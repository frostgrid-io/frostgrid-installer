#!/bin/bash

# Frostgrid Comprehensive Installation Script
# This script installs all required packages, creates users, sets up directories,
# configures containers, and starts the Frostgrid application
set -e

# Configuration
DEPLOYMENT_DIR="/opt/frostgrid"
# Registry the images come from when nothing else names one (keep in sync with
# manage.sh). FROSTGRID_REGISTRY, in the shell or in env.production, names another.
DEFAULT_REGISTRY="registry.gitlab.com/frostgrid/frostgrid"
# The version this installer belongs to (keep in sync with manage.sh): the file
# VERSION beside the scripts folder, which a release stamps with its tag. It is
# what gets installed when --version names no other. Empty in a checkout that is
# no release: its file still holds the placeholder.
installer_version() {
    local file stamp
    file="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../VERSION"
    [ -f "$file" ] || return 0
    stamp="$(head -n 1 "$file" | tr -d '[:space:]')"
    [[ "$stamp" =~ ^[0-9]+([.][0-9]+)*$ ]] && printf '%s' "$stamp"
    return 0
}
INSTALLER_VERSION="$(installer_version)"
# With no version of its own the installer asks for "latest", which a registry
# that holds only releases does not have.
IMAGE_VERSION="${INSTALLER_VERSION:-latest}"
# 1 once --version named one.
VERSION_GIVEN=0
if [ -n "$INSTALLER_VERSION" ]; then
    DEFAULT_VERSION_NOTE="$INSTALLER_VERSION, this installer's own"
else
    DEFAULT_VERSION_NOTE="latest: this installer has no version of its own"
fi
EDA_RULEBOOK_IMAGE_VERSION="v1.3.2"
EDA_RULEBOOK_IMAGE_REPO="frostgrid-eda-rulebook"
# Database start commands (keep in sync with manage.sh): listen only on the
# pod's loopback, so EDA activation containers on frostgrid-network cannot reach them.
POSTGRES_CMD=(postgres -c listen_addresses=localhost)
VALKEY_CMD=(valkey-server --aclfile /etc/valkey/users.acl --maxmemory 256mb --maxmemory-policy noeviction --bind 127.0.0.1 -::1)
POD_NAME="frostgrid-pod"
NETWORK_NAME="frostgrid-network"

# --- Rootless Podman configuration ------------------------------------------
# The entire stack runs under the unprivileged "frostgrid" user (rootless Podman).
# These identifiers drive the rootless user session, the per-user systemd
# manager, and the per-user Podman API socket.
APP_USER="frostgrid"
APP_UID="1500"
APP_GID="1500"
# Celery shares job workspaces with job containers through this group. A job runs
# as a host id of its own, not frostgrid. Must match JOB_GROUP_IN_CELERY in
# fastapi_app/services/runner_workspace_service.py.
JOB_GROUP_IN_CELERY="3001"
# subuid/subgid range delegated to frostgrid for in-container UID mapping. 65536
# covers every UID we use inside containers (postgres 70, valkey 999, ...).
APP_SUBID_START="100000"
APP_SUBID_COUNT="65536"
# Per-user runtime dir (created by `loginctl enable-linger`). Holds the user
# systemd manager bus and the rootless Podman socket.
APP_RUNTIME_DIR="/run/user/${APP_UID}"
# Rootless Podman API socket published by the per-user podman.socket unit.
APP_PODMAN_SOCKET="${APP_RUNTIME_DIR}/podman/podman.sock"
# Host port the frontend publishes HTTPS on. Rootless Podman cannot bind
# privileged ports (<1024), so HTTPS is served on a high port instead of 443.
HTTPS_PORT="${HTTPS_PORT:-8443}"
APP_LOG_DIR="/var/log/frostgrid"

# Run a command as the lingering frostgrid user with the environment its user
# systemd manager and rootless Podman need. HOME points rootless container
# storage at /opt/frostgrid/.local; XDG_RUNTIME_DIR + DBUS reach the user systemd
# manager and the rootless Podman socket. Use this in place of bare
# `systemctl --user`; bare `podman` is routed automatically (see below).
as_app_user() {
    # A container must not inherit the proxy of the shell that creates it. Podman
    # copies proxy variables in by default, password included, and they would stay
    # until the container is created again: an install or update that runs with a
    # proxy would leave it in every Frostgrid container. A container gets a proxy only
    # from env.production. Pulls are not touched, so they still use the shell's proxy.
    if [ "${1:-}" = podman ] && { [ "${2:-}" = run ] || [ "${2:-}" = create ]; }; then
        set -- podman "$2" --http-proxy=false "${@:3}"
    fi
    # From /: rootless Podman enters the folder it was started in and stops if it
    # cannot, and frostgrid may not enter the one this script runs from, such as an
    # installer unpacked in root's home. Every path passed in is absolute.
    # Without the registry login: Podman's helpers (conmon, pasta, rootlessport)
    # keep the environment they start with for as long as the containers run, and
    # `podman login` takes the token on stdin.
    (cd / && runuser -u "$APP_USER" -- env -u REGISTRY_USER -u REGISTRY_PASSWORD \
        HOME="$DEPLOYMENT_DIR" \
        XDG_RUNTIME_DIR="$APP_RUNTIME_DIR" \
        XDG_CONFIG_HOME="$DEPLOYMENT_DIR/.config" \
        DBUS_SESSION_BUS_ADDRESS="unix:path=${APP_RUNTIME_DIR}/bus" \
        "$@")
}

# Route every `podman ...` invocation in this script through the rootless frostgrid
# session. The function only exists in this (root) shell; the runuser/env child
# process executes the real /usr/bin/podman binary, so there is no recursion.
# This converts all create/run/exec/pull/unshare calls (including array-based
# ones like "${PODMAN_CMD[@]}") to rootless without editing each call site.
podman() {
    as_app_user podman "$@"
}

# Base images of runtime environments. Podman downloads them itself and takes no
# proxy from a build, so they are fetched here, where the admin's shell has the
# proxy during an install or update. Keep the list in step with BASE_IMAGES in
# fastapi_app/services/direct_builder_service.py of the application.
# FROSTGRID_BASE_PYTHON_VERSIONS in env.production narrows it; empty fetches none.
RUNTIME_BASE_IMAGE_PREFIX="registry.access.redhat.com/ubi9/python-"
# Red Hat publishes no ubi9 image for Python 3.10.
RUNTIME_BASE_PYTHON_VERSIONS="3.9 3.11 3.12"

runtime_base_python_versions() {
    local env_file="$DEPLOYMENT_DIR/configs/env.production"
    if grep -q '^FROSTGRID_BASE_PYTHON_VERSIONS=' "$env_file" 2>/dev/null; then
        sed -n 's/^FROSTGRID_BASE_PYTHON_VERSIONS=//p' "$env_file" | tail -1 | tr -d "\"'" | tr ',' ' '
    else
        echo "$RUNTIME_BASE_PYTHON_VERSIONS"
    fi
}

# Never fails the caller: a host with no way out keeps the images it has. The
# pull runs the real binary, so the proxy in this shell reaches it.
pull_runtime_base_images() {
    local versions version image problem unreachable=0
    versions=$(runtime_base_python_versions)
    if [ -z "${versions// /}" ]; then
        echo "ℹ️  Base images of runtime environments are not fetched (FROSTGRID_BASE_PYTHON_VERSIONS is empty)"
        return 0
    fi
    echo "📥 Fetching the base images of runtime environments (Python $(echo $versions))..."
    for version in $versions; do
        case "$version" in
            3.9|3.11|3.12) ;;
            *) echo "   ⚠️  Python $version is not a version Frostgrid builds; skipped"; continue ;;
        esac
        image="${RUNTIME_BASE_IMAGE_PREFIX}${version//./}"
        if problem=$(as_app_user timeout 900 podman pull -q "$image" 2>&1 >/dev/null); then
            echo "   ✅ Python $version: $image"
            continue
        fi
        echo "   ⚠️  Python $version: $image could not be fetched"
        case "$problem" in
            *"dial tcp"*|*"no route to host"*|*"connection refused"*|*"i/o timeout"*|*"no such host"*|*"proxyconnect"*|*"Proxy Authentication"*|*"deadline exceeded"*|"")
                # The registry is out of reach, or the pull ran out of time: the others would fail the same way.
                unreachable=1
                break
                ;;
            *)
                # The registry answered: this one image is the problem. The last line says which.
                echo "      $(printf '%s' "$problem" | tail -n 1 | cut -c1-200)"
                ;;
        esac
    done
    if [ "$unreachable" = 1 ]; then
        echo "   ⚠️  The registry was not reached, so the rest was not tried. A runtime environment"
        echo "      builds only for a Python version whose base image is on this host. Behind a"
        echo "      proxy, set it in the shell and run:"
        echo "      https_proxy=http://<proxy>:<port> ./manage.sh pull-base-images"
    fi
    return 0
}

# Container logs go to fixed files that outlive the containers, for the client's
# log agent to read. At the size limit conmon starts a new file, so set
# FROSTGRID_LOG_MAX_SIZE in env.production to keep more. Do not add logrotate with
# copytruncate: after that first new file conmon no longer appends, so truncating
# leaves a run of NUL bytes.
container_log_args() {
    local size
    sudo install -d -m 0750 -o "$APP_USER" -g "$APP_USER" "$APP_LOG_DIR"
    size=$(sed -n 's/^FROSTGRID_LOG_MAX_SIZE=//p' "$DEPLOYMENT_DIR/configs/env.production" 2>/dev/null | tail -1)
    echo "--log-driver k8s-file --log-opt path=$APP_LOG_DIR/$1.log --log-opt max-size=${size:-500mb}"
}

# Chown a host path to the host UID/GID that the given in-container UID/GID
# maps to under the pod's --userns=keep-id mapping. For an in-container UID C
# below the frostgrid UID (1500) -- which covers postgres and valkey (999) --
# keep-id maps C to host (${APP_SUBID_START} + C). We chown directly as root
# (which can target any host UID); note this differs from `podman unshare`'s
# default mapping, so do not use unshare here. Usage: map_chown [-R] <uid:gid> <path>
map_chown() {
    local recurse=""
    if [ "$1" = "-R" ]; then recurse="-R"; shift; fi
    local owner="$1"
    local path="$2"
    local cuid="${owner%%:*}"
    local cgid="${owner##*:}"
    local huid=$(( APP_SUBID_START + cuid ))
    local hgid=$(( APP_SUBID_START + cgid ))
    chown $recurse "${huid}:${hgid}" "$path"
}

# One registry setting: the shell's value wins, then the line in env.production.
# Before a first install has put that file in place, the copy in this package is
# read, because setup_configuration installs that very file.
registry_setting() {
    local key="$1" value="${!1:-}" env_file="$DEPLOYMENT_DIR/configs/env.production"
    [ -f "$env_file" ] || env_file="../configs/env.production"
    [ -n "$value" ] || value="$(sed -n "s/^$key=//p" "$env_file" 2>/dev/null | tail -1 | tr -d "\"'")"
    printf '%s' "$value"
}

# Sets REGISTRY, the registry and project every image is pulled from, and
# REGISTRY_TLS_ARGS, which goes on every call that talks to it. The certificate
# is checked unless FROSTGRID_REGISTRY_TLS_VERIFY=false says the registry has none
# that can be checked, as a registry on a private network may not.
resolve_registry() {
    REGISTRY="$(registry_setting FROSTGRID_REGISTRY)"
    REGISTRY="${REGISTRY:-$DEFAULT_REGISTRY}"
    REGISTRY_TLS_ARGS=()
    case "$(registry_setting FROSTGRID_REGISTRY_TLS_VERIFY | tr '[:upper:]' '[:lower:]')" in
        false|0|no) REGISTRY_TLS_ARGS=(--tls-verify=false) ;;
    esac
}

