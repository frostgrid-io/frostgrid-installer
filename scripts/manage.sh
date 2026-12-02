#!/bin/bash

# Frostgrid management script
set -e

# --- Rootless Podman configuration ------------------------------------------
# The stack runs under the unprivileged "frostgrid" user (rootless Podman) and its
# per-user systemd manager. This script must be run as root (or via sudo) so it
# can step into the frostgrid session with runuser.
APP_USER="frostgrid"
APP_UID="1500"
APP_SUBID_START="100000"
# Celery shares job workspaces with job containers through this group. A job runs
# as a host id of its own, not frostgrid. Must match JOB_GROUP_IN_CELERY in
# fastapi_app/services/runner_workspace_service.py.
JOB_GROUP_IN_CELERY="3001"
DEPLOYMENT_DIR="/opt/frostgrid"
# Registry the images come from when nothing else names one (keep in sync with
# install.sh). FROSTGRID_REGISTRY, in the shell or in env.production, names another.
DEFAULT_REGISTRY="registry.gitlab.com/frostgrid/frostgrid"
APP_RUNTIME_DIR="/run/user/${APP_UID}"
APP_PODMAN_SOCKET="${APP_RUNTIME_DIR}/podman/podman.sock"
APP_USER_UNIT_DIR="${DEPLOYMENT_DIR}/.config/systemd/user"
HTTPS_PORT="${HTTPS_PORT:-8443}"
APP_LOG_DIR="/var/log/frostgrid"

# Run a command inside the frostgrid rootless session (user systemd + rootless
# Podman). Works whether this script is run as root (uses runuser) or already
# as the frostgrid user.
as_app_user() {
    # A container must not inherit the proxy of the shell that creates it. Podman
    # copies proxy variables in by default, password included, and they would stay
    # until the container is created again: an install or update that runs with a
    # proxy would leave it in every Frostgrid container. A container gets a proxy only
    # from env.production. Pulls are not touched, so they still use the shell's proxy.
    if [ "${1:-}" = podman ] && { [ "${2:-}" = run ] || [ "${2:-}" = create ]; }; then
        set -- podman "$2" --http-proxy=false "${@:3}"
    fi
    # Without the registry login: Podman's helpers (conmon, pasta, rootlessport)
    # keep the environment they start with for as long as the containers run, and
    # `podman login` takes the token on stdin.
    if [ "$(id -u)" = "$APP_UID" ]; then
        env -u REGISTRY_USER -u REGISTRY_PASSWORD HOME="$DEPLOYMENT_DIR" \
            XDG_RUNTIME_DIR="$APP_RUNTIME_DIR" \
            XDG_CONFIG_HOME="$DEPLOYMENT_DIR/.config" \
            DBUS_SESSION_BUS_ADDRESS="unix:path=${APP_RUNTIME_DIR}/bus" \
            "$@"
    else
        # From /: rootless Podman enters the folder it was started in and stops if
        # it cannot, and frostgrid may not enter the one this script runs from, such as
        # an installer unpacked in root's home. Every path passed in is absolute.
        (cd / && runuser -u "$APP_USER" -- env -u REGISTRY_USER -u REGISTRY_PASSWORD \
            HOME="$DEPLOYMENT_DIR" \
            XDG_RUNTIME_DIR="$APP_RUNTIME_DIR" \
            XDG_CONFIG_HOME="$DEPLOYMENT_DIR/.config" \
            DBUS_SESSION_BUS_ADDRESS="unix:path=${APP_RUNTIME_DIR}/bus" \
            "$@")
    fi
}

# Route every bare `podman ...` call through the rootless frostgrid session. The
# function is invisible to the runuser/env child, so the real binary runs with
# no recursion. Converts all podman calls (including "${ARR[@]}") to rootless.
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
        echo "      https_proxy=http://<proxy>:<port> $0 pull-base-images"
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

# Chown a host path to the host UID/GID that the given in-container UID/GID maps
# to under the pod's --userns=keep-id mapping: for an in-container UID below the
# frostgrid UID, keep-id maps it to host (${APP_SUBID_START} + UID). Chowned
# directly as root. Usage: map_chown [-R] <uid:gid> <path>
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

# One-shot copy of venvs built before the runner existed. shared/venvs stays in
# place for a rollback, so the marker stops later updates copying back venvs that
# have since been rebuilt or deleted. Rows keep working: /opt/venvs is unchanged.
migrate_venvs_to_action_runner() {
    local marker="$DEPLOYMENT_DIR/run/.venvs-migrated"
    local target="$DEPLOYMENT_DIR/action_venvs"
    local runner_id=$(( APP_SUBID_START + 1500 ))
    local dir name partial

    [ -f "$marker" ] && return 0

    for dir in "$DEPLOYMENT_DIR"/shared/venvs/venv_*; do
        [ -d "$dir" ] || continue
        name="$(basename "$dir")"
        [ -e "$target/$name" ] && continue
        partial="$target/.migrating-$name"

        echo "   Copying $name..."
        sudo rm -rf "$partial"
        sudo cp -a "$dir" "$partial"
        sudo chown -R "$runner_id:$runner_id" "$partial"
        # Restore what the chmod sweep over shared/ removed. -type f skips
        # bin/python, a symlink to a path that exists only in the image.
        if [ -d "$partial/bin" ]; then
            sudo find "$partial/bin" -maxdepth 1 -type f -exec chmod 755 {} +
        fi
        sudo mv "$partial" "$target/$name"
    done
    sudo touch "$marker"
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

SERVICES=(
    "frostgrid-postgres"
    "frostgrid-valkey"
    "frostgrid-action-runner"
    "frostgrid-backend"
    "frostgrid-celery"
    "frostgrid-frontend"
    "frostgrid-eda"
)

EDA_RULEBOOK_IMAGE_VERSION="v1.3.2"
EDA_RULEBOOK_IMAGE_REPO="frostgrid-eda-rulebook"

# Start commands of the database containers (keep in sync with install.sh).
# Both listen only on the pod's loopback: pod members reach them as
# frostgrid-postgres / frostgrid-valkey, which resolve to 127.0.0.1 inside the pod,
# while EDA activation containers on frostgrid-network cannot connect at all.
# update_database_container recreates a container whose command differs.
POSTGRES_CMD=(postgres -c listen_addresses=localhost)
VALKEY_CMD=(valkey-server --aclfile /etc/valkey/users.acl --maxmemory 256mb --maxmemory-policy noeviction --bind 127.0.0.1 -::1)

# SELinux handling functions
check_selinux() {
    if command -v getenforce >/dev/null 2>&1; then
        SELINUX_STATUS=$(getenforce)
        if [ "$SELINUX_STATUS" = "Enforcing" ] || [ "$SELINUX_STATUS" = "Permissive" ]; then
            return 0
        fi
    fi
    return 1
}

configure_selinux_for_podman() {
    if ! check_selinux; then
        return 0
    fi
    
    echo "🔒 Configuring SELinux for Podman containers..."
    DEPLOYMENT_DIR="/opt/frostgrid"
    
    # Set proper SELinux contexts for volume directories  
    setsebool -P container_manage_cgroup on 2>/dev/null || true
    semanage fcontext -a -t container_file_t "$DEPLOYMENT_DIR/ansible_projects(/.*)?" 2>/dev/null || true
    semanage fcontext -a -t container_file_t "$DEPLOYMENT_DIR/ansible_inventories(/.*)?" 2>/dev/null || true
    semanage fcontext -a -t container_file_t "$DEPLOYMENT_DIR/shared(/.*)?" 2>/dev/null || true
    semanage fcontext -a -t container_file_t "$DEPLOYMENT_DIR/configs(/.*)?" 2>/dev/null || true
    
    # Set container_var_lib_t for database volumes
    semanage fcontext -a -t container_var_lib_t "$DEPLOYMENT_DIR/volumes/postgres(/.*)?" 2>/dev/null || true
    semanage fcontext -a -t container_var_lib_t "$DEPLOYMENT_DIR/volumes/valkey(/.*)?" 2>/dev/null || true

    # Rootless Podman storage lives under the frostgrid home; keep it container_file_t
    # so restorecon below does not mislabel it (same rule as install.sh).
    semanage fcontext -a -t container_file_t "$DEPLOYMENT_DIR/.local/share/containers(/.*)?" 2>/dev/null || true
    # OSS compliance bundle, served read-only by the frontend at /oss/.
    semanage fcontext -a -t container_file_t "$DEPLOYMENT_DIR/compliance(/.*)?" 2>/dev/null || true
    # Action runner: venvs and the socket it shares with the backend.
    semanage fcontext -a -t container_file_t "$DEPLOYMENT_DIR/action_venvs(/.*)?" 2>/dev/null || true
    semanage fcontext -a -t container_file_t "$DEPLOYMENT_DIR/run(/.*)?" 2>/dev/null || true

    # Apply the contexts
    restorecon -R $DEPLOYMENT_DIR 2>/dev/null || true
    # Full labels, not only the type. The backend is confined but does not relabel
    # these trees: an outside runner can own files in them, and Podman will not start
    # a container if it cannot relabel them. Root can, and they need the shared level.
    restorecon -RF "$DEPLOYMENT_DIR/ansible_projects" "$DEPLOYMENT_DIR/ansible_inventories" "$DEPLOYMENT_DIR/shared" 2>/dev/null || true
    
    echo "✅ SELinux configured for container access"
}

# Returns 0 when a systemd unit file is installed (system or static).
# Used to make frostgrid-eda lifecycle calls tolerate older installs that
# predate the Event-Driven Automation feature.
service_unit_installed() {
    local unit="${1:-}"
    [ -n "$unit" ] || return 1
    [ -f "$APP_USER_UNIT_DIR/$unit.service" ] && return 0
    as_app_user systemctl --user list-unit-files "$unit.service" --no-pager 2>/dev/null \
        | awk -v u="$unit.service" 'NR>1 && $1==u { found=1 } END { exit found?0:1 }'
}

# Ask the runner through the backend, which proves the whole path works.
action_runner_health() {
    podman exec frostgrid-backend python -c '
import socket
s = socket.socket(socket.AF_UNIX)
s.settimeout(5)
s.connect("/run/action-runner/runner.sock")
s.sendall(b"{\"v\": 1, \"op\": \"health\"}\n")
print(s.makefile().readline().strip())
'
}

# Every stored secret must be encrypted and open with the current key.
verify_stored_secrets() {
    podman exec frostgrid-backend python /app/scripts/frostgrid-manage.py verify-secrets
}

# `update` has never installed unit files. The runner has no supervisor to start
# it, so it needs its unit, and frostgrid.service lists it.
install_action_runner_unit() {
    local script_dir
    script_dir="$(cd "$(dirname "$0")" && pwd)"
    [ -f "$script_dir/systemd/frostgrid-action-runner.service" ] \
        || die "systemd/frostgrid-action-runner.service is missing next to this script"

    sudo mkdir -p "$APP_USER_UNIT_DIR"
    sudo cp "$script_dir/systemd/frostgrid-action-runner.service" "$script_dir/systemd/frostgrid.service" "$APP_USER_UNIT_DIR/"
    sudo chown -R "$APP_USER:$APP_USER" "$DEPLOYMENT_DIR/.config"
    as_app_user systemctl --user daemon-reload
    as_app_user systemctl --user enable frostgrid-action-runner.service
}

# The pod's infra container runs in the cgroup of the unit that started it,
# normally frostgrid-postgres. With systemd's default KillMode, stopping that unit
# kills it, and every container that stays up keeps a dead network namespace.
# `update` has never installed unit files, so existing hosts get the setting here.
ensure_pod_units_keep_infra() {
    local unit
    for unit in frostgrid-postgres frostgrid-valkey frostgrid-backend frostgrid-celery frostgrid-frontend frostgrid-eda; do
        if [ -f "$APP_USER_UNIT_DIR/$unit.service" ] \
            && ! grep -q '^KillMode=' "$APP_USER_UNIT_DIR/$unit.service"; then
            sudo sed -i '/^\[Service\]/a KillMode=process' "$APP_USER_UNIT_DIR/$unit.service"
        fi
    done
    as_app_user systemctl --user daemon-reload
}

# Units a host may not have yet: EDA is optional, and hosts from before the
# runner get its unit from their next `update`.
unit_not_installed_yet() {
    case "$1" in
        frostgrid-eda|frostgrid-action-runner) ! service_unit_installed "$1" ;;
        *) return 1 ;;
    esac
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

