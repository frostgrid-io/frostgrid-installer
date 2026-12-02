#!/usr/bin/env python3
"""
Frostgrid Management Script
Similar to AWX's awx-manage, provides utilities for managing encryption keys,
database passwords, and other sensitive configurations.
"""
import os
import sys
import argparse
import getpass
import json
import subprocess
import re
from pathlib import Path
from datetime import datetime
import platform
from urllib.parse import quote, unquote

# Add parent directory to path to import fastapi_app modules
sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

from fastapi_app.core.encryption import EncryptionManager, EncryptionError


class FrostgridManager:
    """Main management class for Frostgrid administrative tasks"""
    
    def __init__(self):
        self.is_development = self._check_development_env()
        self.base_path = self._get_base_path()
        # Pass the correct key path to EncryptionManager based on environment
        key_path = self.base_path / 'security' / 'encryption.key'
        self.encryption = EncryptionManager(key_path=str(key_path))
    
    def _check_development_env(self) -> bool:
        """Check if running in development environment"""
        return (
            os.getenv('ENVIRONMENT') == 'development' or
            platform.system() == 'Darwin' or  # macOS
            'localhost' in os.getenv('DATABASE_URL', '')
        )
    
    def _get_base_path(self) -> Path:
        """Get base path for configuration files"""
        if self.is_development:
            # Development: use user home directory
            return Path.home() / '.frostgrid'
        else:
            # Check if running inside container
            if Path('/app').exists() and str(Path(__file__).resolve()).startswith('/app'):
                # Container environment
                return Path('/app')
            else:
                # Host environment
                return Path('/opt/frostgrid')
    
    def _get_env_file_path(self) -> Path:
        """Get path to environment configuration file"""
        if self.is_development:
            # Development: use local.env in project directory
            return Path(__file__).parent.parent / 'local.env'
        else:
            # Check if running inside container
            if Path('/app').exists() and str(Path(__file__).resolve()).startswith('/app'):
                # Container environment: configs are mounted at /app/configs
                return Path('/app/configs/env.production')
            else:
                # Host environment: configs are at /opt/frostgrid/configs
                return Path('/opt/frostgrid/configs/env.production')
    
    def generate_key(self, args):
        """Generate a new encryption key"""
        print("🔐 Generating new encryption key...")
        
        # Check if key already exists
        if self.encryption.key_path.exists():
            response = input(f"⚠️  Encryption key already exists at {self.encryption.key_path}\n"
                           "Overwrite? This will make existing encrypted data unreadable! [y/N]: ")
            if response.lower() != 'y':
                print("❌ Operation cancelled")
                return 1
        
        # Generate new key
        key = self.encryption.generate_key()
        
        # Save key with proper permissions
        try:
            self.encryption.save_key(key)
            print(f"✅ Encryption key generated and saved to {self.encryption.key_path}")
            print(f"   Permissions set to 600 (owner read/write only)")
            
            # Set ownership if running as root (production only)
            if os.geteuid() == 0 and not self.is_development:
                try:
                    import pwd
                    frostgrid_user = pwd.getpwnam('frostgrid')
                    os.chown(self.encryption.key_path, frostgrid_user.pw_uid, frostgrid_user.pw_gid)
                    os.chown(self.encryption.key_path.parent, frostgrid_user.pw_uid, frostgrid_user.pw_gid)
                    print(f"   Ownership set to frostgrid:frostgrid")
                except Exception as e:
                    print(f"⚠️  Warning: Could not set ownership: {e}")
            
            return 0
        except Exception as e:
            print(f"❌ Failed to save encryption key: {e}")
            return 1
    
    def encrypt_db_password(self, args):
        """Encrypt database password and update configuration"""
        print("🔐 Encrypting database password...")
        
        # Check if encryption key exists
        if not self.encryption.key_path.exists():
            print(f"❌ Encryption key not found at {self.encryption.key_path}")
            print("   Run 'frostgrid-manage generate-key' first")
            return 1
        
        # Get current database URL
        env_file = self._get_env_file_path()
        if not env_file.exists():
            print(f"❌ Configuration file not found at {env_file}")
            return 1
        
        # Read current configuration
        with open(env_file, 'r') as f:
            env_content = f.read()
        
        # Parse DATABASE_URL
        db_url_match = re.search(r'DATABASE_URL=(.+)', env_content)
        if not db_url_match:
            print("❌ DATABASE_URL not found in configuration")
            return 1
        
        db_url = db_url_match.group(1)
        
        # Extract password from URL
        # Format: postgresql://user:password@host:port/database
        url_match = re.match(r'(postgresql(?:\+\w+)?://[^:]+:)([^@]+)(@.+)', db_url)
        if not url_match:
            print("❌ Could not parse DATABASE_URL")
            return 1
        
        prefix = url_match.group(1)
        current_password = unquote(url_match.group(2))
        suffix = url_match.group(3)
        
        # Check if password is already encrypted (base64 pattern)
        if re.match(r'^[A-Za-z0-9+/]+=*$', current_password) and len(current_password) > 50:
            print("ℹ️  Database password appears to be already encrypted")
            response = input("Re-encrypt with current key? [y/N]: ")
            if response.lower() != 'y':
                return 0
        
        # Get password to encrypt
        if args.password:
            password = args.password
        else:
            # Try to decrypt if already encrypted
            try:
                password = self.encryption.decrypt(current_password)
                print(f"ℹ️  Using decrypted password from configuration")
            except:
                password = current_password
                print(f"ℹ️  Using password from configuration: {password[:3]}...")
        
        # Encrypt password
        try:
            encrypted_password = self.encryption.encrypt(password)
            
            # Update configuration
            new_db_url = f"{prefix}{quote(encrypted_password, safe='')}{suffix}"
            new_content = env_content.replace(
                f'DATABASE_URL={db_url}',
                f'DATABASE_URL={new_db_url}'
            )
            
            # Add encryption marker if not present
            if 'DB_PASSWORD_ENCRYPTED=' not in new_content:
                new_content += '\n# Database password encryption\nDB_PASSWORD_ENCRYPTED=true\n'
            
            # Backup current file. This pre-encryption copy contains the
            # plaintext secret, so restrict it to owner-only before writing.
            backup_file = env_file.with_suffix('.bak.' + datetime.now().strftime('%Y%m%d_%H%M%S'))
            with open(backup_file, 'w') as f:
                f.write(env_content)
            os.chmod(backup_file, 0o600)
            
            # Write updated configuration (owner rw, group r, no world access).
            with open(env_file, 'w') as f:
                f.write(new_content)
            os.chmod(env_file, 0o640)
            
            print(f"✅ Database password encrypted successfully")
            print(f"   Backup saved to: {backup_file}")
            print(f"   Configuration updated: {env_file}")
            
            return 0
            
        except Exception as e:
            print(f"❌ Failed to encrypt password: {e}")
            return 1
    
    def decrypt_db_password(self, args):
        """Decrypt database password for viewing or external use"""
        print("🔓 Decrypting database password...")
        
        # Check if encryption key exists
        if not self.encryption.key_path.exists():
            print(f"❌ Encryption key not found at {self.encryption.key_path}")
            return 1
        
        # Get current database URL
        env_file = self._get_env_file_path()
        if not env_file.exists():
            print(f"❌ Configuration file not found at {env_file}")
            return 1
        
        # Read current configuration
        with open(env_file, 'r') as f:
            env_content = f.read()
        
        # Parse DATABASE_URL
        db_url_match = re.search(r'DATABASE_URL=(.+)', env_content)
        if not db_url_match:
            print("❌ DATABASE_URL not found in configuration")
            return 1
        
        db_url = db_url_match.group(1)
        
        # Extract password from URL
        url_match = re.match(r'(postgresql(?:\+\w+)?://[^:]+:)([^@]+)(@.+)', db_url)
        if not url_match:
            print("❌ Could not parse DATABASE_URL")
            return 1
        
        encrypted_password = unquote(url_match.group(2))
        
        # Decrypt password
        try:
            password = self.encryption.decrypt(encrypted_password)
            
            if args.show:
                print(f"📋 Decrypted password: {password}")
            else:
                print(f"📋 Decrypted password: {password[:3]}... (use --show to display full password)")
            
            # Show full connection string if requested
            if args.connection_string:
                prefix = url_match.group(1)
                suffix = url_match.group(3)
                full_url = f"{prefix}{password}{suffix}"
                print(f"📋 Full connection string: {full_url}")
            
            return 0
            
        except Exception as e:
            print(f"❌ Failed to decrypt password: {e}")
            print("   Password might not be encrypted or key might be wrong")
            return 1

    def encrypt_redis_url(self, args):
        """Encrypt Redis URL password and update configuration"""
        print("🔐 Encrypting Redis URL password...")

        if not self.encryption.key_path.exists():
            print(f"❌ Encryption key not found at {self.encryption.key_path}")
            print("   Run 'frostgrid-manage generate-key' first")
            return 1

        env_file = self._get_env_file_path()
        if not env_file.exists():
            print(f"❌ Configuration file not found at {env_file}")
            return 1

        with open(env_file, 'r') as f:
            env_content = f.read()

        redis_url_match = re.search(r'REDIS_URL=(.+)', env_content)
        if not redis_url_match:
            print("❌ REDIS_URL not found in configuration")
            return 1

        redis_url = redis_url_match.group(1)
        url_match = re.match(r'(redis://)([^@]+)(@.+)', redis_url)
        if not url_match:
            print("❌ Could not parse REDIS_URL (expected redis://user:password@host:port/db)")
            return 1

        prefix = url_match.group(1)
        auth_part = url_match.group(2)
        suffix = url_match.group(3)
        if ':' not in auth_part:
            print("❌ REDIS_URL does not contain a password component")
            return 1
        username, current_password = auth_part.rsplit(':', 1)
        current_password = unquote(current_password)

        if re.match(r'^[A-Za-z0-9+/]+=*$', current_password) and len(current_password) > 50:
            print("ℹ️  Redis URL password appears to be already encrypted")
            response = input("Re-encrypt with current key? [y/N]: ")
            if response.lower() != 'y':
                return 0

        if args.password:
            password = args.password
        else:
            try:
                password = self.encryption.decrypt(current_password)
                print("ℹ️  Using decrypted password from configuration")
            except Exception:
                password = current_password
                print(f"ℹ️  Using password from configuration: {password[:3]}...")

        try:
            encrypted_password = self.encryption.encrypt(password)
            encoded_password = quote(encrypted_password, safe='')
            new_redis_url = f"{prefix}{username}:{encoded_password}{suffix}"
            new_content = env_content.replace(
                f'REDIS_URL={redis_url}',
                f'REDIS_URL={new_redis_url}'
            )

            if 'REDIS_URL_ENCRYPTED=' in new_content:
                new_content = re.sub(r'REDIS_URL_ENCRYPTED=.*', 'REDIS_URL_ENCRYPTED=true', new_content)
            else:
                new_content += '\n# Redis URL password encryption\nREDIS_URL_ENCRYPTED=true\n'

            # Pre-encryption backup holds the plaintext secret; owner-only.
            backup_file = env_file.with_suffix('.bak.' + datetime.now().strftime('%Y%m%d_%H%M%S'))
            with open(backup_file, 'w') as f:
                f.write(env_content)
            os.chmod(backup_file, 0o600)

            with open(env_file, 'w') as f:
                f.write(new_content)
            os.chmod(env_file, 0o640)

            print("✅ Redis URL password encrypted successfully")
            print(f"   Backup saved to: {backup_file}")
            print(f"   Configuration updated: {env_file}")
            return 0

        except Exception as e:
            print(f"❌ Failed to encrypt Redis URL password: {e}")
            return 1

    def decrypt_redis_url(self, args):
        """Decrypt Redis URL password for viewing or external use"""
        print("🔓 Decrypting Redis URL password...")

        if not self.encryption.key_path.exists():
            print(f"❌ Encryption key not found at {self.encryption.key_path}")
            return 1

        env_file = self._get_env_file_path()
        if not env_file.exists():
            print(f"❌ Configuration file not found at {env_file}")
            return 1

        with open(env_file, 'r') as f:
            env_content = f.read()

        redis_url_match = re.search(r'REDIS_URL=(.+)', env_content)
        if not redis_url_match:
            print("❌ REDIS_URL not found in configuration")
            return 1

        redis_url = redis_url_match.group(1)
        url_match = re.match(r'(redis://)([^@]+)(@.+)', redis_url)
        if not url_match:
            print("❌ Could not parse REDIS_URL")
            return 1

        prefix = url_match.group(1)
        auth_part = url_match.group(2)
        suffix = url_match.group(3)
        if ':' not in auth_part:
            print("❌ REDIS_URL does not contain a password component")
            return 1
        username, encrypted_password = auth_part.rsplit(':', 1)
        encrypted_password = unquote(encrypted_password)

        try:
            password = self.encryption.decrypt(encrypted_password)
            if args.show:
                print(f"📋 Decrypted Redis password: {password}")
            else:
                print(f"📋 Decrypted Redis password: {password[:3]}... (use --show to display full password)")

            if args.connection_string:
                full_url = f"{prefix}{username}:{password}{suffix}"
                print(f"📋 Full Redis URL: {full_url}")
            return 0
        except Exception as e:
            print(f"❌ Failed to decrypt Redis URL password: {e}")
            print("   Password might not be encrypted or key might be wrong")
            return 1
    
    def rotate_db_password(self, args):
        """Generate new database password and update all configurations"""
        print("🔄 Rotating database password...")
        
        if self.is_development:
            print("⚠️  Password rotation is only supported in production environment")
            return 1
        
        # Generate new password
        import secrets
        import string
        alphabet = string.ascii_letters + string.digits
        new_password = ''.join(secrets.choice(alphabet) for _ in range(24))
        
        print(f"📝 Generated new password: {new_password[:3]}...")
        
        # Update PostgreSQL password
        try:
            # Connect to database and change password
            import psycopg2
            from urllib.parse import urlparse
            
            # Get current database URL
            env_file = self._get_env_file_path()
            with open(env_file, 'r') as f:
                env_content = f.read()
            
            db_url_match = re.search(r'DATABASE_URL=(.+)', env_content)
            if not db_url_match:
                print("❌ DATABASE_URL not found")
                return 1
            
            current_db_url = db_url_match.group(1)
            
            # Check if password is encrypted and decrypt if needed
            url_match = re.match(r'(postgresql(?:\+\w+)?://[^:]+:)([^@]+)(@.+)', current_db_url)
            if not url_match:
                print("❌ Could not parse DATABASE_URL")
                return 1
            
            prefix = url_match.group(1)
            current_password = unquote(url_match.group(2))
            suffix = url_match.group(3)
            
            # Check if password is encrypted (base64 pattern) and decrypt it
            if re.match(r'^[A-Za-z0-9+/]+=*$', current_password) and len(current_password) > 50:
                print("ℹ️  Decrypting current database password...")
                try:
                    decrypted_password = self.encryption.decrypt(current_password)
                    # Create decrypted URL for connection
                    decrypted_db_url = f"{prefix}{decrypted_password}{suffix}"
                except Exception as e:
                    print(f"❌ Failed to decrypt current password: {e}")
                    return 1
            else:
                # Password is not encrypted
                decrypted_password = current_password
                decrypted_db_url = current_db_url
            
            # Parse the decrypted URL
            parsed = urlparse(decrypted_db_url)
            
            # Connect using current database credentials to change password
            conn = psycopg2.connect(
                host=parsed.hostname,
                port=parsed.port,
                database=parsed.path.lstrip('/'),  # Remove leading slash from path
                user=parsed.username,
                password=decrypted_password
            )
            
            with conn.cursor() as cur:
                # Note: Username must be formatted directly (not parameterized) for ALTER USER
                cur.execute(
                    f"ALTER USER {parsed.username} WITH PASSWORD %s",
                    (new_password,)
                )
            conn.commit()
            conn.close()
            
            print("✅ PostgreSQL password updated")
            
            # Now update configuration with encrypted password
            self.encrypt_db_password(argparse.Namespace(password=new_password))
            
            print("✅ Password rotation complete")
            print("   Please restart all Frostgrid services")
            
            return 0
            
        except Exception as e:
            print(f"❌ Failed to rotate password: {e}")
            return 1
    
    def show_info(self, args):
        """Show current encryption configuration"""
        print("ℹ️  Frostgrid Encryption Information")
        print(f"   Environment: {'Development' if self.is_development else 'Production'}")
        print(f"   Base path: {self.base_path}")
        print(f"   Key path: {self.encryption.key_path}")
        print(f"   Key exists: {'Yes ✅' if self.encryption.key_path.exists() else 'No ❌'}")
        
        if self.encryption.key_path.exists():
            stat = os.stat(self.encryption.key_path)
            print(f"   Key permissions: {oct(stat.st_mode)[-3:]}")
            print(f"   Key modified: {datetime.fromtimestamp(stat.st_mtime).strftime('%Y-%m-%d %H:%M:%S')}")
        
        # Check if database password is encrypted
        env_file = self._get_env_file_path()
        if env_file.exists():
            with open(env_file, 'r') as f:
                env_content = f.read()
            
            is_encrypted = 'DB_PASSWORD_ENCRYPTED=true' in env_content
            print(f"   Database password encrypted: {'Yes ✅' if is_encrypted else 'No ❌'}")
            redis_is_encrypted = 'REDIS_URL_ENCRYPTED=true' in env_content
            print(f"   Redis URL password encrypted: {'Yes ✅' if redis_is_encrypted else 'No ❌'}")
        
        return 0


    def verify_secrets(self, args):
        """Check every stored secret is encrypted and opens with the current key."""
        import asyncio
        from fastapi_app.migrate_platform_secrets import find_secret_problems

        checked, problems = asyncio.run(find_secret_problems())
        for problem in problems:
            print(f"❌ {problem}")
        if problems:
            print(f"❌ {len(problems)} of {checked} stored secrets have a problem")
            return 1
        print(f"✅ All {checked} stored secrets are encrypted and readable")
        return 0