# Make sure the frostgrid user (rootless Podman keeps its own credentials) is logged
# in to the registry. Never prompts without a terminal, so unattended installs
# fail fast instead of waiting for input:
#   1. REGISTRY_USER / REGISTRY_PASSWORD are set: log in with them, in place of
#      any login stored before. This is how a renewed token takes effect. If the
#      registry refuses them the answer is 2, and the login stored before
#      stays as it was.
#   2. frostgrid is already logged in
#   3. root is logged in (e.g. `podman login` by automation): reuse root's auth file
#   4. interactive terminal: prompt
ensure_registry_login() {
    local registry="${REGISTRY%%/*}" auth_dir="$DEPLOYMENT_DIR/.config/containers" root_auth
    # Written here, not to the default under the runtime directory, which a reboot
    # empties.
    install -d -o "$APP_USER" -g "$APP_USER" -m 700 "$DEPLOYMENT_DIR/.config" "$auth_dir"
    if [ -n "${REGISTRY_USER:-}" ] && [ -n "${REGISTRY_PASSWORD:-}" ]; then
        # A refused login leaves the file as it was, so a mistyped token does not
        # cost the login stored before.
        if printf '%s\n' "$REGISTRY_PASSWORD" \
            | podman login --authfile "$auth_dir/auth.json" "${REGISTRY_TLS_ARGS[@]}" -u "$REGISTRY_USER" --password-stdin "$registry"; then
            # Podman reads the file under the runtime directory before this one, so
            # a login left there would be used instead of the token given now.
            podman logout --authfile "$APP_RUNTIME_DIR/containers/auth.json" "$registry" >/dev/null 2>&1 || true
            return 0
        fi
        echo "❌ Could not log in to $registry with REGISTRY_USER and REGISTRY_PASSWORD (Podman's reason is above)" >&2
        return 2
    fi
    podman login --get-login "$registry" >/dev/null 2>&1 && return 0
    for root_auth in /run/user/0/containers/auth.json /run/containers/0/auth.json /root/.config/containers/auth.json; do
        [ -f "$root_auth" ] && grep -q "\"$registry\"" "$root_auth" || continue
        install -o "$APP_USER" -g "$APP_USER" -m 600 "$root_auth" "$auth_dir/auth.json"
        podman login --get-login "$registry" >/dev/null 2>&1 && return 0
    done
    if [ -t 0 ]; then
        podman login --authfile "$auth_dir/auth.json" "${REGISTRY_TLS_ARGS[@]}" "$registry" && return 0
    fi
    return 1
}

# The images no install can do without (keep in sync with check_update_images in
# manage.sh).
REQUIRED_IMAGES=(frostgrid-backend frostgrid-frontend frostgrid-celery frostgrid-action-runner frostgrid-valkey frostgrid-postgres)

# Stops before anything is pulled, and before any container or database exists,
# if the registry does not hold every required image in the version asked for.
# Each missing image used to be a warning only, and the install went on until it
# failed after the database was already set up.
check_install_images() {
    local name tags newest
    for name in "${REQUIRED_IMAGES[@]}"; do
        if ! tags=$(podman search "${REGISTRY_TLS_ARGS[@]}" --list-tags --limit 5000 --format '{{.Tag}}' "$REGISTRY/$name"); then
            log_error "Cannot read $name from $REGISTRY. Check the registry login. Nothing was pulled."
            exit 1
        fi
        grep -qxF "$IMAGE_VERSION" <<<"$tags" && continue

        if [ "$VERSION_GIVEN" = 1 ] || [ -n "$INSTALLER_VERSION" ]; then
            log_error "$name:$IMAGE_VERSION is not in $REGISTRY. Nothing was pulled."
        else
            log_error "No --version was given and this installer has none of its own, so it asked for '$IMAGE_VERSION', and $REGISTRY has no such $name. Nothing was pulled."
        fi
        newest="$(grep -E '^[0-9]+([.][0-9]+)*$' <<<"$tags" | sort -V | tail -1)"
        if [ -n "$newest" ]; then
            log_info "Versions there: $(grep -E '^[0-9]+([.][0-9]+)*$' <<<"$tags" | sort -V | tail -5 | tr '\n' ' ')"
            log_info "Run the installer again with one of them: sudo ./install.sh --version $newest"
        fi
        exit 1
    done
}

# A required image that cannot be pulled ends the install here, before any
# container exists, so the installer can simply be run again.
stop_without_image() {
    log_error "Could not pull $1:$IMAGE_VERSION from $REGISTRY (Podman's reason is above). No container was made: run the installer again."
    exit 1
}

# uid:gid of <user> inside <image>: postgres is 70:70 on Alpine and 999:999 on
# Debian, so ownership and --user always follow the image that runs.
image_user_ids() {
    local image="$1" user="$2" uid gid
    uid="$(podman run --rm --pull=never --entrypoint id "$image" -u "$user" 2>/dev/null)" || return 1
    gid="$(podman run --rm --pull=never --entrypoint id "$image" -g "$user" 2>/dev/null)" || return 1
    echo "$uid:$gid"
}

# Color codes for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m' # No Color

# Helper functions
log_info() {
    echo -e "${BLUE}ℹ️  $1${NC}"
}

log_success() {
    echo -e "${GREEN}✅ $1${NC}"
}

log_warning() {
    echo -e "${YELLOW}⚠️  $1${NC}"
}

log_error() {
    echo -e "${RED}❌ $1${NC}"
}

log_header() {
    echo -e "${BLUE}🚀 $1${NC}"
    echo "=================================="
}

usage() {
    cat <<EOF
Usage: sudo ./install.sh [--version <tag>]

Options:
  -v, --version <tag>   Install that version
                        (default: $DEFAULT_VERSION_NOTE)
  -h, --help            Show this help message

Environment:
  REGISTRY_USER, REGISTRY_PASSWORD   Log in to the registry with these (otherwise
                                     the installer asks at the prompt)
  FROSTGRID_REGISTRY                     Registry and project that hold the images

Examples:
  sudo ./install.sh
  sudo ./install.sh --version 1.2.3
EOF
}

parse_version_args() {
    while [ $# -gt 0 ]; do
        case "$1" in
            -h|--help)
                usage
                exit 0
                ;;
            -v|--version)
                shift
                if [ -z "${1:-}" ]; then
                    echo "Error: --version requires a value" >&2
                    usage >&2
                    exit 2
                fi
                IMAGE_VERSION="$1"
                VERSION_GIVEN=1
                ;;
            --version=*)
                IMAGE_VERSION="${1#*=}"
                if [ -z "$IMAGE_VERSION" ]; then
                    echo "Error: --version requires a value" >&2
                    usage >&2
                    exit 2
                fi
                VERSION_GIVEN=1
                ;;
            *)
                echo "Error: Unknown argument: $1" >&2
                usage >&2
                exit 2
                ;;
        esac
        shift
    done
}

# Generate secure random password
generate_db_password() {
    # Generate a 24-character random password
    local password=$(openssl rand -base64 18 | tr -d "=+/" | cut -c1-24)
    echo "$password"
}

generate_valkey_password() {
    # Generate a 24-character random password
    local password=$(openssl rand -base64 18 | tr -d "=+/" | cut -c1-24)
    echo "$password"
}

set_env_value() {
    local env_file="${1:-}"
    local key="${2:-}"
    local value="${3:-}"
    local tmp_file

    [ -n "$env_file" ] && [ -n "$key" ] || return 1
    tmp_file="$(mktemp)"
    awk -v key="$key" -v value="$value" '
        BEGIN { done = 0 }
        $0 ~ "^[[:space:]]*(export[[:space:]]+)?" key "[[:space:]]*=" {
            if (!done) {
                print key "=" value
                done = 1
            }
            next
        }
        { print }
        END {
            if (!done) {
                print key "=" value
            }
        }
    ' "$env_file" > "$tmp_file"
    cat "$tmp_file" > "$env_file"
    rm -f "$tmp_file"
}

# The backend refuses to start with a missing, short (< 32 chars) or published
# JWT signing key; keep this list in sync with KNOWN_DEFAULT_SECRET_KEYS in
# fastapi_app/core/security.py.
secret_key_is_weak() {
    local key="${1:-}"

    case "$key" in
        ""|supersecretkey|local-development-secret-key|local-development-secret-key-change-in-production|your-super-secret-key-change-in-production)
            return 0 ;;
    esac
    [ "${#key}" -lt 32 ]
}

# Generate a per-host SECRET_KEY when the current one is weak. Must run before
# the backend container is created: --env-file is read at create time.
ensure_secret_key() {
    local env_file="${1:-}"
    local current

    current="$(sed -n 's/^SECRET_KEY=//p' "$env_file" 2>/dev/null | tail -1)"
    if secret_key_is_weak "$current"; then
        set_env_value "$env_file" "SECRET_KEY" "$(openssl rand -hex 32)"
        log_success "Generated a per-host SECRET_KEY"
    else
        log_info "SECRET_KEY already present and strong"
    fi
}

# Check if running as root
check_root() {
    if [ "$EUID" -ne 0 ]; then
        log_error "This script must be run as root"
        echo "Usage: sudo ./install.sh [--version <tag>]"
        exit 1
    fi
}

# SELinux handling functions
check_selinux() {
    if command -v getenforce >/dev/null 2>&1; then
        SELINUX_STATUS=$(getenforce)
        if [ "$SELINUX_STATUS" = "Enforcing" ] || [ "$SELINUX_STATUS" = "Permissive" ]; then
            log_info "SELinux detected: $SELINUX_STATUS"
            return 0
        else
            log_info "SELinux is disabled"
            return 1
        fi
    else
        log_info "SELinux not detected"
        return 1
    fi
}

configure_selinux_for_podman() {
    if ! check_selinux; then
        return 0
    fi
    
    log_info "Configuring SELinux for Podman containers..."
    
    # Install SELinux policy packages for containers
    if command -v dnf >/dev/null 2>&1; then
        dnf install -y container-selinux selinux-policy-targeted policycoreutils-python-utils 2>/dev/null || true
    elif command -v yum >/dev/null 2>&1; then
        yum install -y container-selinux selinux-policy-targeted policycoreutils-python-utils 2>/dev/null || true
    fi
    
    # Set proper SELinux contexts for volume directories
    log_info "Setting SELinux contexts for volume directories..."

    if ! command -v semanage >/dev/null 2>&1; then
        log_error "semanage command not found. Cannot configure SELinux contexts."
        log_info "Please install policycoreutils-python-utils or equivalent for your distribution."
        return 1
    fi
    
    # Set container_file_t context for shared volumes (allows read/write from containers)
    if ! setsebool -P container_manage_cgroup on; then
        log_warning "Failed to set container_manage_cgroup boolean. Container management might be affected."
    fi
    
    # Ensure additional container permissions for SELinux
    log_info "Setting additional SELinux permissions for containers..."
    setsebool -P virt_use_xserver on 2>/dev/null || log_warning "Failed to set virt_use_xserver"
    setsebool -P virt_use_comm on 2>/dev/null || log_warning "Failed to set virt_use_comm"

    semanage fcontext -a -t container_file_t "$DEPLOYMENT_DIR/ansible_projects(/.*)?" || log_warning "Failed to set context for ansible_projects"
    semanage fcontext -a -t container_file_t "$DEPLOYMENT_DIR/ansible_inventories(/.*)?" || log_warning "Failed to set context for ansible_inventories"
    semanage fcontext -a -t container_file_t "$DEPLOYMENT_DIR/shared(/.*)?" || log_warning "Failed to set context for shared"
    semanage fcontext -a -t container_file_t "$DEPLOYMENT_DIR/configs(/.*)?" || log_warning "Failed to set context for configs"
    
    # Set container_var_lib_t for database volumes
    semanage fcontext -a -t container_var_lib_t "$DEPLOYMENT_DIR/volumes/postgres(/.*)?" || log_warning "Failed to set context for postgres volume"
    semanage fcontext -a -t container_var_lib_t "$DEPLOYMENT_DIR/volumes/valkey(/.*)?" || log_warning "Failed to set context for valkey volume"

    # Rootless Podman keeps its image/container storage under the frostgrid home
    # (/opt/frostgrid/.local/share/containers). Because /opt is not a standard home
    # location, label it container_file_t so the subsequent restorecon does not
    # mislabel it (which would break rootless Podman under enforcing SELinux).
    semanage fcontext -a -t container_file_t "$DEPLOYMENT_DIR/.local/share/containers(/.*)?" 2>/dev/null \
        || log_warning "Failed to set context for rootless container storage"

    # OSS compliance bundle, served read-only by the frontend at /oss/.
    semanage fcontext -a -t container_file_t "$DEPLOYMENT_DIR/compliance(/.*)?" 2>/dev/null \
        || log_warning "Failed to set context for compliance"

    # Action runner: venvs and the socket it shares with the backend.
    semanage fcontext -a -t container_file_t "$DEPLOYMENT_DIR/action_venvs(/.*)?" 2>/dev/null \
        || log_warning "Failed to set context for action_venvs"
    semanage fcontext -a -t container_file_t "$DEPLOYMENT_DIR/run(/.*)?" 2>/dev/null \
        || log_warning "Failed to set context for run"

    # Apply the contexts
    if ! restorecon -R $DEPLOYMENT_DIR; then
        log_warning "Failed to restore SELinux contexts. Manual restore may be needed."
    fi
    # Full labels, not only the type. The backend is confined but does not relabel
    # these trees: an outside runner can own files in them, and Podman will not start
    # a container if it cannot relabel them. Root can, and they need the shared level.
    restorecon -RF "$DEPLOYMENT_DIR/ansible_projects" "$DEPLOYMENT_DIR/ansible_inventories" "$DEPLOYMENT_DIR/shared" 2>/dev/null || true
    
    log_success "SELinux configured for Podman container access"
}