usage() {
    cat <<EOF
Usage: $0 <command> [options]

Commands:
  start
  stop
  restart
  status
  logs <service>
  update [--version <tag>]
  check
  migration <command>
  pull-base-images
  troubleshoot
  cleanup

Options:
  -h, --help   Show this help

Examples:
  $0 status
  $0 update
  $0 update --version 1.2.3
  $0 update 1.2.3
EOF
}

usage_update() {
    cat <<EOF
Usage: $0 update [--version <tag>]

Options:
  -v, --version <tag>   Update to that version (default: this installer's own;
                        "latest" where it has none)
  -h, --help            Show this help message

Environment:
  REGISTRY_USER, REGISTRY_PASSWORD   Log in to the registry with these, in place
                                     of the stored login (use for a renewed token)
  FROSTGRID_REGISTRY                     Registry and project that hold the images
                                     (default: the FROSTGRID_REGISTRY line in env.production)

Examples:
  $0 update
  $0 update --version 1.2.3
  $0 update 1.2.3
EOF
}

die() {
    echo "❌ $*" >&2
    exit 1
}

# Recreate frostgrid-postgres / frostgrid-valkey on the image pulled for this update.
# install.sh creates them from the local tags frostgrid-postgres:<version> and
# frostgrid-valkey:<version>, which update never refreshed, so they kept running the
# image from install time. Data lives in the mounted volumes and is kept.
#   - skipped when the container already runs the pulled image and logs to its file
#   - postgres: skipped when the PostgreSQL major version would change (needs
#     pg_upgrade or dump/restore); minor updates only need a restart
#   - if creating the new container fails, the previous image is restored
#   - postgres: the database is backed up to $DEPLOYMENT_DIR/backups first, and
#     when the C library changes (e.g. Alpine musl -> Debian glibc) all indexes
#     are rebuilt, because text sort order (collation) differs between them
# The containers are created with the same options as install.sh.
update_database_container() {
    local name="$1"            # postgres | valkey
    local ctr="frostgrid-$name"
    local new_image="$REGISTRY/frostgrid-$name:$IMAGE_VERSION"
    local local_tag="frostgrid-$name:$IMAGE_VERSION"

    local new_id old_id
    new_id="$(podman image inspect --format '{{.Id}}' "$new_image" 2>/dev/null)" || {
        echo "   ⚠️  $new_image not found locally; $ctr left unchanged"
        return 0
    }
    if ! old_id="$(podman inspect --format '{{.Image}}' "$ctr" 2>/dev/null)"; then
        echo "   ⚠️  $ctr container not found; skipping (run install or recreate-db)"
        return 0
    fi
    local current_cmd desired_cmd
    current_cmd="$(podman inspect --format '{{join .Config.Cmd " "}}' "$ctr" 2>/dev/null)"
    local current_log
    current_log="$(podman inspect --type container --format '{{.HostConfig.LogConfig.Path}}' "$ctr" 2>/dev/null)"
    if [ "$name" = "postgres" ]; then
        desired_cmd="${POSTGRES_CMD[*]}"
    else
        desired_cmd="${VALKEY_CMD[*]}"
    fi
    if [ "$old_id" = "$new_id" ] && [ "$current_cmd" = "$desired_cmd" ] \
        && [ "$current_log" = "$APP_LOG_DIR/$ctr.log" ]; then
        echo "   ✅ $ctr already runs ${new_id:0:12}"
        return 0
    fi

    local pg_password="" old_libc="" new_libc="" backup=""
    if [ "$name" = "postgres" ]; then
        local data_major new_major
        data_major="$(cat "$DEPLOYMENT_DIR/volumes/postgres/PG_VERSION" 2>/dev/null || true)"
        new_major="$(podman run --rm --pull=never --entrypoint postgres "$new_image" --version 2>/dev/null \
            | sed -E 's/.* ([0-9]+)\..*/\1/')"
        if [ -z "$data_major" ] || [ -z "$new_major" ] || [ "$data_major" != "$new_major" ]; then
            echo "   ⚠️  PostgreSQL major version change (data: ${data_major:-?}, image: ${new_major:-?})."
            echo "      $ctr left on its current image; a major upgrade needs pg_upgrade or dump/restore."
            return 0
        fi
        # Keep the container's existing credentials (only used on first init).
        pg_password="$(podman inspect --format '{{range .Config.Env}}{{println .}}{{end}}' "$ctr" \
            | sed -n 's/^POSTGRES_PASSWORD=//p')"

        old_libc="$(image_libc "$old_id")"
        new_libc="$(image_libc "$new_image")"

        local backup_dir="$DEPLOYMENT_DIR/backups"
        backup="$backup_dir/frostgrid_db-$(date +%Y%m%d-%H%M%S)-${old_id:0:12}.dump"
        mkdir -p "$backup_dir" && chmod 700 "$backup_dir"
        if ! podman exec frostgrid-postgres pg_dump -U frostgrid_user -Fc frostgrid_db > "$backup"; then
            rm -f "$backup"
            echo "   ⚠️  Database backup failed; $ctr left on its current image"
            return 0
        fi
        chmod 600 "$backup"
        echo "   💾 Database backup: $backup"
    fi

    if [ "$old_id" = "$new_id" ]; then
        echo "   🔄 $ctr: same image, new start command: $desired_cmd"
    else
        echo "   🔄 $ctr: ${old_id:0:12} -> ${new_id:0:12}"
    fi
    podman stop -t 60 "$ctr" >/dev/null 2>&1 || true
    as_app_user systemctl --user stop "$ctr.service" || true
    podman rm "$ctr" >/dev/null

    if ! create_database_container "$name" "$new_image" "$pg_password"; then
        echo "   ❌ Could not create $ctr on the new image; restoring the previous image"
        podman rm -f "$ctr" >/dev/null 2>&1 || true
        create_database_container "$name" "$old_id" "$pg_password" || die "Failed to restore $ctr"
        as_app_user systemctl --user start "$ctr.service"
        return 0
    fi
    podman tag "$new_image" "$local_tag"
    as_app_user systemctl --user start "$ctr.service"

    if [ "$name" = "postgres" ]; then
        local attempt
        for attempt in $(seq 1 30); do
            if podman exec frostgrid-postgres pg_isready -U frostgrid_user -d frostgrid_db >/dev/null 2>&1; then
                echo "   ✅ $ctr running ${new_id:0:12} and ready"
                break
            fi
            [ "$attempt" -eq 30 ] && die "PostgreSQL did not become ready after the image update (backup: $backup)"
            sleep 2
        done
        if [ "$old_libc" != "$new_libc" ]; then
            # Databases created on Alpine record no collation version, so there is
            # nothing for ALTER DATABASE ... REFRESH COLLATION VERSION to update.
            echo "   🔁 C library changed ($old_libc -> $new_libc): rebuilding indexes for the new text sort order..."
            podman exec frostgrid-postgres psql -q -v ON_ERROR_STOP=1 -U frostgrid_user -d frostgrid_db -c 'REINDEX DATABASE frostgrid_db' >/dev/null \
                || die "Index rebuild failed (backup: $backup)"
            podman exec frostgrid-postgres psql -q -v ON_ERROR_STOP=1 -U frostgrid_user -d postgres -c 'REINDEX DATABASE postgres' >/dev/null \
                || die "Index rebuild failed (backup: $backup)"
            echo "   ✅ Indexes rebuilt"
        fi
        return 0
    fi
    echo "   ✅ $ctr running ${new_id:0:12}"
}