def main():
    """Main entry point"""
    parser = argparse.ArgumentParser(
        description='Frostgrid Management Utility',
        formatter_class=argparse.RawDescriptionHelpFormatter,
        epilog="""
Examples:
  frostgrid-manage generate-key              Generate new encryption key
  frostgrid-manage encrypt-db-password       Encrypt database password
  frostgrid-manage decrypt-db-password       Show decrypted database password
  frostgrid-manage encrypt-redis-url         Encrypt Redis URL password
  frostgrid-manage decrypt-redis-url         Show decrypted Redis URL password
  frostgrid-manage rotate-db-password        Generate and set new database password
  frostgrid-manage info                      Show encryption configuration
        """
    )
    
    subparsers = parser.add_subparsers(dest='command', help='Commands')
    
    # generate-key command
    parser_genkey = subparsers.add_parser('generate-key', help='Generate new encryption key')
    
    # encrypt-db-password command
    parser_encrypt = subparsers.add_parser('encrypt-db-password', help='Encrypt database password')
    parser_encrypt.add_argument('--password', help='Password to encrypt (otherwise uses current)')
    
    # decrypt-db-password command
    parser_decrypt = subparsers.add_parser('decrypt-db-password', help='Decrypt database password')
    parser_decrypt.add_argument('--show', action='store_true', help='Show full password')
    parser_decrypt.add_argument('--connection-string', action='store_true', 
                               help='Show full connection string with decrypted password')

    # encrypt-redis-url command
    parser_encrypt_redis = subparsers.add_parser('encrypt-redis-url', help='Encrypt Redis URL password')
    parser_encrypt_redis.add_argument('--password', help='Password to encrypt (otherwise uses current)')

    # decrypt-redis-url command
    parser_decrypt_redis = subparsers.add_parser('decrypt-redis-url', help='Decrypt Redis URL password')
    parser_decrypt_redis.add_argument('--show', action='store_true', help='Show full password')
    parser_decrypt_redis.add_argument('--connection-string', action='store_true',
                                      help='Show full Redis URL with decrypted password')
    
    # rotate-db-password command
    parser_rotate = subparsers.add_parser('rotate-db-password', 
                                         help='Generate new password and update database')
    
    # info command
    parser_info = subparsers.add_parser('info', help='Show encryption configuration')

    # verify-secrets command
    parser_verify = subparsers.add_parser('verify-secrets',
                                          help='Check every stored secret is encrypted and readable')
    
    args = parser.parse_args()
    
    if not args.command:
        parser.print_help()
        return 1
    
    # Create manager instance
    manager = FrostgridManager()
    
    # Execute command
    commands = {
        'generate-key': manager.generate_key,
        'encrypt-db-password': manager.encrypt_db_password,
        'decrypt-db-password': manager.decrypt_db_password,
        'encrypt-redis-url': manager.encrypt_redis_url,
        'decrypt-redis-url': manager.decrypt_redis_url,
        'rotate-db-password': manager.rotate_db_password,
        'info': manager.show_info,
        'verify-secrets': manager.verify_secrets,
    }
    
    if args.command in commands:
        return commands[args.command](args)
    else:
        print(f"Unknown command: {args.command}")
        return 1


if __name__ == '__main__':
    sys.exit(main())