# Copy the example playbooks out of the backend image into ansible_projects, as
# the frostgrid user, which owns that folder: the backend container may not write it.
# A folder that already exists is left alone, so a reinstall keeps local edits.
copy_example_projects() {
    if [ "${FROSTGRID_SEED_EXAMPLES:-true}" = "false" ]; then
        log_info "Example content skipped (FROSTGRID_SEED_EXAMPLES=false)"
        return 0
    fi
    local source="/app/fastapi_app/examples/projects"
    local name copied=0
    for name in $(podman exec frostgrid-backend ls "$source" 2>/dev/null); do
        if [ -e "$DEPLOYMENT_DIR/ansible_projects/$name" ]; then
            continue
        fi
        if podman cp "frostgrid-backend:$source/$name" "$DEPLOYMENT_DIR/ansible_projects/$name"; then
            copied=$((copied + 1))
        else
            log_warning "Could not copy example project $name"
        fi
    done
    if [ "$copied" -gt 0 ]; then
        restorecon -RF "$DEPLOYMENT_DIR/ansible_projects" 2>/dev/null || true
        log_success "Copied $copied example project(s) into $DEPLOYMENT_DIR/ansible_projects"
    fi
}

# Valkey saves its data in a forked background process; without memory
# overcommit that fork can fail (and Valkey warns at startup) even when enough
# memory is free. vm.overcommit_memory is host-wide, so it is set on the host and
# persisted in /etc/sysctl.d.
configure_memory_overcommit() {
    local conf=/etc/sysctl.d/90-frostgrid-valkey.conf
    log_info "Enabling memory overcommit for Valkey (vm.overcommit_memory=1)..."
    echo "vm.overcommit_memory = 1" > "$conf"
    if sysctl -q -w vm.overcommit_memory=1; then
        log_success "vm.overcommit_memory=1 set and persisted in $conf"
    else
        log_warning "Could not set vm.overcommit_memory=1 now; it applies after reboot ($conf)"
    fi
}

# Firewall handling functions
configure_firewall() {
    if command -v firewall-cmd >/dev/null 2>&1 && systemctl is-active --quiet firewalld; then
        log_info "firewalld detected. Configuring firewall rules..."
        
        # Add rule for HTTPS. Rootless Podman serves HTTPS on a high port
        # (default 8443) because unprivileged users cannot bind 443.
        if ! firewall-cmd --permanent --add-port=${HTTPS_PORT}/tcp; then
            log_warning "Failed to add firewall rule for port ${HTTPS_PORT}"
        fi
        
        # Reload firewall to apply changes
        if ! firewall-cmd --reload; then
            log_error "Failed to reload firewall. Manual reload may be needed."
        fi
        
        log_success "Firewall configured to allow HTTPS traffic on port ${HTTPS_PORT}"
    else
        log_info "firewalld not detected or not active. Skipping firewall configuration."
    fi
}

# Detect operating system
detect_os() {
    if [ -f /etc/os-release ]; then
        . /etc/os-release
        OS=$NAME
        OS_VERSION=$VERSION_ID
    else
        log_error "Cannot detect operating system"
        exit 1
    fi
    log_info "Detected OS: $OS $OS_VERSION"
}

# Install required packages
install_packages() {
    log_header "Installing Required Packages"
    
    if [[ "$OS" == *"Ubuntu"* ]] || [[ "$OS" == *"Debian"* ]]; then
        # Update package list
        log_info "Updating package list..."
        apt-get update
        
        # Install required packages
        log_info "Installing required packages..."
        apt-get install -y \
            curl \
            wget \
            git \
            systemd \
            ca-certificates \
            gnupg \
            lsb-release \
            software-properties-common
            
        # Install Podman
        log_info "Installing Podman..."
        apt-get install -y podman
        
    elif [[ "$OS" == *"CentOS"* ]] || [[ "$OS" == *"Red Hat"* ]] || [[ "$OS" == *"Rocky"* ]] || [[ "$OS" == *"AlmaLinux"* ]]; then
        # Update package list
        log_info "Updating package list..."
        #dnf update -y || yum update -y
        
        # Install required packages
        log_info "Installing required packages..."
        #dnf install -y curl wget git systemd ca-certificates || yum install -y curl wget git systemd ca-certificates
        
        # Install Podman
        log_info "Installing Podman..."
        #dnf install -y podman || yum install -y podman

        # Rootless Podman dependencies: passt/slirp4netns enable rootless pod
        # port publishing, fuse-overlayfs provides rootless storage, crun is the
        # rootless OCI runtime, and shadow-utils provides newuidmap/newgidmap.
        # Tolerant of air-gapped hosts where these are pre-provisioned.
        log_info "Ensuring rootless Podman dependencies are present..."
        dnf install -y podman passt slirp4netns fuse-overlayfs crun shadow-utils 2>/dev/null \
            || log_warning "Could not install rootless dependencies via dnf; assuming they are pre-installed"
        
    elif [[ "$OS" == *"Fedora"* ]]; then
        # Update package list
        log_info "Updating package list..."
        dnf update -y
        
        # Install required packages. The extra packages (passt/slirp4netns for
        # rootless port publishing, fuse-overlayfs + crun + shadow-utils for
        # rootless storage and subuid mapping) are required to run the whole
        # stack as the unprivileged frostgrid user.
        log_info "Installing required packages..."
        dnf install -y \
            curl \
            wget \
            git \
            systemd \
            ca-certificates \
            podman \
            passt \
            slirp4netns \
            fuse-overlayfs \
            crun \
            shadow-utils
            
    else
        log_warning "Unsupported operating system: $OS"
        log_info "Please install podman, curl, wget, git, and systemd manually"
        read -p "Continue anyway? [y/N]: " -n 1 -r
        echo
        if [[ ! $REPLY =~ ^[Yy]$ ]]; then
            exit 1
        fi
    fi
    
    log_success "Package installation completed"
}

# Configure Podman socket
configure_podman_socket() {
    log_header "Configuring Rootless Podman Socket"

    # Make sure no rootful root-level Podman API socket is left listening; the
    # rootless stack uses the per-user socket exclusively.
    log_info "Disabling any system-level podman.socket..."
    systemctl disable --now podman.socket 2>/dev/null || true
    rm -f /etc/systemd/system/podman.socket.d/override.conf 2>/dev/null || true

    # Enable the rootless Podman API socket inside the frostgrid user's systemd
    # manager. This publishes $APP_PODMAN_SOCKET, owned by frostgrid, which the
    # backend/celery/eda containers mount to manage sibling rootless containers.
    log_info "Enabling rootless podman.socket for the frostgrid user..."
    as_app_user systemctl --user enable --now podman.socket \
        || log_warning "Failed to enable rootless podman.socket for frostgrid"

    # Give the socket a moment to appear.
    for _i in $(seq 1 20); do
        [ -S "$APP_PODMAN_SOCKET" ] && break
        sleep 0.5
    done

    log_info "Verifying rootless Podman socket status..."
    if [ -S "$APP_PODMAN_SOCKET" ]; then
        log_success "Rootless Podman socket is active at $APP_PODMAN_SOCKET"
        ls -l "$APP_PODMAN_SOCKET" 2>/dev/null || true
    else
        log_warning "Rootless Podman socket not found at $APP_PODMAN_SOCKET"
        as_app_user systemctl --user status podman.socket --no-pager -l 2>/dev/null || true
    fi
}

parse_version_args "$@"

echo "Installing Frostgrid application with comprehensive setup..."

# Pre-flight checks
check_root

# A host installed before the product was renamed is converted once, by its own
# script. Installing over it would make new passwords for a database that already
# has data. The check goes when that script goes.
convert_script="$(cd "$(dirname "$0")" && pwd)/migrate-to-frostgrid.sh"
if [ -f "$convert_script" ]; then
    bash "$convert_script" --detect || exit 1
fi

detect_os

resolve_registry
log_info "Registry: $REGISTRY"
if [ "$VERSION_GIVEN" = 1 ]; then
    log_info "Version: $IMAGE_VERSION"
elif [ -n "$INSTALLER_VERSION" ]; then
    log_info "Version: $IMAGE_VERSION (this installer's own)"
else
    log_info "Version: $IMAGE_VERSION (no --version was given, and this installer has none of its own)"
fi