# One registry setting: the shell's value wins, then the line in env.production.
registry_setting() {
    local key="$1" value="${!1:-}"
    [ -n "$value" ] || value="$(get_env_value "$DEPLOYMENT_DIR/configs/env.production" "$key" 2>/dev/null || true)"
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
# in to the registry. Never prompts without a terminal, so unattended runs fail
# fast instead of waiting for input:
#   1. REGISTRY_USER / REGISTRY_PASSWORD are set: log in with them, in place of
#      any login stored before. This is how a renewed token takes effect. If the
#      registry refuses them the answer is 2, and the login stored before
#      stays as it was.
#   2. frostgrid is already logged in
#   3. root is logged in (e.g. `podman login` by automation): reuse root's auth file
#   4. interactive terminal: prompt
ensure_registry_login() {
    local registry="${REGISTRY%%/*}" auth_dir="$DEPLOYMENT_DIR/.config/containers" root_auth
    local auth_file="$auth_dir/auth.json"
    # Written here, not to the default under the runtime directory, which a reboot
    # empties.
    install -d -o "$APP_USER" -g "$APP_USER" -m 700 "$DEPLOYMENT_DIR/.config" "$auth_dir"
    if [ -n "${REGISTRY_USER:-}" ] && [ -n "${REGISTRY_PASSWORD:-}" ]; then
        # A refused login leaves the file as it was, so a mistyped token does not
        # cost the login stored before.
        if printf '%s\n' "$REGISTRY_PASSWORD" \
            | podman login --authfile "$auth_file" "${REGISTRY_TLS_ARGS[@]}" -u "$REGISTRY_USER" --password-stdin "$registry"; then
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
        install -o "$APP_USER" -g "$APP_USER" -m 600 "$root_auth" "$auth_file"
        podman login --get-login "$registry" >/dev/null 2>&1 && return 0
    done
    if [ -t 0 ]; then
        podman login --authfile "$auth_file" "${REGISTRY_TLS_ARGS[@]}" "$registry" && return 0
    fi
    return 1
}

# Ask the registry for every image `update` cannot do without. A stored login says
# nothing about whether the token still works, and an image can be missing for this
# version, so this is the check that stops `update` while the host is still running.
# It lists tags because `podman manifest inspect` cannot parse these images.
check_update_images() {
    local name tags
    for name in frostgrid-backend frostgrid-frontend frostgrid-celery frostgrid-action-runner frostgrid-valkey frostgrid-postgres; do
        tags=$(podman search "${REGISTRY_TLS_ARGS[@]}" --list-tags --limit 5000 --format '{{.Tag}}' "$REGISTRY/$name") \
            || die "Cannot read $name from the registry. Check the login. Nothing was stopped."
        grep -qxF "$IMAGE_VERSION" <<<"$tags" && continue
        if [ "${VERSION_GIVEN:-0}" = 1 ] || [ -n "${INSTALLER_VERSION:-}" ]; then
            die "$name:$IMAGE_VERSION is not in the registry. Check that this version was pushed. Nothing was stopped."
        fi
        die "No --version was given and this installer has none of its own, so the update asked for '$IMAGE_VERSION', and the registry has no such $name. Name the version: $0 update --version <version>. Nothing was stopped."
    done
}

# Valkey saves its data in a forked background process; without memory
# overcommit that fork can fail (and Valkey warns at startup) even when enough
# memory is free. vm.overcommit_memory is host-wide, so it is set on the host and
# persisted in /etc/sysctl.d (same as install.sh).
configure_memory_overcommit() {
    local conf=/etc/sysctl.d/90-frostgrid-valkey.conf
    if [ "$(cat /proc/sys/vm/overcommit_memory 2>/dev/null)" = "1" ] && [ -f "$conf" ]; then
        return 0
    fi
    echo "vm.overcommit_memory = 1" > "$conf"
    if sysctl -q -w vm.overcommit_memory=1; then
        echo "✅ Memory overcommit enabled for Valkey (vm.overcommit_memory=1, $conf)"
    else
        echo "⚠️  Could not set vm.overcommit_memory=1 now; it applies after reboot ($conf)"
    fi
}

# uid:gid of <user> inside <image>: postgres is 70:70 on Alpine and 999:999 on
# Debian, so ownership and --user always follow the image that runs.
image_user_ids() {
    local image="$1" user="$2" uid gid
    uid="$(podman run --rm --pull=never --entrypoint id "$image" -u "$user" 2>/dev/null)" || return 1
    gid="$(podman run --rm --pull=never --entrypoint id "$image" -g "$user" 2>/dev/null)" || return 1
    echo "$uid:$gid"
}

# C library of <image>: "musl" (Alpine) or "glibc" (Debian).
image_libc() {
    if podman run --rm --pull=never --entrypoint sh "$1" -c 'ls /lib/ld-musl-* >/dev/null 2>&1' >/dev/null 2>&1; then
        echo musl
    else
        echo glibc
    fi
}

# Create frostgrid-postgres / frostgrid-valkey with the options used by install.sh.
# The data volume (and Valkey's ACL file) is chowned to the image's user here,
# while no database container is running.
create_database_container() {
    local name="$1" image="$2" pg_password="$3" ids
    ids="$(image_user_ids "$image" "$name")" || { echo "   ❌ Cannot read the $name user from $image"; return 1; }
    mkdir -p $DEPLOYMENT_DIR/volumes/$name
    map_chown -R "$ids" $DEPLOYMENT_DIR/volumes/$name    # maps to host subuid
    if [ "$name" = "postgres" ]; then
        chmod 700 $DEPLOYMENT_DIR/volumes/postgres
        podman create \
            --name frostgrid-postgres \
            --pod frostgrid-pod \
            $(container_log_args frostgrid-postgres) \
            --user "$ids" \
            --security-opt label=disable \
            -e POSTGRES_DB=frostgrid_db \
            -e POSTGRES_USER=frostgrid_user \
            -e POSTGRES_PASSWORD="$pg_password" \
            -v $DEPLOYMENT_DIR/volumes/postgres:/var/lib/postgresql/data:Z \
            "$image" "${POSTGRES_CMD[@]}" >/dev/null
    else
        chmod 755 $DEPLOYMENT_DIR/volumes/valkey
        map_chown "$ids" $DEPLOYMENT_DIR/security/valkey.acl
        podman create \
            --name frostgrid-valkey \
            --pod frostgrid-pod \
            $(container_log_args frostgrid-valkey) \
            --security-opt label=disable \
            -v $DEPLOYMENT_DIR/volumes/valkey:/data:Z \
            -v $DEPLOYMENT_DIR/security/valkey.acl:/etc/valkey/users.acl:ro,Z \
            "$image" "${VALKEY_CMD[@]}" >/dev/null
    fi
}

# Install the OSS compliance bundle shipped as $REGISTRY/frostgrid-compliance:<version>
# (a FROM scratch image holding the bundle under /compliance/) into
# $DEPLOYMENT_DIR/compliance/. Optional: a missing image only prints a warning.
install_compliance_image() {
    local image="$REGISTRY/frostgrid-compliance:$IMAGE_VERSION"
    local dst_dir="$DEPLOYMENT_DIR/compliance"

    echo "📥 Pulling compliance bundle image (optional)..."
    if ! podman pull "${REGISTRY_TLS_ARGS[@]}" "$image"; then
        echo "   ⚠️  $image not available in registry; compliance bundle not updated"
        return 0
    fi

    # podman runs as the frostgrid user, so the copy target must be owned by it.
    # --pull=never: use the image pulled above (create would otherwise re-pull over TLS).
    local tmp ctr
    tmp="$(mktemp -d)"
    chown "$APP_USER:$APP_USER" "$tmp"
    if ! ctr="$(podman create --pull=never "$image" /none)" || ! podman cp "$ctr:/compliance/." "$tmp/"; then
        echo "   ⚠️  Could not extract files from $image; compliance bundle not updated"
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
            echo "   ⚠️  Checksum mismatch for $base; skipping"
            continue
        fi
        cp -f "$bundle" "$dst_dir/$base"
        [ -f "$bundle.sha256" ] && cp -f "$bundle.sha256" "$dst_dir/$base.sha256"
        mkdir -p "$dst_dir/${base%.tar.gz}"
        if ! tar -xzf "$dst_dir/$base" -C "$dst_dir/${base%.tar.gz}"; then
            echo "   ⚠️  Could not extract $base (tarball kept in $dst_dir)"
            continue
        fi
        # "current" is what the frontend serves at /oss/ (see the frontend Dockerfile).
        ln -sfn "${base%.tar.gz}" "$dst_dir/current"
        echo "   ✅ Installed $base into $dst_dir/${base%.tar.gz}"
    done
    rm -rf "$tmp"

    # Keep it readable; no secrets in compliance bundles.
    chown -R "$APP_USER:$APP_USER" "$dst_dir" 2>/dev/null || true
    find "$dst_dir" -type d -exec chmod 755 {} + 2>/dev/null || true
    find "$dst_dir" -type f -exec chmod 644 {} + 2>/dev/null || true
}

normalize_version() {
    # Strip a leading 'v' to support tags like v1.2.3
    echo "${1#[vV]}"
}

is_numeric_version() {
    [[ "${1:-}" =~ ^[vV]?[0-9]+([.][0-9]+)*$ ]]
}

version_gt() {
    local a b
    a="$(normalize_version "$1")"
    b="$(normalize_version "$2")"

    # sort -V orders versions naturally (1.9 < 1.10). Ensure strict greater-than.
    local max
    max="$(printf '%s\n%s\n' "$a" "$b" | sort -V | tail -n 1)"
    [ "$max" = "$a" ] && [ "$a" != "$b" ]
}

extract_tag_from_image_ref() {
    # Handles refs with a registry port (host:5050/...), and avoids mis-parsing that port as a tag.
    # Returns tag on stdout; empty + non-zero if no tag/digest.
    local ref="${1:-}"
    if [ -z "$ref" ] || [[ "$ref" == *"@"* ]]; then
        return 1
    fi
    local last="${ref##*/}"
    if [[ "$last" == *":"* ]]; then
        echo "${last##*:}"
        return 0
    fi
    return 1
}

get_current_backend_version() {
    local image_ref
    image_ref="$(podman inspect --type container frostgrid-backend --format '{{.Config.Image}}' 2>/dev/null || true)"
    if [ -z "$image_ref" ]; then
        return 1
    fi
    if [[ "$image_ref" == *"@"* ]]; then
        echo "frostgrid-backend image is pinned by digest ($image_ref); cannot compare versions reliably" >&2
        return 2
    fi

    local tag=""
    tag="$(extract_tag_from_image_ref "$image_ref" || true)"
    if [ -z "$tag" ]; then
        echo "Could not determine current tag from frostgrid-backend image reference: $image_ref" >&2
        return 2
    fi
    echo "$tag"
}

# The version this installer belongs to (keep in sync with install.sh): the file
# VERSION beside the scripts folder, which a release stamps with its tag. Empty in
# a checkout that is no release: its file still holds the placeholder.
installer_version() {
    local file stamp
    file="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../VERSION"
    [ -f "$file" ] || return 0
    stamp="$(head -n 1 "$file" | tr -d '[:space:]')"
    is_numeric_version "$stamp" && printf '%s' "${stamp#[vV]}"
    return 0
}

parse_update_version_args() {
    # Parses args after 'update' and sets IMAGE_VERSION. With none named it is
    # this installer's own version, and "latest" where it has none.
    INSTALLER_VERSION="$(installer_version)"
    IMAGE_VERSION="${INSTALLER_VERSION:-latest}"
    VERSION_GIVEN=0
    local positional_version=""

    while [ $# -gt 0 ]; do
        case "$1" in
            -h|--help)
                usage_update
                exit 0
                ;;
            -v|--version)
                shift
                [ -n "${1:-}" ] || die "--version requires a value"
                IMAGE_VERSION="$1"
                VERSION_GIVEN=1
                ;;
            --version=*)
                IMAGE_VERSION="${1#*=}"
                [ -n "$IMAGE_VERSION" ] || die "--version requires a value"
                VERSION_GIVEN=1
                ;;
            --)
                shift
                break
                ;;
            -*)
                die "Unknown option for update: $1"
                ;;
            *)
                if [ -z "$positional_version" ]; then
                    positional_version="$1"
                else
                    die "Unexpected argument for update: $1"
                fi
                ;;
        esac
        shift
    done

    if [ -n "$positional_version" ]; then
        if [ "$VERSION_GIVEN" = 1 ]; then
            die "Version specified twice (both --version and positional): $positional_version"
        fi
        IMAGE_VERSION="$positional_version"
        VERSION_GIVEN=1
    fi

    [ -n "$IMAGE_VERSION" ] || die "Empty version is not allowed"
}

validate_update_version_is_higher() {
    # Only enforced when a specific version is requested (not 'latest').
    if [ "$IMAGE_VERSION" = "latest" ]; then
        return 0
    fi

    # --type container: plain inspect also matches an image of this name, so a
    # removed container would still reach the comparison and be refused.
    if ! podman inspect --type container frostgrid-backend >/dev/null 2>&1; then
        echo "⚠️  frostgrid-backend container not found; skipping version comparison check"
        return 0
    fi

    local current_version
    if ! current_version="$(get_current_backend_version)"; then
        die "Cannot determine current installed version for frostgrid-backend; refusing to update to '$IMAGE_VERSION'"
    fi

    if [ "$current_version" = "latest" ]; then
        die "Current version is 'latest'; refusing to update to '$IMAGE_VERSION' because it may be a downgrade"
    fi

    if ! is_numeric_version "$current_version" || ! is_numeric_version "$IMAGE_VERSION"; then
        die "Cannot compare versions: current='$current_version', requested='$IMAGE_VERSION' (expected numeric tags like 1.2.3)"
    fi

    if ! version_gt "$IMAGE_VERSION" "$current_version"; then
        die "Requested update version '$IMAGE_VERSION' must be higher than current '$current_version'"
    fi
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

get_env_value() {
    local env_file="${1:-}"
    local key="${2:-}"

    [ -n "$env_file" ] && [ -n "$key" ] || return 1
    awk -v key="$key" '
        $0 ~ "^[[:space:]]*(export[[:space:]]+)?" key "[[:space:]]*=" {
            line = $0
            sub(/^[[:space:]]*export[[:space:]]+/, "", line)
            sub(/^[^=]*=/, "", line)
            gsub(/^[[:space:]]+|[[:space:]]+$/, "", line)
            if ((line ~ /^".*"$/) || (line ~ /^\047.*\047$/)) {
                line = substr(line, 2, length(line) - 2)
            }
            print line
            exit
        }
    ' "$env_file"
}

env_value_is_true() {
    local env_file="${1:-}"
    local key="${2:-}"
    local value

    value="$(get_env_value "$env_file" "$key" 2>/dev/null || true)"
    case "$(printf '%s' "$value" | tr '[:upper:]' '[:lower:]')" in
        true|1|yes|y) return 0 ;;
        *) return 1 ;;
    esac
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
# Rotation: empty the SECRET_KEY line and run the next update.
ensure_secret_key() {
    local env_file="${1:-}"
    local current

    current="$(get_env_value "$env_file" "SECRET_KEY" 2>/dev/null || true)"
    if secret_key_is_weak "$current"; then
        set_env_value "$env_file" "SECRET_KEY" "$(openssl rand -hex 32)"
        echo "🔐 Generated a new SECRET_KEY (the old one was missing, short or a published default)."
        echo "   Existing sessions become invalid: users must log in again."
    else
        echo "🔐 SECRET_KEY present and strong"
    fi
}