# Create application user and directory structure
setup_user_and_directories() {
    log_header "Setting Up User and Directory Structure"
    
    # Create deployment directory structure
    log_info "Creating deployment directory structure..."
    mkdir -p $DEPLOYMENT_DIR/{configs,volumes,scripts,ansible_projects,ansible_inventories,shared,security,compliance}
    mkdir -p $DEPLOYMENT_DIR/volumes/{postgres,valkey}
    mkdir -p $DEPLOYMENT_DIR/shared/runtime_environments
    # EDA (Event-Driven Automation) shared workspaces. The backend writes per-
    # activation rulebook/inventory/vars here; the frostgrid-eda supervisor reads
    # the same paths through a bind mount.
    mkdir -p $DEPLOYMENT_DIR/shared/eda/{activations,projects,decision_envs}
    cp frostgrid-manage.py $DEPLOYMENT_DIR/scripts/frostgrid-manage.py
    chmod +x $DEPLOYMENT_DIR/scripts/frostgrid-manage.py
    # Create application user with fixed UID for container compatibility.
    # Rootless Podman needs a usable login shell (for `runuser`/user systemd)
    # and a home directory (rootless container storage lives in ~/.local).
    # The account password is locked so it cannot be used for interactive login.
    log_info "Creating application user..."
    if ! id "$APP_USER" >/dev/null 2>&1; then
        groupadd -r -g "$APP_GID" "$APP_USER" \
            && useradd -r -u "$APP_UID" -g "$APP_USER" -d "$DEPLOYMENT_DIR" -s /bin/bash "$APP_USER"
        passwd -l "$APP_USER" >/dev/null 2>&1 || true
        log_success "Created frostgrid user with UID $APP_UID"
    else
        # Check if existing user has correct UID
        EXISTING_UID=$(id -u "$APP_USER")
        if [ "$EXISTING_UID" != "$APP_UID" ]; then
            log_warning "User frostgrid exists with UID $EXISTING_UID (expected $APP_UID)"
            log_warning "Consider removing and recreating the user for proper container permissions"
        else
            log_info "User frostgrid already exists with correct UID $APP_UID"
        fi
        # Ensure a usable shell for rootless sessions even on pre-existing users.
        usermod -s /bin/bash "$APP_USER" 2>/dev/null || true
    fi

    # Delegate a subordinate UID/GID range so rootless Podman can map
    # in-container UIDs (e.g. postgres 70, valkey 999) to unprivileged host IDs.
    log_info "Configuring rootless subuid/subgid delegation for frostgrid..."
    if ! grep -q "^${APP_USER}:" /etc/subuid 2>/dev/null; then
        echo "${APP_USER}:${APP_SUBID_START}:${APP_SUBID_COUNT}" >> /etc/subuid
    fi
    if ! grep -q "^${APP_USER}:" /etc/subgid 2>/dev/null; then
        echo "${APP_USER}:${APP_SUBID_START}:${APP_SUBID_COUNT}" >> /etc/subgid
    fi

    # Enable lingering so the frostgrid user's systemd manager (and the rootless
    # Podman socket + service units) start at boot without an interactive login.
    log_info "Enabling systemd lingering for frostgrid..."
    loginctl enable-linger "$APP_USER" || log_warning "Could not enable linger for frostgrid"
    # Explicitly bring up the per-user systemd manager so the runtime dir, DBus
    # session, and `systemctl --user` are immediately usable from this script.
    systemctl start "user@${APP_UID}.service" 2>/dev/null || true
    # Wait for the per-user runtime dir + DBus socket to appear.
    for _i in $(seq 1 30); do
        [ -S "${APP_RUNTIME_DIR}/bus" ] && break
        sleep 0.5
    done
    if [ ! -d "$APP_RUNTIME_DIR" ]; then
        log_warning "Per-user runtime dir $APP_RUNTIME_DIR not present yet; rootless startup may be delayed"
    fi
    
    # Set permissions
    log_info "Setting directory permissions..."
    # Not the whole tree. Under four folders the owner of a file is an id inside
    # a container: the image storage (.local), the database volumes, the action
    # venvs and the runner's folders. On a host installed before, a recursive
    # chown there hands every file of every stored image to one owner, and those
    # images then fail to start or run with the wrong users. The steps further
    # down give these four their owners.
    find "$DEPLOYMENT_DIR" -xdev \
        \( -path "$DEPLOYMENT_DIR/.local" -o -path "$DEPLOYMENT_DIR/volumes" \
           -o -path "$DEPLOYMENT_DIR/action_venvs" -o -path "$DEPLOYMENT_DIR/run" \) -prune \
        -o -exec chown -h frostgrid:frostgrid {} +
    chown frostgrid:frostgrid "$DEPLOYMENT_DIR/volumes"
    # Shared runtime directories must be writable from hardened containers
    # (root user with CAP_DAC_OVERRIDE dropped).
    chown -R frostgrid:root $DEPLOYMENT_DIR/shared
    chmod 755 $DEPLOYMENT_DIR
    
    # Generate encryption key if it doesn't exist
    log_info "Setting up encryption..."
    if [ ! -f "$DEPLOYMENT_DIR/security/encryption.key" ]; then
        log_info "Generating encryption key..."
        # Generate a 256-bit (32 byte) key and encode as base64
        openssl rand -base64 32 > $DEPLOYMENT_DIR/security/encryption.key
        # Owner-only read for the frostgrid user (UID 1500). All application
        # containers (backend/celery/eda) run as 1500:1500 and mount this file
        # read-only, so the owner bit is sufficient; no group/world access.
        chmod 600 $DEPLOYMENT_DIR/security/encryption.key
        chown frostgrid:frostgrid $DEPLOYMENT_DIR/security/encryption.key
        log_success "Encryption key generated and secured"
    else
        log_info "Encryption key already exists"
    fi
    
    # Generate SSL certificate if it doesn't exist
    log_info "Setting up SSL certificate..."
    SSL_DIR="$DEPLOYMENT_DIR/configs/ssl"
    if [ ! -f "$SSL_DIR/server.crt" ]; then
        log_info "Generating self-signed SSL certificate..."
        mkdir -p "$SSL_DIR"
        HOSTNAME=$(hostname -f 2>/dev/null || echo "frostgrid.local")
        openssl req -x509 -nodes -days 3650 -newkey rsa:2048 \
            -keyout "$SSL_DIR/server.key" \
            -out "$SSL_DIR/server.crt" \
            -subj "/CN=$HOSTNAME" \
            -addext "subjectAltName=DNS:$HOSTNAME,DNS:localhost,IP:127.0.0.1" 2>/dev/null
        chmod 644 "$SSL_DIR/server.key"
        chmod 644 "$SSL_DIR/server.crt"
        chown -R frostgrid:frostgrid "$SSL_DIR"
        log_success "SSL certificate generated for $HOSTNAME"
    else
        log_info "SSL certificate already exists"
    fi
    
    # Create symlink for frostgrid-manage command
    log_info "Creating frostgrid-manage command..."
    if [ -f "$DEPLOYMENT_DIR/scripts/frostgrid-manage.py" ]; then
        ln -sf $DEPLOYMENT_DIR/scripts/frostgrid-manage.py /usr/local/bin/frostgrid-manage
        chmod +x /usr/local/bin/frostgrid-manage
        log_success "frostgrid-manage command created"
    else
        log_warning "frostgrid-manage.py not found in scripts directory"
    fi
    find "$DEPLOYMENT_DIR/shared" -type d -exec chmod 775 {} + 2>/dev/null || log_warning "Could not set shared directory permissions"
    find "$DEPLOYMENT_DIR/shared" -type f -exec chmod 664 {} + 2>/dev/null || true
    
    # PostgreSQL / Valkey volume ownership is set when their containers are
    # created, from the user of the image (see image_user_ids).
    chmod 700 $DEPLOYMENT_DIR/volumes/postgres
    chmod 755 $DEPLOYMENT_DIR/volumes/valkey

    log_success "User and directory setup completed"
}