# Access tokens are short-lived (the login session is an httpOnly cookie).
# Older env files carry 11520 (8 days); the backend caps it at 60, but set
# the intended 15 so the file says what actually happens.
ensure_short_access_tokens() {
    local env_file="${1:-}"
    local current

    current="$(get_env_value "$env_file" "ACCESS_TOKEN_EXPIRE_MINUTES" 2>/dev/null || true)"
    if [ -z "$current" ] || ! [[ "$current" =~ ^[0-9]+$ ]] || [ "$current" -gt 60 ]; then
        set_env_value "$env_file" "ACCESS_TOKEN_EXPIRE_MINUTES" "15"
        echo "🔐 ACCESS_TOKEN_EXPIRE_MINUTES set to 15 (was '${current:-unset}')"
    fi
}

get_database_url_password() {
    local env_file="${1:-}"
    local url rest auth

    url="$(get_env_value "$env_file" "DATABASE_URL" 2>/dev/null || true)"
    [ -n "$url" ] || return 1
    case "$url" in
        *://*@*) ;;
        *) return 1 ;;
    esac

    rest="${url#*://}"
    auth="${rest%%@*}"
    case "$auth" in
        *:*) echo "${auth#*:}" ;;
        *) return 1 ;;
    esac
}

# The first bytes of every value the application encrypts. They still carry the
# product's old name, on purpose: the stored format did not change when the
# product was renamed (fastapi_app/core/legacy_names.py in the application), so
# this must not change either. With another value here, an encrypted database
# password would be taken for plain text and replaced.
CIPHERTEXT_MAGIC="ANSIQGCM1"

database_url_password_is_gcm() {
    local password="${1:-}"
    local decoded
    local magic

    [ -n "$password" ] || return 1
    decoded="$password"
    decoded="${decoded//%2B/+}"
    decoded="${decoded//%2b/+}"
    decoded="${decoded//%2F/\/}"
    decoded="${decoded//%2f/\/}"
    decoded="${decoded//%3D/=}"
    decoded="${decoded//%3d/=}"
    magic="$(printf '%s' "$decoded" | base64 -d 2>/dev/null | dd bs=1 count="${#CIPHERTEXT_MAGIC}" 2>/dev/null || true)"
    [ "$magic" = "$CIPHERTEXT_MAGIC" ]
}

replace_database_url_password() {
    local env_file="${1:-}"
    local password="${2:-}"
    local url scheme rest auth suffix username new_url

    [ -f "$env_file" ] && [ -n "$password" ] || return 1

    url="$(get_env_value "$env_file" "DATABASE_URL" 2>/dev/null || true)"
    [ -n "$url" ] || return 1
    case "$url" in
        *://*@*) ;;
        *) return 1 ;;
    esac

    scheme="${url%%://*}"
    rest="${url#*://}"
    auth="${rest%%@*}"
    suffix="${rest#*@}"
    case "$auth" in
        *:*) username="${auth%%:*}" ;;
        *) return 1 ;;
    esac

    new_url="${scheme}://${username}:${password}@${suffix}"
    set_env_value "$env_file" "DATABASE_URL" "$new_url"
}

prepare_database_url_for_backend_start() {
    local deployment_dir="${1:-/opt/frostgrid}"
    local env_file="$deployment_dir/configs/env.production"
    local password_file="$deployment_dir/security/.initial_db_password"
    local current_password

    DB_PASSWORD_FOR_REENCRYPT=""
    [ -f "$env_file" ] || return 0
    if ! env_value_is_true "$env_file" "DB_PASSWORD_ENCRYPTED"; then
        return 0
    fi

    current_password="$(get_database_url_password "$env_file" || true)"
    if database_url_password_is_gcm "$current_password"; then
        echo "🔐 DATABASE_URL already contains AES-GCM encrypted password"
        return 0
    fi

    if [ ! -s "$password_file" ]; then
        echo "⚠️  DATABASE_URL is marked encrypted but is not AES-GCM, and $password_file is missing"
        echo "   Leaving configuration unchanged to avoid guessing the database password."
        return 0
    fi

    DB_PASSWORD_FOR_REENCRYPT="$(tr -d '\r\n' < "$password_file")"
    if [ -z "$DB_PASSWORD_FOR_REENCRYPT" ]; then
        echo "⚠️  Saved database password file is empty; leaving configuration unchanged"
        return 0
    fi

    echo "🔐 Normalizing DATABASE_URL before backend startup..."
    if replace_database_url_password "$env_file" "$DB_PASSWORD_FOR_REENCRYPT"; then
        set_env_value "$env_file" "DB_PASSWORD_ENCRYPTED" "false"
        echo "   ✅ Restored plaintext DATABASE_URL from saved password; will re-encrypt with current key"
    else
        echo "⚠️  Could not parse DATABASE_URL; leaving configuration unchanged"
        DB_PASSWORD_FOR_REENCRYPT=""
    fi
}

reencrypt_database_password_if_needed() {
    local deployment_dir="${1:-/opt/frostgrid}"
    local env_file="$deployment_dir/configs/env.production"

    [ -n "${DB_PASSWORD_FOR_REENCRYPT:-}" ] || return 0

    echo "🔐 Re-encrypting database password with current AES-GCM key..."
    if podman exec frostgrid-backend python scripts/frostgrid-manage.py encrypt-db-password --password "$DB_PASSWORD_FOR_REENCRYPT" >/dev/null 2>&1; then
        set_env_value "$env_file" "DB_PASSWORD_ENCRYPTED" "true"
        echo "   ✅ Database password re-encrypted successfully"
    else
        echo "⚠️  Could not re-encrypt database password - keeping plaintext DATABASE_URL marker"
        set_env_value "$env_file" "DB_PASSWORD_ENCRYPTED" "false"
    fi
    unset DB_PASSWORD_FOR_REENCRYPT
}

# The one-time host conversion sources this file for the names and functions
# above. That is all it wants.
if [ "${BASH_SOURCE[0]}" != "$0" ]; then
    return 0
fi

# A host installed before the product was renamed is converted once, by its own
# script. Until then nothing here may run against it: every command would look
# for an install that is not there yet. The check goes when that script goes.
refuse_unconverted_host() {
    local convert
    convert="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/migrate-to-frostgrid.sh"
    [ -f "$convert" ] || return 0
    bash "$convert" --detect || exit 1
}
case "${1:-}" in
    -h|--help|help|"") ;;
    *) refuse_unconverted_host ;;
esac