# Copy configuration files
setup_configuration() {
    log_header "Setting Up Configuration Files"
    
    # Copy configuration files to deployment directory
    log_info "Copying configuration files..."
    if [ -d "../configs" ]; then
        cp -r ../configs/* $DEPLOYMENT_DIR/configs/
        # Root-in-container runs with CAP_DAC_OVERRIDE dropped, so it needs
        # regular filesystem write permission for config backup/updates.
        chown -R frostgrid:root $DEPLOYMENT_DIR/configs 2>/dev/null || log_warning "Could not set config ownership"
        chmod 775 $DEPLOYMENT_DIR/configs 2>/dev/null || log_warning "Could not set configs directory permissions"
        if [ -f "$DEPLOYMENT_DIR/configs/env.production" ]; then
            # Not world-readable: holds SECRET_KEY and (later) encrypted creds.
            # Final ownership/mode is re-asserted by harden_permissions().
            chmod 640 "$DEPLOYMENT_DIR/configs/env.production" 2>/dev/null || log_warning "Could not set env.production permissions"
            # Kept here so that every later update pulls from the registry this
            # install used, whether or not the shell still names it.
            set_env_value "$DEPLOYMENT_DIR/configs/env.production" "FROSTGRID_REGISTRY" "$REGISTRY"
            if [ ${#REGISTRY_TLS_ARGS[@]} -gt 0 ]; then
                set_env_value "$DEPLOYMENT_DIR/configs/env.production" "FROSTGRID_REGISTRY_TLS_VERIFY" "false"
            fi
        fi
    else
        log_warning "Configuration directory not found, you may need to copy configs manually"
    fi
    
    # Copy migrations directory to deployment directory
    log_info "Copying migrations directory..."
    if [ -d "../migrations" ]; then
        cp -r ../migrations $DEPLOYMENT_DIR/
        chown -R frostgrid:frostgrid $DEPLOYMENT_DIR/migrations 2>/dev/null || log_warning "Could not set migrations ownership"
    elif [ -d "$DEPLOYMENT_DIR/migrations" ]; then
        log_info "Using existing migrations directory at $DEPLOYMENT_DIR/migrations"
    else
        log_info "Host migrations directory not found; continuing with migrations bundled in backend image"
    fi
    
    log_success "Configuration setup completed"
}

# Install OSS compliance bundle(s) if present in installer package.
setup_compliance_bundle() {
    log_header "Setting Up OSS Compliance Bundle"

    local script_dir
    script_dir="$(cd "$(dirname "$0")" && pwd)"
    local src_dir="$script_dir/../compliance"
    local dst_dir="$DEPLOYMENT_DIR/compliance"

    mkdir -p "$dst_dir"

    if [ ! -d "$src_dir" ]; then
        log_info "No compliance folder found in installer package ($src_dir); skipping"
        return 0
    fi

    if ! command -v tar >/dev/null 2>&1; then
        log_warning "tar not found; cannot extract compliance bundles (will still copy tar.gz files)"
    fi

    shopt -s nullglob
    local bundles=( "$src_dir"/frostgrid-compliance-*.tar.gz )
    local aux_files=(
        "$src_dir"/frostgrid-sbom-*.tar.gz
        "$src_dir"/frostgrid-sbom-*.tar.gz.sha256
        "$src_dir"/THIRD_PARTY_NOTICES-*.md
    )
    shopt -u nullglob

    if [ ${#bundles[@]} -eq 0 ] && [ ${#aux_files[@]} -eq 0 ]; then
        log_info "No compliance artifacts found in $src_dir; skipping"
        return 0
    fi

    log_info "Installing compliance artifacts into $dst_dir ..."

    # Copy SBOM tarballs and rendered notices (if present).
    for f in "${aux_files[@]}"; do
        if [ -f "$f" ]; then
            log_info "Copying $(basename "$f")"
            cp -f "$f" "$dst_dir/"
        fi
    done

    for bundle in "${bundles[@]}"; do
        local base
        base="$(basename "$bundle")"
        log_info "Copying $base"
        cp -f "$bundle" "$dst_dir/$base"
        if [ -f "$bundle.sha256" ]; then
            cp -f "$bundle.sha256" "$dst_dir/$base.sha256"
        fi

        if command -v tar >/dev/null 2>&1; then
            local extract_dir="$dst_dir/${base%.tar.gz}"
            mkdir -p "$extract_dir"
            log_info "Extracting to $extract_dir"
            tar -xzf "$dst_dir/$base" -C "$extract_dir"
        fi
    done

    # Keep it readable; no secrets expected in compliance bundles.
    chown -R frostgrid:frostgrid "$dst_dir" 2>/dev/null || true
    find "$dst_dir" -type d -exec chmod 755 {} + 2>/dev/null || true
    find "$dst_dir" -type f -exec chmod 644 {} + 2>/dev/null || true

    log_success "Compliance bundle installation completed"
}

# Install the OSS compliance bundle shipped as $REGISTRY/frostgrid-compliance:<version>
# (a FROM scratch image holding the bundle under /compliance/) into
# $DEPLOYMENT_DIR/compliance/. Optional: a missing image only logs a warning.
install_compliance_image() {
    log_header "Installing OSS Compliance Bundle Image"

    local image="$REGISTRY/frostgrid-compliance:$IMAGE_VERSION"
    local dst_dir="$DEPLOYMENT_DIR/compliance"

    if ! podman pull "${REGISTRY_TLS_ARGS[@]}" "$image"; then
        log_warning "$image not available in registry; skipping"
        return 0
    fi

    # podman runs as the frostgrid user, so the copy target must be owned by it.
    # --pull=never: use the image pulled above (create would otherwise re-pull over TLS).
    local tmp ctr
    tmp="$(mktemp -d)"
    chown "$APP_USER:$APP_USER" "$tmp"
    if ! ctr="$(podman create --pull=never "$image" /none)" || ! podman cp "$ctr:/compliance/." "$tmp/"; then
        log_warning "Could not extract files from $image; skipping"
        [ -n "$ctr" ] && podman rm -f "$ctr" >/dev/null 2>&1 || true
        rm -rf "$tmp"
        return 0
    fi
    podman rm -f "$ctr" >/dev/null 2>&1 || true

    mkdir -p "$dst_dir"
    local bundle base
    for bundle in "$tmp"/frostgrid-compliance-*.tar.gz; do
        [ -f "$bundle" ] || continue
        base="$(basename "$bundle")"
        if [ -f "$bundle.sha256" ] && ! (cd "$tmp" && sha256sum -c --status "$base.sha256"); then
            log_warning "Checksum mismatch for $base; skipping"
            continue
        fi
        cp -f "$bundle" "$dst_dir/$base"
        [ -f "$bundle.sha256" ] && cp -f "$bundle.sha256" "$dst_dir/$base.sha256"
        mkdir -p "$dst_dir/${base%.tar.gz}"
        if ! tar -xzf "$dst_dir/$base" -C "$dst_dir/${base%.tar.gz}"; then
            log_warning "Could not extract $base (tarball kept in $dst_dir)"
            continue
        fi
        # "current" is what the frontend serves at /oss/ (see the frontend Dockerfile).
        ln -sfn "${base%.tar.gz}" "$dst_dir/current"
        log_info "Installed $base into $dst_dir/${base%.tar.gz}"
    done
    rm -rf "$tmp"

    # Keep it readable; no secrets in compliance bundles.
    chown -R frostgrid:frostgrid "$dst_dir" 2>/dev/null || true
    find "$dst_dir" -type d -exec chmod 755 {} + 2>/dev/null || true
    find "$dst_dir" -type f -exec chmod 644 {} + 2>/dev/null || true

    log_success "Compliance bundle image installed"
}

# Function to detect Podman socket path
detect_podman_socket() {
    # Rootless deployment: the only socket we use is the frostgrid user's.
    if [ -S "$APP_PODMAN_SOCKET" ]; then
        echo "$APP_PODMAN_SOCKET"
        return 0
    fi
    # If no socket found, return empty (will skip socket mount)
    echo ""
    return 1
}

# Pull container images
pull_images() {
    log_header "Pulling Container Images"
    
    log_info "Logging into GitLab registry..."
    if command -v podman >/dev/null 2>&1; then
        local login_result=0
        ensure_registry_login || login_result=$?
        if [ "$login_result" = 2 ]; then
            # The token was given for this install, so going on without it would
            # only fail later, at the first image that is missing.
            log_error "Check the username and token, and that the token has not expired. Nothing was pulled."
            exit 1
        elif [ "$login_result" != 0 ]; then
            # The images are private: without a login every pull would fail, and
            # the install would stop later, at the first image it cannot find.
            log_error "Not logged in to ${REGISTRY%%/*}: set REGISTRY_USER/REGISTRY_PASSWORD, run 'podman login ${REGISTRY%%/*}' as root first, or run the installer from a terminal. Nothing was pulled."
            exit 1
        fi
        
        check_install_images

        log_info "Pulling images from GitLab registry..."
        log_info "Pulling frostgrid-backend..."
        if podman pull "${REGISTRY_TLS_ARGS[@]}" $REGISTRY/frostgrid-backend:$IMAGE_VERSION; then
            podman tag $REGISTRY/frostgrid-backend:$IMAGE_VERSION frostgrid-backend:$IMAGE_VERSION
            log_success "frostgrid-backend pulled and tagged successfully"
        else
            stop_without_image frostgrid-backend
        fi
        
        log_info "Pulling frostgrid-frontend..."
        if podman pull "${REGISTRY_TLS_ARGS[@]}" $REGISTRY/frostgrid-frontend:$IMAGE_VERSION; then
            podman tag $REGISTRY/frostgrid-frontend:$IMAGE_VERSION frostgrid-frontend:$IMAGE_VERSION
            log_success "frostgrid-frontend pulled and tagged successfully"
        else
            stop_without_image frostgrid-frontend
        fi
        
        log_info "Pulling frostgrid-celery..."
        if podman pull "${REGISTRY_TLS_ARGS[@]}" $REGISTRY/frostgrid-celery:$IMAGE_VERSION; then
            podman tag $REGISTRY/frostgrid-celery:$IMAGE_VERSION frostgrid-celery:$IMAGE_VERSION
            log_success "frostgrid-celery pulled and tagged successfully"
        else
            stop_without_image frostgrid-celery
        fi

        log_info "Pulling frostgrid-action-runner..."
        if podman pull "${REGISTRY_TLS_ARGS[@]}" $REGISTRY/frostgrid-action-runner:$IMAGE_VERSION; then
            podman tag $REGISTRY/frostgrid-action-runner:$IMAGE_VERSION frostgrid-action-runner:$IMAGE_VERSION
            log_success "frostgrid-action-runner pulled and tagged successfully"
        else
            stop_without_image frostgrid-action-runner
        fi

        log_info "Pulling frostgrid-eda..."
        if podman pull "${REGISTRY_TLS_ARGS[@]}" $REGISTRY/frostgrid-eda:$IMAGE_VERSION; then
            podman tag $REGISTRY/frostgrid-eda:$IMAGE_VERSION frostgrid-eda:$IMAGE_VERSION
            log_success "frostgrid-eda pulled and tagged successfully"
        else
            log_warning "Could not pull frostgrid-eda from registry (the EDA container will be skipped)"
        fi

        log_info "Pulling pinned EDA rulebook image..."
        if podman pull "${REGISTRY_TLS_ARGS[@]}" $REGISTRY/$EDA_RULEBOOK_IMAGE_REPO:$EDA_RULEBOOK_IMAGE_VERSION; then
            podman tag $REGISTRY/$EDA_RULEBOOK_IMAGE_REPO:$EDA_RULEBOOK_IMAGE_VERSION $EDA_RULEBOOK_IMAGE_REPO:$EDA_RULEBOOK_IMAGE_VERSION
            log_success "$EDA_RULEBOOK_IMAGE_REPO:$EDA_RULEBOOK_IMAGE_VERSION pulled and tagged successfully"
        else
            log_warning "Could not pull $EDA_RULEBOOK_IMAGE_REPO from registry; rulebook activations will not start until it is pulled"
        fi

        # Valkey and Postgres are Frostgrid's own images too. A stock image from
        # Docker Hub is no stand-in: it is not the one the release was tested with.
        log_info "Pulling frostgrid-valkey..."
        if podman pull "${REGISTRY_TLS_ARGS[@]}" $REGISTRY/frostgrid-valkey:$IMAGE_VERSION; then
            podman tag $REGISTRY/frostgrid-valkey:$IMAGE_VERSION frostgrid-valkey:$IMAGE_VERSION
            log_success "frostgrid-valkey pulled and tagged successfully"
        else
            stop_without_image frostgrid-valkey
        fi

        log_info "Pulling frostgrid-postgres..."
        if podman pull "${REGISTRY_TLS_ARGS[@]}" $REGISTRY/frostgrid-postgres:$IMAGE_VERSION; then
            podman tag $REGISTRY/frostgrid-postgres:$IMAGE_VERSION frostgrid-postgres:$IMAGE_VERSION
            log_success "frostgrid-postgres pulled and tagged successfully"
        else
            stop_without_image frostgrid-postgres
        fi

        log_success "Image pulling completed"
    else
        log_error "Podman not found, cannot pull images"
        exit 1
    fi
}

# Create container pod and network
create_pod_and_network() {
    log_header "Creating Container Pod and Network"
    
    log_info "Creating custom network..."
    podman network create $NETWORK_NAME || log_info "Network already exists"
    
    log_info "Creating pod with shared network..."
    # EDA port is configurable via env (default 5000). Even though the EDA
    # feature is disabled by default, we publish the port up front so it can
    # be enabled from the UI later without recreating the pod.
    #
    # Bind it to 127.0.0.1 only: EDA webhook/event-stream traffic reaches the
    # supervisor through the frontend reverse proxy (443), so the raw port must
    # not be exposed on all interfaces. Publishing 0.0.0.0 would leave it
    # listening host-wide and reachable if firewalld were ever disabled.
    EDA_EXTERNAL_PORT="${EDA_EXTERNAL_PORT:-5000}"
    # Rootless Podman cannot bind privileged ports, so HTTPS is published on
    # ${HTTPS_PORT} (default 8443) -> container 8443 instead of 443 -> 8443.
    #
    # --userns=keep-id is set on the POD (not individual containers): Podman
    # forbids per-container userns when joining a pod, so the infra container
    # owns the mapping and every container inherits it. keep-id maps the frostgrid
    # host UID (1500) to 1500 inside the containers, so the backend/celery/eda
    # (run as 1500) read the frostgrid-owned configs/keys directly. Lower in-
    # container UIDs (postgres 70, valkey 999) map to ${APP_SUBID_START}+UID.
    podman pod create \
        --name $POD_NAME \
        --network $NETWORK_NAME \
        --userns=keep-id \
        --publish ${HTTPS_PORT}:8443 \
        --publish 127.0.0.1:${EDA_EXTERNAL_PORT}:5000 || log_info "Pod already exists"

    log_success "Pod and network created successfully"
}

# --- Job workspaces ----------------------------------------------------------
# A workspace holds a job's decrypted credentials, so it stays in RAM: a crash
# cannot leave them on disk or in a backup. It is in fstab to return after a
# reboot, and mounted into frostgrid-celery only. Projects are copied in, so set
# FROSTGRID_JOB_TMPFS_SIZE in env.production if they do not fit the default.
ensure_job_tmpfs() {
    local dir="$DEPLOYMENT_DIR/run/runner_jobs"
    local size options
    size=$(sed -n 's/^FROSTGRID_JOB_TMPFS_SIZE=//p' "$DEPLOYMENT_DIR/configs/env.production" 2>/dev/null | tail -1)
    options="rw,nosuid,nodev,size=${size:-25%},mode=0700,uid=$APP_UID,gid=$APP_UID"
    # A host without SELinux refuses this option.
    if check_selinux; then
        options+=",rootcontext=system_u:object_r:container_file_t:s0"
    fi

    sudo mkdir -p "$dir"
    sudo sed -i "\\|^tmpfs $dir |d" /etc/fstab
    echo "tmpfs $dir tmpfs $options 0 0" | sudo tee -a /etc/fstab >/dev/null
    sudo systemctl daemon-reload
    if mountpoint -q "$dir"; then
        sudo mount -o remount "$dir"
    else
        sudo mount "$dir"
    fi
}

# --- CPU priority of jobs ----------------------------------------------------
# Jobs run niced (JOB_CONTAINER_NICE), so Frostgrid itself stays responsive when they
# fill the CPU. With autogroup on, the kernel shares the CPU between sessions
# first and nice counts only inside one, and every Ansible fork starts a session
# of its own. Off, nice counts across all processes, as on most servers.
disable_sched_autogroup() {
    echo "kernel.sched_autogroup_enabled = 0" | sudo tee /etc/sysctl.d/90-frostgrid-scheduler.conf >/dev/null
    sudo sysctl -q -w kernel.sched_autogroup_enabled=0 2>/dev/null || true
}

# --- Action runner -----------------------------------------------------------
# Runs user-written actions, each in its own sandbox, outside the pod and with
# no access to secrets. Its files belong to host uid ${APP_SUBID_START}+1500:
# container uid 1500 under the runner's --uidmap, deliberately not the frostgrid user
# that owns the encryption key.
ensure_action_runner_dirs() {
    local runner_id=$(( APP_SUBID_START + 1500 ))
    sudo mkdir -p "$DEPLOYMENT_DIR/action_venvs" "$DEPLOYMENT_DIR/run/action-runner"
    sudo chown "$runner_id:$runner_id" "$DEPLOYMENT_DIR/action_venvs"
    sudo chmod 0750 "$DEPLOYMENT_DIR/action_venvs"
    # The runner creates the socket; setgid hands it the frostgrid group, so the
    # backend can connect across the two user namespaces.
    sudo chown "$runner_id:$APP_UID" "$DEPLOYMENT_DIR/run/action-runner"
    sudo chmod 2770 "$DEPLOYMENT_DIR/run/action-runner"
    # SELinux rules are applied before these directories exist on first update.
    sudo restorecon -R "$DEPLOYMENT_DIR/action_venvs" "$DEPLOYMENT_DIR/run" 2>/dev/null || true
}

start_action_runner() {
    local image="$1"
    local socket="$DEPLOYMENT_DIR/run/action-runner/runner.sock"

    sudo rm -f "$socket"
    # Keep the flags that shape file ownership in step with CONTAINER_FLAGS in
    # fastapi_app/tasks/virtual_environment_tasks.py. Not in the pod: pod members
    # share loopback with Postgres and Valkey. No --env-file: no secrets here.
    podman run -d --replace \
        --name frostgrid-action-runner \
        --restart=always \
        $(container_log_args frostgrid-action-runner) \
        --uidmap 0:1:2048 --gidmap 0:1:2048 --user 1500:1500 \
        --read-only --tmpfs /tmp:rw,nosuid,nodev,size=32m \
        --cap-drop=ALL --security-opt=no-new-privileges \
        --pids-limit 512 --memory 1g \
        -v "$DEPLOYMENT_DIR/action_venvs:/opt/venvs:ro,z" \
        -v "$DEPLOYMENT_DIR/run/action-runner:/run/action-runner:z" \
        "$image" >/dev/null

    for _ in {1..30}; do
        [ -S "$socket" ] && return 0
        sleep 1
    done
    podman logs --tail 20 frostgrid-action-runner 2>&1 || true
    return 1
}

# Create containers (consolidating create_containers.sh functionality)
create_containers() {
    log_header "Creating Application Containers"
    
    # Configure SELinux for container access
    configure_selinux_for_podman
    
    # Ensure runtime environment build configuration is in env.production
    log_info "Checking runtime environment build configuration..."
    ENV_FILE="$DEPLOYMENT_DIR/configs/env.production"
    if [ -f "$ENV_FILE" ] && ! grep -q "RUNTIME_ENV_BUILD_MODE" "$ENV_FILE" 2>/dev/null; then
        log_info "Adding runtime environment build configuration to env.production..."
        cat >> "$ENV_FILE" << 'EOF'

# Runtime Environment Build Configuration
RUNTIME_ENV_BUILD_MODE=remote
USE_REMOTE_PODMAN=true
PODMAN_SOCKET_PATH=/run/podman/podman.sock
EOF
    fi
    
    # Per-host JWT signing key; the backend refuses to start without one.
    ensure_secret_key "$ENV_FILE"

    # Generate EDA_SERVICE_TOKEN early so it is present in env.production when
    # the backend container is created (the EDA container is created later, but
    # both containers share this token via --env-file env.production).
    if ! grep -q "^EDA_SERVICE_TOKEN=" "$DEPLOYMENT_DIR/configs/env.production" 2>/dev/null; then
        eda_token=$(openssl rand -hex 32)
        echo "EDA_SERVICE_TOKEN=$eda_token" >> "$DEPLOYMENT_DIR/configs/env.production"
        log_success "Generated EDA_SERVICE_TOKEN"
    else
        log_info "EDA_SERVICE_TOKEN already present in env.production"
    fi

    # Generate secure database password
    log_info "Generating secure database password..."
    DB_PASSWORD=$(generate_db_password)
    log_success "Generated secure database password"

    # Generate secure Valkey password
    log_info "Generating secure Valkey password..."
    VALKEY_PASSWORD=$(generate_valkey_password)
    log_success "Generated secure Valkey password"
    
    # Save the initial password securely
    echo "$DB_PASSWORD" > $DEPLOYMENT_DIR/security/.initial_db_password
    chmod 600 $DEPLOYMENT_DIR/security/.initial_db_password
    chown frostgrid:frostgrid $DEPLOYMENT_DIR/security/.initial_db_password
    log_info "Initial password saved to $DEPLOYMENT_DIR/security/.initial_db_password"

    # Save Valkey password securely
    echo "$VALKEY_PASSWORD" > $DEPLOYMENT_DIR/security/.initial_valkey_password
    chmod 600 $DEPLOYMENT_DIR/security/.initial_valkey_password
    chown frostgrid:frostgrid $DEPLOYMENT_DIR/security/.initial_valkey_password
    log_info "Valkey password saved to $DEPLOYMENT_DIR/security/.initial_valkey_password"
    
    # Update env.production with the new password
    log_info "Updating configuration with new password..."
    sed -i "s/start123/$DB_PASSWORD/g" $DEPLOYMENT_DIR/configs/env.production
    sed -i "s#redis://frostgrid-valkey:6379/0#redis://frostgrid:$VALKEY_PASSWORD@frostgrid-valkey:6379/0#g" $DEPLOYMENT_DIR/configs/env.production
    sed -i "s#redis://frostgrid:[^@]*@frostgrid-valkey:6379/0#redis://frostgrid:$VALKEY_PASSWORD@frostgrid-valkey:6379/0#g" $DEPLOYMENT_DIR/configs/env.production
    # The backend starts once with plaintext env vars, then frostgrid-manage
    # rewrites DATABASE_URL with AES-GCM ciphertext after the container is up.
    set_env_value "$DEPLOYMENT_DIR/configs/env.production" "DB_PASSWORD_ENCRYPTED" "false"

    # Build Valkey ACL file (disable default user, allow dedicated frostgrid user)
    log_info "Creating Valkey ACL configuration..."
    cat > "$DEPLOYMENT_DIR/security/valkey.acl" << EOF
user default off
user frostgrid on >$VALKEY_PASSWORD ~* &* +@all
EOF
    chmod 600 "$DEPLOYMENT_DIR/security/valkey.acl"    # chowned to the Valkey user below
    log_success "Valkey ACL configuration created at $DEPLOYMENT_DIR/security/valkey.acl"
    
    # Create PostgreSQL container
    log_info "Creating PostgreSQL container..."
    if podman images --format "{{.Repository}}:{{.Tag}}" | grep "frostgrid-postgres:$IMAGE_VERSION" >/dev/null; then
        POSTGRES_IMAGE="frostgrid-postgres:$IMAGE_VERSION"
    else
        log_error "frostgrid-postgres:$IMAGE_VERSION not found and no fallback available"
        log_info "Check that version $IMAGE_VERSION exists in $REGISTRY and that the registry login can read it."
        exit 1
    fi
    
    # Ensure PostgreSQL volume permissions are correct before container creation
    log_info "Ensuring PostgreSQL volume permissions..."
    POSTGRES_IDS="$(image_user_ids "$POSTGRES_IMAGE" postgres)" \
        || { log_error "Cannot read the postgres user from $POSTGRES_IMAGE"; exit 1; }
    mkdir -p $DEPLOYMENT_DIR/volumes/postgres
    map_chown -R "$POSTGRES_IDS" $DEPLOYMENT_DIR/volumes/postgres  # maps to host subuid
    chmod 700 $DEPLOYMENT_DIR/volumes/postgres

    # Pin the container user to the image's postgres user (999 on Debian): under
    # the pod's keep-id mapping it would otherwise run as the invoking user (1500)
    # and fail to access its data dir, which map_chown gave to that user above.
    podman create \
        --name frostgrid-postgres \
        --pod $POD_NAME \
        $(container_log_args frostgrid-postgres) \
        --user "$POSTGRES_IDS" \
        --security-opt label=disable \
        -e POSTGRES_DB=frostgrid_db \
        -e POSTGRES_USER=frostgrid_user \
        -e POSTGRES_PASSWORD=$DB_PASSWORD \
        -v $DEPLOYMENT_DIR/volumes/postgres:/var/lib/postgresql/data:Z \
        $POSTGRES_IMAGE "${POSTGRES_CMD[@]}"
    
    # Start PostgreSQL container to initialize database
    log_info "Starting PostgreSQL container for initialization..."
    podman start frostgrid-postgres
    sleep 10
    
    # Create Valkey container
    log_info "Creating Valkey container..."
    if podman images --format "{{.Repository}}:{{.Tag}}" | grep "frostgrid-valkey:$IMAGE_VERSION" >/dev/null; then
        VALKEY_IMAGE="frostgrid-valkey:$IMAGE_VERSION"
    else
        log_error "frostgrid-valkey:$IMAGE_VERSION not found and no fallback available"
        log_info "Check that version $IMAGE_VERSION exists in $REGISTRY and that the registry login can read it."
        exit 1
    fi
    
    # Ensure Valkey volume permissions are correct before container creation
    log_info "Ensuring Valkey volume permissions..."
    VALKEY_IDS="$(image_user_ids "$VALKEY_IMAGE" valkey)" \
        || { log_error "Cannot read the valkey user from $VALKEY_IMAGE"; exit 1; }
    mkdir -p $DEPLOYMENT_DIR/volumes/valkey
    map_chown -R "$VALKEY_IDS" $DEPLOYMENT_DIR/volumes/valkey  # maps to host subuid
    chmod 755 $DEPLOYMENT_DIR/volumes/valkey
    map_chown "$VALKEY_IDS" "$DEPLOYMENT_DIR/security/valkey.acl"

    podman create \
        --name frostgrid-valkey \
        --pod $POD_NAME \
        $(container_log_args frostgrid-valkey) \
        --security-opt label=disable \
        -v $DEPLOYMENT_DIR/volumes/valkey:/data:Z \
        -v $DEPLOYMENT_DIR/security/valkey.acl:/etc/valkey/users.acl:ro,Z \
        $VALKEY_IMAGE "${VALKEY_CMD[@]}"
    
    # Start Valkey container
    log_info "Starting Valkey container..."
    podman start frostgrid-valkey
    
    # Detect Podman socket path
    log_info "Detecting Podman socket path..."
    PODMAN_SOCKET=$(detect_podman_socket)
    
    # Get frostgrid user UID and GID
    APP_UID=$(id -u frostgrid)
    APP_GID=$(id -g frostgrid)
    
    # Before the backend: it mounts the socket directory, and with no subprocess
    # fallback every action would fail without the runner.
    log_info "Creating action runner container..."
    if ! podman image exists "frostgrid-action-runner:$IMAGE_VERSION"; then
        log_error "Image frostgrid-action-runner:$IMAGE_VERSION not found"
        exit 1
    fi
    ensure_action_runner_dirs
    if ! ensure_job_tmpfs; then
        log_error "Could not mount $DEPLOYMENT_DIR/run/runner_jobs; jobs would refuse to run"
        exit 1
    fi
    disable_sched_autogroup
    if ! start_action_runner "frostgrid-action-runner:$IMAGE_VERSION"; then
        log_error "frostgrid-action-runner did not open its socket; actions and venv builds would fail"
        exit 1
    fi
    log_success "Action runner is up"

    # Create backend container. It gets no Podman socket: it asks the worker instead,
    # and so it needs no label=disable and SELinux confines it.
    log_info "Creating backend container..."
    
    # Build the podman run command
    PODMAN_CMD=(
        "podman" "run" "-d"
        "--name" "frostgrid-backend"
        "--pod" "$POD_NAME"
        $(container_log_args frostgrid-backend)
        "-e" "IMAGE_VERSION=$IMAGE_VERSION"
        "--user" "1500:1500"
        "--cap-drop=ALL"
        "--env-file" "$DEPLOYMENT_DIR/configs/env.production"
        "-v" "$DEPLOYMENT_DIR/configs:/app/configs:Z"
        # Not relabelled: see configure_selinux_for_podman.
        "-v" "$DEPLOYMENT_DIR/ansible_projects:/app/ansible_projects"
        "-v" "$DEPLOYMENT_DIR/ansible_inventories:/app/ansible_inventories"
        "-v" "$DEPLOYMENT_DIR/shared:/shared"
        "-v" "$DEPLOYMENT_DIR/shared:$DEPLOYMENT_DIR/shared"
        "-v" "$DEPLOYMENT_DIR/run/action-runner:/run/action-runner:z"
        "-v" "$DEPLOYMENT_DIR/security/encryption.key:/app/security/encryption.key:ro,Z"
        "-v" "$DEPLOYMENT_DIR/scripts:/app/scripts:Z"
        "-e" "ACTION_RUNNER_SOCKET=/run/action-runner/runner.sock"
    )
    
    # Add the image name
    PODMAN_CMD+=("frostgrid-backend:$IMAGE_VERSION")
    
    # Create the backend container (without starting)
    PODMAN_CREATE_CMD=("${PODMAN_CMD[@]}")
    PODMAN_CREATE_CMD[1]="create"  # Replace "run" with "create"
    # Remove the -d flag since create doesn't start the container
    unset PODMAN_CREATE_CMD[2]
    # Rebuild array to remove gaps
    PODMAN_CREATE_CMD=("${PODMAN_CREATE_CMD[@]}")
    if ! "${PODMAN_CREATE_CMD[@]}"; then
        log_error "Failed to create backend container"
        exit 1
    fi
    
    # Start the backend container
    log_info "Starting backend container..."
    if ! podman start frostgrid-backend; then
        log_error "Failed to start backend container"
        podman logs frostgrid-backend | tail -10
        exit 1
    fi
    
    # Wait for backend container to be running
    log_info "Waiting for backend container to be ready..."
    for i in {1..30}; do
        if podman exec frostgrid-backend echo "Container is ready" 2>/dev/null; then
            log_success "Backend container is ready!"
            break
        fi
        log_info "Waiting... ($i/30)"
        sleep 2
    done
    
    # Encrypt the database password in configuration
    log_info "Encrypting database password..."
    if podman exec frostgrid-backend python scripts/frostgrid-manage.py encrypt-db-password --password "$DB_PASSWORD" 2>/dev/null; then
        log_success "Database password encrypted successfully"
        # Update env.production to mark password as encrypted
        log_info "Updating environment configuration to use encrypted password..."
        set_env_value "$DEPLOYMENT_DIR/configs/env.production" "DB_PASSWORD_ENCRYPTED" "true"
        log_success "Environment configuration updated"
        # Clear the password variable from memory
        unset DB_PASSWORD
    else
        log_warning "Could not encrypt database password - continuing with plain text"
        log_warning "You can encrypt it later with: frostgrid-manage encrypt-db-password"
        # Ensure DB_PASSWORD_ENCRYPTED is set to false if encryption failed
        set_env_value "$DEPLOYMENT_DIR/configs/env.production" "DB_PASSWORD_ENCRYPTED" "false"
    fi

    # Encrypt the Redis URL password in configuration
    log_info "Encrypting Redis URL password..."
    if podman exec frostgrid-backend python scripts/frostgrid-manage.py encrypt-redis-url --password "$VALKEY_PASSWORD" 2>/dev/null; then
        log_success "Redis URL password encrypted successfully"
        if grep -q "REDIS_URL_ENCRYPTED=" $DEPLOYMENT_DIR/configs/env.production; then
            sed -i "s/REDIS_URL_ENCRYPTED=.*/REDIS_URL_ENCRYPTED=true/" $DEPLOYMENT_DIR/configs/env.production
        else
            echo "REDIS_URL_ENCRYPTED=true" >> $DEPLOYMENT_DIR/configs/env.production
        fi
        unset VALKEY_PASSWORD
    else
        log_warning "Could not encrypt Redis URL password - continuing with plain text"
        log_warning "You can encrypt it later with: frostgrid-manage encrypt-redis-url"
        if grep -q "REDIS_URL_ENCRYPTED=" $DEPLOYMENT_DIR/configs/env.production; then
            sed -i "s/REDIS_URL_ENCRYPTED=.*/REDIS_URL_ENCRYPTED=false/" $DEPLOYMENT_DIR/configs/env.production
        else
            echo "REDIS_URL_ENCRYPTED=false" >> $DEPLOYMENT_DIR/configs/env.production
        fi
    fi
    
    # Verify PostgreSQL is accessible and permissions are correct
    log_info "Verifying PostgreSQL connectivity..."
    max_attempts=30
    attempt=1
    while [ $attempt -le $max_attempts ]; do
        if podman exec frostgrid-postgres pg_isready -U frostgrid_user -d frostgrid_db >/dev/null 2>&1; then
            log_success "PostgreSQL is ready and accessible!"
            break
        fi
        if [ $attempt -eq $max_attempts ]; then
            log_error "PostgreSQL failed to become ready after $max_attempts attempts"
            log_info "Checking PostgreSQL logs..."
            podman logs frostgrid-postgres | tail -10
            exit 1
        fi
        log_info "Waiting for PostgreSQL... (attempt $attempt/$max_attempts)"
        sleep 2
        attempt=$((attempt + 1))
    done
    
    # Example content for a new install: init_db creates teams, projects and
    # credentials when the database has no user yet, and the projects need their
    # playbooks on the host first. FROSTGRID_SEED_EXAMPLES=false starts empty.
    copy_example_projects

    # Behind a proxy: the proxy this install runs with is saved as the proxy for
    # builds (Settings), or the example environments could not download their
    # packages. Passed by name, so a proxy password is not on a command line.
    # FROSTGRID_SEED_BUILD_PROXY= (set and empty) saves none.
    export FROSTGRID_SEED_BUILD_PROXY="${FROSTGRID_SEED_BUILD_PROXY-${https_proxy:-${HTTPS_PROXY:-${http_proxy:-${HTTP_PROXY:-}}}}}"
    export FROSTGRID_SEED_BUILD_NO_PROXY="${FROSTGRID_SEED_BUILD_NO_PROXY-${no_proxy:-${NO_PROXY:-}}}"

    # Run database initialization
    log_info "Running database initialization..."
    if podman exec -e FROSTGRID_SEED_EXAMPLES="${FROSTGRID_SEED_EXAMPLES:-true}" -e FROSTGRID_SEED_BUILD_PROXY -e FROSTGRID_SEED_BUILD_NO_PROXY frostgrid-backend python -m fastapi_app.init_db; then
        log_success "Database initialization completed!"
    else
        log_error "Database initialization failed!"
        log_info "Checking PostgreSQL logs for troubleshooting..."
        podman logs frostgrid-postgres | tail -10
        exit 1
    fi
    
    # Recreate backend so it loads the now-encrypted env.production
    # (it was created before the encryption step above)
    log_info "Recreating backend container with encrypted configuration..."
    podman stop frostgrid-backend 2>/dev/null
    podman rm frostgrid-backend 2>/dev/null
    if ! "${PODMAN_CREATE_CMD[@]}"; then
        log_error "Failed to recreate backend container"
        exit 1
    fi
    if ! podman start frostgrid-backend; then
        log_error "Failed to start recreated backend container"
        podman logs frostgrid-backend | tail -10
        exit 1
    fi
    log_success "Backend container recreated with encrypted configuration"
    
    # Create Celery worker container
    log_info "Creating Celery worker container with runtime environment build capabilities..."
    
    # Check if custom Celery image exists, otherwise fail (no public fallback for custom app)
    if podman images --format "{{.Repository}}:{{.Tag}}" | grep "frostgrid-celery:$IMAGE_VERSION" >/dev/null; then
        CELERY_IMAGE="frostgrid-celery:$IMAGE_VERSION"
    else
        log_error "frostgrid-celery:$IMAGE_VERSION not found and no fallback available"
        log_info "Check that version $IMAGE_VERSION exists in $REGISTRY and that the registry login can read it."
        exit 1
    fi
    
    CELERY_PODMAN_CMD=(
        "podman" "run" "-d"
        "--name" "frostgrid-celery"
        "--pod" "$POD_NAME"
        $(container_log_args frostgrid-celery)
        "-e" "IMAGE_VERSION=$IMAGE_VERSION"
        "--user" "1500:1500"
        "--group-add" "$JOB_GROUP_IN_CELERY"
        "--cap-drop=ALL"
        "--env-file" "$DEPLOYMENT_DIR/configs/env.production"
        "-v" "$DEPLOYMENT_DIR/ansible_projects:/app/ansible_projects:z"
        # No relabelling on these three. Celery runs with label=disable, so it reads
        # them whatever the label, and relabelling would take them from the confined
        # backend, which owns it.
        "-v" "$DEPLOYMENT_DIR/ansible_inventories:/app/ansible_inventories"
        "-v" "$DEPLOYMENT_DIR/shared:/shared:z"
        "-v" "$DEPLOYMENT_DIR/shared:$DEPLOYMENT_DIR/shared:z"
        "-v" "$DEPLOYMENT_DIR/run/runner_jobs:$DEPLOYMENT_DIR/run/runner_jobs:z"
        "-v" "$DEPLOYMENT_DIR/security/encryption.key:/app/security/encryption.key:ro"
        "-v" "$DEPLOYMENT_DIR/scripts:/app/scripts"
        "-e" "ACTION_RUNNER_IMAGE=frostgrid-action-runner:$IMAGE_VERSION"
        "-e" "RUNNER_JOBS_DIR=$DEPLOYMENT_DIR/run/runner_jobs"
    )
    
    # Add Podman socket mount for runtime environment builds if available
    if [ -n "$PODMAN_SOCKET" ] && [ -S "$PODMAN_SOCKET" ]; then
        log_success "Adding Podman socket access for runtime environment builds"
        CELERY_PODMAN_CMD+=(
            "-v" "$PODMAN_SOCKET:/run/podman/podman.sock:Z"
            "--security-opt" "label=disable"
        )
    else
        log_warning "Podman socket not found - runtime environment builds will not work"
    fi
    
    # Add the image name and command. CELERY_JOB_CONCURRENCY and
    # CELERY_SYSTEM_CONCURRENCY in env.production size the two workers.
    CELERY_PODMAN_CMD+=("$CELERY_IMAGE")
    CELERY_PODMAN_CMD+=("celery-workers")
    
    # Create the celery container (without starting)
    CELERY_CREATE_CMD=("${CELERY_PODMAN_CMD[@]}")
    CELERY_CREATE_CMD[1]="create"  # Replace "run" with "create"
    # Remove the -d flag since create doesn't start the container
    unset CELERY_CREATE_CMD[2]
    # Rebuild array to remove gaps
    CELERY_CREATE_CMD=("${CELERY_CREATE_CMD[@]}")
    "${CELERY_CREATE_CMD[@]}" || log_error "Failed to create celery container"
    
    # Start the celery container
    log_info "Starting Celery container..."
    podman start frostgrid-celery
    
    # Create frontend container
    log_info "Creating frontend container..."
    if podman images --format "{{.Repository}}:{{.Tag}}" | grep "frostgrid-frontend:$IMAGE_VERSION" >/dev/null; then
        FRONTEND_IMAGE="frostgrid-frontend:$IMAGE_VERSION"
    else
        log_error "frostgrid-frontend:$IMAGE_VERSION not found and no fallback available"
        log_info "Check that version $IMAGE_VERSION exists in $REGISTRY and that the registry login can read it."
        exit 1
    fi
    
    podman create \
        --name frostgrid-frontend \
        --pod $POD_NAME \
        $(container_log_args frostgrid-frontend) \
        -v $DEPLOYMENT_DIR/configs/ssl:/etc/nginx/ssl:ro,Z \
        -v $DEPLOYMENT_DIR/compliance:/usr/share/frostgrid-compliance:ro,z \
        $FRONTEND_IMAGE
    
    # Start the frontend container
    log_info "Starting frontend container..."
    podman start frostgrid-frontend

    # Create the Event-Driven Automation supervisor container. The container is
    # always created (so the supervisor reconcile loop can run); the feature
    # itself stays inert until `settings.eda_enabled` is flipped to `true` in
    # the application Settings page.
    create_eda_container

    log_success "All containers created successfully!"
}