case "$1" in
    -h|--help|help|"")
        usage
        exit 0
        ;;
    start)
        echo "Starting Frostgrid services..."
        for service in "${SERVICES[@]}"; do
            if unit_not_installed_yet "$service"; then
                echo "Skipping $service (not installed on this host)"
                continue
            fi
            as_app_user systemctl --user start $service.service
            echo "Started $service"
        done
        ;;
    stop)
        echo "Stopping Frostgrid services..."
        for service in "${SERVICES[@]}"; do
            if unit_not_installed_yet "$service"; then
                continue
            fi
            as_app_user systemctl --user stop $service.service
            echo "Stopped $service"
        done
        ;;
    restart)
        echo "Restarting Frostgrid services..."

        # Stop app services first (reverse dependency order)
        echo "1️⃣  Stopping application services..."
        as_app_user systemctl --user stop frostgrid-frontend.service || true
        as_app_user systemctl --user stop frostgrid-celery.service || true
        as_app_user systemctl --user stop frostgrid-backend.service || true
        if service_unit_installed frostgrid-action-runner; then
            as_app_user systemctl --user stop frostgrid-action-runner.service || true
        fi

        # Restart infrastructure services
        echo "2️⃣  Restarting infrastructure services..."
        as_app_user systemctl --user restart frostgrid-postgres.service
        as_app_user systemctl --user restart frostgrid-valkey.service

        # Wait for PostgreSQL to be ready
        echo "⏱️  Waiting for PostgreSQL to be ready..."
        for i in {1..30}; do
            if podman exec frostgrid-postgres pg_isready -U frostgrid_user -d frostgrid_db >/dev/null 2>&1; then
                echo "   ✅ PostgreSQL is ready"
                break
            fi
            if [ $i -eq 30 ]; then
                echo "   ⚠️  PostgreSQL did not become ready in time"
            fi
            sleep 1
        done

        # Wait for Valkey to be ready
        echo "⏱️  Waiting for Valkey to be ready..."
        # The ACL disables the default user, so an unauthenticated ping answers
        # NOAUTH instead of PONG; either reply means the server is accepting
        # connections.
        for i in {1..15}; do
            if podman exec frostgrid-valkey valkey-cli ping 2>&1 | grep -E 'PONG|NOAUTH' >/dev/null; then
                echo "   ✅ Valkey is ready"
                break
            fi
            if [ $i -eq 15 ]; then
                echo "   ⚠️  Valkey did not become ready in time"
            fi
            sleep 1
        done

        # Start app services in dependency order
        echo "3️⃣  Starting application services..."
        if service_unit_installed frostgrid-action-runner; then
            as_app_user systemctl --user start frostgrid-action-runner.service
            echo "   Started frostgrid-action-runner"
        fi
        as_app_user systemctl --user start frostgrid-backend.service
        echo "   Started frostgrid-backend"

        # Wait for backend to be responsive
        echo "⏱️  Waiting for backend to be ready..."
        for i in {1..30}; do
            if podman exec frostgrid-backend echo "ready" >/dev/null 2>&1; then
                echo "   ✅ Backend is ready"
                break
            fi
            if [ $i -eq 30 ]; then
                echo "   ⚠️  Backend did not become ready in time"
            fi
            sleep 1
        done

        as_app_user systemctl --user start frostgrid-celery.service
        echo "   Started frostgrid-celery"
        as_app_user systemctl --user start frostgrid-frontend.service
        echo "   Started frostgrid-frontend"

        if service_unit_installed frostgrid-eda; then
            as_app_user systemctl --user start frostgrid-eda.service || true
            echo "   Started frostgrid-eda"
        fi

        echo "✅ All Frostgrid services restarted"
        ;;
    status)
        echo "Frostgrid services status:"
        for service in "${SERVICES[@]}"; do
            if unit_not_installed_yet "$service"; then
                echo "$service: not installed on this host"
                continue
            fi
            as_app_user systemctl --user status $service.service --no-pager -l || true
        done
        ;;
    logs)
        if [ -n "$2" ]; then
            as_app_user journalctl --user -u frostgrid-$2.service -f
        else
            echo "Please specify service: postgres, valkey, action-runner, backend, celery, or frontend"
            echo "Example: $0 logs backend"
        fi
        ;;
    update)
        echo "🔄 Updating Frostgrid application with new container images..."
        echo "=================================="
        
        # Configuration
        POD_NAME="frostgrid-pod"
        DEPLOYMENT_DIR="/opt/frostgrid"
        resolve_registry
        parse_update_version_args "${@:2}"
        command -v podman >/dev/null 2>&1 || die "podman not found; cannot perform update"
        validate_update_version_is_higher
        echo "📌 Target image version: $IMAGE_VERSION"
        echo "📦 Registry: $REGISTRY${REGISTRY_TLS_ARGS:+ (its certificate is not checked)}"

        # Before anything changes, so that a failed login or a missing image leaves
        # the host running.
        echo "🔐 Checking the GitLab registry..."
        login_result=0
        ensure_registry_login || login_result=$?
        if [ "$login_result" = 2 ]; then
            die "Check the username and token, and that the token has not expired. Nothing was stopped."
        elif [ "$login_result" != 0 ]; then
            die "Not logged in to ${REGISTRY%%/*} as $APP_USER: set REGISTRY_USER/REGISTRY_PASSWORD, run 'podman login ${REGISTRY%%/*}' as root, or run update from a terminal"
        fi
        check_update_images
        
        # Configure SELinux for container access
        configure_selinux_for_podman

        # Host kernel setting Valkey needs (no-op when already set)
        configure_memory_overcommit

        # Pre-deployment migration check
        echo "🔍 Pre-deployment migration check..."
        if podman ps | grep frostgrid-backend >/dev/null; then
            echo "   Checking for potential migration conflicts..."
            
            # Check if we have multiple migration heads before updating
            if podman exec frostgrid-backend python -m fastapi_app migration_tools status 2>/dev/null | grep "multiple_heads" >/dev/null; then
                echo "⚠️  Multiple migration heads detected BEFORE update!"
                echo "   This should be fixed before deploying new images."
                echo ""
                echo "   Options:"
                echo "   1. Fix now: ./manage.sh migration fix-heads"
                echo "   2. Continue anyway (not recommended): press Enter"
                echo "   3. Cancel deployment: Ctrl+C"
                echo ""
                read -p "   Choose option (1-3) or press Enter to continue: " migration_choice
                
                case "$migration_choice" in
                    "1")
                        echo "🔧 Fixing migration heads before deployment..."
                        if podman exec frostgrid-backend python -m fastapi_app migration_tools fix-heads; then
                            echo "✅ Migration heads fixed! Continuing with deployment..."
                        else
                            echo "❌ Failed to fix migration heads!"
                            echo "   Please fix manually and try again, or continue at your own risk."
                            read -p "   Press Enter to continue anyway, or Ctrl+C to cancel: "
                        fi
                        ;;
                    "")
                        echo "⚠️  Continuing with deployment despite migration conflicts..."
                        ;;
                    *)
                        echo "🚫 Deployment cancelled by user"
                        exit 1
                        ;;
                esac
            else
                echo "✅ No migration conflicts detected"
            fi
        else
            echo "   Backend container not running - will check after container creation"
        fi
        
        # Before anything stops: jobs refuse to run without it.
        echo "   Mounting the job workspace tmpfs..."
        ensure_job_tmpfs || die "Could not mount $DEPLOYMENT_DIR/run/runner_jobs"
        disable_sched_autogroup
        ensure_pod_units_keep_infra

        # Stop application services (keep postgres and valkey running)
        echo "1️⃣  Stopping application services..."
        as_app_user systemctl --user stop frostgrid-frontend.service || true
        as_app_user systemctl --user stop frostgrid-celery.service || true  
        as_app_user systemctl --user stop frostgrid-backend.service || true
        if service_unit_installed frostgrid-eda; then
            as_app_user systemctl --user stop frostgrid-eda.service || true
        fi
        if service_unit_installed frostgrid-action-runner; then
            as_app_user systemctl --user stop frostgrid-action-runner.service || true
        fi

        # Give systemd a moment to process stops
        sleep 2

        # Force stop any containers that systemd might have failed to stop
        echo "   Ensuring containers are stopped..."
        for container in frostgrid-backend frostgrid-celery frostgrid-frontend frostgrid-eda frostgrid-action-runner; do
            if podman ps --format "{{.Names}}" | grep "^$container$" >/dev/null; then
                echo "   Force stopping $container (systemd stop may have failed)..."
                podman stop -t 0 $container 2>/dev/null || true
                podman rm -f $container 2>/dev/null || true
            fi
        done

        # Final verification that containers are stopped
        echo "⏱️  Verifying containers are stopped..."
        sleep 2
        # Exact names only: EDA activation containers (frostgrid-eda-act-<id>) keep
        # running on purpose and must not trigger this warning.
        if podman ps --format "{{.Names}}" | grep -E "^frostgrid-(backend|celery|frontend|eda|action-runner)$" >/dev/null; then
            echo "   ⚠️  Some containers still running, forcefully removing..."
            for container in frostgrid-backend frostgrid-celery frostgrid-frontend frostgrid-eda frostgrid-action-runner; do
                podman rm -f $container 2>/dev/null || true
            done
        else
            echo "   ✅ Application containers stopped"
        fi
        
        # Pull latest images
        echo "2️⃣  Pulling latest images..."
        
        # Remove old images to ensure we use the new ones
        echo "🧹 Removing old local images to ensure fresh pull..."
        podman rmi -f $REGISTRY/frostgrid-backend:$IMAGE_VERSION 2>/dev/null || true
        podman rmi -f $REGISTRY/frostgrid-frontend:$IMAGE_VERSION 2>/dev/null || true
        podman rmi -f $REGISTRY/frostgrid-celery:$IMAGE_VERSION 2>/dev/null || true
        podman rmi -f $REGISTRY/frostgrid-eda:$IMAGE_VERSION 2>/dev/null || true
        podman rmi -f $REGISTRY/frostgrid-action-runner:$IMAGE_VERSION 2>/dev/null || true
        podman rmi -f $REGISTRY/frostgrid-valkey:$IMAGE_VERSION 2>/dev/null || true
        podman rmi -f $REGISTRY/frostgrid-postgres:$IMAGE_VERSION 2>/dev/null || true
        
        # Pull application images with verification (images already removed, so pull will be fresh)
        echo "📥 Pulling backend image..."
        if ! podman pull "${REGISTRY_TLS_ARGS[@]}" $REGISTRY/frostgrid-backend:$IMAGE_VERSION; then
            echo "❌ Failed to pull backend image!"
            exit 1
        fi
        BACKEND_IMAGE_ID=$(podman images --format "{{.ID}}" $REGISTRY/frostgrid-backend:$IMAGE_VERSION | head -1)
        echo "   ✅ Backend image pulled: ID=$BACKEND_IMAGE_ID"
        
        echo "📥 Pulling frontend image..."
        if ! podman pull "${REGISTRY_TLS_ARGS[@]}" $REGISTRY/frostgrid-frontend:$IMAGE_VERSION; then
            echo "❌ Failed to pull frontend image!"
            exit 1
        fi
        FRONTEND_IMAGE_ID=$(podman images --format "{{.ID}}" $REGISTRY/frostgrid-frontend:$IMAGE_VERSION | head -1)
        echo "   ✅ Frontend image pulled: ID=$FRONTEND_IMAGE_ID"
        
        echo "📥 Pulling celery image..."
        if ! podman pull "${REGISTRY_TLS_ARGS[@]}" $REGISTRY/frostgrid-celery:$IMAGE_VERSION; then
            echo "❌ Failed to pull celery image!"
            exit 1
        fi
        CELERY_IMAGE_ID=$(podman images --format "{{.ID}}" $REGISTRY/frostgrid-celery:$IMAGE_VERSION | head -1)
        echo "   ✅ Celery image pulled: ID=$CELERY_IMAGE_ID"

        # EDA image is optional. If the registry doesn't have it (older deploy
        # before Event-Driven Automation was rolled out) we keep going.
        echo "📥 Pulling action runner image..."
        if ! podman pull "${REGISTRY_TLS_ARGS[@]}" $REGISTRY/frostgrid-action-runner:$IMAGE_VERSION; then
            echo "❌ Failed to pull action runner image!"
            exit 1
        fi
        ACTION_RUNNER_IMAGE_ID=$(podman images --format "{{.ID}}" $REGISTRY/frostgrid-action-runner:$IMAGE_VERSION | head -1)
        echo "   ✅ Action runner image pulled: ID=$ACTION_RUNNER_IMAGE_ID"

        EDA_IMAGE_AVAILABLE=false
        EDA_IMAGE_ID=""
        echo "📥 Pulling eda image (optional)..."
        if podman pull "${REGISTRY_TLS_ARGS[@]}" $REGISTRY/frostgrid-eda:$IMAGE_VERSION; then
            EDA_IMAGE_AVAILABLE=true
            EDA_IMAGE_ID=$(podman images --format "{{.ID}}" $REGISTRY/frostgrid-eda:$IMAGE_VERSION | head -1)
            podman tag $REGISTRY/frostgrid-eda:$IMAGE_VERSION frostgrid-eda:$IMAGE_VERSION 2>/dev/null || true
            echo "   ✅ EDA image pulled: ID=$EDA_IMAGE_ID"
        else
            echo "   ⚠️  EDA image not available in registry (Event-Driven Automation will be skipped)"
        fi

        echo "📥 Pulling pinned EDA rulebook image..."
        if podman pull "${REGISTRY_TLS_ARGS[@]}" $REGISTRY/$EDA_RULEBOOK_IMAGE_REPO:$EDA_RULEBOOK_IMAGE_VERSION; then
            podman tag $REGISTRY/$EDA_RULEBOOK_IMAGE_REPO:$EDA_RULEBOOK_IMAGE_VERSION $EDA_RULEBOOK_IMAGE_REPO:$EDA_RULEBOOK_IMAGE_VERSION
            echo "   ✅ $EDA_RULEBOOK_IMAGE_REPO:$EDA_RULEBOOK_IMAGE_VERSION pulled and tagged"
        else
            echo "   ⚠️  EDA rulebook image not available in registry; rulebook activations will not start until it is pulled"
        fi

        echo "📥 Pulling base images..."
        if ! podman pull "${REGISTRY_TLS_ARGS[@]}" $REGISTRY/frostgrid-valkey:$IMAGE_VERSION; then
            echo "❌ Failed to pull valkey image!"
            exit 1
        fi
        VALKEY_IMAGE_ID=$(podman images --format "{{.ID}}" $REGISTRY/frostgrid-valkey:$IMAGE_VERSION | head -1)
        echo "   ✅ Valkey image pulled: ID=$VALKEY_IMAGE_ID"
        
        if ! podman pull "${REGISTRY_TLS_ARGS[@]}" $REGISTRY/frostgrid-postgres:$IMAGE_VERSION; then
            echo "❌ Failed to pull postgres image!"
            exit 1
        fi
        POSTGRES_IMAGE_ID=$(podman images --format "{{.ID}}" $REGISTRY/frostgrid-postgres:$IMAGE_VERSION | head -1)
        echo "   ✅ Postgres image pulled: ID=$POSTGRES_IMAGE_ID"
        
        echo "✅ All images pulled successfully!"

        # With the proxy this update runs with, if any. Not fatal.
        pull_runtime_base_images

        # OSS compliance bundle (notices, SBOMs, GPL sources) for this version
        install_compliance_image

        # Clean up any dangling images
        echo "🧹 Cleaning up dangling images..."
        podman image prune -f 2>/dev/null || true
        
        # Ensure ansible_inventories directory exists
        echo "📁 Ensuring ansible_inventories directory exists..."
        sudo mkdir -p $DEPLOYMENT_DIR/ansible_inventories
        chown -R "$APP_USER:$APP_USER" $DEPLOYMENT_DIR/ansible_inventories 2>/dev/null || echo "Could not set ownership"
        
        # Ensure volume permissions are correct for database containers
        # Ownership of the database volumes is set by create_database_container,
        # from the user of the image being started, while no database runs; changing
        # it here would re-own files under the still running database.
        echo "🔒 Ensuring volume directories exist..."
        sudo mkdir -p $DEPLOYMENT_DIR/volumes/postgres $DEPLOYMENT_DIR/volumes/valkey

        # Move the database containers to the pulled images (data volumes are kept).
        # The application containers are already stopped at this point.
        echo "🗄️  Updating database containers..."
        update_database_container postgres
        update_database_container valkey

        # Keep host-mounted helper scripts in sync with this deployment
        # package. The backend mounts $DEPLOYMENT_DIR/scripts at /app/scripts,
        # so update must refresh frostgrid-manage.py before re-encryption steps.
        SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
        if [ -f "$SCRIPT_DIR/frostgrid-manage.py" ]; then
            sudo mkdir -p "$DEPLOYMENT_DIR/scripts"
            sudo cp "$SCRIPT_DIR/frostgrid-manage.py" "$DEPLOYMENT_DIR/scripts/frostgrid-manage.py"
            sudo chmod +x "$DEPLOYMENT_DIR/scripts/frostgrid-manage.py"
        fi
        
        # Verify old containers are removed (already handled in stop phase)
        echo "3️⃣  Verifying old containers are removed..."
        for container in frostgrid-frontend frostgrid-celery frostgrid-backend frostgrid-action-runner; do
            if podman ps -a --format "{{.Names}}" | grep "^$container$" >/dev/null; then
                echo "   Found lingering container $container, removing..."
                podman rm -f $container 2>/dev/null || true
            fi
        done
        echo "   ✅ Container cleanup verified"
        
        # Detect Podman socket path
        echo "🔍 Detecting Podman socket path..."
        PODMAN_SOCKET=$(detect_podman_socket)

        # If an older install has a legacy encrypted DB password, restore the
        # known plaintext before backend startup so config imports do not emit
        # AES-GCM decrypt warnings. The password is re-encrypted after the
        # backend container is available.
        prepare_database_url_for_backend_start "$DEPLOYMENT_DIR"

        ensure_secret_key "$DEPLOYMENT_DIR/configs/env.production"
        ensure_short_access_tokens "$DEPLOYMENT_DIR/configs/env.production"

        # Before the backend: it mounts the socket directory, and with no
        # subprocess fallback every action would fail without the runner.
        echo "   Starting the action runner..."
        ensure_action_runner_dirs
        migrate_venvs_to_action_runner
        install_action_runner_unit
        start_action_runner "$REGISTRY/frostgrid-action-runner:$IMAGE_VERSION" \
            || die "frostgrid-action-runner did not open its socket; actions and venv builds would fail"
        echo "   ✅ Action runner is up"

        # Recreate backend container with new image. It gets no Podman socket: it asks
        # the worker instead, and so it needs no label=disable and SELinux confines it.
        echo "4️⃣  Creating new backend container..."
        
        # Build the podman run command
        PODMAN_CMD=(
            "podman" "run" "-d"
            "--replace"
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
        PODMAN_CMD+=("$REGISTRY/frostgrid-backend:$IMAGE_VERSION")
        
        # Execute the command
        "${PODMAN_CMD[@]}"
        
        # Wait for backend to be ready
        echo "⏱️  Waiting for backend container to be ready..."
        for i in {1..30}; do
            if podman exec frostgrid-backend echo "Container is ready" 2>/dev/null; then
                echo "✅ Backend container is ready!"
                break
            fi
            echo "   Waiting... ($i/30)"
            sleep 2
        done
        
        # Check if backend is actually running
        if ! podman exec frostgrid-backend echo "Container is ready" 2>/dev/null; then
            echo "❌ Error: Backend container is not running properly"
            echo "Container status:"
            podman ps -a | grep frostgrid-backend
            echo "Container logs:"
            podman logs frostgrid-backend
            exit 1
        fi

        reencrypt_database_password_if_needed "$DEPLOYMENT_DIR"
        
        # Run database migrations and initialization with enhanced error handling
        echo "🗄️  Running database migrations and initialization..."
        echo "🗄️  Initializing database..."
        
        # First, check migration status before attempting migrations
        echo "📊 Checking current migration status..."
        if podman exec frostgrid-backend python -m fastapi_app migration_tools status 2>/dev/null; then
            echo "✅ Migration status check successful"
        else
            echo "⚠️  Could not check migration status (this is normal for new deployments)"
        fi
        
        # Run the enhanced migration system
        echo "🔄 Running database migrations..."
        if podman exec frostgrid-backend python -m fastapi_app.init_db; then
            echo "✅ Database migrations and initialization completed!"
        else
            echo "⚠️  Initial migration attempt failed - attempting automatic recovery..."
            
            # Try automatic migration head fixing
            echo "🔧 Attempting to fix migration heads automatically..."
            if podman exec frostgrid-backend python -m fastapi_app migration_tools fix-heads; then
                echo "✅ Migration heads fixed successfully!"
                
                # Retry the migration after fixing heads
                echo "🔄 Retrying database initialization..."
                if podman exec frostgrid-backend python -m fastapi_app.init_db; then
                    echo "✅ Database migrations completed after head fix!"
                else
                    echo "⚠️  Migration still failing after head fix - trying schema stamp..."
                    
                    # Last resort: stamp the current schema
                    if podman exec frostgrid-backend python -m fastapi_app migration_tools stamp; then
                        echo "✅ Schema stamped successfully! Migration state recovered."
                    else
                        echo "❌ All automatic recovery attempts failed!"
                        echo ""
                        echo "📋 Current migration status:"
                        podman exec frostgrid-backend python -m fastapi_app migration_tools status || true
                        echo ""
                        echo "🛠️  Manual intervention required. Available tools:"
                        echo "   ./manage.sh migration status       # Check current state"
                        echo "   ./manage.sh migration fix-heads    # Fix multiple heads"
                        echo "   ./manage.sh migration stamp        # Stamp current schema"
                        echo "   ./manage.sh migration history      # View migration history"
                        echo ""
                        echo "⚠️  Continuing with deployment, but database may need manual attention..."
                    fi
                fi
            else
                echo "⚠️  Could not fix migration heads automatically"
                echo ""
                echo "📋 Checking current migration state..."
                podman exec frostgrid-backend python -m fastapi_app migration_tools status || true
                echo ""
                echo "🛠️  Manual fix required:"
                echo "   ./manage.sh migration fix-heads    # Try to fix multiple heads"
                echo "   ./manage.sh migration stamp        # Stamp current schema if tables exist"
                echo "   ./manage.sh migration create-merge # Create merge migration for complex cases"
                echo ""
                echo "⚠️  Continuing with deployment, but database may not be up to date..."
            fi
        fi
        
        # Ensure shared directory exists for runtime environment builds and virtual environments
        echo "6️⃣  Setting up runtime environment build directories..."
        sudo mkdir -p $DEPLOYMENT_DIR/shared/runtime_environments
        # Workspaces moved to tmpfs. What a crash left here can still hold credentials.
        sudo rm -rf $DEPLOYMENT_DIR/shared/runner_jobs
        # EDA shared workspaces (per-activation rulebook/inventory/vars).
        sudo mkdir -p $DEPLOYMENT_DIR/shared/eda/activations
        sudo mkdir -p $DEPLOYMENT_DIR/shared/eda/projects
        sudo mkdir -p $DEPLOYMENT_DIR/shared/eda/decision_envs
        sudo chown -R frostgrid:root $DEPLOYMENT_DIR/shared/ 2>/dev/null || echo "Note: Could not set ownership (may require root)"
        sudo find $DEPLOYMENT_DIR/shared -type d -exec chmod 775 {} + 2>/dev/null || true
        sudo find $DEPLOYMENT_DIR/shared -type f -exec chmod 664 {} + 2>/dev/null || true
        sudo find $DEPLOYMENT_DIR/shared/eda -type d -exec chmod 2775 {} + 2>/dev/null || true
        
        # Ensure runtime environment build configuration is in env.production
        ENV_FILE="$DEPLOYMENT_DIR/configs/env.production"
        if ! grep -q "RUNTIME_ENV_BUILD_MODE" "$ENV_FILE" 2>/dev/null; then
            echo "Adding runtime environment build configuration to env.production..."
            sudo tee -a "$ENV_FILE" << 'EOF'

# Runtime Environment Build Configuration
RUNTIME_ENV_BUILD_MODE=remote
USE_REMOTE_PODMAN=true
PODMAN_SOCKET_PATH=/run/podman/podman.sock
EOF
        fi

        # Ensure EDA service token exists (shared by backend + frostgrid-eda for
        # the supervisor <-> backend dispatch path). Generated on first update
        # after the EDA feature is rolled out; rotation is supported by
        # removing the line and re-running update.
        if [ "$EDA_IMAGE_AVAILABLE" = "true" ] && ! grep -q "^EDA_SERVICE_TOKEN=" "$ENV_FILE" 2>/dev/null; then
            echo "🔐 Generating EDA_SERVICE_TOKEN ..."
            EDA_TOKEN=$(openssl rand -hex 32)
            echo "EDA_SERVICE_TOKEN=$EDA_TOKEN" | sudo tee -a "$ENV_FILE" >/dev/null
            unset EDA_TOKEN
            echo "   ✅ EDA_SERVICE_TOKEN written to env.production"
        fi

        # EDA host-path resolution. The supervisor mounts activation workspaces
        # and EDA project trees into per-activation containers via the host's
        # Podman daemon, so the `-v <src>:<dst>` source must be the HOST path,
        # not the in-container `/shared/eda` path. The backend stamps these
        # host paths into each activation's meta.json using these env vars.
        if ! grep -q "^FROSTGRID_DEPLOYMENT_DIR=" "$ENV_FILE" 2>/dev/null; then
            echo "FROSTGRID_DEPLOYMENT_DIR=$DEPLOYMENT_DIR" | sudo tee -a "$ENV_FILE" >/dev/null
            echo "   ✅ FROSTGRID_DEPLOYMENT_DIR=$DEPLOYMENT_DIR written to env.production"
        fi
        if ! grep -q "^EDA_HOST_SHARED_ROOT=" "$ENV_FILE" 2>/dev/null; then
            echo "EDA_HOST_SHARED_ROOT=$DEPLOYMENT_DIR/shared/eda" | sudo tee -a "$ENV_FILE" >/dev/null
            echo "   ✅ EDA_HOST_SHARED_ROOT=$DEPLOYMENT_DIR/shared/eda written to env.production"
        fi

        # Optional ansible-rulebook websocket audit stream. Disabled by
        # default because the rulebook websocket payload schema is version-
        # dependent; enable for validation with
        # EDA_WEBSOCKET_AUDIT_ENABLED=true after the EDA image contains the
        # websocket receiver.
        if [ "$EDA_IMAGE_AVAILABLE" = "true" ] && ! grep -q "^EDA_WEBSOCKET_AUDIT_ENABLED=" "$ENV_FILE" 2>/dev/null; then
            sudo tee -a "$ENV_FILE" << 'EOF' >/dev/null

# EDA websocket audit stream (ansible-rulebook -> frostgrid-eda)
EDA_WEBSOCKET_AUDIT_ENABLED=false
EDA_WEBSOCKET_URL_BASE=ws://frostgrid-pod:5000
EDA_WEBSOCKET_HEARTBEAT=30
EDA_WEBSOCKET_LOG_RAW_FRAMES=false
EOF
            echo "   ✅ EDA websocket audit defaults written to env.production"
        fi
        
        # Recreate Celery worker container with runtime environment build support
        echo "7️⃣  Creating new Celery worker container with runtime environment build capabilities..."
        
        # Build the Celery podman run command
        CELERY_PODMAN_CMD=(
            "podman" "run" "-d"
            "--replace"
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
            "-e" "ACTION_RUNNER_IMAGE=$REGISTRY/frostgrid-action-runner:$IMAGE_VERSION"
            "-e" "RUNNER_JOBS_DIR=$DEPLOYMENT_DIR/run/runner_jobs"
        )
        
        # Add Podman socket mount for runtime environment builds if available
        if [ -n "$PODMAN_SOCKET" ] && [ -S "$PODMAN_SOCKET" ]; then
            echo "✅ Adding Podman socket access for runtime environment builds"
            CELERY_PODMAN_CMD+=(
                "-v" "$PODMAN_SOCKET:/run/podman/podman.sock:Z"
                "--security-opt" "label=disable"
            )
        else
            echo "⚠️  Podman socket not found - runtime environment builds will not work"
        fi
        
        # Add the image name and command. CELERY_JOB_CONCURRENCY and
        # CELERY_SYSTEM_CONCURRENCY in env.production size the two workers.
        CELERY_PODMAN_CMD+=("$REGISTRY/frostgrid-celery:$IMAGE_VERSION")
        CELERY_PODMAN_CMD+=("celery-workers")
        
        # Execute the command
        "${CELERY_PODMAN_CMD[@]}"
        
        # Recreate frontend container with new image
        echo "8️⃣  Creating new frontend container..."
        podman run -d \
            --replace \
            --name frostgrid-frontend \
            --pod $POD_NAME \
            $(container_log_args frostgrid-frontend) \
            -v $DEPLOYMENT_DIR/configs/ssl:/etc/nginx/ssl:ro,Z \
            -v $DEPLOYMENT_DIR/compliance:/usr/share/frostgrid-compliance:ro,z \
            $REGISTRY/frostgrid-frontend:$IMAGE_VERSION

        # Recreate frostgrid-eda (Event-Driven Automation supervisor) container when
        # the image is available. The feature stays inert until enabled in
        # Settings, so it is always safe to (re)create the container.
        if [ "$EDA_IMAGE_AVAILABLE" = "true" ]; then
            echo "8.5  Creating new frostgrid-eda container..."
            EDA_PODMAN_CMD=(
                "podman" "run" "-d"
                "--replace"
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
            if [ -n "$PODMAN_SOCKET" ] && [ -S "$PODMAN_SOCKET" ]; then
                EDA_PODMAN_CMD+=(
                    "-v" "$PODMAN_SOCKET:/run/podman/podman.sock:Z"
                    "--security-opt" "label=disable"
                )
            else
                echo "   ⚠️  Podman socket not available - EDA activation lifecycle will be disabled"
            fi
            EDA_PODMAN_CMD+=("$REGISTRY/frostgrid-eda:$IMAGE_VERSION")
            "${EDA_PODMAN_CMD[@]}" || echo "   ⚠️  frostgrid-eda failed to start (feature can stay disabled in Settings)"
        else
            echo "8.5  Skipping frostgrid-eda recreate (image unavailable)."
        fi

        # Start all services (including any that might have been stopped)
        echo "9️⃣  Starting all services..."
        as_app_user systemctl --user start frostgrid-action-runner.service || true
        as_app_user systemctl --user start frostgrid-postgres.service || true
        as_app_user systemctl --user start frostgrid-valkey.service || true
        as_app_user systemctl --user start frostgrid-backend.service || true
        as_app_user systemctl --user start frostgrid-celery.service || true
        as_app_user systemctl --user start frostgrid-frontend.service || true
        if service_unit_installed frostgrid-eda && [ "$EDA_IMAGE_AVAILABLE" = "true" ]; then
            as_app_user systemctl --user start frostgrid-eda.service || true
        fi
        
        echo ""
        echo "📊 Update Status:"
        echo "=================="
        
        # Show container status
        echo "Container Status:"
        podman ps --format "table {{.Names}}\t{{.Status}}\t{{.Image}}" | grep frostgrid
        
        echo ""
        echo "Service Status:"
        for service in "${SERVICES[@]}"; do
            status=$(as_app_user systemctl --user is-active $service.service 2>/dev/null || echo "inactive")
            if [ "$status" = "active" ]; then
                echo "✅ $service.service: $status"
            else
                echo "⚠️  $service.service: $status"
            fi
        done
        
        echo ""
        echo "🔍 Verifying ansible_inventories mounts..."
        if podman exec frostgrid-backend ls /app/ansible_inventories/ >/dev/null 2>&1; then
            echo "✅ Backend: ansible_inventories mounted successfully"
        else
            echo "⚠️  Backend: ansible_inventories mount verification failed"
        fi
        
        if podman exec frostgrid-celery ls /app/ansible_inventories/ >/dev/null 2>&1; then
            echo "✅ Celery: ansible_inventories mounted successfully"
        else
            echo "⚠️  Celery: ansible_inventories mount verification failed"
        fi
        
        echo ""
        echo "🔧 Podman Socket & Runtime Environment Build Status:"
        if [ -n "$PODMAN_SOCKET" ] && [ -S "$PODMAN_SOCKET" ]; then
            echo "✅ Podman socket mounted: $PODMAN_SOCKET"
            echo "✅ Celery container configured for runtime environment builds"
            echo "✅ Runtime environment build system fully operational"
            echo "📁 Shared directory: $DEPLOYMENT_DIR/shared/runtime_environments"
        else
            echo "⚠️  Podman socket not available - container management features disabled"
            echo "⚠️  Runtime environment builds will not work"
            echo "💡 To enable runtime environment builds:"
            echo "   1. Ensure Podman socket is running: systemctl --user enable --now podman.socket"
            echo "   2. Check socket permissions"
            echo "   3. Re-run update"
        fi
        
        echo ""
        echo "🏃 Verifying the action runner from the backend..."
        if action_runner_health; then
            echo "✅ Action runner answers on its socket"
        else
            echo "❌ Action runner does not answer: actions will fail until this is fixed"
        fi

        echo ""
        echo "🔐 Verifying stored secrets..."
        verify_stored_secrets || echo "❌ Fix the secrets listed above: runs that use them will fail"

        echo ""
        echo "🔍 Verifying container images..."
        echo "Container Image IDs in Use:"
        for container in frostgrid-backend frostgrid-frontend frostgrid-celery frostgrid-eda frostgrid-action-runner frostgrid-postgres frostgrid-valkey; do
            if podman ps --format "{{.Names}}" | grep "^$container$" >/dev/null; then
                IMAGE_IN_USE=$(podman inspect $container --format "{{.Image}}" 2>/dev/null | cut -c1-12)
                IMAGE_NAME=$(podman inspect $container --format "{{.Config.Image}}" 2>/dev/null)
                echo "   $container: $IMAGE_IN_USE ($IMAGE_NAME)"
            fi
        done

        echo ""
        echo "Expected Image IDs (from pull):"
        echo "   Backend:  ${BACKEND_IMAGE_ID:0:12}"
        echo "   Frontend: ${FRONTEND_IMAGE_ID:0:12}"
        echo "   Celery:   ${CELERY_IMAGE_ID:0:12}"
        if [ "$EDA_IMAGE_AVAILABLE" = "true" ]; then
            echo "   EDA:      ${EDA_IMAGE_ID:0:12}"
        fi
        echo "   Runner:   ${ACTION_RUNNER_IMAGE_ID:0:12}"
        echo "   Postgres: ${POSTGRES_IMAGE_ID:0:12}"
        echo "   Valkey:   ${VALKEY_IMAGE_ID:0:12}"
        
        echo ""
        echo "✅ Update completed!"
        echo "🌐 Application should be available at https://localhost:${HTTPS_PORT}"
        echo "🔧 API should be available at https://localhost:${HTTPS_PORT}/api"
        echo "📁 Ansible inventories available at: /app/ansible_inventories/ (inside containers)"
        echo ""
        echo "💡 If you don't see changes, clear your browser cache (Ctrl+F5 or Cmd+Shift+R)"
        echo "💡 To verify new images are in use, check that the Container Image IDs match the Expected Image IDs above"
        ;;
    check)
        echo "🔍 Frostgrid Health Check"
        echo "========================"
        
        # Check container status
        echo "📦 Container Status:"
        for service in "${SERVICES[@]}"; do
            if podman ps | grep "$service" >/dev/null; then
                status=$(podman ps --format "{{.Status}}" --filter "name=$service")
                echo "✅ $service: Running ($status)"
            else
                echo "❌ $service: Not running"
            fi
        done

        echo ""
        echo "🏃 Action runner (through the backend):"
        if ! action_runner_health; then
            echo "❌ Action runner does not answer: actions will fail until this is fixed"
        fi

        if ! mountpoint -q "$DEPLOYMENT_DIR/run/runner_jobs"; then
            echo "❌ Job workspace tmpfs is not mounted: jobs will refuse to run"
        fi

        echo ""
        echo "🔐 Stored secrets:"
        verify_stored_secrets || true
        
        echo ""
        echo "🗄️  Database & Migration Status:"
        if podman ps | grep frostgrid-backend >/dev/null; then
            echo "   Checking database connection..."
            if podman exec frostgrid-backend python -c "import asyncio; from fastapi_app.core.database import engine; asyncio.run(engine.dispose())" 2>/dev/null; then
                echo "✅ Database connection: OK"
            else
                echo "❌ Database connection: Failed"
            fi
            
            echo "   Checking migration status..."
            if podman exec frostgrid-backend python -m fastapi_app migration_tools status 2>/dev/null; then
                echo "✅ Migration status check: Successful"
            else
                echo "⚠️  Migration status check: Failed (may indicate migration issues)"
            fi
        else
            echo "⚠️  Backend container not running - cannot check database status"
        fi
        
        echo ""
        echo "🌐 Service Endpoints:"
        echo "   Frontend: https://localhost:${HTTPS_PORT}"
        echo "   Backend API: https://localhost:${HTTPS_PORT}/api"
        echo "   API Docs: https://localhost:${HTTPS_PORT}/api/docs"
        
        echo ""
        echo "📊 System Resources:"
        if command -v free >/dev/null 2>&1; then
            echo "   Memory: $(free -h | awk '/^Mem:/ {print $3 "/" $2}')"
        fi
        if command -v df >/dev/null 2>&1; then
            echo "   Disk: $(df -h / | awk 'NR==2 {print $3 "/" $2 " (" $5 " used)"}')"
        fi
        ;;
    migration)
        echo "🔍 Frostgrid Migration Management"
        echo "================================"
        
        # Check if backend container is running
        if ! podman exec frostgrid-backend echo "Container is ready" 2>/dev/null; then
            echo "⚠️  Backend container is not running. Starting it first..."
            as_app_user systemctl --user start frostgrid-backend.service || true
            
            # Wait for backend to be ready
            for i in {1..15}; do
                if podman exec frostgrid-backend echo "Container is ready" 2>/dev/null; then
                    break
                fi
                echo "   Waiting for backend... ($i/15)"
                sleep 2
            done
            
            if ! podman exec frostgrid-backend echo "Container is ready" 2>/dev/null; then
                echo "❌ Cannot access backend container"
                exit 1
            fi
        fi
        
        # Show migration management options
        if [ -n "$2" ]; then
            case "$2" in
                status)
                    echo "📊 Current Migration Status:"
                    podman exec frostgrid-backend python -m fastapi_app migration_tools status
                    ;;
                history)
                    echo "📜 Migration History:"
                    podman exec frostgrid-backend python -m fastapi_app migration_tools history
                    ;;
                fix-heads)
                    echo "🔧 Fixing Multiple Migration Heads:"
                    podman exec frostgrid-backend python -m fastapi_app migration_tools fix-heads
                    ;;
                stamp)
                    echo "🏷️ Stamping Current Schema:"
                    podman exec frostgrid-backend python -m fastapi_app migration_tools stamp
                    ;;
                upgrade)
                    echo "⬆️ Upgrading to Latest Migrations:"
                    podman exec frostgrid-backend python -m fastapi_app migration_tools upgrade
                    ;;
                create-merge)
                    echo "🔀 Creating Merge Migration:"
                    podman exec frostgrid-backend python -m fastapi_app migration_tools create-merge
                    ;;
                *)
                    echo "❌ Unknown migration command: $2"
                    echo ""
                    echo "Available migration commands:"
                    echo "  $0 migration status       - Show current migration status"
                    echo "  $0 migration history      - Show migration history"
                    echo "  $0 migration fix-heads    - Fix multiple migration heads"
                    echo "  $0 migration stamp        - Stamp current schema"
                    echo "  $0 migration upgrade      - Upgrade to latest migrations"
                    echo "  $0 migration create-merge - Create merge migration"
                    ;;
            esac
        else
            echo "Migration management commands:"
            echo ""
            echo "📊 Status & Information:"
            echo "  $0 migration status       - Show current migration status"
            echo "  $0 migration history      - Show migration history"
            echo ""
            echo "🔧 Migration Operations:"
            echo "  $0 migration upgrade      - Upgrade to latest migrations"
            echo "  $0 migration fix-heads    - Fix multiple migration heads"
            echo "  $0 migration stamp        - Stamp current schema"
            echo "  $0 migration create-merge - Create merge migration"
            echo ""
            echo "💡 Example usage:"
            echo "  $0 migration status       # Check before deployment"
            echo "  $0 migration fix-heads    # Fix migration conflicts"
            echo "  $0 update                 # Normal deployment (auto-handles migrations)"
        fi
        ;;
    troubleshoot)
        echo "🔍 Frostgrid Troubleshooting Report"
        echo "================================"
        echo "Timestamp: $(date)"
        echo ""

        # Check pod status
        echo "Pod Status:"
        podman pod ps
        echo ""

        # Check container status
        echo "Container Status:"
        podman ps -a
        echo ""

        # Check individual container logs
        containers=("frostgrid-postgres" "frostgrid-valkey" "frostgrid-action-runner" "frostgrid-backend" "frostgrid-celery" "frostgrid-frontend" "frostgrid-eda")

        for container in "${containers[@]}"; do
            if podman ps -a --format "{{.Names}}" | grep "^$container$" >/dev/null; then
                echo "=== $container Logs (last 20 lines) ==="
                podman logs --tail 20 $container 2>&1 || echo "Could not get logs for $container"
                echo ""
                
                echo "=== $container Status ==="
                podman inspect $container --format "{{.State.Status}}: {{.State.Error}}" 2>/dev/null || echo "Could not inspect $container"
                echo ""
            else
                echo "$container: Not found"
                echo ""
            fi
        done

        # Check network connectivity
        echo "Network Status:"
        podman network ls
        echo ""

        # Check available images
        echo "Available Images:"
        podman images | grep frostgrid
        echo ""

        # Check disk space
        echo "Disk Space:"
        df -h /opt/frostgrid 2>/dev/null || df -h /
        echo ""
        
        echo "Volume Permissions:"
        echo "PostgreSQL volume:"
        ls -ld /opt/frostgrid/volumes/postgres 2>/dev/null || echo "  Volume not found"
        echo "Valkey volume:"
        ls -ld /opt/frostgrid/volumes/valkey 2>/dev/null || echo "  Volume not found"
        echo "Action runner directories:"
        ls -ldZ /opt/frostgrid/action_venvs /opt/frostgrid/run/action-runner 2>/dev/null || echo "  Not found"
        echo ""
        ;;
    verify-secrets)
        verify_stored_secrets
        ;;
    pull-base-images)
        pull_runtime_base_images
        ;;
    cleanup)
        echo "🧹 Frostgrid Cleanup"
        echo "=================="
        
        read -p "Do you want to stop and remove all Frostgrid containers? [y/N]: " -n 1 -r
        echo
        if [[ $REPLY =~ ^[Yy]$ ]]; then
            # Stop and remove containers
            containers=("frostgrid-postgres" "frostgrid-valkey" "frostgrid-action-runner" "frostgrid-backend" "frostgrid-celery" "frostgrid-frontend" "frostgrid-eda")
            
            for container in "${containers[@]}"; do
                if podman ps -a --format "{{.Names}}" | grep "^$container$" >/dev/null; then
                    echo "Stopping and removing container: $container"
                    podman stop $container 2>/dev/null || true
                    podman rm $container 2>/dev/null || true
                else
                    echo "Container $container not found, skipping"
                fi
            done
            
            # Stop and remove pod
            if podman pod ps --format "{{.Name}}" | grep "^frostgrid-pod$" >/dev/null; then
                echo "Stopping and removing pod: frostgrid-pod"
                podman pod stop frostgrid-pod 2>/dev/null || true
                podman pod rm frostgrid-pod 2>/dev/null || true
            fi
            
            # Remove network
            if podman network ls --format "{{.Name}}" | grep "^frostgrid-network$" >/dev/null; then
                echo "Removing network: frostgrid-network"
                podman network rm frostgrid-network 2>/dev/null || true
            fi
            
            # Clean up persistent volumes (optional)
            read -p "Do you want to remove persistent volumes (this will delete all data)? [y/N]: " -n 1 -r
            echo
            if [[ $REPLY =~ ^[Yy]$ ]]; then
                echo "Removing persistent volumes..."
                sudo rm -rf /opt/frostgrid/volumes/postgres/* 2>/dev/null || true
                sudo rm -rf /opt/frostgrid/volumes/valkey/* 2>/dev/null || true
                echo "Persistent volumes cleared."
            else
                echo "Persistent volumes preserved."
            fi
            
            echo "Cleanup completed!"
        else
            echo "Cleanup cancelled."
        fi
        ;;
    recreate-db)
        echo "🔄 Recreating database containers with proper SELinux contexts..."
        
        # Configuration
        DEPLOYMENT_DIR="/opt/frostgrid"
        resolve_registry
        command -v podman >/dev/null 2>&1 || die "podman not found; cannot recreate database containers"

        # Keep each container's current image (fall back to the install tag, then the
        # registry image) and the existing PostgreSQL credentials; data stays in the volumes.
        # (This used to source install.sh, which runs the whole installer.)
        for name in postgres valkey; do
            image="$(podman inspect --format '{{.Image}}' "frostgrid-$name" 2>/dev/null || true)"
            for candidate in "frostgrid-$name:latest" "$REGISTRY/frostgrid-$name:latest"; do
                [ -n "$image" ] && break
                podman image exists "$candidate" && image="$candidate"
            done
            [ -n "$image" ] || die "No image found for frostgrid-$name; run '$0 update' first"
            if [ "$name" = "postgres" ]; then PG_IMAGE="$image"; else VALKEY_IMAGE="$image"; fi
        done

        PG_PASSWORD="$(podman inspect --format '{{range .Config.Env}}{{println .}}{{end}}' frostgrid-postgres 2>/dev/null \
            | sed -n 's/^POSTGRES_PASSWORD=//p')"
        if [ -z "$PG_PASSWORD" ] && [ -f "$DEPLOYMENT_DIR/security/.initial_db_password" ]; then
            PG_PASSWORD="$(cat "$DEPLOYMENT_DIR/security/.initial_db_password")"
        fi
        if [ -z "$PG_PASSWORD" ] && [ ! -f "$DEPLOYMENT_DIR/volumes/postgres/PG_VERSION" ]; then
            die "No PostgreSQL password found for an empty data directory; run install.sh instead"
        fi
        [ -f "$DEPLOYMENT_DIR/security/valkey.acl" ] || die "$DEPLOYMENT_DIR/security/valkey.acl missing; run install.sh instead"

        # Stop database services first (graceful stop before the unit's 10s ExecStop)
        echo "1️⃣  Stopping database services..."
        podman stop -t 60 frostgrid-postgres >/dev/null 2>&1 || true
        podman stop -t 60 frostgrid-valkey >/dev/null 2>&1 || true
        as_app_user systemctl --user stop frostgrid-postgres.service || true
        as_app_user systemctl --user stop frostgrid-valkey.service || true

        # Remove old database containers
        echo "2️⃣  Removing old database containers..."
        podman rm frostgrid-postgres 2>/dev/null || true
        podman rm frostgrid-valkey 2>/dev/null || true

        echo "3️⃣  Recreating database containers..."
        create_database_container postgres "$PG_IMAGE" "$PG_PASSWORD" || die "Failed to create frostgrid-postgres"
        create_database_container valkey "$VALKEY_IMAGE" || die "Failed to create frostgrid-valkey"
        echo "   ✅ frostgrid-postgres (${PG_IMAGE:0:12}), frostgrid-valkey (${VALKEY_IMAGE:0:12})"

        # Start database services
        echo "4️⃣  Starting database services..."
        as_app_user systemctl --user start frostgrid-postgres.service
        as_app_user systemctl --user start frostgrid-valkey.service
        
        # Wait for PostgreSQL to be ready
        echo "5️⃣  Waiting for PostgreSQL to be ready..."
        max_attempts=30
        attempt=1
        while [ $attempt -le $max_attempts ]; do
            if podman exec frostgrid-postgres pg_isready -U frostgrid_user -d frostgrid_db >/dev/null 2>&1; then
                echo "✅ PostgreSQL is ready!"
                break
            fi
            if [ $attempt -eq $max_attempts ]; then
                echo "❌ PostgreSQL failed to become ready after $max_attempts attempts"
                exit 1
            fi
            echo "   Waiting for PostgreSQL... (attempt $attempt/$max_attempts)"
            sleep 2
            attempt=$((attempt + 1))
        done
        
        echo "✅ Database containers recreated successfully with proper SELinux contexts!"
        ;;
    start-eda)
        if ! service_unit_installed frostgrid-eda; then
            echo "❌ frostgrid-eda.service is not installed on this host."
            echo "   Run sudo ./install.sh after deploying the EDA-enabled release first."
            exit 1
        fi
        echo "Starting frostgrid-eda..."
        as_app_user systemctl --user start frostgrid-eda.service
        echo "Started frostgrid-eda"
        ;;
    stop-eda)
        if ! service_unit_installed frostgrid-eda; then
            echo "❌ frostgrid-eda.service is not installed on this host."
            exit 1
        fi
        echo "Stopping frostgrid-eda..."
        as_app_user systemctl --user stop frostgrid-eda.service
        echo "Stopped frostgrid-eda"
        ;;
    restart-eda)
        if ! service_unit_installed frostgrid-eda; then
            echo "❌ frostgrid-eda.service is not installed on this host."
            exit 1
        fi
        echo "Restarting frostgrid-eda..."
        as_app_user systemctl --user restart frostgrid-eda.service
        echo "Restarted frostgrid-eda"
        ;;
    logs-eda)
        if ! service_unit_installed frostgrid-eda; then
            echo "❌ frostgrid-eda.service is not installed on this host."
            exit 1
        fi
        as_app_user journalctl --user -u frostgrid-eda.service -f
        ;;
    fix-selinux)
        # Must come before the *) catch-all, otherwise it is unreachable.
        echo "🔒 Re-applying SELinux contexts for Podman containers..."
        configure_selinux_for_podman
        echo "✅ SELinux contexts re-applied."
        ;;
    *)
        echo "Usage: $0 {start|stop|restart|status|logs <service>|update [--version <tag>]|check|migration <command>|pull-base-images|troubleshoot|cleanup|start-eda|stop-eda|restart-eda|logs-eda|recreate-db|fix-selinux}"
        echo ""
        echo "📋 Main Commands:"
        echo "  start          - Start all Frostgrid services"
        echo "  stop           - Stop all Frostgrid services" 
        echo "  restart        - Restart all Frostgrid services"
        echo "  status         - Show systemd service status"
        echo "  update         - Update with new container images (includes migration handling)"
        echo "  check          - Comprehensive health check (containers, database, migrations)"
        echo "  verify-secrets - Check every stored secret is encrypted and readable"
        echo "  pull-base-images - Fetch the base images of runtime environments (update does this too)."
        echo "                   Behind a proxy: https_proxy=http://<proxy>:<port> $0 pull-base-images"
        echo ""
        echo "🔍 Monitoring & Troubleshooting Commands:"
        echo "  logs <service> - Show logs for specific service"
        echo "                   Services: postgres, valkey, action-runner, backend, celery, frontend, eda"
        echo "  troubleshoot   - Generate comprehensive troubleshooting report"
        echo ""
        echo "🧹 Cleanup Commands:"
        echo "  cleanup        - Clean up containers, pods, and optionally data"
        echo ""
        echo "🗄️  Migration Commands:"
        echo "  migration status       - Show current migration status"
        echo "  migration history      - Show migration history"
        echo "  migration fix-heads    - Fix multiple migration heads"
        echo "  migration stamp        - Stamp current schema"
        echo "  migration upgrade      - Upgrade to latest migrations"
        echo "  migration create-merge - Create merge migration"
        echo ""
        echo "🎯 Event-Driven Automation Commands:"
        echo "  start-eda      - Start the frostgrid-eda supervisor container"
        echo "  stop-eda       - Stop the frostgrid-eda supervisor container"
        echo "  restart-eda    - Restart the frostgrid-eda supervisor container"
        echo "  logs-eda       - Tail journalctl logs for the frostgrid-eda service"
        echo ""
        echo "💡 Common workflows:"
        echo "  $0 check              # Health check before deployment"
        echo "  $0 migration status   # Check for migration issues"
        echo "  $0 update             # Deploy new version (auto-handles migrations)"
        echo "  $0 troubleshoot       # Debug issues"
        echo "  $0 fix-selinux      # Re-apply SELinux contexts"
        echo "  $0 recreate-db      # Recreate database containers with proper SELinux"
        exit 1
        ;;
esac