# Create the EDA (Event-Driven Automation) supervisor container. Idempotent and
# safe to call from create_containers during install and from manage.sh during
# update / recreate flows.
create_eda_container() {
    log_header "Creating Event-Driven Automation Supervisor Container"

    # Ensure EDA shared directories exist on the host.
    mkdir -p "$DEPLOYMENT_DIR/shared/eda/activations"
    mkdir -p "$DEPLOYMENT_DIR/shared/eda/projects"
    mkdir -p "$DEPLOYMENT_DIR/shared/eda/decision_envs"
    chown -R frostgrid:root "$DEPLOYMENT_DIR/shared/eda" 2>/dev/null || true
    find "$DEPLOYMENT_DIR/shared/eda" -type d -exec chmod 2775 {} + 2>/dev/null || true

    # EDA_SERVICE_TOKEN is generated early in create_containers() so that
    # the backend container already has it via --env-file. Just verify it
    # exists here (idempotent guard for standalone calls from manage.sh).
    if ! grep -q "^EDA_SERVICE_TOKEN=" "$DEPLOYMENT_DIR/configs/env.production" 2>/dev/null; then
        local eda_token
        eda_token=$(openssl rand -hex 32)
        echo "EDA_SERVICE_TOKEN=$eda_token" >> "$DEPLOYMENT_DIR/configs/env.production"
        log_success "Generated EDA_SERVICE_TOKEN"
    else
        log_success "EDA_SERVICE_TOKEN confirmed in env.production"
    fi

    # EDA host-path resolution. The supervisor mounts activation workspaces
    # and EDA project trees into per-activation containers via the host's
    # Podman daemon, so the `-v <src>:<dst>` source must be the HOST path,
    # not the in-container `/shared/eda` path. The backend stamps these host
    # paths into each activation's meta.json using these env vars.
    if ! grep -q "^FROSTGRID_DEPLOYMENT_DIR=" "$DEPLOYMENT_DIR/configs/env.production" 2>/dev/null; then
        echo "FROSTGRID_DEPLOYMENT_DIR=$DEPLOYMENT_DIR" >> "$DEPLOYMENT_DIR/configs/env.production"
        log_success "Set FROSTGRID_DEPLOYMENT_DIR=$DEPLOYMENT_DIR in env.production"
    fi
    if ! grep -q "^EDA_HOST_SHARED_ROOT=" "$DEPLOYMENT_DIR/configs/env.production" 2>/dev/null; then
        echo "EDA_HOST_SHARED_ROOT=$DEPLOYMENT_DIR/shared/eda" >> "$DEPLOYMENT_DIR/configs/env.production"
        log_success "Set EDA_HOST_SHARED_ROOT=$DEPLOYMENT_DIR/shared/eda in env.production"
    fi

    # Resolve the EDA image. The EDA container is optional - if the image is
    # missing we skip silently so installs work even when EDA hasn't been
    # built/pushed yet. The feature can be enabled later via manage.sh update.
    local eda_image=""
    if podman images --format "{{.Repository}}:{{.Tag}}" | grep "frostgrid-eda:$IMAGE_VERSION" >/dev/null; then
        eda_image="frostgrid-eda:$IMAGE_VERSION"
    else
        log_warning "frostgrid-eda:$IMAGE_VERSION not found. Skipping EDA container creation."
        log_info "Once $REGISTRY has that image, 'manage.sh update' creates the EDA container."
        return 0
    fi

    # Reuse the previously detected socket path (set in create_containers).
    local socket="${PODMAN_SOCKET:-$(detect_podman_socket)}"

    local eda_cmd=(
        "podman" "create"
        "--name" "frostgrid-eda"
        "--pod" "$POD_NAME"
        $(container_log_args frostgrid-eda)
        "-e" "IMAGE_VERSION=$IMAGE_VERSION"
        "--user" "1500:1500"
        "--env-file" "$DEPLOYMENT_DIR/configs/env.production"
        "-v" "$DEPLOYMENT_DIR/ansible_projects:/app/ansible_projects:ro,z"
        "-v" "$DEPLOYMENT_DIR/shared/eda:/shared/eda:z"
        "-v" "$DEPLOYMENT_DIR/security/encryption.key:/app/security/encryption.key:ro"
        "-e" "FROSTGRID_BACKEND_URL=http://frostgrid-backend:8000"
    )

    if [ -n "$socket" ] && [ -S "$socket" ]; then
        log_success "EDA supervisor will manage activations via $socket"
        eda_cmd+=(
            "-v" "$socket:/run/podman/podman.sock:Z"
            "--security-opt" "label=disable"
        )
    else
        log_warning "Podman socket not available - EDA activation lifecycle will be disabled"
    fi

    eda_cmd+=("$eda_image")

    if ! "${eda_cmd[@]}"; then
        log_error "Failed to create frostgrid-eda container"
        return 1
    fi

    log_info "Starting EDA supervisor container..."
    if podman start frostgrid-eda; then
        log_success "frostgrid-eda started"
    else
        log_warning "frostgrid-eda failed to start (feature can stay disabled in Settings)"
    fi
}

# Install systemd services
install_systemd_services() {
    log_header "Installing Rootless Systemd User Services"

    # Rootless deployment: units run inside the frostgrid user's systemd manager
    # (started at boot via lingering), not as system units. They live under
    # the user's XDG config dir so `systemctl --user` can manage them.
    local user_unit_dir="$DEPLOYMENT_DIR/.config/systemd/user"

    if [ -d "systemd" ]; then
        log_info "Installing systemd user service files to $user_unit_dir..."
        mkdir -p "$user_unit_dir"
        cp systemd/*.service "$user_unit_dir/"
        chown -R "$APP_USER:$APP_USER" "$DEPLOYMENT_DIR/.config"

        as_app_user systemctl --user daemon-reload

        log_info "Enabling Frostgrid user services..."
        as_app_user systemctl --user enable frostgrid-postgres.service
        as_app_user systemctl --user enable frostgrid-valkey.service
        as_app_user systemctl --user enable frostgrid-action-runner.service
        as_app_user systemctl --user enable frostgrid-backend.service
        as_app_user systemctl --user enable frostgrid-celery.service
        as_app_user systemctl --user enable frostgrid-frontend.service
        if [ -f "$user_unit_dir/frostgrid-eda.service" ]; then
            as_app_user systemctl --user enable frostgrid-eda.service
        fi

        log_success "Systemd user services installed and enabled"
    else
        log_warning "Systemd service files not found, you may need to install them manually"
    fi
}

# Start services - containers are already running from installation
start_services() {
    log_header "Enabling Frostgrid Services for System Startup"
    
    # Since containers are already created and started during installation,
    # we just need to ensure systemd services will manage them on future boots
    log_info "Containers are already running from installation process"
    log_info "Systemd services are enabled and will manage containers on future boots"
    
    # Verify all containers are running
    log_info "Verifying container status..."
    if podman ps --format "{{.Names}}" | grep "frostgrid-postgres" >/dev/null && \
       podman ps --format "{{.Names}}" | grep "frostgrid-valkey" >/dev/null && \
       podman ps --format "{{.Names}}" | grep "frostgrid-action-runner" >/dev/null && \
       podman ps --format "{{.Names}}" | grep "frostgrid-backend" >/dev/null && \
       podman ps --format "{{.Names}}" | grep "frostgrid-celery" >/dev/null && \
       podman ps --format "{{.Names}}" | grep "frostgrid-frontend" >/dev/null; then
        log_success "All core containers are running!"
    else
        log_warning "Some containers may not be running properly"
        log_info "Check status with: ./manage.sh troubleshoot"
    fi
    # EDA is optional - only report status, don't fail the install.
    if podman ps --format "{{.Names}}" | grep "frostgrid-eda" >/dev/null; then
        log_success "frostgrid-eda is running (feature stays inactive until enabled in Settings)"
    else
        log_info "frostgrid-eda not running (Event-Driven Automation feature unavailable until its image is pulled)"
    fi
}

# Show completion info
show_completion_info() {
    log_header "Installation Complete!"
    
    echo ""
    log_success "Frostgrid installation completed with:"
    echo "   • Complete package installation and user setup"
    echo "   • Valkey message broker (Redis replacement)"
    echo "   • Podman socket integration for container management"
    echo "   • Enhanced API endpoints for container operations"
    echo "   • Systemd service integration"
    
    echo ""
    log_info "Application URLs:"
    echo "   Frontend: https://localhost:${HTTPS_PORT} (or https://<server-ip>:${HTTPS_PORT})"
    echo "   API Documentation: https://localhost:${HTTPS_PORT}/api/docs"
    echo "   Note: HTTPS is served on port ${HTTPS_PORT} (rootless Podman cannot bind 443)"
    echo "   Note: Using self-signed certificate - browser will show security warning"
    
    if [ "${FROSTGRID_SEED_EXAMPLES:-true}" != "false" ]; then
        echo ""
        log_info "Example content (new database only):"
        echo "   • Teams platform, storage and linux, with access for groups named frostgrid-*"
        echo "     (e.g. frostgrid-storage-ops = operator in storage). Users get team roles at SSO login."
        echo "   • Example projects, workflows and a shared Form Action"
        echo "   • Example credentials with the secret 'change-me': replace them before use"
        echo "   • Runtime environment ee-default and virtual environment actions-default are queued to build"
    fi

    echo ""
    log_info "Management Commands:"
    echo "   Start services:    ./manage.sh start"
    echo "   Stop services:     ./manage.sh stop"
    echo "   Check status:      ./manage.sh status"
    echo "   Update app:        ./manage.sh update"
    echo "   Troubleshoot:      ./manage.sh troubleshoot"
    
    echo ""
    log_info "🔐 Security Information:"
    echo "   • Database password has been randomly generated"
    echo "   • Encryption key created at: $DEPLOYMENT_DIR/security/encryption.key"
    if [ -f "$DEPLOYMENT_DIR/security/.initial_db_password" ]; then
        echo "   • Initial DB password saved at: $DEPLOYMENT_DIR/security/.initial_db_password"
    fi
    echo "   • Database password is encrypted in configuration"
    echo ""
    echo "   To view decrypted password: frostgrid-manage decrypt-db-password --show"
    echo "   To rotate password: frostgrid-manage rotate-db-password"

    echo ""
    log_info "📄 Open Source Compliance:"
    echo "   • Compliance bundle (SBOM + notices): $DEPLOYMENT_DIR/compliance/"
    if ls "$DEPLOYMENT_DIR/compliance"/frostgrid-compliance-* >/dev/null 2>&1; then
        echo "   • Extracted bundle(s):"
        ls -1 "$DEPLOYMENT_DIR/compliance"/frostgrid-compliance-* 2>/dev/null | sed 's/^/     - /'
    else
        echo "   • No compliance bundle was bundled with this installer package."
        echo "     (Ask your vendor for the Frostgrid compliance bundle for this release.)"
    fi
}

# Re-assert tight permissions on secret material after all other steps.
# The in-container DB/Redis password encryption step rewrites env.production
# and drops timestamped env.bak.* backups (created with the container umask,
# i.e. world-readable, and the pre-encryption backup still holds the plaintext
# DB password). This runs last so it is authoritative regardless of what the
# encryption tooling left behind.
harden_permissions() {
    log_header "Hardening Secret File Permissions"

    # security/ directory: owner-only. Bind mounts of files inside are resolved
    # by the (root) podman runtime, so 700 does not impede container access.
    chmod 700 "$DEPLOYMENT_DIR/security" 2>/dev/null || true
    if [ -f "$DEPLOYMENT_DIR/security/encryption.key" ]; then
        chown frostgrid:frostgrid "$DEPLOYMENT_DIR/security/encryption.key" 2>/dev/null || true
        chmod 600 "$DEPLOYMENT_DIR/security/encryption.key" 2>/dev/null || true
    fi

    # Live env files hold SECRET_KEY / EDA_SERVICE_TOKEN (and encrypted DB pw).
    # Owner frostgrid (UID 1500) is the identity the app containers run as; root can
    # always read/write. No group/world access.
    for f in env.production; do
        if [ -f "$DEPLOYMENT_DIR/configs/$f" ]; then
            chown frostgrid:frostgrid "$DEPLOYMENT_DIR/configs/$f" 2>/dev/null || true
            chmod 640 "$DEPLOYMENT_DIR/configs/$f" 2>/dev/null || true
        fi
    done

    # Stale pre-encryption backups contain plaintext secrets; remove them.
    rm -f "$DEPLOYMENT_DIR"/configs/env.bak.* 2>/dev/null || true

    log_success "Secret file permissions hardened"
}

# Installation steps
install_packages
configure_firewall
configure_memory_overcommit
setup_user_and_directories
configure_podman_socket
setup_configuration
setup_compliance_bundle
pull_images
pull_runtime_base_images
install_compliance_image
create_pod_and_network
create_containers
install_systemd_services
start_services
harden_permissions
show_completion_info

log_success "Installation completed successfully!"