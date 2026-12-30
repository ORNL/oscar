#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

script_path=${BASH_SOURCE[0]}
storage_original_args=("$@")
storage_test_mode=false
if [[ ${BASH_SOURCE[0]} != "$0" && ${OSCAR_STORAGE_TEST_MODE:-} == 1 ]]; then
    storage_test_mode=true
fi
case $script_path in */*) script_parent=${script_path%/*} ;; *) script_parent=. ;; esac
script_dir=$(CDPATH= cd -- "$script_parent" && pwd -P)
script_path="$script_dir/${script_path##*/}"
storage_command=${1:-help}
if (($#)); then shift; fi

fail() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
[[ -f $script_path && ! -L $script_path ]] ||
    fail "OSCAR storage launcher must be a regular, non-symlink file: $script_path"
require_supported_storage_host() {
    [[ $(uname -s) != Darwin ]] ||
        fail 'OSCAR 4.0 storage administration is not supported on macOS Docker Desktop; use Ubuntu 24.04/26.04 LTS or Windows.'
}
heading() { printf '\n== %s ==\n' "$*"; }
compose_up_has_explicit_services() {
    shift || return 1
    while (($# > 0)); do
        case "$1" in
            --) shift; (($# > 0)) && return 0 || return 1 ;;
            --pull|--wait-timeout|--timeout|-t|--scale|--exit-code-from|--attach|--no-attach)
                shift 2 || return 1
                ;;
            -*)
                shift
                ;;
            *)
                return 0
                ;;
        esac
    done
    return 1
}

compose() {
    local tunnel_rp_id="" archive_cfg storage_root tunnel_env
    local tunnel_enabled=false tunnel_domain="" tunnel_service="" tunnel_login_url="" tunnel_auth_key_file="" tunnel_state_dir=""
    local compose_files=(--file "$script_dir/compose.yaml")
    local compose_args=("$@")
    local extra_env=()
    archive_cfg=$(env_value OSCAR_ARCHIVE_DIR '')
    if [[ -n $archive_cfg && $archive_cfg == /* ]]; then
        storage_root=$(dirname "$archive_cfg")
    else
        storage_root="$(CDPATH= cd -- "$script_dir/.." && pwd -P)/oscar-storage"
    fi
    tunnel_env="$storage_root/remote-access/tunnel.env"
    if [[ -f $tunnel_env ]] && awk -F= '$1 == "TUNNEL_ENABLED" { v=substr($0, index($0, "=") + 1); gsub(/\r/, "", v); if (v == "true") found=1 } END { exit !found }' "$tunnel_env"; then
        tunnel_enabled=true
        tunnel_domain=$(awk -F= '$1 == "TUNNEL_DOMAIN" { print substr($0, index($0, "=") + 1); exit }' "$tunnel_env" | tr -d '\r')
        tunnel_service=$(awk -F= '$1 == "TUNNEL_SERVICE" { print substr($0, index($0, "=") + 1); exit }' "$tunnel_env" | tr -d '\r')
        tunnel_login_url=$(awk -F= '$1 == "TUNNEL_LOGIN_URL" { print substr($0, index($0, "=") + 1); exit }' "$tunnel_env" | tr -d '\r')
        tunnel_auth_key_file=$(awk -F= '$1 == "TUNNEL_AUTH_KEY_FILE" { print substr($0, index($0, "=") + 1); exit }' "$tunnel_env" | tr -d '\r')
        tunnel_state_dir=$(awk -F= '$1 == "TUNNEL_STATE_DIR" { print substr($0, index($0, "=") + 1); exit }' "$tunnel_env" | tr -d '\r')
        tunnel_rp_id=$tunnel_domain
    fi
    if [[ $tunnel_enabled == true && ${1:-} == up && -f $script_dir/compose.tunnel.yaml && -n $tunnel_domain && -n $tunnel_service ]]; then
        [[ -n $tunnel_login_url ]] || tunnel_login_url="https://vpn.$tunnel_domain"
        [[ -n $tunnel_auth_key_file ]] || tunnel_auth_key_file="$storage_root/remote-access/tunnel-auth-key.txt"
        [[ -n $tunnel_state_dir ]] || tunnel_state_dir="$storage_root/remote-access/state"
        compose_files+=(--file "$script_dir/compose.tunnel.yaml")
        extra_env+=(
            "TUNNEL_DOMAIN=$tunnel_domain"
            "TUNNEL_SERVICE=$tunnel_service"
            "TUNNEL_LOGIN_URL=$tunnel_login_url"
            "TUNNEL_AUTH_KEY_FILE=$tunnel_auth_key_file"
            "TUNNEL_STATE_DIR=$tunnel_state_dir"
        )
        if ! compose_up_has_explicit_services "$@"; then
            compose_args+=(postgres oscar gateway)
        fi
    fi
    (
        cd "$script_dir"
        env -u COMPOSE_FILE -u COMPOSE_PROJECT_NAME -u COMPOSE_ENV_FILES -u COMPOSE_PROFILES \
            -u OSCAR_VERSION -u OSCAR_DEPLOYMENT_ID -u OSCAR_ARCHIVE_DIR -u OSCAR_BACKUP_DIR \
            -u OSCAR_BACKUP_MODE -u OSCAR_WAL_ARCHIVE_DIR -u OSCAR_SECRETS_DIR -u OSCAR_TLS_DIR -u OSCAR_BACKUP_KEY_FILE \
            -u OSCAR_HTTPS_PORT -u OSCAR_TIMEZONE -u OSCAR_JAVA_OPTS -u OSCAR_POSTGIS_PLATFORM \
            -u TUNNEL_DOMAIN -u TUNNEL_SERVICE -u TUNNEL_LOGIN_URL -u TUNNEL_AUTH_KEY_FILE -u TUNNEL_STATE_DIR \
            OSCAR_WEBAUTHN_RP_ID="$tunnel_rp_id" \
            ${extra_env[@]+"${extra_env[@]}"} \
            docker compose --project-name oscar --env-file "$script_dir/.env" "${compose_files[@]}" "${compose_args[@]}"
    )
}

stop_deployment_ordered() {
    # Keep PostgreSQL online until OSCAR has completed its bounded writer and
    # module shutdown. Compose otherwise signals every named service at once.
    compose stop gateway
    compose stop oscar
    compose stop postgres
}
oscar_image() { printf 'oscar:%s' "$(env_value OSCAR_VERSION local)"; }

archive_object_helper() {
    local operation=$1 relative=$2 expected_sha=$3 archive_access=$4 export_root=${5:-}
    local image args=(run --rm --network none --read-only --cap-drop ALL --security-opt no-new-privileges
        --user 10001:10001 --entrypoint /usr/local/bin/oscar-archive-object
        --volume "$archive_dir:/archive:$archive_access")
    image=$(oscar_image)
    [[ -z $export_root ]] || args+=(--volume "$export_root:/export")
    args+=("$image" "$operation" "$relative" "$expected_sha")
    docker "${args[@]}"
}

publish_export_directory() {
    local source=$1 destination=$2 parent source_name destination_name image owner group
    parent=${source%/*}
    [[ ${destination%/*} == "$parent" ]] || fail 'Archive export staging and destination must share one parent directory.'
    source_name=${source##*/}
    destination_name=${destination##*/}
    [[ $source_name != */* && $destination_name != */* && -n $source_name && -n $destination_name ]] ||
        fail 'Archive export publication names are invalid.'
    image=$(oscar_image)
    owner=$(file_owner_id "$parent") || fail "Cannot inspect archive export parent owner: $parent"
    group=$(file_group_id "$parent") || fail "Cannot inspect archive export parent group: $parent"
    docker run --rm --network none --read-only --cap-drop ALL --security-opt no-new-privileges \
        --user "$owner:$group" --entrypoint /usr/local/bin/oscar-atomic-publish \
        --volume "$parent:/publish" "$image" /publish "$source_name" "$destination_name"
}

env_value() {
    local name=$1 fallback=$2 source_file="$script_dir/.env"
    [[ -f $source_file ]] || source_file="$script_dir/.env.example"
    local value
    value=$(awk -F= -v name="$name" '$1 == name { print substr($0, index($0, "=") + 1); exit }' "$source_file")
    printf '%s' "${value:-$fallback}"
}

valid_backup_mode() { [[ $1 == disabled || $1 == single ]]; }

configured_backup_mode() {
    local mode
    mode=$(env_value OSCAR_BACKUP_MODE disabled)
    valid_backup_mode "$mode" || fail 'OSCAR_BACKUP_MODE must be exactly disabled or single.'
    printf '%s' "$mode"
}

require_single_backup_mode() {
    [[ $(configured_backup_mode) == single ]] ||
        fail 'OSCAR backups are disabled. Re-run upgrade with --backup-mode single --backup-dir <safe-absolute-backup-path> before using backup, verification, pruning, or restore.'
}

assert_managed_environment_bindings() {
    local environment_file="$script_dir/.env" name count value mode required
    [[ -f $environment_file && ! -L $environment_file ]] || fail 'Deployment .env must be a regular, non-symlink file.'
    mode=$(configured_backup_mode)
    for name in OSCAR_VERSION OSCAR_DEPLOYMENT_ID OSCAR_ARCHIVE_DIR OSCAR_BACKUP_MODE OSCAR_BACKUP_DIR \
        OSCAR_WAL_ARCHIVE_DIR OSCAR_SECRETS_DIR OSCAR_TLS_DIR OSCAR_BACKUP_KEY_FILE; do
        count=$(awk -F= -v name="$name" '$1 == name { count++ } END { print count+0 }' "$environment_file")
        required=false
        case $name in
            OSCAR_VERSION|OSCAR_DEPLOYMENT_ID|OSCAR_ARCHIVE_DIR|OSCAR_BACKUP_MODE|OSCAR_SECRETS_DIR|OSCAR_TLS_DIR) required=true ;;
            OSCAR_BACKUP_DIR|OSCAR_BACKUP_KEY_FILE) [[ $mode == single ]] && required=true ;;
        esac
        if $required; then
            ((count == 1)) || fail "Deployment .env must contain exactly one literal $name binding."
        else
            ((count <= 1)) || fail "Deployment .env contains duplicate optional $name bindings."
            ((count == 1)) || continue
        fi
        value=$(awk -F= -v name="$name" '$1 == name { print substr($0, index($0, "=") + 1); exit }' "$environment_file")
        [[ -n $value && $value != *'$'* && $value != *'#'* && $value != *\"* && $value != *\'* &&
           $value != *[[:space:]]* ]] ||
            fail "Deployment .env contains a Compose-interpreted or nonliteral $name value."
        [[ $name != OSCAR_BACKUP_MODE ]] || valid_backup_mode "$value" ||
            fail 'OSCAR_BACKUP_MODE must be exactly disabled or single.'
        case $name in
            OSCAR_ARCHIVE_DIR)
                [[ $value == /* ]] || fail "$name must be an absolute stable storage-root path."
                ;;
            OSCAR_BACKUP_DIR)
                [[ $mode != single || $value == /* ]] || fail "$name must be an absolute stable storage-root path."
                ;;
            OSCAR_WAL_ARCHIVE_DIR)
                [[ $value == /* ]] || fail "A preserved $name must be an absolute path."
                ;;
        esac
    done
}

required_release_version=$(awk -F= '$1 == "OSCAR_VERSION" { print substr($0, index($0, "=") + 1); exit }' "$script_dir/.env.example")
[[ $required_release_version =~ ^[0-9]+\.[0-9]+\.[0-9]+([.-][0-9A-Za-z.-]+)?$ ]] ||
    fail 'The packaged OSCAR release version is missing or invalid.'
readonly required_release_version
readonly max_backup_archive_generation_ids=1000000
readonly max_backup_archive_generation_inventory_bytes=37000000
readonly validator_scratch_tmpfs=/tmp:rw,noexec,nosuid,nodev,size=1024m,mode=0700,uid=0,gid=0

valid_deployment_id() {
    [[ $1 =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ ]]
}

volume_deployment_label() {
    local label
    label=$(docker volume inspect --format '{{ index .Labels "com.botts.oscar.deployment-id" }}' "$1" 2>/dev/null || true)
    [[ $label == '<no value>' ]] && label=''
    printf '%s' "$label"
}

assert_deployment_volume_ownership() {
    local deployment_id state_label postgres_label
    deployment_id=$(env_value OSCAR_DEPLOYMENT_ID '')
    valid_deployment_id "$deployment_id" || fail 'OSCAR_DEPLOYMENT_ID is missing or invalid; run the release initialization or upgrade preflight before storage administration.'
    docker volume inspect oscar_oscar_state >/dev/null 2>&1 || fail 'Required Docker volume is missing: oscar_oscar_state.'
    docker volume inspect oscar_postgres_data >/dev/null 2>&1 || fail 'Required Docker volume is missing: oscar_postgres_data.'
    state_label=$(volume_deployment_label oscar_oscar_state)
    postgres_label=$(volume_deployment_label oscar_postgres_data)
    if [[ $state_label == "$deployment_id" && $postgres_label == "$deployment_id" ]]; then return 0; fi
    fail 'OSCAR named volumes do not match this deployment identity. No storage operation was performed.'
}

absolute_path() {
    local value=$1
    case $value in
        /*) printf '%s' "$value" ;;
        *) printf '%s/%s' "$script_dir" "${value#./}" ;;
    esac
}

archive_dir=$(env_value OSCAR_ARCHIVE_DIR ../oscar-storage/archive)
backup_dir=$(env_value OSCAR_BACKUP_DIR ../oscar-storage/backups)
wal_archive_dir=$(env_value OSCAR_WAL_ARCHIVE_DIR ../oscar-storage/wal-archive)
backup_key_file=$(env_value OSCAR_BACKUP_KEY_FILE ./secrets/backup-key.txt)
archive_dir=$(absolute_path "$archive_dir")
backup_dir=$(absolute_path "$backup_dir")
wal_archive_dir=$(absolute_path "$wal_archive_dir")
backup_key_file=$(absolute_path "$backup_key_file")

path_contains() {
    local parent=${1%/} child=${2%/}
    [[ $child == "$parent" || $child == "$parent"/* ]]
}

validate_storage_path_shape() {
    local label=$1 value=${2%/} trimmed
    [[ $value == /* && $value != *$'\n'* && $value != *$'\r'* &&
       "/$value/" != */../* && "/$value/" != */./* ]] ||
        fail "$label must be a normalized absolute path without control or parent-directory components: $value"
    trimmed=${value#/}
    [[ $value != / && $trimmed == */* ]] ||
        fail "$label is too broad; configure a dedicated directory at least two components below the filesystem root: $value"
    path_contains "$value" "$script_dir" &&
        fail "$label must not equal or contain the OSCAR release directory: $value"
    path_contains "$script_dir" "$value" &&
        fail "$label must not be located inside the versioned OSCAR release directory: $value"
    if [[ -n ${HOME:-} ]] && path_contains "$value" "$HOME"; then
        fail "$label must not equal or contain the administrator home directory: $value"
    fi
}

assert_no_symlink_components() {
    local value=$1 remainder=${1#/} current='' component
    IFS='/' read -r -a components <<<"$remainder"
    for component in "${components[@]}"; do
        [[ -n $component ]] || continue
        current="$current/$component"
        [[ ! -L $current ]] || fail "Privileged storage paths must not contain symbolic links: $current"
    done
}

assert_safe_creatable_directory_path() {
    local value=$1 remainder=${1#/} current='' component
    IFS='/' read -r -a components <<<"$remainder"
    for component in "${components[@]}"; do
        [[ -n $component ]] || continue
        current="$current/$component"
        [[ ! -L $current ]] || fail "Privileged storage paths must not contain symbolic links: $current"
        if [[ -e $current ]]; then
            [[ -d $current ]] || fail "Privileged storage path component is not a directory: $current"
        else
            # Only this missing suffix may be created. Revalidate the complete
            # path immediately after mkdir to catch a link substitution.
            return 0
        fi
    done
}

validate_archive_directory() {
    local archive_real
    validate_storage_path_shape OSCAR_ARCHIVE_DIR "$archive_dir"
    [[ -d $archive_dir ]] ||
        fail 'Configured archive directory is missing; run OSCAR init/upgrade preparation first.'
    assert_no_symlink_components "$archive_dir"
    archive_real=$(realpath "$archive_dir") || fail "Cannot resolve archive directory: $archive_dir"
    archive_dir=$archive_real
}

validate_storage_directories() {
    local archive_real backup_real
    validate_archive_directory
    validate_storage_path_shape OSCAR_BACKUP_DIR "$backup_dir"
    [[ -d $backup_dir ]] ||
        fail 'Configured backup directory is missing; run OSCAR init/upgrade preparation first.'
    assert_no_symlink_components "$backup_dir"
    archive_real=$archive_dir
    backup_real=$(realpath "$backup_dir") || fail "Cannot resolve backup directory: $backup_dir"
    if path_contains "$archive_real" "$backup_real" || path_contains "$backup_real" "$archive_real"; then
        fail 'Archive and backup directories must be distinct and must not contain one another.'
    fi
    archive_dir=$archive_real
    backup_dir=$backup_real
}

file_owner_id() {
    if stat -c %u "$1" >/dev/null 2>&1; then stat -c %u "$1"; else stat -f %u "$1"; fi
}

file_group_id() {
    if stat -c %g "$1" >/dev/null 2>&1; then stat -c %g "$1"; else stat -f %g "$1"; fi
}

file_mode() {
    local raw
    if stat -c %a "$1" >/dev/null 2>&1; then
        stat -c %a "$1"
    else
        # Darwin's %Lp omits the sticky/set-id bits.  %p includes both the
        # object type and permission bits, so mask it down to the latter.
        raw=$(stat -f %p "$1") || return
        printf '%o\n' "$((8#$raw & 07777))"
    fi
}

fsync_path() {
    sync -f "$1" 2>/dev/null || sync 2>/dev/null || fail "Could not durably flush storage metadata: $1"
}

durably_flush_tree() (
    local root=$1 path scratch files directories
    scratch=$(mktemp -d "${TMPDIR:-/tmp}/oscar-durable-tree.XXXXXX")
    cleanup_durable_tree_scratch() { local rc=$?; set +e; trap '' HUP INT TERM; case $scratch in "${TMPDIR:-/tmp}"/oscar-durable-tree.*) rm -rf -- "$scratch" ;; esac; return "$rc"; }
    trap cleanup_durable_tree_scratch EXIT
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM
    files=$scratch/files
    directories=$scratch/directories
    find "$root" -type f -print0 >"$files" || fail "Could not enumerate files for durable flush: $root"
    find "$root" -depth -type d -print0 >"$directories" || fail "Could not enumerate directories for durable flush: $root"
    while IFS= read -r -d '' path; do fsync_path "$path"; done <"$files"
    while IFS= read -r -d '' path; do fsync_path "$path"; done <"$directories"
)

storage_identity_value() {
    local marker=$1 name=$2
    awk -F= -v name="$name" '$1 == name { print substr($0, index($0, "=") + 1); exit }' "$marker"
}

assert_storage_root_identity() {
    local root=$1 kind=$2 deployment_id marker="$1/.oscar-storage-root" owner group mode expected_group expected_mode
    deployment_id=$(env_value OSCAR_DEPLOYMENT_ID '')
    valid_deployment_id "$deployment_id" || fail 'OSCAR_DEPLOYMENT_ID is missing or invalid; storage roots cannot be authenticated.'
    [[ -f $marker && ! -L $marker ]] || fail "Storage root is unclaimed or its identity marker is unsafe: $root"
    owner=$(file_owner_id "$marker") || fail "Cannot inspect storage root identity owner: $marker"
    mode=$(file_mode "$marker") || fail "Cannot inspect storage root identity permissions: $marker"
    [[ $owner == ${EUID:-$(id -u)} && $mode =~ ^[0-7]?[0-7][0-7]$ && $((8#$mode & 022)) -eq 0 ]] ||
        fail "Storage root identity must be administrator-owned and not group/world writable: $marker"
    [[ $(wc -l <"$marker" | tr -d '[:space:]') == 8 &&
       $(grep -Fxc 'format=oscar-storage-root-identity' "$marker") == 1 &&
       $(grep -Fxc 'version=1' "$marker") == 1 &&
       $(grep -Ec '^deployment_id=[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' "$marker") == 1 &&
       $(grep -Ec '^root_kind=(archive|backup|wal-archive)$' "$marker") == 1 &&
       $(grep -Ec '^adoption=(new|explicit-existing)$' "$marker") == 1 &&
       $(grep -Ec '^claimed_at=[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$' "$marker") == 1 &&
       $(grep -Ec '^adopted_at=(none|[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z)$' "$marker") == 1 &&
       $(grep -Ec '^adopted_by=(none|[A-Za-z0-9_.@-]{1,128})$' "$marker") == 1 ]] ||
        fail "Storage root identity marker is malformed: $marker"
    [[ $(storage_identity_value "$marker" deployment_id) == "$deployment_id" ]] ||
        fail "Storage root belongs to another OSCAR deployment: $root"
    [[ $(storage_identity_value "$marker" root_kind) == "$kind" ]] ||
        fail "Storage roots were swapped or misconfigured; expected $kind identity at $root"
    owner=$(file_owner_id "$root") || fail "Cannot inspect storage root owner: $root"
    group=$(file_group_id "$root") || fail "Cannot inspect storage root group: $root"
    mode=$(file_mode "$root") || fail "Cannot inspect storage root permissions: $root"
    case $kind in
        archive) expected_group=10001; expected_mode=1770 ;;
        wal-archive) expected_group=999; expected_mode=1770 ;;
        backup) expected_group=0; expected_mode=700 ;;
        *) fail "Unknown storage root kind: $kind" ;;
    esac
    # A backup interrupted while pg_basebackup owns its staging tree can leave
    # only this documented transient root mode behind. The authenticated marker
    # has already bound the path/kind/deployment, so repair that exact state
    # before rejecting every other ownership or mode drift.
    if [[ $kind == backup && $owner == ${EUID:-$(id -u)} && $group == 999 && $mode == 710 ]]; then
        chown 0:0 "$root"
        chmod 0700 "$root"
        fsync_path "$root"
        group=$(file_group_id "$root")
        mode=$(file_mode "$root")
    fi
    [[ $owner == ${EUID:-$(id -u)} && $group == "$expected_group" && $mode == "$expected_mode" ]] ||
        fail "Storage root ownership or mode cannot protect its administrator-owned identity marker: $root (expected owner ${EUID:-$(id -u)}, group $expected_group, mode $expected_mode)"
    case $(storage_identity_value "$marker" adoption) in
        new)
            [[ $(storage_identity_value "$marker" adopted_at) == none &&
               $(storage_identity_value "$marker" adopted_by) == none ]] ||
                fail "New storage root has inconsistent adoption metadata: $marker"
            ;;
        explicit-existing)
            [[ $(storage_identity_value "$marker" adopted_at) != none &&
               $(storage_identity_value "$marker" adopted_by) != none ]] ||
                fail "Adopted storage root is missing audit metadata: $marker"
            ;;
    esac
}

assert_storage_root_identities() {
    assert_storage_root_identity "$archive_dir" archive
    assert_storage_root_identity "$backup_dir" backup
}

assert_archive_root_identity() {
    assert_storage_root_identity "$archive_dir" archive
}

write_storage_root_identity() {
    local root=$1 kind=$2 adoption=$3 deployment_id actor=none now adopted_at=none marker temporary
    deployment_id=$(env_value OSCAR_DEPLOYMENT_ID '')
    valid_deployment_id "$deployment_id" || fail 'OSCAR_DEPLOYMENT_ID is missing or invalid; storage roots cannot be claimed.'
    marker="$root/.oscar-storage-root"
    [[ ! -e $marker && ! -L $marker ]] || fail "Refusing to replace an existing storage root identity: $marker"
    now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    if [[ $adoption == explicit-existing ]]; then
        actor=${SUDO_USER:-${USER:-root}}
        [[ $actor =~ ^[A-Za-z0-9_.@-]{1,128}$ ]] || actor=root
        adopted_at=$now
    fi
    temporary=$(mktemp "$root/.oscar-storage-root.tmp.XXXXXX")
    {
        printf 'format=oscar-storage-root-identity\n'
        printf 'version=1\n'
        printf 'deployment_id=%s\n' "$deployment_id"
        printf 'root_kind=%s\n' "$kind"
        printf 'adoption=%s\n' "$adoption"
        printf 'claimed_at=%s\n' "$now"
        printf 'adopted_at=%s\n' "$adopted_at"
        printf 'adopted_by=%s\n' "$actor"
    } >"$temporary"
    chown "${EUID:-$(id -u)}" "$temporary"
    chmod 0600 "$temporary"
    fsync_path "$temporary"
    if ! ln "$temporary" "$marker"; then
        rm -f -- "$temporary"
        fail "Storage root identity appeared concurrently; no identity was replaced: $marker"
    fi
    rm -f -- "$temporary"
    fsync_path "$root"
    assert_storage_root_identity "$root" "$kind"
}

claim_storage_root() {
    local root=$1 kind=$2 marker="$1/.oscar-storage-root"
    if [[ -e $marker || -L $marker ]]; then
        assert_storage_root_identity "$root" "$kind"
        return
    fi
    if [[ -n $(find "$root" -mindepth 1 -maxdepth 1 -print -quit) ]]; then
        fail "Nonempty $kind storage root is unclaimed and has no .oscar-storage-root identity marker: $root"
    fi
    write_storage_root_identity "$root" "$kind" new
}

validate_offline_backup_directory() {
    validate_storage_path_shape OSCAR_BACKUP_DIR "$backup_dir"
    [[ -d $backup_dir && ! -L $backup_dir ]] || fail "Configured backup directory is missing or is a symbolic link: $backup_dir"
    assert_no_symlink_components "$backup_dir"
    backup_dir=$(realpath "$backup_dir") || fail "Cannot resolve backup directory: $backup_dir"
}

acquire_storage_admin_lock() {
    case $storage_command in help|-h|--help) return ;; esac
    local deployment_id lock_directory lock_file status owner mode
    deployment_id=$(env_value OSCAR_DEPLOYMENT_ID '')
    valid_deployment_id "$deployment_id" || fail 'OSCAR_DEPLOYMENT_ID is missing or invalid; a deployment-scoped storage lock cannot be acquired.'
    if $storage_test_mode && [[ -n ${OSCAR_STORAGE_LOCK_DIR:-} ]]; then
        lock_directory=$OSCAR_STORAGE_LOCK_DIR
    else
        case $(uname -s) in
            Linux) lock_directory=/run/lock/oscar-storage ;;
            Darwin) lock_directory=/private/var/run/oscar-storage ;;
            *) lock_directory=/var/run/oscar-storage ;;
        esac
    fi
    assert_safe_creatable_directory_path "$lock_directory"
    mkdir -p "$lock_directory" || fail "Cannot create stable storage lock directory: $lock_directory"
    [[ -d $lock_directory && ! -L $lock_directory ]] || fail "Storage lock directory is unsafe: $lock_directory"
    assert_no_symlink_components "$lock_directory"
    chmod 0700 "$lock_directory"
    owner=$(file_owner_id "$lock_directory") || fail "Cannot inspect storage lock directory owner: $lock_directory"
    [[ $owner == ${EUID:-$(id -u)} ]] || fail "Storage lock directory is not administrator-owned: $lock_directory"
    lock_file="$lock_directory/$deployment_id.lock"
    if [[ -e $lock_file || -L $lock_file ]]; then
        [[ -f $lock_file && ! -L $lock_file ]] || fail "Storage administration lock is not a regular file: $lock_file"
    else
        (umask 077; : >"$lock_file") || fail "Cannot create storage administration lock: $lock_file"
    fi
    chmod 0600 "$lock_file"
    owner=$(file_owner_id "$lock_file") || fail "Cannot inspect storage administration lock owner: $lock_file"
    mode=$(file_mode "$lock_file") || fail "Cannot inspect storage administration lock permissions: $lock_file"
    [[ $owner == ${EUID:-$(id -u)} && $((8#$mode & 022)) -eq 0 ]] ||
        fail "Storage administration lock is not administrator-owned and private: $lock_file"
    if command -v flock >/dev/null 2>&1; then
        exec 9>>"$lock_file"
        flock -n 9 || fail 'Another OSCAR storage administration command is already running.'
        return
    fi
    if command -v lockf >/dev/null 2>&1; then
        # BSD/macOS lockf locks the already-open descriptor inherited from this
        # shell. The lock therefore remains held by this process without an
        # environment-variable recursion bypass and is released on every exit.
        exec 9>>"$lock_file"
        set +e
        lockf -s -t 0 9
        status=$?
        set -e
        if ((status == 75)); then
            fail 'Another OSCAR storage administration command is already running.'
        fi
        ((status == 0)) || fail 'The OSCAR storage administration lock could not be acquired.'
        return
    fi
    fail 'Neither flock nor lockf is available; refusing to run storage administration without a crash-safe lock.'
}

require_admin() { [[ ${EUID:-$(id -u)} -eq 0 ]] || fail 'Run this command as root (for example, with sudo).'; }
require_configured() {
    [[ -f $script_dir/.env ]] || fail 'Run OSCAR init first.'
    assert_managed_environment_bindings
}
require_backup_key() { [[ -s $backup_key_file ]] || fail "Backup key is missing: $backup_key_file"; }

psql_admin() {
    compose exec -T postgres sh -eu -c '
        PGPASSWORD=$(cat /run/secrets/postgres_bootstrap_password)
        PGOPTIONS=-csearch_path=oscar,public
        export PGPASSWORD PGOPTIONS
        exec psql --set=ON_ERROR_STOP=1 --username oscar_bootstrap --dbname gis "$@"
    ' psql-wrapper "$@"
}

vacuumdb_analyze_in_stages() {
    printf 'Refreshing PostgreSQL planner statistics (vacuumdb --analyze-in-stages --jobs=2)...\n'
    compose exec -T postgres sh -eu -c '
        PGPASSWORD=$(cat /run/secrets/postgres_bootstrap_password)
        export PGPASSWORD
        exec vacuumdb --username=oscar_bootstrap --dbname=gis --analyze-in-stages --jobs=2 --quiet
    ' </dev/null
}

cleanup_orphaned_usb_stage_volumes() {
    command -v docker >/dev/null 2>&1 || return 0
    local max_age_sec=${OSCAR_ORPHAN_STAGE_MAX_AGE_SECONDS:-86400}
    [[ $max_age_sec =~ ^[0-9]+$ ]] || max_age_sec=86400
    local now_epoch vol created_at vol_epoch age_sec attached removed=0
    now_epoch=$(date -u +%s)
    while IFS= read -r vol; do
        [[ -n $vol ]] || continue
        [[ $vol =~ ^oscar_usb_.*stage_.*$ || $vol =~ ^oscar_usb_pgverify_.*$ ]] || continue
        attached=$(docker ps -a --filter "volume=$vol" --format '{{.ID}}' 2>/dev/null || true)
        [[ -z $attached ]] || continue
        created_at=$(docker volume inspect --format '{{.CreatedAt}}' "$vol" 2>/dev/null | tr -d '\r' || true)
        [[ -n $created_at ]] || continue
        vol_epoch=''
        if command -v python3 >/dev/null 2>&1; then
            vol_epoch=$(python3 - "$created_at" <<'PY' 2>/dev/null || true
import datetime, re, sys
raw = sys.argv[1].strip()
m = re.match(r"^(\d{4}-\d{2}-\d{2})[T ](\d{2}:\d{2}:\d{2})(?:\.\d+)?(Z|[+-]\d{2}:?\d{2})?", raw)
if not m:
    sys.exit(0)
tz = m.group(3) or "Z"
if tz == "Z":
    tz = "+00:00"
elif len(tz) == 5 and ":" not in tz:
    tz = tz[:3] + ":" + tz[3:]
dt = datetime.datetime.fromisoformat(f"{m.group(1)}T{m.group(2)}{tz}")
print(int(dt.timestamp()))
PY
)
        fi
        if [[ -z $vol_epoch ]]; then
            vol_epoch=$(date -u -d "$created_at" +%s 2>/dev/null || true)
        fi
        [[ $vol_epoch =~ ^[0-9]+$ ]] || continue
        age_sec=$((now_epoch - vol_epoch))
        if ((age_sec >= max_age_sec)); then
            if docker volume rm "$vol" >/dev/null 2>&1; then
                printf 'Removed orphaned ephemeral backup volume: %s (age=%ss)\n' "$vol" "$age_sec"
                ((removed += 1))
            fi
        fi
    done < <(docker volume ls --format '{{.Name}}' 2>/dev/null || true)
    if ((removed == 0)); then
        printf 'No orphaned oscar_usb_*stage_* volumes older than %ss found.\n' "$max_age_sec"
    fi
}

valid_backup_id() { [[ $1 =~ ^[0-9]{8}T[0-9]{6}Z-[0-9a-f]{8}$ ]]; }
valid_release_version() { [[ $1 =~ ^[0-9]+\.[0-9]+\.[0-9]+([.-][0-9A-Za-z.-]+)?$ ]]; }
valid_uuid() { [[ $1 =~ ^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[1-5][0-9a-fA-F]{3}-[89abAB][0-9a-fA-F]{3}-[0-9a-fA-F]{12}$ ]]; }
valid_observation_id() {
    local LC_ALL=C maximum=9223372036854775807
    [[ $1 =~ ^[1-9][0-9]{0,18}$ ]] || return 1
    # Intentional fixed-width lexicographical compare (19-digit int64 upper bound).
    # shellcheck disable=SC2071
    ((${#1} < 19)) || [[ $1 == "$maximum" || $1 < "$maximum" ]]
}
valid_before() { [[ $1 =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]]; }
valid_store_key() { [[ $1 =~ ^[A-Za-z_][A-Za-z0-9_]{0,62}$ ]]; }
valid_id_scope() {
    [[ $1 == 0 || $1 =~ ^-?[1-9][0-9]{0,9}$ ]] || return 1
    (($1 >= -2147483648 && $1 <= 2147483647)) 2>/dev/null
}
valid_relative_path() {
    [[ $1 =~ ^[A-Za-z0-9][A-Za-z0-9._/+=-]*$ ]] &&
        [[ $1 != /* && $1 != *//* && "/$1/" != */../* ]]
}
valid_archive_directory_path() {
    [[ $1 == datasets || $1 == datasets/observations ||
       $1 =~ ^datasets/observations/date=[0-9]{4}-[0-9]{2}-[0-9]{2}$ ||
       $1 =~ ^datasets/observations/date=[0-9]{4}-[0-9]{2}-[0-9]{2}/profile=[A-Za-z0-9_-]+$ ]]
}
valid_archive_object_path() {
    [[ $1 =~ ^datasets/observations/date=[0-9]{4}-[0-9]{2}-[0-9]{2}/profile=[A-Za-z0-9_-]+/generation-[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\.(parquet|schemas\.json\.gz|manifest\.json)$ ]]
}
valid_archive_partial_path() {
    [[ $1 =~ ^datasets/observations/date=[0-9]{4}-[0-9]{2}-[0-9]{2}/profile=[A-Za-z0-9_-]+/generation-[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\.(parquet|schemas\.json\.gz|manifest\.json)\.partial.*$ ]]
}

release_template_version() {
    awk -F= '$1 == "OSCAR_VERSION" { print substr($0, index($0, "=") + 1); exit }' \
        "$script_dir/.env.example"
}

require_local_image() {
    local image=$1
    [[ -n $image ]] || fail 'Compose resolved an empty container image name.'
    docker image inspect "$image" >/dev/null 2>&1 ||
        fail "Required local container image is unavailable: $image"
}

postgres_image() {
    local image
    image=$(compose config --images | awk '/(^|\/)oscar-postgis:/ { print; exit }')
    [[ -n $image ]] || fail 'Could not resolve the PostgreSQL image from compose.yaml.'
    printf '%s' "$image"
}

resolve_release_images() {
    local image app='' postgres='' gateway=''
    while IFS= read -r image; do
        case $image in
            */oscar-postgis:*|oscar-postgis:*) [[ -z $postgres ]] || fail 'Compose resolves more than one OSCAR PostGIS image.'; postgres=$image ;;
            */oscar:*|oscar:*) [[ -z $app ]] || fail 'Compose resolves more than one OSCAR application image.'; app=$image ;;
            *nginx-unprivileged:*) [[ -z $gateway ]] || fail 'Compose resolves more than one OSCAR gateway image.'; gateway=$image ;;
        esac
    done < <(compose config --images | sort -u)
    [[ -n $app && -n $postgres && -n $gateway ]] || fail 'Could not resolve exactly one application, PostGIS, and gateway image from Compose.'
    printf '%s\n%s\n%s\n' "$app" "$postgres" "$gateway"
}

image_inspect_value() {
    docker image inspect "$1" --format "$2" 2>/dev/null || fail "Required local container image is unavailable: $1"
}

write_image_inventory() {
    local root=$1 images app postgres gateway app_id postgres_id gateway_id app_digests postgres_digests gateway_digests app_version postgres_version postgres_profile
    images=$(resolve_release_images)
    app=$(sed -n '1p' <<<"$images"); postgres=$(sed -n '2p' <<<"$images"); gateway=$(sed -n '3p' <<<"$images")
    app_id=$(image_inspect_value "$app" '{{.Id}}'); postgres_id=$(image_inspect_value "$postgres" '{{.Id}}'); gateway_id=$(image_inspect_value "$gateway" '{{.Id}}')
    app_digests=$(image_inspect_value "$app" '{{json .RepoDigests}}'); postgres_digests=$(image_inspect_value "$postgres" '{{json .RepoDigests}}'); gateway_digests=$(image_inspect_value "$gateway" '{{json .RepoDigests}}')
    app_version=$(image_inspect_value "$app" '{{ index .Config.Labels "org.opencontainers.image.version" }}')
    postgres_version=$(image_inspect_value "$postgres" '{{ index .Config.Labels "org.opencontainers.image.version" }}')
    postgres_profile=$(image_inspect_value "$postgres" '{{ index .Config.Labels "com.botts.oscar.storage-profile" }}')
    [[ $app_version == "$required_release_version" && $postgres_version == "$required_release_version" && $postgres_profile == "$required_release_version" ]] ||
        fail 'Release images do not carry the required OSCAR version/storage-profile labels.'
    {
        printf 'format=oscar-image-inventory\nversion=1\n'
        printf 'application_name=%s\napplication_id=%s\napplication_repo_digests=%s\napplication_version_label=%s\n' "$app" "$app_id" "$app_digests" "$app_version"
        printf 'postgres_name=%s\npostgres_id=%s\npostgres_repo_digests=%s\npostgres_version_label=%s\npostgres_storage_profile_label=%s\n' "$postgres" "$postgres_id" "$postgres_digests" "$postgres_version" "$postgres_profile"
        printf 'gateway_name=%s\ngateway_id=%s\ngateway_repo_digests=%s\n' "$gateway" "$gateway_id" "$gateway_digests"
        printf 'created_at=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    } >"$root/image-inventory.txt"
}

image_inventory_value() {
    local root=$1 name=$2 file="$1/image-inventory.txt"
    awk -F= -v name="$name" '$1 == name { print substr($0, index($0, "=") + 1); exit }' "$file"
}

validate_image_inventory() {
    local root=$1 compare_current=${2:-false} expected_release_version=${3:-$required_release_version} file="$1/image-inventory.txt" key value images app postgres gateway role current_name current_id current_digests current_version current_profile
    local repo_digests_pattern='^(null|\[("[A-Za-z0-9._/@:+-]+"(,"[A-Za-z0-9._/@:+-]+")*)?\])$'
    local keys=(format version application_name application_id application_repo_digests application_version_label postgres_name postgres_id postgres_repo_digests postgres_version_label postgres_storage_profile_label gateway_name gateway_id gateway_repo_digests created_at)
    [[ -f $file && ! -L $file && $(wc -l <"$file" | tr -d '[:space:]') == 15 ]] || fail 'Authenticated image inventory is missing or malformed.'
    for key in "${keys[@]}"; do [[ $(grep -Ec "^${key}=" "$file") == 1 ]] || fail "Image inventory must contain exactly one $key field."; done
    [[ $(image_inventory_value "$root" format) == oscar-image-inventory && $(image_inventory_value "$root" version) == 1 ]] || fail 'Image inventory format/version is unsupported.'
    for key in application_name postgres_name gateway_name; do
        value=$(image_inventory_value "$root" "$key"); [[ $value =~ ^[A-Za-z0-9][A-Za-z0-9._/@:-]*$ ]] || fail "Image inventory has an invalid $key."
    done
    for key in application_id postgres_id gateway_id; do
        value=$(image_inventory_value "$root" "$key"); [[ $value =~ ^sha256:[0-9a-f]{64}$ ]] || fail "Image inventory has an invalid $key."
    done
    for key in application_repo_digests postgres_repo_digests gateway_repo_digests; do
        value=$(image_inventory_value "$root" "$key"); [[ $value =~ $repo_digests_pattern ]] || fail "Image inventory has an invalid $key."
    done
    if [[ $(image_inventory_value "$root" application_version_label) != "$expected_release_version" ||
          $(image_inventory_value "$root" postgres_version_label) != "$expected_release_version" ||
          $(image_inventory_value "$root" postgres_storage_profile_label) != "$expected_release_version" ]]; then
        if [[ $expected_release_version == "$required_release_version" ]]; then
            fail 'Image inventory release labels do not match this OSCAR release.'
        fi
        fail "Image inventory release labels do not match expected OSCAR release $expected_release_version."
    fi
    [[ $(image_inventory_value "$root" created_at) =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]] || fail 'Image inventory creation time is invalid.'
    [[ $compare_current == true ]] || return 0
    images=$(resolve_release_images); app=$(sed -n '1p' <<<"$images"); postgres=$(sed -n '2p' <<<"$images"); gateway=$(sed -n '3p' <<<"$images")
    for role in application postgres gateway; do
        case $role in application) current_name=$app ;; postgres) current_name=$postgres ;; gateway) current_name=$gateway ;; esac
        [[ $(image_inventory_value "$root" "${role}_name") == "$current_name" ]] || fail "Restore image name mismatch for $role."
        current_id=$(image_inspect_value "$current_name" '{{.Id}}'); current_digests=$(image_inspect_value "$current_name" '{{json .RepoDigests}}')
        [[ $(image_inventory_value "$root" "${role}_id") == "$current_id" ]] || fail "Restore image ID mismatch for $role."
        # RepoDigests are registry-transport provenance, not image content:
        # docker save/load commonly drops them while preserving the exact
        # content-addressed image ID, name, and labels required below.
        if [[ $(image_inventory_value "$root" "${role}_repo_digests") != "$current_digests" ]]; then
            printf 'WARNING: %s image repository-digest provenance differs after transport; exact image ID and required labels still match.\n' "$role" >&2
        fi
    done
    current_version=$(image_inspect_value "$app" '{{ index .Config.Labels "org.opencontainers.image.version" }}')
    [[ $current_version == $(image_inventory_value "$root" application_version_label) ]] || fail 'Restore application OCI version label mismatch.'
    current_version=$(image_inspect_value "$postgres" '{{ index .Config.Labels "org.opencontainers.image.version" }}')
    current_profile=$(image_inspect_value "$postgres" '{{ index .Config.Labels "com.botts.oscar.storage-profile" }}')
    [[ $current_version == $(image_inventory_value "$root" postgres_version_label) && $current_profile == $(image_inventory_value "$root" postgres_storage_profile_label) ]] || fail 'Restore PostGIS OCI label mismatch.'
}

# Capability-free uid0 helpers must not inherit an image-owned workdir. The
# OSCAR state workdir is deliberately mode 0700 for uid 10001; use / explicitly
# so root without DAC override can run cwd-sensitive tools such as find(1).
validate_release_config_archive() {
    local root=$1 image=$2
    docker run --rm --network none --read-only --cap-drop ALL --security-opt no-new-privileges --memory=2g \
        --tmpfs "$validator_scratch_tmpfs" --env TMPDIR=/tmp --workdir / --user 0 --entrypoint sh \
        --volume "$root:/backup:ro" --volume "$script_dir:/validator:ro" "$image" -eu -c '
        sh /validator/validate-storage-archive.sh release-config /backup/release-config.tar.gz
    ' || fail 'Release-config archive validation failed.'
}

validate_backup_archive_members() {
    local root=$1 image=$2 schema_version=${3:-1}
    local state_sha=${4:-} archive_sha=${5:-} release_sha=${6:-} wal_sha=${7:-}
    local extract_allowlist=${8:-} extract_dir=${9:-}
    if [[ $schema_version != 1 && $schema_version != 2 ]]; then
        fail "Unsupported OSCAR backup schema version: $schema_version"
    fi
    local -a extra_volumes=()
    local -a validator_args=("$schema_version" "$state_sha" "$archive_sha" "$release_sha" "$wal_sha")
    if [[ -n $extract_allowlist && -n $extract_dir ]]; then
        extra_volumes+=(
            --volume "$extract_allowlist:/extract-allowlist.txt:ro"
            --volume "$extract_dir:/snapshot"
        )
        validator_args+=(1)
    else
        validator_args+=(0)
    fi
    docker run --rm --network none --read-only --cap-drop ALL --security-opt no-new-privileges --memory=2g \
        --tmpfs "$validator_scratch_tmpfs" --env TMPDIR=/tmp --workdir / --user 0 --entrypoint sh \
        --volume "$root:/backup:ro" --volume "$backup_key_file:/backup-key.txt:ro" \
        --volume "$script_dir:/validator:ro" "${extra_volumes[@]}" "$image" -eu -c '
        umask 077
        secret_archive=$(mktemp /tmp/oscar-secrets.XXXXXX.tar.gz)
        trap '\''rm -f -- "$secret_archive"'\'' EXIT
        trap '\''exit 129'\'' HUP; trap '\''exit 130'\'' INT; trap '\''exit 143'\'' TERM
        openssl enc -d -aes-256-cbc -pbkdf2 -pass file:/backup-key.txt \
            -in /backup/deployment-secrets.tar.gz.enc -out "$secret_archive"
        schema=$1; state_sha=$2; archive_sha=$3; release_sha=$4; wal_sha=$5; do_extract=$6
        set --
        if [ -n "$state_sha" ]; then set -- "$@" --expected-sha256 "$state_sha"; fi
        if [ "$do_extract" = 1 ]; then set -- "$@" --extract-allowlist /extract-allowlist.txt --extract-dir /snapshot; fi
        set -- "$@" oscar-state /backup/oscar-state.tar.gz
        if [ -n "$archive_sha" ]; then set -- "$@" --expected-sha256 "$archive_sha"; fi
        set -- "$@" cold-archive /backup/archive.tar.gz
        if [ "$schema" = 1 ]; then
            if [ -n "$wal_sha" ]; then set -- "$@" --expected-sha256 "$wal_sha"; fi
            set -- "$@" wal-archive /backup/wal-archive.tar.gz
        fi
        if [ -n "$release_sha" ]; then set -- "$@" --expected-sha256 "$release_sha"; fi
        set -- "$@" release-config /backup/release-config.tar.gz
        set -- "$@" deployment-secrets "$secret_archive"
        sh /validator/validate-storage-archive.sh "$@"
    ' validator "${validator_args[@]}" || fail 'Backup archive member validation failed.'
}

write_verified_marker() (
    local root=$1 marker_temp marker="$1/VERIFIED"
    if [[ -e $marker || -L $marker ]]; then
        [[ -f $marker && ! -L $marker ]] || fail "VERIFIED marker is not a regular, non-symlink file: $marker"
    fi
    marker_temp=$(mktemp "$root/.VERIFIED.XXXXXX")
    cleanup_verified_marker_temp() { local rc=$?; set +e; trap '' HUP INT TERM; rm -f -- "$marker_temp"; return "$rc"; }
    trap cleanup_verified_marker_temp EXIT
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM
    date -u +%Y-%m-%dT%H:%M:%SZ >"$marker_temp"
    chown "${EUID:-$(id -u)}" "$marker_temp"
    chmod 0600 "$marker_temp"
    fsync_path "$marker_temp"
    mv -f -- "$marker_temp" "$marker"
    fsync_path "$root"
    trap - EXIT HUP INT TERM
)

calculate_journal_confirmation_hmac() {
    local receipt=$1 image=$2 tag
    [[ -f $receipt && ! -L $receipt ]] || fail 'Journal-confirmation receipt payload is missing or unsafe.'
    tag=$(docker run --rm --network none --read-only --cap-drop ALL --security-opt no-new-privileges \
        --workdir / --user 0 --entrypoint sh --volume "$receipt:/journal-confirmation:ro" \
        --volume "$backup_key_file:/backup-key.txt:ro" "$image" -eu -c '
            key=$(cat /backup-key.txt)
            head -n 4 /journal-confirmation |
                openssl dgst -sha256 -hmac "$key" -binary | openssl base64 -A
        ')
    [[ $tag =~ ^[A-Za-z0-9+/]{43}=$ ]] || fail 'Could not authenticate the journal-confirmation receipt.'
    printf '%s' "$tag"
}

write_journal_confirmation_receipt() (
    local root=$1 backup_id=$2 oscar_state_sha=$3 image=$4 temporary receipt="$1/JOURNAL_CONFIRMED" tag
    valid_backup_id "$backup_id" || fail 'Invalid backup ID for journal confirmation receipt.'
    [[ $oscar_state_sha =~ ^[0-9a-f]{64}$ ]] || fail 'Invalid OSCAR-state hash for journal confirmation receipt.'
    [[ ! -e $receipt && ! -L $receipt ]] || fail "Journal confirmation receipt already exists: $receipt"
    temporary=$(mktemp "$root/.JOURNAL_CONFIRMED.XXXXXX")
    cleanup_journal_confirmation_temp() { local rc=$?; set +e; trap '' HUP INT TERM; rm -f -- "$temporary"; return "$rc"; }
    trap cleanup_journal_confirmation_temp EXIT
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM
    {
        printf 'format=oscar-journal-backup-confirmation\n'
        printf 'version=2\n'
        printf 'backup_id=%s\n' "$backup_id"
        printf 'oscar_state_sha256=%s\n' "$oscar_state_sha"
    } >"$temporary"
    tag=$(calculate_journal_confirmation_hmac "$temporary" "$image")
    printf 'hmac_sha256=%s\n' "$tag" >>"$temporary"
    chown "${EUID:-$(id -u)}" "$temporary"
    chmod 0600 "$temporary"
    fsync_path "$temporary"
    mv -- "$temporary" "$receipt"
    fsync_path "$root"
    trap - EXIT HUP INT TERM
)

validate_journal_confirmation_receipt() {
    local root=$1 backup_id=$2 oscar_state_sha=$3 image=$4 receipt="$1/JOURNAL_CONFIRMED" expected actual
    [[ -f $receipt && ! -L $receipt ]] || fail 'Authenticated journal confirmation receipt is missing or unsafe.'
    [[ $(sed -n '1p' "$receipt") == format=oscar-journal-backup-confirmation &&
       $(sed -n '2p' "$receipt") == version=2 &&
       $(sed -n '3p' "$receipt") == "backup_id=$backup_id" &&
       $(sed -n '4p' "$receipt") == "oscar_state_sha256=$oscar_state_sha" &&
       $(sed -n '5p' "$receipt") =~ ^hmac_sha256=[A-Za-z0-9+/]{43}=$ ]] ||
        fail 'Authenticated journal confirmation receipt does not match this recovery point.'
    expected=${BASH_REMATCH[0]#hmac_sha256=}
    cmp -s -- "$receipt" <(printf 'format=oscar-journal-backup-confirmation\nversion=2\nbackup_id=%s\noscar_state_sha256=%s\nhmac_sha256=%s\n' \
        "$backup_id" "$oscar_state_sha" "$expected") ||
        fail 'Authenticated journal confirmation receipt is not in canonical LF-terminated form.'
    actual=$(calculate_journal_confirmation_hmac "$receipt" "$image")
    [[ $actual == "$expected" ]] || fail 'Journal-confirmation receipt authentication failed.'
}

validate_archive_generation_inventory() {
    local root=$1 file="$1/archive-generation-ids.txt" bytes last_byte count=0 inventory_sha
    local LC_ALL=C
    [[ -f $file && ! -L $file ]] ||
        fail 'Authenticated archive-generation inventory is missing or unsafe.'
    if ! bytes=$(stat -c %s -- "$file" 2>/dev/null); then
        bytes=$(stat -f %z "$file" 2>/dev/null) ||
            fail 'Could not inspect the authenticated archive-generation inventory size.'
    fi
    [[ $bytes =~ ^[0-9]+$ && $bytes -le $max_backup_archive_generation_inventory_bytes ]] ||
        fail 'Authenticated archive-generation inventory exceeds its size limit.'
    if ((bytes > 0)); then
        last_byte=$(tail -c 1 -- "$file" | od -An -t x1 | tr -d '[:space:]')
        [[ $last_byte == 0a ]] ||
            fail 'Authenticated archive-generation inventory is not canonically newline terminated.'
    fi
    count=$(LC_ALL=C awk -v max_ids="$max_backup_archive_generation_ids" -v expected_bytes="$bytes" '
        BEGIN {
            h = "[0-9a-f]"
            h4 = h h h h
            uuid_re = "^" h4 h4 "-" h4 "-[1-5]" h h h "-[89ab]" h h h "-" h4 h4 h4 "$"
            prev = ""
            count = 0
            err = 0
        }
        {
            count++
            if (count > max_ids) {
                print "ERROR: Authenticated archive-generation inventory exceeds its entry limit." > "/dev/stderr"
                err = 2; exit 2
            }
            if ($0 !~ uuid_re) {
                print "ERROR: Authenticated archive-generation inventory contains a noncanonical UUID." > "/dev/stderr"
                err = 3; exit 3
            }
            if (prev != "" && $0 <= prev) {
                print "ERROR: Authenticated archive-generation inventory is unsorted or contains duplicates." > "/dev/stderr"
                err = 4; exit 4
            }
            prev = $0
        }
        END {
            if (err != 0) exit err
            if (expected_bytes + 0 != count * 37) {
                print "ERROR: Authenticated archive-generation inventory has noncanonical record framing." > "/dev/stderr"
                err = 5; exit 5
            }
            printf "%d\n", count
        }
    ' "$file") || fail 'Authenticated archive-generation inventory validation failed.'
    [[ $count =~ ^[0-9]+$ ]] ||
        fail 'Authenticated archive-generation inventory returned an invalid entry count.'
    ((bytes == count * 37)) ||
        fail 'Authenticated archive-generation inventory has noncanonical record framing.'
    inventory_sha=$(sha256_file "$file") ||
        fail 'Could not hash the authenticated archive-generation inventory.'
    [[ $inventory_sha =~ ^[0-9a-f]{64}$ ]] ||
        fail 'Could not hash the authenticated archive-generation inventory.'
    printf '%s|%s|%s\n' "$count" "$inventory_sha" "$bytes"
}

write_archive_generation_inventory() {
    local root=$1 file="$1/archive-generation-ids.txt"
    psql_admin --quiet --tuples-only --no-align --command \
        "SELECT id::text FROM oscar_archive_generation WHERE state IN ('ACTIVE','SEALED') ORDER BY id LIMIT $((max_backup_archive_generation_ids + 1));" >"$file"
    validate_archive_generation_inventory "$root" >/dev/null
}

upsert_verified_backup_epoch() {
    local root=$1 backup_id=$2 epoch_id=$3 postgres_lsn=$4 epoch_sha inventory_receipt
    local generation_count generation_inventory_sha256 generation_inventory_bytes receipt receipt_state
    valid_backup_id "$backup_id" && valid_uuid "$epoch_id" && [[ $postgres_lsn =~ ^[0-9A-F]+/[0-9A-F]+$ ]] ||
        fail 'Authenticated backup epoch fields are invalid for the live verification receipt.'
    epoch_sha=$(sha256_file "$root/epoch.json")
    inventory_receipt=$(validate_archive_generation_inventory "$root")
    IFS='|' read -r generation_count generation_inventory_sha256 generation_inventory_bytes <<<"$inventory_receipt"
    assert_deployment_volume_ownership
    receipt=$(cat <<SQL | psql_admin --quiet --tuples-only --no-align | tr -d '[:space:]'
WITH upserted AS (
INSERT INTO oscar_backup_epoch(id,state,postgres_lsn,archive_generation_count,archive_generation_inventory_sha256,archive_generation_inventory_bytes,manifest_path,sha256,verified_at)
VALUES ('$epoch_id','VERIFIED','$postgres_lsn',$generation_count,'$generation_inventory_sha256',$generation_inventory_bytes,'$backup_id/epoch.json','$epoch_sha',now())
ON CONFLICT (id) DO UPDATE SET
 state='VERIFIED',
 verified_at=CASE WHEN oscar_backup_epoch.state='VERIFIED' THEN oscar_backup_epoch.verified_at ELSE now() END
WHERE oscar_backup_epoch.state IN ('CREATED','VERIFIED')
  AND oscar_backup_epoch.postgres_lsn IS NOT DISTINCT FROM EXCLUDED.postgres_lsn
  AND oscar_backup_epoch.archive_generation_count IS NOT DISTINCT FROM EXCLUDED.archive_generation_count
  AND oscar_backup_epoch.archive_generation_inventory_sha256 IS NOT DISTINCT FROM EXCLUDED.archive_generation_inventory_sha256
  AND oscar_backup_epoch.archive_generation_inventory_bytes IS NOT DISTINCT FROM EXCLUDED.archive_generation_inventory_bytes
  AND oscar_backup_epoch.manifest_path IS NOT DISTINCT FROM EXCLUDED.manifest_path
  AND oscar_backup_epoch.sha256 IS NOT DISTINCT FROM EXCLUDED.sha256
RETURNING id::text||'|'||state
)
SELECT * FROM upserted;
SQL
    )
    receipt_state=${receipt#*|}
    [[ ${receipt%%|*} == "$epoch_id" && $receipt_state == VERIFIED ]] ||
        fail 'Backup epoch UUID already exists with a foreign identity/state; no catalog row was changed.'
}

release_config_version() {
    local root=$1 image=$2
    docker run --rm --network none --read-only --cap-drop ALL --security-opt no-new-privileges \
        --workdir / --user 0 --entrypoint sh --volume "$root:/backup:ro" "$image" -eu -c \
        'tar -xOzf /backup/release-config.tar.gz .env.example' |
        awk -F= '$1 == "OSCAR_VERSION" { print substr($0, index($0, "=") + 1); exit }'
}

backup_epoch_version() {
    awk -F'"' '/"oscarVersion"/ { print $4; exit }' "$1/epoch.json"
}

backup_schema_version() {
    awk -F'[: ,]+' '/"version"/ { print $3; exit }' "$1/epoch.json"
}

write_checksum_hmac() {
    local root=$1 image=$2 tag
    tag=$(docker run --rm --network none --read-only --cap-drop ALL --security-opt no-new-privileges \
        --workdir / --user 0 --entrypoint sh --volume "$root:/backup:ro" --volume "$backup_key_file:/backup-key.txt:ro" \
        "$image" -eu -c '
            key=$(cat /backup-key.txt)
            openssl dgst -sha256 -hmac "$key" -binary /backup/SHA256SUMS | openssl base64 -A
        ')
    [[ $tag =~ ^[A-Za-z0-9+/]{43}=$ ]] || fail 'Could not create the backup authentication tag.'
    printf '%s\n' "$tag" >"$root/SHA256SUMS.hmac"
}

verify_checksum_hmac() {
    local root=$1 image=$2 expected actual
    [[ -f $root/SHA256SUMS && ! -L $root/SHA256SUMS ]] ||
        fail 'SHA256SUMS must be a regular, non-symlink file.'
    if [[ ! -s $root/SHA256SUMS.hmac ]]; then
        fail "Backup has no SHA256SUMS.hmac and cannot be accepted as an authenticated $required_release_version recovery point."
    fi
    [[ -f $root/SHA256SUMS.hmac && ! -L $root/SHA256SUMS.hmac ]] ||
        fail 'SHA256SUMS.hmac must be a regular, non-symlink file.'
    expected=$(tr -d '\r\n' <"$root/SHA256SUMS.hmac")
    [[ $expected =~ ^[A-Za-z0-9+/]{43}=$ ]] || fail 'Backup authentication tag is malformed.'
    actual=$(docker run --rm --network none --read-only --cap-drop ALL --security-opt no-new-privileges \
        --workdir / --user 0 --entrypoint sh \
        --volume "$root:/backup:ro" --volume "$backup_key_file:/backup-key.txt:ro" \
        "$image" -eu -c '
            key=$(cat /backup-key.txt)
            openssl dgst -sha256 -hmac "$key" -binary /backup/SHA256SUMS | openssl base64 -A
        ')
    [[ $actual == "$expected" ]] || fail 'Backup authentication failed; SHA256SUMS or a backup payload may have been altered.'
}

calculate_current_pointer_hmac() {
    local pointer=$1 image=$2 tag
    [[ -f $pointer && ! -L $pointer ]] || fail 'CURRENT pointer payload is missing or unsafe.'
    tag=$(docker run --rm --network none --read-only --cap-drop ALL --security-opt no-new-privileges \
        --workdir / --user 0 --entrypoint sh --volume "$pointer:/current:ro" \
        --volume "$backup_key_file:/backup-key.txt:ro" "$image" -eu -c '
            key=$(cat /backup-key.txt)
            head -n 3 /current | openssl dgst -sha256 -hmac "$key" -binary | openssl base64 -A
        ')
    [[ $tag =~ ^[A-Za-z0-9+/]{43}=$ ]] || fail 'Could not authenticate the CURRENT backup pointer.'
    printf '%s' "$tag"
}

validate_current_backup_pointer() {
    local pointer="$backup_dir/CURRENT" image=${1:-$(oscar_image)} expected actual backup_id owner mode
    [[ -f $pointer && ! -L $pointer ]] || fail 'The single-backup CURRENT pointer is missing or unsafe.'
    owner=$(file_owner_id "$pointer") || fail 'Cannot inspect CURRENT pointer ownership.'
    mode=$(file_mode "$pointer") || fail 'Cannot inspect CURRENT pointer permissions.'
    [[ $owner == ${EUID:-$(id -u)} && $mode == 600 ]] ||
        fail 'The CURRENT backup pointer must be administrator-owned with mode 0600.'
    [[ $(sed -n '1p' "$pointer") == format=oscar-current-backup &&
       $(sed -n '2p' "$pointer") == version=1 &&
       $(sed -n '3p' "$pointer") =~ ^backup_id=[0-9]{8}T[0-9]{6}Z-[0-9a-f]{8}$ &&
       $(sed -n '4p' "$pointer") =~ ^hmac_sha256=[A-Za-z0-9+/]{43}=$ ]] ||
        fail 'The CURRENT backup pointer is malformed.'
    backup_id=$(storage_identity_value "$pointer" backup_id)
    valid_backup_id "$backup_id" || fail 'The CURRENT backup pointer contains an invalid backup ID.'
    expected=$(storage_identity_value "$pointer" hmac_sha256)
    cmp -s -- "$pointer" <(printf 'format=oscar-current-backup\nversion=1\nbackup_id=%s\nhmac_sha256=%s\n' \
        "$backup_id" "$expected") || fail 'The CURRENT backup pointer is not in canonical LF-terminated form.'
    actual=$(calculate_current_pointer_hmac "$pointer" "$image")
    [[ $actual == "$expected" ]] || fail 'The CURRENT backup pointer authentication failed.'
    printf '%s' "$backup_id"
}

write_current_backup_pointer() {
    local backup_id=$1 image=$2 pointer="$backup_dir/CURRENT" temporary tag
    valid_backup_id "$backup_id" || fail 'Cannot publish an invalid CURRENT backup ID.'
    temporary=$(mktemp "$backup_dir/.CURRENT.tmp.XXXXXX")
    {
        printf 'format=oscar-current-backup\n'
        printf 'version=1\n'
        printf 'backup_id=%s\n' "$backup_id"
    } >"$temporary"
    chown "${EUID:-$(id -u)}" "$temporary"
    chmod 0600 "$temporary"
    fsync_path "$temporary"
    tag=$(calculate_current_pointer_hmac "$temporary" "$image")
    printf 'hmac_sha256=%s\n' "$tag" >>"$temporary"
    fsync_path "$temporary"
    mv -f -- "$temporary" "$pointer"
    fsync_path "$backup_dir"
    [[ $(validate_current_backup_pointer "$image") == "$backup_id" ]] ||
        fail 'The committed CURRENT pointer did not identify the new recovery point.'
}

# Authenticate a schema-v2 recovery point created by a strictly distinct prior
# OSCAR release without invoking the current release's pg_verifybackup or
# release-config allowlist (both of which are bound to the current release /
# PostgreSQL major). Every cryptographic and structural boundary must pass
# under the deployment's backup key before callers may classify the snapshot
# as an authenticated prior-release recovery point (status 13).
verify_prior_release_schema_v2_backup() {
    local backup_id=$1 root=$2 image
    local line expected_hash relative actual_hash object
    local epoch_expected_sha='' image_inv_expected_sha='' oscar_state_sha=''
    local oscar_state_entries=0 archive_entries=0 generation_entries=0 secret_entries=0
    local epoch_entries=0 image_entries=0 release_entries=0 wal_entries=0
    local epoch_id epoch_version epoch_backup_id epoch_format epoch_schema_version epoch_state epoch_lsn epoch_created_at epoch_key
    local marker marker_value owner mode

    valid_backup_id "$backup_id" || fail 'Invalid backup ID.'
    [[ $root == "$backup_dir/$backup_id" || $root == "$backup_dir/.deleting-$backup_id" ]] ||
        fail 'Prior-release verification may inspect only its matching final or .deleting snapshot directory.'
    require_admin || fail 'Administrator privileges are required.'
    require_configured || fail 'OSCAR deployment is not configured.'
    require_backup_key || fail 'Backup key is unavailable.'
    assert_private_backup_snapshot_directory "$root" || fail "Backup directory failed safety checks: $root"
    [[ -d $root && -s $root/SHA256SUMS ]] || fail "Backup is incomplete: $root"

    image=$(oscar_image) || fail 'Could not resolve local OSCAR image.'
    require_local_image "$image" || fail "Required local OSCAR image is unavailable: $image"
    verify_checksum_hmac "$root" "$image" || fail 'Backup HMAC verification failed.'
    validate_backup_manifest_inventory "$root" || fail 'Backup manifest inventory validation failed.'

    while IFS= read -r line || [[ -n $line ]]; do
        [[ ${line:64:4} == '  ./' ]] || fail "Invalid checksum entry: $line"
        expected_hash=${line:0:64}
        relative=${line:68}
        [[ $expected_hash =~ ^[0-9a-f]{64}$ && -n $relative ]] || fail "Invalid checksum entry: $line"
        case $relative in
            oscar-state.tar.gz)
                oscar_state_sha=$expected_hash
                oscar_state_entries=$((oscar_state_entries + 1))
                ;;
            archive.tar.gz) archive_entries=$((archive_entries + 1)) ;;
            archive-generation-ids.txt) generation_entries=$((generation_entries + 1)) ;;
            deployment-secrets.tar.gz.enc) secret_entries=$((secret_entries + 1)) ;;
            epoch.json)
                epoch_expected_sha=$expected_hash
                epoch_entries=$((epoch_entries + 1))
                ;;
            image-inventory.txt)
                image_inv_expected_sha=$expected_hash
                image_entries=$((image_entries + 1))
                ;;
            release-config.tar.gz) release_entries=$((release_entries + 1)) ;;
            wal-archive.tar.gz) wal_entries=$((wal_entries + 1)) ;;
        esac
    done <"$root/SHA256SUMS"

    ((oscar_state_entries == 1 && archive_entries == 1 && generation_entries == 1 &&
      secret_entries == 1 && epoch_entries == 1 && image_entries == 1 &&
      release_entries == 1 && wal_entries == 0)) ||
        fail 'Authenticated prior-release checksum manifest must contain each required schema-v2 payload exactly once.'
    [[ $oscar_state_sha =~ ^[0-9a-f]{64}$ && $epoch_expected_sha =~ ^[0-9a-f]{64}$ && $image_inv_expected_sha =~ ^[0-9a-f]{64}$ ]] ||
        fail 'Authenticated prior-release checksum entries are malformed.'

    # Bind epoch.json and image-inventory.txt cryptographically to the
    # HMAC-authenticated SHA256SUMS manifest before trusting any metadata field.
    object=$(backup_object_path "$root" epoch.json) || fail 'Backup epoch path validation failed.'
    actual_hash=$(sha256_file "$object") || fail 'Could not hash backup epoch.'
    [[ $actual_hash == "$epoch_expected_sha" ]] || fail 'Backup epoch checksum mismatch.'

    object=$(backup_object_path "$root" image-inventory.txt) || fail 'Backup image-inventory path validation failed.'
    actual_hash=$(sha256_file "$object") || fail 'Could not hash backup image inventory.'
    [[ $actual_hash == "$image_inv_expected_sha" ]] || fail 'Backup image-inventory checksum mismatch.'

    [[ $(wc -l <"$root/epoch.json" | tr -d '[:space:]') == 12 ]] ||
        fail 'Backup epoch must contain exactly the supported field set.'
    for epoch_key in format version backupEpochId backupId createdAt oscarVersion postgresLsn archiveRoot secrets state; do
        [[ $(grep -Ec "^[[:space:]]*\"${epoch_key}\"[[:space:]]*:" "$root/epoch.json") == 1 ]] ||
            fail "Backup epoch must contain exactly one $epoch_key field."
    done
    epoch_id=$(awk -F'"' '/"backupEpochId"/ {print $4; exit}' "$root/epoch.json")
    epoch_version=$(backup_epoch_version "$root")
    epoch_schema_version=$(backup_schema_version "$root")
    epoch_backup_id=$(awk -F'"' '/"backupId"/ {print $4; exit}' "$root/epoch.json")
    epoch_format=$(awk -F'"' '/"format"/ {print $4; exit}' "$root/epoch.json")
    epoch_state=$(awk -F'"' '/"state"/ {print $4; exit}' "$root/epoch.json")
    epoch_lsn=$(awk -F'"' '/"postgresLsn"/ {print $4; exit}' "$root/epoch.json")
    epoch_created_at=$(awk -F'"' '/"createdAt"/ {print $4; exit}' "$root/epoch.json")
    valid_uuid "$epoch_id" || fail 'Backup epoch manifest UUID is invalid.'
    [[ $epoch_format == oscar-backup-epoch && $epoch_schema_version == 2 &&
       $epoch_backup_id == "$backup_id" && $epoch_state == CREATED ]] ||
        fail 'Prior-release backup epoch identity, schema version, or creation state is invalid.'
    valid_release_version "$epoch_version" || fail 'Prior-release backup epoch OSCAR version is invalid.'
    [[ $epoch_version != "$required_release_version" ]] ||
        fail 'Backup epoch identifies the current OSCAR release rather than a prior release.'
    [[ $epoch_lsn =~ ^[0-9A-F]+/[0-9A-F]+$ ]] || fail 'Prior-release backup epoch PostgreSQL LSN is invalid.'
    [[ $epoch_created_at =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]] ||
        fail 'Prior-release backup epoch creation time is invalid.'

    validate_image_inventory "$root" false "$epoch_version" ||
        fail 'Prior-release backup image inventory validation failed.'

    marker="$root/VERIFIED"
    [[ -f $marker && ! -L $marker ]] || fail 'Prior-release VERIFIED marker is missing or unsafe.'
    owner=$(file_owner_id "$marker") || fail 'Cannot inspect prior-release VERIFIED marker owner.'
    mode=$(file_mode "$marker") || fail 'Cannot inspect prior-release VERIFIED marker permissions.'
    marker_value=$(sed -n '1p' "$marker") || fail 'Cannot read prior-release VERIFIED marker.'
    [[ $owner == ${EUID:-$(id -u)} && $mode == 600 &&
       $marker_value =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]] ||
        fail 'Prior-release VERIFIED marker is malformed or has unsafe ownership/permissions.'
    cmp -s -- "$marker" <(printf '%s\n' "$marker_value") ||
        fail 'Prior-release VERIFIED marker is not in canonical LF-terminated form.'
    validate_journal_confirmation_receipt "$root" "$backup_id" "$oscar_state_sha" "$image" ||
        fail 'Prior-release journal-confirmation receipt validation failed.'
}

# Return 0 only for a fully authenticated, accepted schema-v2 recovery point
# belonging to the current OSCAR release.
# Callers use the nonzero status to preserve and explain candidates rather than
# treating an authenticated immutable core as retention authorization:
#   10 = incomplete or unauthenticated core
#   11 = authenticated legacy schema-v1 recovery point
#   12 = authenticated schema-v2 core without valid acceptance sidecars
#   13 = authenticated, accepted schema-v2 recovery point from a prior OSCAR release
accepted_schema_v2_backup_for_cleanup() (
    local backup_id=$1 supplied_root=${2:-} verify_depth=${3:-metadata} root schema_version epoch_version marker marker_value owner mode oscar_state_sha oscar_state_count
    local verify_mode='read-only-cleanup'
    if [[ $verify_depth == full ]]; then
        verify_mode='read-only'
    fi
    valid_backup_id "$backup_id" || return 10
    if [[ -n $supplied_root ]]; then
        root=$supplied_root
    else
        root="$backup_dir/$backup_id"
    fi

    if [[ -f $root/epoch.json && ! -L $root/epoch.json ]]; then
        epoch_version=$(backup_epoch_version "$root" 2>/dev/null || true)
        if valid_release_version "$epoch_version" && [[ $epoch_version != "$required_release_version" ]]; then
            if (verify_prior_release_schema_v2_backup "$backup_id" "$root") >/dev/null 2>&1; then
                return 13
            fi
            return 10
        fi
    fi

    if [[ -n $supplied_root ]]; then
        (verify_backup "$backup_id" "$verify_mode" "$root") >/dev/null 2>&1 || return 10
    elif [[ ${_oscar_preverified_backup_id:-} == "$backup_id" &&
            ${_oscar_preverified_oscar_state_sha:-} =~ ^[0-9a-f]{64}$ ]]; then
        (verify_backup "$backup_id" read-only-preverified) >/dev/null 2>&1 || return 10
    else
        (verify_backup "$backup_id" "$verify_mode") >/dev/null 2>&1 || return 10
    fi
    schema_version=$(backup_schema_version "$root")
    [[ $schema_version == 2 ]] || return 11

    marker="$root/VERIFIED"
    [[ -f $marker && ! -L $marker ]] || return 12
    owner=$(file_owner_id "$marker") || return 12
    mode=$(file_mode "$marker") || return 12
    marker_value=$(sed -n '1p' "$marker") || return 12
    [[ $owner == ${EUID:-$(id -u)} && $mode == 600 &&
       $marker_value =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]] || return 12
    cmp -s -- "$marker" <(printf '%s\n' "$marker_value") || return 12
    oscar_state_count=$(awk '$2 == "./oscar-state.tar.gz" { count++ } END { print count + 0 }' "$root/SHA256SUMS")
    [[ $oscar_state_count == 1 ]] || return 12
    oscar_state_sha=$(awk '$2 == "./oscar-state.tar.gz" { print $1; exit }' "$root/SHA256SUMS")
    [[ $oscar_state_sha =~ ^[0-9a-f]{64}$ ]] || return 12
    (validate_journal_confirmation_receipt \
        "$root" "$backup_id" "$oscar_state_sha" "$(oscar_image)") >/dev/null 2>&1 || return 12
)

warn_preserved_backup_cleanup_candidate() {
    local path=$1 status=$2 prior_version
    case $status in
        10) printf 'WARNING: preserving incomplete or unauthenticated backup candidate for operator review: %s\n' "$path" >&2 ;;
        11) printf 'WARNING: preserving legacy schema-version-1 recovery point: %s\n' "$path" >&2 ;;
        12) printf 'WARNING: preserving authenticated but unaccepted schema-version-2 backup candidate for operator review: %s\n' "$path" >&2 ;;
        13)
            prior_version=$(backup_epoch_version "$path" 2>/dev/null || true)
            if valid_release_version "$prior_version"; then
                printf 'WARNING: preserving authenticated prior-release (%s) schema-version-2 recovery point for operator review/archival: %s\n' "$prior_version" "$path" >&2
            else
                printf 'WARNING: preserving authenticated prior-release schema-version-2 recovery point for operator review/archival: %s\n' "$path" >&2
            fi
            ;;
        *) printf 'WARNING: preserving backup candidate with unknown cleanup eligibility for operator review: %s\n' "$path" >&2 ;;
    esac
}

# Materialize a complete directory scan before callers classify or remove any
# entry. A producer behind process substitution can fail invisibly, which is
# unacceptable when an incomplete scan could make recovery appear unambiguous.
capture_checked_directory_entries() {
    local root=$1 output=$2 scope=${3:-direct}
    case $scope in
        direct)
            find "$root" -mindepth 1 -maxdepth 1 -print0 >"$output" ||
                fail "Could not enumerate backup directory safely: $root"
            ;;
        recursive)
            find "$root" -mindepth 1 -print0 >"$output" ||
                fail "Could not enumerate backup tree safely: $root"
            ;;
        *) fail "Unknown backup enumeration scope: $scope" ;;
    esac
}

cleanup_snapshot_sidecar_temps() (
    local root=$1 path name owner mode scratch entries temporary
    local -a temporaries=()
    assert_private_backup_snapshot_directory "$root"
    scratch=$(mktemp -d "${TMPDIR:-/tmp}/oscar-backup-sidecars.XXXXXX")
    cleanup_sidecars_scratch() { local rc=$?; set +e; trap '' HUP INT TERM; case $scratch in "${TMPDIR:-/tmp}"/oscar-backup-sidecars.*) rm -rf -- "$scratch" ;; esac; return "$rc"; }
    trap cleanup_sidecars_scratch EXIT
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM
    entries=$scratch/entries
    capture_checked_directory_entries "$root" "$entries"
    while IFS= read -r -d '' path; do
        name=${path##*/}
        case $name in
            .VERIFIED.*|.JOURNAL_CONFIRMED.*)
                [[ $name =~ ^\.(VERIFIED|JOURNAL_CONFIRMED)\.[A-Za-z0-9]{6}$ ]] ||
                    fail "Malformed backup acceptance temporary was preserved: $path"
                [[ -f $path && ! -L $path ]] ||
                    fail "Backup acceptance temporary is unsafe: $path"
                owner=$(file_owner_id "$path") || fail "Cannot inspect backup acceptance temporary owner: $path"
                mode=$(file_mode "$path") || fail "Cannot inspect backup acceptance temporary permissions: $path"
                [[ $owner == ${EUID:-$(id -u)} && $mode == 600 ]] ||
                    fail "Backup acceptance temporary must be administrator-owned with mode 0600: $path"
                temporaries+=("$path")
                ;;
        esac
    done <"$entries"
    for temporary in "${temporaries[@]}"; do
        rm -f -- "$temporary"
        fsync_path "$root"
    done
)

cleanup_noncurrent_backup_snapshots() (
    local current_id=$1 image=$2 allow_prior_release_current=${3:-false}
    local path name deleting owner mode backup_id cleanup_status current_status=0 prior_version superseded_prior_version scratch entries
    [[ $(validate_current_backup_pointer "$image") == "$current_id" ]] ||
        fail 'Refusing snapshot cleanup without an authenticated CURRENT pointer.'
    if accepted_schema_v2_backup_for_cleanup "$current_id"; then
        :
    else
        current_status=$?
        if ((current_status == 13)); then
            prior_version=$(backup_epoch_version "$backup_dir/$current_id" 2>/dev/null || true)
            if ! valid_release_version "$prior_version"; then
                prior_version='unknown'
            fi
            if [[ $allow_prior_release_current == true ]]; then
                printf 'NOTE: existing CURRENT snapshot %s belongs to prior OSCAR release %s; preserving it untouched until the new %s recovery point commits.\n' \
                    "$current_id" "$prior_version" "$required_release_version" >&2
                return 0
            fi
            fail "CURRENT snapshot $current_id belongs to prior OSCAR release $prior_version; destructive restore and same-release cleanup require an authenticated $required_release_version recovery point."
        fi
        fail 'Refusing snapshot cleanup because CURRENT is not a fully authenticated, accepted schema-version-2 recovery point.'
    fi
    scratch=$(mktemp -d "${TMPDIR:-/tmp}/oscar-backup-cleanup.XXXXXX")
    cleanup_backup_cleanup_scratch() { local rc=$?; set +e; trap '' HUP INT TERM; case $scratch in "${TMPDIR:-/tmp}"/oscar-backup-cleanup.*) rm -rf -- "$scratch" ;; esac; return "$rc"; }
    trap cleanup_backup_cleanup_scratch EXIT
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM
    entries=$scratch/entries
    capture_checked_directory_entries "$backup_dir" "$entries"
    cleanup_snapshot_sidecar_temps "$backup_dir/$current_id"
    while IFS= read -r -d '' path; do
        [[ -n $path ]] || continue
        name=${path##*/}
        if [[ $name =~ ^\.deleting-uncommitted-v2-([0-9]{8}T[0-9]{6}Z-[0-9a-f]{8})$ ]]; then
            backup_id=${BASH_REMATCH[1]}
            [[ $backup_id != "$current_id" ]] || fail 'CURRENT backup cannot be an uncommitted-v2 deletion candidate.'
            [[ ! -e $backup_dir/$backup_id && ! -L $backup_dir/$backup_id ]] ||
                fail "Both live and uncommitted-v2 deletion snapshots exist: $backup_id"
            [[ -d $path && ! -L $path ]] || fail "Uncommitted-v2 deletion tombstone is unsafe: $path"
            owner=$(file_owner_id "$path") || fail "Cannot inspect uncommitted-v2 deletion tombstone owner: $path"
            mode=$(file_mode "$path") || fail "Cannot inspect uncommitted-v2 deletion tombstone permissions: $path"
            [[ $owner == ${EUID:-$(id -u)} && $mode == 700 ]] ||
                fail "Uncommitted-v2 deletion tombstone must be administrator-owned with mode 0700: $path"
            printf 'WARNING: preserving legacy uncommitted schema-version-2 deletion tombstone for operator review: %s\n' "$path" >&2
            continue
        fi
        if [[ $name == .deleting-uncommitted-v2-* ]]; then
            fail "Malformed uncommitted-v2 deletion tombstone was preserved: $path"
        fi
        if [[ $name =~ ^\.deleting-([0-9]{8}T[0-9]{6}Z-[0-9a-f]{8})$ ]]; then
            backup_id=${BASH_REMATCH[1]}
            [[ $backup_id != "$current_id" ]] || fail 'CURRENT backup cannot be a deletion candidate.'
            [[ -d $path && ! -L $path ]] || fail "Backup deletion tombstone is unsafe: $path"
            owner=$(file_owner_id "$path") || fail "Cannot inspect backup deletion tombstone owner: $path"
            mode=$(file_mode "$path") || fail "Cannot inspect backup deletion tombstone permissions: $path"
            [[ $owner == ${EUID:-$(id -u)} && $mode == 700 ]] ||
                fail "Backup deletion tombstone must be administrator-owned with mode 0700: $path"
            if accepted_schema_v2_backup_for_cleanup "$backup_id" "$path"; then
                rm -rf -- "$path"
                fsync_path "$backup_dir"
            else
                cleanup_status=$?
                if ((cleanup_status == 13)); then
                    prior_version=$(backup_epoch_version "$path" 2>/dev/null || true)
                    rm -rf -- "$path"
                    fsync_path "$backup_dir"
                    if valid_release_version "$prior_version"; then
                        printf 'Removed superseded authenticated prior-release (%s) schema-version-2 backup tombstone: %s\n' "$prior_version" "$backup_id"
                    else
                        printf 'Removed superseded authenticated prior-release schema-version-2 backup tombstone: %s\n' "$backup_id"
                    fi
                else
                    warn_preserved_backup_cleanup_candidate "$path" "$cleanup_status"
                fi
            fi
            continue
        fi
        if [[ $name == .deleting-* && $name != .deleting-partial-* ]]; then
            fail "Malformed backup deletion tombstone was preserved: $path"
        fi
        if [[ $name =~ ^[0-9]{8}T[0-9]{6}Z-[0-9a-f]{8}\.partial$ ]]; then
            continue
        fi
        if [[ $name =~ ^[0-9]{8}T ]] && ! valid_backup_id "$name"; then
            fail "Malformed backup snapshot candidate was preserved: $path"
        fi
        valid_backup_id "$name" || continue
        [[ $name != "$current_id" ]] || continue
        superseded_prior_version=''
        if accepted_schema_v2_backup_for_cleanup "$name"; then
            :
        else
            cleanup_status=$?
            if ((cleanup_status == 13)); then
                superseded_prior_version=$(backup_epoch_version "$path" 2>/dev/null || true)
            else
                warn_preserved_backup_cleanup_candidate "$path" "$cleanup_status"
                continue
            fi
        fi
        deleting="$backup_dir/.deleting-$name"
        [[ ! -e $deleting && ! -L $deleting ]] || fail "Backup deletion staging path already exists: $deleting"
        mv -- "$path" "$deleting"
        fsync_path "$backup_dir"
        rm -rf -- "$deleting"
        fsync_path "$backup_dir"
        if [[ -n $superseded_prior_version ]]; then
            if valid_release_version "$superseded_prior_version"; then
                printf 'Removed superseded authenticated prior-release (%s) schema-version-2 backup: %s\n' "$superseded_prior_version" "$name"
            else
                printf 'Removed superseded authenticated prior-release schema-version-2 backup: %s\n' "$name"
            fi
        fi
    done <"$entries"
)

cleanup_uncommitted_schema_v2_snapshots() (
    local image=$1 path name backup_id final deleting owner mode cleanup_status accepted_count scratch entries index
    local -a accepted_ids=() accepted_paths=() legacy_ids=() legacy_paths=()
    scratch=$(mktemp -d "${TMPDIR:-/tmp}/oscar-backup-recovery.XXXXXX")
    cleanup_backup_recovery_scratch() { local rc=$?; set +e; trap '' HUP INT TERM; case $scratch in "${TMPDIR:-/tmp}"/oscar-backup-recovery.*) rm -rf -- "$scratch" ;; esac; return "$rc"; }
    trap cleanup_backup_recovery_scratch EXIT
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM
    entries=$scratch/entries
    capture_checked_directory_entries "$backup_dir" "$entries"
    while IFS= read -r -d '' path; do
        [[ -n $path ]] || continue
        name=${path##*/}
        if [[ $name =~ ^\.deleting-uncommitted-v2-([0-9]{8}T[0-9]{6}Z-[0-9a-f]{8})$ ]]; then
            backup_id=${BASH_REMATCH[1]}
            final="$backup_dir/$backup_id"
            [[ ! -e $final && ! -L $final ]] ||
                fail "Both live and uncommitted-v2 deletion snapshots exist without CURRENT: $backup_id"
            [[ -d $path && ! -L $path ]] || fail "Uncommitted-v2 deletion tombstone is unsafe: $path"
            owner=$(file_owner_id "$path") || fail "Cannot inspect uncommitted-v2 deletion tombstone owner: $path"
            mode=$(file_mode "$path") || fail "Cannot inspect uncommitted-v2 deletion tombstone permissions: $path"
            [[ $owner == ${EUID:-$(id -u)} && $mode == 700 ]] ||
                fail "Uncommitted-v2 deletion tombstone must be administrator-owned with mode 0700: $path"
            printf 'WARNING: preserving legacy uncommitted schema-version-2 deletion tombstone for operator review: %s\n' "$path" >&2
            continue
        fi
        if [[ $name == .deleting-uncommitted-v2-* ]]; then
            fail "Malformed uncommitted-v2 deletion tombstone was preserved: $path"
        fi
        if [[ $name =~ ^\.deleting-([0-9]{8}T[0-9]{6}Z-[0-9a-f]{8})$ ]]; then
            backup_id=${BASH_REMATCH[1]}
            final="$backup_dir/$backup_id"
            [[ ! -e $final && ! -L $final ]] ||
                fail "Both live and deleting backup snapshots exist without CURRENT: $backup_id"
            [[ -d $path && ! -L $path ]] || fail "Backup deletion tombstone is unsafe: $path"
            owner=$(file_owner_id "$path") || fail "Cannot inspect backup deletion tombstone owner: $path"
            mode=$(file_mode "$path") || fail "Cannot inspect backup deletion tombstone permissions: $path"
            [[ $owner == ${EUID:-$(id -u)} && $mode == 700 ]] ||
                fail "Backup deletion tombstone must be administrator-owned with mode 0700: $path"
            if accepted_schema_v2_backup_for_cleanup "$backup_id" "$path" full; then
                accepted_ids+=("$backup_id")
                accepted_paths+=("$path")
            else
                cleanup_status=$?
                if ((cleanup_status == 11)); then
                    # Defer the recovery rename until the complete scan proves
                    # there is no ambiguous set of accepted schema-v2 points.
                    legacy_ids+=("$backup_id")
                    legacy_paths+=("$path")
                else
                    warn_preserved_backup_cleanup_candidate "$path" "$cleanup_status"
                fi
            fi
            continue
        fi
        if [[ $name == .deleting-* && $name != .deleting-partial-* ]]; then
            fail "Malformed backup deletion tombstone was preserved: $path"
        fi
        if [[ $name =~ ^[0-9]{8}T[0-9]{6}Z-[0-9a-f]{8}\.partial$ ]]; then
            continue
        fi
        if [[ $name =~ ^[0-9]{8}T ]] && ! valid_backup_id "$name"; then
            fail "Malformed backup snapshot candidate was preserved: $path"
        fi
        valid_backup_id "$name" || continue
        deleting="$backup_dir/.deleting-$name"
        [[ ! -e $deleting && ! -L $deleting ]] ||
            fail "Both live and deleting backup snapshots exist without CURRENT: $name"
        [[ ! -e $backup_dir/.deleting-uncommitted-v2-$name &&
           ! -L $backup_dir/.deleting-uncommitted-v2-$name ]] ||
            fail "Both live and uncommitted-v2 deletion snapshots exist without CURRENT: $name"
        if accepted_schema_v2_backup_for_cleanup "$name" '' full; then
            accepted_ids+=("$name")
            accepted_paths+=("$path")
        else
            cleanup_status=$?
            warn_preserved_backup_cleanup_candidate "$path" "$cleanup_status"
            continue
        fi
    done <"$entries"

    accepted_count=${#accepted_ids[@]}
    if ((accepted_count > 1)); then
        printf 'WARNING: preserving multiple authenticated accepted schema-version-2 recovery points because CURRENT is missing.\n' >&2
        fail 'Cannot reconstruct CURRENT unambiguously; operator review is required.'
    fi
    for ((index = 0; index < ${#legacy_ids[@]}; index++)); do
        backup_id=${legacy_ids[index]}
        path=${legacy_paths[index]}
        final="$backup_dir/$backup_id"
        [[ ! -e $final && ! -L $final ]] ||
            fail "Refusing to overwrite a live backup while restoring legacy recovery point: $final"
        mv -- "$path" "$final"
        fsync_path "$backup_dir"
        printf 'WARNING: restored and preserved legacy schema-version-1 recovery point: %s\n' "$final" >&2
    done
    if ((accepted_count == 1)); then
        backup_id=${accepted_ids[0]}
        path=${accepted_paths[0]}
        final="$backup_dir/$backup_id"
        if [[ $path != "$final" ]]; then
            [[ ! -e $final && ! -L $final ]] ||
                fail "Refusing to overwrite a live backup while restoring accepted recovery point: $final"
            mv -- "$path" "$final"
            fsync_path "$backup_dir"
        fi
        cleanup_snapshot_sidecar_temps "$final"
        write_current_backup_pointer "$backup_id" "$image"
        printf 'Recovered authenticated CURRENT pointer for accepted schema-version-2 backup: %s\n' "$backup_id"
    fi
)

cleanup_abandoned_single_backup_staging() (
    local path name backup_id owner group mode scratch entries
    scratch=$(mktemp -d "${TMPDIR:-/tmp}/oscar-backup-staging.XXXXXX")
    cleanup_backup_staging_scratch() { local rc=$?; set +e; trap '' HUP INT TERM; case $scratch in "${TMPDIR:-/tmp}"/oscar-backup-staging.*) rm -rf -- "$scratch" ;; esac; return "$rc"; }
    trap cleanup_backup_staging_scratch EXIT
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM
    entries=$scratch/entries
    capture_checked_directory_entries "$backup_dir" "$entries"
    while IFS= read -r -d '' path; do
        name=${path##*/}
        case $name in
            .journal-confirm-*|.restore-payload-*)
                [[ $name =~ ^\.(journal-confirm|restore-payload)-([0-9]{8}T[0-9]{6}Z-[0-9a-f]{8})\.[A-Za-z0-9]{6}$ ]] ||
                    fail "Malformed backup recovery scratch entry was preserved: $path"
                [[ -d $path && ! -L $path ]] || fail "Backup recovery scratch entry is unsafe: $path"
                owner=$(file_owner_id "$path") || fail "Cannot inspect backup recovery scratch owner: $path"
                group=$(file_group_id "$path") || fail "Cannot inspect backup recovery scratch group: $path"
                mode=$(file_mode "$path") || fail "Cannot inspect backup recovery scratch permissions: $path"
                [[ $owner == ${EUID:-$(id -u)} &&
                   ($mode == 700 || ($name == .journal-confirm-* && $mode == 710 && $group == 10001)) ]] ||
                    fail "Backup recovery scratch has an unrecognized owner, group, or mode: $path"
                rm -rf -- "$path"
                fsync_path "$backup_dir"
                ;;
            .CURRENT.tmp.*)
                [[ $name =~ ^\.CURRENT\.tmp\.[A-Za-z0-9]{6}$ ]] ||
                    fail "Malformed CURRENT staging entry was preserved: $path"
                [[ -f $path && ! -L $path ]] || fail "Abandoned CURRENT staging entry is unsafe: $path"
                owner=$(file_owner_id "$path") || fail "Cannot inspect abandoned CURRENT staging owner: $path"
                mode=$(file_mode "$path") || fail "Cannot inspect abandoned CURRENT staging permissions: $path"
                [[ $owner == ${EUID:-$(id -u)} && $mode == 600 ]] ||
                    fail "Abandoned CURRENT staging entry must be administrator-owned with mode 0600: $path"
                rm -f -- "$path"
                fsync_path "$backup_dir"
                ;;
            *.partial)
                backup_id=${name%.partial}
                valid_backup_id "$backup_id" || fail "Malformed backup partial was preserved: $path"
                [[ -d $path && ! -L $path ]] || fail "Abandoned backup staging entry is unsafe: $path"
                owner=$(file_owner_id "$path") || fail "Cannot inspect abandoned backup staging owner: $path"
                mode=$(file_mode "$path") || fail "Cannot inspect abandoned backup staging permissions: $path"
                [[ $owner == ${EUID:-$(id -u)} && $mode == 700 ]] ||
                    fail "Abandoned backup staging entry must be administrator-owned with mode 0700: $path"
                printf 'WARNING: preserving incomplete backup staging candidate for operator review: %s\n' "$path" >&2
                ;;
            .deleting-partial-*)
                backup_id=${name#.deleting-partial-}
                valid_backup_id "$backup_id" || fail "Malformed deleting backup partial was preserved: $path"
                [[ -d $path && ! -L $path ]] || fail "Abandoned backup deletion staging entry is unsafe: $path"
                owner=$(file_owner_id "$path") || fail "Cannot inspect abandoned backup deletion staging owner: $path"
                mode=$(file_mode "$path") || fail "Cannot inspect abandoned backup deletion staging permissions: $path"
                [[ $owner == ${EUID:-$(id -u)} && $mode == 700 ]] ||
                    fail "Abandoned backup deletion staging entry must be administrator-owned with mode 0700: $path"
                printf 'WARNING: preserving interrupted partial-backup deletion tombstone for operator review: %s\n' "$path" >&2
                ;;
            .CURRENT.tmp*) fail "Malformed CURRENT staging entry was preserved: $path" ;;
        esac
    done <"$entries"
)

recover_single_backup_state() {
    local pointer="$backup_dir/CURRENT" image=$1 allow_prior_release_current=${2:-true} current_id
    if [[ -e $pointer || -L $pointer ]]; then
        current_id=$(validate_current_backup_pointer "$image") || return 1
        cleanup_noncurrent_backup_snapshots "$current_id" "$image" "$allow_prior_release_current" || return 1
    else
        cleanup_uncommitted_schema_v2_snapshots "$image" || return 1
    fi
    cleanup_abandoned_single_backup_staging || return 1
}

assert_private_backup_snapshot_directory() {
    local root=$1 owner mode
    [[ ${root%/*} == "$backup_dir" && -d $root && ! -L $root ]] ||
        fail "Backup snapshot must be a direct, non-link directory below the configured backup root: $root"
    owner=$(file_owner_id "$root") || fail "Cannot inspect backup snapshot owner: $root"
    mode=$(file_mode "$root") || fail "Cannot inspect backup snapshot permissions: $root"
    [[ $owner == ${EUID:-$(id -u)} && $mode == 700 ]] ||
        fail "Backup snapshot must be administrator-owned with mode 0700: $root"
}

backup_object_path() {
    local root=$1 relative=$2 root_real parent_relative parent_real candidate resolved
    valid_relative_path "$relative" || fail "Unsafe backup checksum path: $relative"
    root_real=$(realpath "$root") || fail "Backup root is unavailable: $root"
    case $relative in */*) parent_relative=${relative%/*} ;; *) parent_relative=. ;; esac
    parent_real=$(realpath "$root/$parent_relative") || fail "Backup object parent is unavailable: $relative"
    case "$parent_real/" in "$root_real/"|"$root_real"/*/) ;; *) fail "Backup object escapes its root: $relative" ;; esac
    candidate="$parent_real/${relative##*/}"
    [[ -f $candidate && ! -L $candidate ]] || fail "Backup object is missing or not a regular file: $relative"
    resolved=$(realpath "$candidate") || fail "Backup object cannot be resolved: $relative"
    case "$resolved" in "$root_real"/*) ;; *) fail "Backup object escapes its root: $relative" ;; esac
    printf '%s' "$resolved"
}

validate_backup_manifest_inventory() (
    local root=$1 scratch manifest_paths actual_paths filesystem_entries line relative entry owner mode
    scratch=$(mktemp -d "${TMPDIR:-/tmp}/oscar-backup-inventory.XXXXXX") ||
        fail 'Could not create backup manifest inventory scratch directory.'
    cleanup_manifest_inventory_scratch() { local rc=$?; set +e; trap '' HUP INT TERM; case $scratch in "${TMPDIR:-/tmp}"/oscar-backup-inventory.*) rm -rf -- "$scratch" ;; esac; return "$rc"; }
    trap cleanup_manifest_inventory_scratch EXIT
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM
    manifest_paths=$scratch/manifest
    actual_paths=$scratch/actual
    filesystem_entries=$scratch/filesystem
    : >"$manifest_paths" || fail 'Could not initialize manifest path list.'
    : >"$actual_paths" || fail 'Could not initialize actual path list.'
    while IFS= read -r line || [[ -n $line ]]; do
        [[ ${line:64:4} == '  ./' ]] || fail "Invalid checksum entry: $line"
        relative=${line:68}
        valid_relative_path "$relative" || fail "Unsafe backup checksum path: $relative"
        printf '%s\n' "$relative" >>"$manifest_paths"
    done <"$root/SHA256SUMS"
    [[ -z $(sort "$manifest_paths" | uniq -d) ]] || fail 'Authenticated checksum manifest contains duplicate paths.'
    capture_checked_directory_entries "$root" "$filesystem_entries" recursive ||
        fail 'Could not enumerate backup directory entries.'
    while IFS= read -r -d '' entry; do
        if [[ -L $entry || (! -f $entry && ! -d $entry) ]]; then
            fail "Backup contains a symbolic link or non-regular entry: ${entry#"$root"/}"
        fi
        relative=${entry#"$root"/}
        if [[ $relative == .VERIFIED.* || $relative == .JOURNAL_CONFIRMED.* ]]; then
            [[ $relative =~ ^\.(VERIFIED|JOURNAL_CONFIRMED)\.[A-Za-z0-9]{6}$ ]] ||
                fail "Malformed backup acceptance temporary was preserved: $relative"
            [[ -f $entry ]] || fail "Backup acceptance temporary is unsafe: $relative"
            owner=$(file_owner_id "$entry") || fail "Cannot inspect backup acceptance temporary owner: $relative"
            mode=$(file_mode "$entry") || fail "Cannot inspect backup acceptance temporary permissions: $relative"
            [[ $owner == ${EUID:-$(id -u)} && $mode == 600 ]] ||
                fail "Backup acceptance temporary must be administrator-owned with mode 0600: $relative"
            continue
        fi
        [[ -f $entry ]] || continue
        case $relative in VERIFIED|JOURNAL_CONFIRMED|SHA256SUMS|SHA256SUMS.hmac) continue ;; esac
        valid_relative_path "$relative" || fail "Unsafe backup filesystem path: $relative"
        printf '%s\n' "$relative" >>"$actual_paths"
    done <"$filesystem_entries"
    sort -u "$manifest_paths" -o "$manifest_paths" ||
        fail 'Could not sort authenticated backup manifest paths.'
    sort -u "$actual_paths" -o "$actual_paths" ||
        fail 'Could not sort actual backup filesystem paths.'
    cmp -s "$manifest_paths" "$actual_paths" ||
        fail 'Authenticated checksum manifest does not exactly cover every backup payload file.'
)

archive_object_path() {
    local relative=$1 allow_missing=${2:-false} root_real parent_relative parent_real candidate resolved
    valid_relative_path "$relative" || fail "Catalog contains unsafe object path: $relative"
    root_real=$(realpath "$archive_dir") || fail "Archive root is unavailable: $archive_dir"
    case $relative in */*) parent_relative=${relative%/*} ;; *) parent_relative=. ;; esac
    parent_real=$(realpath "$archive_dir/$parent_relative") ||
        fail "Archive object parent is unavailable: $relative"
    case "$parent_real/" in "$root_real/"|"$root_real"/*/) ;; *) fail "Archive object escapes the configured root: $relative" ;; esac
    candidate="$parent_real/${relative##*/}"
    if [[ -e $candidate || -L $candidate ]]; then
        [[ -f $candidate && ! -L $candidate ]] || fail "Archive object is not a regular, non-symlink file: $relative"
        resolved=$(realpath "$candidate") || fail "Archive object cannot be resolved: $relative"
        case "$resolved" in "$root_real"/*) ;; *) fail "Archive object escapes the configured root: $relative" ;; esac
        printf '%s' "$resolved"
    elif [[ $allow_missing == true ]]; then
        printf '%s' "$candidate"
    else
        fail "Archive object is missing: $relative"
    fi
}

sha256_file() {
    if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | awk '{print $1}';
    else shasum --algorithm 256 "$1" | awk '{print $1}'; fi
}

readonly _oscar_builtin_archive_object_path_def=$(declare -f archive_object_path)
readonly _oscar_builtin_sha256_file_def=$(declare -f sha256_file)
readonly _oscar_builtin_validate_backup_archive_members_def=$(declare -f validate_backup_archive_members)
readonly _oscar_builtin_validate_release_config_archive_def=$(declare -f validate_release_config_archive)

file_mtime_epoch() {
    if stat -c %Y "$1" >/dev/null 2>&1; then stat -c %Y "$1"; else stat -f %m "$1"; fi
}

audit_archive_filesystem() (
    local reject_partials=${1:-false}
    local root_real entry relative modified now failures=0 fresh_partials=0 scan_failures=0 unreg_count=0 scan_counts=''
    local catalog_file scan_file find_file find_lines_file unregistered_file raw_catalog_file
    root_real=$(realpath "$archive_dir") || fail "Archive root is unavailable: $archive_dir"
    [[ -d $root_real && ! -L $archive_dir ]] || fail "Archive root is not a regular directory: $archive_dir"
    scratch=$(mktemp -d "${TMPDIR:-/tmp}/oscar-archive-audit.XXXXXX")
    catalog_file=$scratch/catalog
    scan_file=$scratch/scan
    find_file=$scratch/find
    find_lines_file=$scratch/find-lines
    unregistered_file=$scratch/unregistered
    raw_catalog_file=$scratch/catalog-read
    : >"$catalog_file"
    : >"$scan_file"
    : >"$find_file"
    : >"$find_lines_file"
    cleanup_audit_scratch() {
        trap '' HUP INT TERM
        case $scratch in "${TMPDIR:-/tmp}"/oscar-archive-audit.*) rm -rf -- "$scratch" ;; esac
    }
    trap cleanup_audit_scratch EXIT
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM

    load_catalog_paths() {
        : >"$raw_catalog_file"
        psql_admin --quiet --tuples-only --no-align --command \
            "SELECT relative_path FROM oscar_archive_object WHERE state IN ('ACTIVE','DELETING') ORDER BY relative_path;" \
            >"$raw_catalog_file"
        LC_ALL=C awk '
            BEGIN {
                d = "[0-9]"; d2 = d d; d4 = d2 d2
                h = "[0-9a-fA-F]"; h4 = h h h h; h8 = h4 h4; h12 = h8 h4
                date_re = d4 "-" d2 "-" d2
                uuid_re = h8 "-" h4 "-" h4 "-" h4 "-" h12
                rel_re = "^[A-Za-z0-9][A-Za-z0-9._/+=-]*$"
                obj_re = "^datasets/observations/date=" date_re "/profile=[A-Za-z0-9_-]+/generation-" uuid_re "\\.(parquet|schemas\\.json\\.gz|manifest\\.json)$"
            }
            $0 == "" { next }
            {
                if ($0 !~ rel_re || substr($0, 1, 1) == "/" || index($0, "//") > 0 || index("/" $0 "/", "/../") > 0 || $0 !~ obj_re) {
                    printf "ERROR: Catalog contains an object path outside the approved archive layout: %s\n", $0 > "/dev/stderr"
                    exit 2
                }
                print $0
            }
        ' "$raw_catalog_file" >>"$catalog_file" ||
            fail 'Catalog contains an object path outside the approved archive layout.'
    }

    load_catalog_paths
    now=$(date +%s)
    # Do not feed find through process substitution: failures in that producer are
    # otherwise invisible to set -e and could make an incomplete scan look clean.
    if find "$root_real" -maxdepth 0 -printf '' >/dev/null 2>&1; then
        find "$root_real" -mindepth 1 -printf '%y\t%T@\t%P\0' >"$find_file"
        # Convert NUL record separators to LF and remap any embedded LF inside
        # filenames to 0x1F (rejected by rel_re) so POSIX/mawk handles every
        # entry in one O(N) pass without NUL truncation or newline injection.
        LC_ALL=C tr '\000\012' '\012\037' <"$find_file" >"$find_lines_file"
        scan_counts=$(LC_ALL=C awk \
            -v root_real="$root_real" \
            -v reject_partials="$reject_partials" \
            -v now="$now" \
            -v scan_file="$scan_file" '
            BEGIN {
                d = "[0-9]"; d2 = d d; d4 = d2 d2
                h = "[0-9a-fA-F]"; h4 = h h h h; h8 = h4 h4; h12 = h8 h4
                date_re = d4 "-" d2 "-" d2
                uuid_re = h8 "-" h4 "-" h4 "-" h4 "-" h12
                rel_re = "^[A-Za-z0-9][A-Za-z0-9._/+=-]*$"
                dir_date_re = "^datasets/observations/date=" date_re "$"
                dir_prof_re = "^datasets/observations/date=" date_re "/profile=[A-Za-z0-9_-]+$"
                obj_re = "^datasets/observations/date=" date_re "/profile=[A-Za-z0-9_-]+/generation-" uuid_re "\\.(parquet|schemas\\.json\\.gz|manifest\\.json)$"
                partial_re = "^datasets/observations/date=" date_re "/profile=[A-Za-z0-9_-]+/generation-" uuid_re "\\.(parquet|schemas\\.json\\.gz|manifest\\.json)\\.partial.*$"
                mtime_re = "^-?[0-9]+(\\.[0-9]+)?$"
                failures = 0
                fresh = 0
            }
            {
                t1 = index($0, "\t")
                if (t1 < 2) {
                    printf "Unsafe archive filesystem entry record\n" > "/dev/stderr"
                    failures++
                    next
                }
                rest = substr($0, t1 + 1)
                t2 = index(rest, "\t")
                if (t2 < 2) {
                    printf "Unsafe archive filesystem entry record\n" > "/dev/stderr"
                    failures++
                    next
                }
                ftype = substr($0, 1, t1 - 1)
                mtime_str = substr(rest, 1, t2 - 1)
                rel = substr(rest, t2 + 1)
                entry = root_real "/" rel
                if (ftype != "f" && ftype != "d") {
                    printf "Unsafe non-regular archive entry: %s\n", entry > "/dev/stderr"
                    failures++
                    next
                }
                if (rel == ".oscar-storage-root") {
                    if (ftype != "f") {
                        printf "Archive root identity marker is not a regular file: %s\n", entry > "/dev/stderr"
                        failures++
                    }
                    next
                }
                if (rel !~ rel_re || substr(rel, 1, 1) == "/" || index(rel, "//") > 0 || index("/" rel "/", "/../") > 0) {
                    printf "Unsafe archive filesystem path: %s\n", entry > "/dev/stderr"
                    failures++
                    next
                }
                if (ftype == "d") {
                    if (!(rel == "datasets" || rel == "datasets/observations" || rel ~ dir_date_re || rel ~ dir_prof_re)) {
                        printf "Archive directory is outside the approved datasets layout: %s\n", rel > "/dev/stderr"
                        failures++
                    }
                    next
                }
                base = rel
                sub(/^.*\//, "", base)
                if (index(base, ".partial") > 0) {
                    if (rel !~ partial_re) {
                        printf "Archive partial is outside the approved generation-object layout: %s\n", rel > "/dev/stderr"
                        failures++
                        next
                    }
                    if (reject_partials == "true") {
                        printf "Archive partial exists while writers are quiesced: %s\n", rel > "/dev/stderr"
                        failures++
                        next
                    }
                    if (mtime_str !~ mtime_re) {
                        printf "ERROR: Cannot read archive partial modification time: %s\n", entry > "/dev/stderr"
                        exit 3
                    }
                    split(mtime_str, mp, ".")
                    modified = mp[1] + 0
                    if (now - modified >= 7200) {
                        printf "Stale archive partial (at least two hours old): %s\n", rel > "/dev/stderr"
                        failures++
                    } else {
                        printf "Archive partial is still within the two-hour in-progress window: %s\n", rel > "/dev/stderr"
                        fresh++
                    }
                    next
                }
                if (rel !~ obj_re) {
                    printf "Archive file is outside the approved generation-object layout: %s\n", rel > "/dev/stderr"
                    failures++
                    next
                }
                print rel > scan_file
            }
            END {
                printf "%d %d\n", failures + 0, fresh + 0
            }
        ' "$find_lines_file") || fail 'Archive filesystem audit failed.'
        read -r scan_failures fresh_partials <<<"$scan_counts"
        failures=$((failures + scan_failures))
    else
        find "$root_real" -mindepth 1 -print0 >"$find_file"
        while IFS= read -r -d '' entry; do
            if [[ -L $entry || (! -f $entry && ! -d $entry) ]]; then
                printf 'Unsafe non-regular archive entry: %s\n' "$entry" >&2
                failures=$((failures + 1))
                continue
            fi
            relative=${entry#"$root_real"/}
            if [[ $relative == .oscar-storage-root ]]; then
                [[ -f $entry ]] || {
                    printf 'Archive root identity marker is not a regular file: %s\n' "$entry" >&2
                    failures=$((failures + 1))
                }
                continue
            fi
            valid_relative_path "$relative" || {
                printf 'Unsafe archive filesystem path: %s\n' "$entry" >&2
                failures=$((failures + 1))
                continue
            }
            if [[ -d $entry ]]; then
                valid_archive_directory_path "$relative" || {
                    printf 'Archive directory is outside the approved datasets layout: %s\n' "$relative" >&2
                    failures=$((failures + 1))
                }
                continue
            fi
            case ${entry##*/} in
                *.partial*)
                    valid_archive_partial_path "$relative" || {
                        printf 'Archive partial is outside the approved generation-object layout: %s\n' "$relative" >&2
                        failures=$((failures + 1))
                        continue
                    }
                    if [[ $reject_partials == true ]]; then
                        printf 'Archive partial exists while writers are quiesced: %s\n' "$relative" >&2
                        failures=$((failures + 1))
                        continue
                    fi
                    modified=$(file_mtime_epoch "$entry") || fail "Cannot read archive partial modification time: $entry"
                    if ((now - modified >= 7200)); then
                        printf 'Stale archive partial (at least two hours old): %s\n' "$relative" >&2
                        failures=$((failures + 1))
                    else
                        printf 'Archive partial is still within the two-hour in-progress window: %s\n' "$relative" >&2
                        fresh_partials=$((fresh_partials + 1))
                    fi
                    continue
                    ;;
            esac
            valid_archive_object_path "$relative" || {
                printf 'Archive file is outside the approved generation-object layout: %s\n' "$relative" >&2
                failures=$((failures + 1))
                continue
            }
            printf '%s\n' "$relative" >>"$scan_file"
        done <"$find_file"
    fi

    # A generation may commit between the first catalog read and the scan. Merge a
    # second read so a just-activated final object is not misreported as an orphan.
    load_catalog_paths
    LC_ALL=C sort -u "$catalog_file" -o "$catalog_file"
    LC_ALL=C sort -u "$scan_file" -o "$scan_file"
    LC_ALL=C comm -23 "$scan_file" "$catalog_file" >"$unregistered_file"
    unreg_count=$(LC_ALL=C awk '
        $0 != "" {
            printf "Unregistered archive object: %s\n", $0 > "/dev/stderr"
            n++
        }
        END { printf "%d\n", n + 0 }
    ' "$unregistered_file")
    failures=$((failures + unreg_count))
    ((failures == 0)) || fail "$failures archive filesystem reconciliation failure(s); no files were changed"
    ((fresh_partials == 0)) || printf '%s recent archive partial(s) reported but not treated as stale.\n' "$fresh_partials"
)

prepare_storage_directories() {
    require_admin
    local mode root kind marker specification
    local -a roots
    if (($#)); then
        fail "Unknown prepare-directories option: $1"
    fi
    mode=$(configured_backup_mode)
    validate_storage_path_shape OSCAR_ARCHIVE_DIR "$archive_dir"
    assert_safe_creatable_directory_path "$archive_dir"
    mkdir -p "$archive_dir"
    roots=("$archive_dir|archive")
    if [[ $mode == single ]]; then
        validate_storage_path_shape OSCAR_BACKUP_DIR "$backup_dir"
        assert_safe_creatable_directory_path "$backup_dir"
        mkdir -p "$backup_dir"
        roots+=("$backup_dir|backup")
        validate_storage_directories
    else
        validate_archive_directory
    fi
    # Reject every unsafe, foreign, or unclaimed nonempty root before changing
    # ownership or mode on any path.
    for specification in "${roots[@]}"; do
        IFS='|' read -r root kind <<<"$specification"
        marker="$root/.oscar-storage-root"
        if [[ -e $marker || -L $marker ]]; then
            assert_storage_root_identity "$root" "$kind"
        elif [[ -n $(find "$root" -mindepth 1 -maxdepth 1 -print -quit) ]]; then
            fail "Nonempty $kind storage root is unclaimed and has no .oscar-storage-root identity marker: $root"
        fi
    done
    # The release images use stable numeric IDs (OSCAR 10001, PostgreSQL 999).
    # Backup payloads include operational data. Only root may traverse the backup tree.
    chown 0:10001 "$archive_dir"
    chmod 1770 "$archive_dir"
    claim_storage_root "$archive_dir" archive
    if [[ $mode == single ]]; then
        chown 0:0 "$backup_dir"
        chmod 0700 "$backup_dir"
        claim_storage_root "$backup_dir" backup
        assert_storage_root_identities
    else
        assert_archive_root_identity
    fi
}

postgres_image_major_version() {
    local image=$1 major
    major=$(docker image inspect "$image" --format '{{range .Config.Env}}{{println .}}{{end}}' 2>/dev/null |
        awk -F= '$1 == "PG_MAJOR" { print $2; exit }' | tr -d '\r[:space:]')
    [[ $major =~ ^[1-9][0-9]*$ ]] || return 1
    printf '%s' "$major"
}

postgres_container_major_version() {
    local container=$1 major
    # Inspect the container's own Config.Env rather than its .Image manifest:
    # under Docker 29+ containerd image store, a same-tag rebuild can GC the
    # old image manifest while the existing container is still running/stopped.
    major=$(docker inspect "$container" --format '{{range .Config.Env}}{{println .}}{{end}}' 2>/dev/null |
        awk -F= '$1 == "PG_MAJOR" { print $2; exit }' | tr -d '\r[:space:]')
    [[ $major =~ ^[1-9][0-9]*$ ]] || return 1
    printf '%s' "$major"
}

postgres_volume_major_version() {
    local helper_image=$1 volume=${2:-oscar_postgres_data} version
    version=$(docker run --rm --network none --read-only --cap-drop ALL --security-opt no-new-privileges \
        --user 999:999 --entrypoint sh --volume "$volume:/var/lib/postgresql:ro" "$helper_image" -eu -c '
            if [ -f /var/lib/postgresql/PG_VERSION ]; then
                printf "LEGACY_FLAT_LAYOUT"
                exit 0
            fi
            # Check interrupted side-by-side upgrade rollback directories BEFORE accepting
            # any single numbered cluster directory (a crash after initdb leaves BOTH
            # .oscar-rollback-<old> and <new>/docker/PG_VERSION present).
            for rb_dir in /var/lib/postgresql/.oscar-rollback-[0-9]*; do
                [ -e "$rb_dir" ] || continue
                rb_name=${rb_dir#/var/lib/postgresql/.oscar-rollback-}
                rb_ver_file="$rb_dir/docker/PG_VERSION"
                if [ ! -f "$rb_ver_file" ]; then
                    printf "INTERRUPTED_UPGRADE_INCOMPLETE:%s" "$rb_name"
                    exit 0
                fi
                rb_major=$(tr -d "[:space:]" <"$rb_ver_file")
                if [ "$rb_name" != "$rb_major" ]; then
                    printf "MISMATCH:.oscar-rollback-%s:%s" "$rb_name" "$rb_major"
                    exit 0
                fi
                printf "INTERRUPTED_UPGRADE:%s" "$rb_major"
                exit 0
            done
            found=""
            count=0
            for ver_file in /var/lib/postgresql/[0-9]*/docker/PG_VERSION; do
                [ -f "$ver_file" ] || continue
                dir_major=${ver_file#/var/lib/postgresql/}
                dir_major=${dir_major%%/docker/PG_VERSION}
                file_major=$(tr -d "[:space:]" <"$ver_file")
                if [ "$dir_major" != "$file_major" ]; then
                    printf "MISMATCH:%s:%s" "$dir_major" "$file_major"
                    exit 0
                fi
                found=$file_major
                count=$((count + 1))
            done
            if [ "$count" -gt 1 ]; then
                printf "MULTIPLE_CLUSTERS"
            elif [ "$count" -eq 1 ]; then
                printf "%s" "$found"
            fi
        ')
    printf '%s' "$version"
}

find_local_postgres_image_for_major() {
    local wanted_major=$1 id ref candidate_major has_postgis fallback=''
    while IFS='|' read -r id ref; do
        [[ -n $id ]] || continue
        candidate_major=$(postgres_image_major_version "$id" || true)
        [[ $candidate_major == "$wanted_major" ]] || continue
        has_postgis=$(docker image inspect "$id" --format '{{range .Config.Env}}{{println .}}{{end}}' 2>/dev/null |
            awk -F= '$1 == "POSTGIS_MAJOR" && $2 != "" { found=1 } END { print found+0 }')
        [[ $has_postgis == 1 ]] || continue
        case $ref in
            oscar-postgis:*|*/oscar-postgis:*) printf '%s' "$id"; return 0 ;;
            postgis/postgis:*|*/postgis/postgis:*|ghcr.io/ornl/postgis:*) [[ -n $fallback ]] || fallback=$id ;;
            *) [[ -n $fallback ]] || fallback=$id ;;
        esac
    done < <(docker image ls --no-trunc --format '{{.ID}}|{{.Repository}}:{{.Tag}}' 2>/dev/null)
    [[ -n $fallback ]] || return 1
    printf '%s' "$fallback"
}

rollback_side_by_side_postgres_upgrade() {
    local target_major=$1 expected_source_major=$2 helper_image=$3 data_vol=${4:-oscar_postgres_data}
    printf 'Rolling back side-by-side PostgreSQL %s -> %s upgrade (instant zero-copy rename restore of PG %s)...\n' \
        "$expected_source_major" "$target_major" "$expected_source_major" >&2
    docker run --rm --network none --read-only --cap-drop ALL --security-opt no-new-privileges \
        --user 999:999 --entrypoint sh \
        --volume "$data_vol:/var/lib/postgresql" \
        "$helper_image" -eu -c '
            target_major=$1
            source_major=$2
            rm -rf -- "/var/lib/postgresql/$target_major"
            if [ -d "/var/lib/postgresql/.oscar-rollback-$source_major" ] && [ ! -e "/var/lib/postgresql/$source_major" ]; then
                mv -- "/var/lib/postgresql/.oscar-rollback-$source_major" "/var/lib/postgresql/$source_major"
            fi
            sync -f /var/lib/postgresql 2>/dev/null || sync
            src_dir="/var/lib/postgresql/$source_major/docker"
            [ -f "$src_dir/PG_VERSION" ] && [ -f "$src_dir/global/pg_control" ] || {
                echo "Source PostgreSQL cluster directory is incomplete after rollback: $src_dir" >&2
                exit 1
            }
            actual=$(tr -d "[:space:]" <"$src_dir/PG_VERSION")
            [ "$actual" = "$source_major" ] || {
                echo "Source PG_VERSION ($actual) does not match expected ($source_major) after rollback." >&2
                exit 1
            }
        ' rollback-pg "$target_major" "$expected_source_major"
    printf 'Zero-copy rollback complete: %s retains untouched PostgreSQL %s cluster.\n' "$data_vol" "$expected_source_major" >&2
}

remove_superseded_postgres_major_dir() {
    local old_major=$1 expected_target_major=$2 helper_image=$3 data_vol=${4:-oscar_postgres_data}
    docker run --rm --network none --read-only --cap-drop ALL --security-opt no-new-privileges \
        --user 999:999 --entrypoint sh \
        --volume "$data_vol:/var/lib/postgresql" \
        "$helper_image" -eu -c '
            old_major=$1
            target_major=$2
            [ "$old_major" != "$target_major" ] || exit 1
            tgt_ver="/var/lib/postgresql/$target_major/docker/PG_VERSION"
            [ -f "$tgt_ver" ] && [ "$(tr -d "[:space:]" <"$tgt_ver")" = "$target_major" ] || {
                echo "Refusing to remove superseded PG $old_major: target PG $target_major is not verified." >&2
                exit 1
            }
            rm -rf -- "/var/lib/postgresql/.oscar-rollback-$old_major" "/var/lib/postgresql/$old_major"
            sync -f /var/lib/postgresql 2>/dev/null || sync
        ' cleanup-old-pg "$old_major" "$expected_target_major"
}

wait_postgres_container_ready() {
    local container=$1 bootstrap_pw_file=$2 require_marker=${3:-false} attempt first_start second_start
    for attempt in $(seq 1 90); do
        if [[ $(docker inspect --format '{{.State.Running}}' "$container" 2>/dev/null || true) != true ]]; then
            docker logs --tail 40 "$container" >&2 || true
            return 1
        fi
        if [[ $require_marker == true ]]; then
            docker exec "$container" sh -eu -c 'test -f "${PGDATA:?PGDATA is required}/.oscar-data-checksum-init"' >/dev/null 2>&1 || {
                sleep 1
                continue
            }
        fi
        if docker exec "$container" pg_isready --host=127.0.0.1 --port=5432 --username=oscar_bootstrap --dbname=gis >/dev/null 2>&1; then
            first_start=$(docker exec "$container" sh -eu -c '
                PGPASSWORD=$(head -n 1 /run/secrets/postgres_bootstrap_password | tr -d "\r\n")
                export PGPASSWORD
                psql --set=ON_ERROR_STOP=1 --quiet --tuples-only --no-align \
                    --host=127.0.0.1 --port=5432 --username=oscar_bootstrap --dbname=gis \
                    --command "SELECT pg_postmaster_start_time();"
            ' 2>/dev/null || true)
            if [[ -n $first_start ]]; then
                if [[ $require_marker != true ]]; then
                    return 0
                fi
                sleep 2
                second_start=$(docker exec "$container" sh -eu -c '
                    PGPASSWORD=$(head -n 1 /run/secrets/postgres_bootstrap_password | tr -d "\r\n")
                    export PGPASSWORD
                    psql --set=ON_ERROR_STOP=1 --quiet --tuples-only --no-align \
                        --host=127.0.0.1 --port=5432 --username=oscar_bootstrap --dbname=gis \
                        --command "SELECT pg_postmaster_start_time();"
                ' 2>/dev/null || true)
                if [[ -n $second_start && $first_start == "$second_start" ]]; then
                    return 0
                fi
            fi
        fi
        sleep 1
    done
    docker logs --tail 40 "$container" >&2 || true
    return 1
}

pg_upgrade_stage_volume=''
pg_upgrade_source_major=''
pg_upgrade_target_major=''
pg_upgrade_active_target_cid=''
pg_upgrade_active_ephemeral_source_cid=''
pg_upgrade_active_source_cid=''
pg_upgrade_active_source_was_running=false
pg_upgrade_active_rollback_armed=false
pg_upgrade_active_image=''
pg_upgrade_active_stage_vol=''
pg_upgrade_active_cluster_major=''
pg_upgrade_active_target_major=''
pg_upgrade_active_data_vol='oscar_postgres_data'

cleanup_pg_upgrade_on_exit() {
    local status=$?
    set +e
    trap '' HUP INT TERM
    if ((status != 0)); then
        [[ -z $pg_upgrade_active_target_cid ]] || docker rm -f "$pg_upgrade_active_target_cid" >/dev/null 2>&1 || true
        [[ -z $pg_upgrade_active_ephemeral_source_cid ]] || docker rm -f "$pg_upgrade_active_ephemeral_source_cid" >/dev/null 2>&1 || true
        if [[ $pg_upgrade_active_rollback_armed == true && -n $pg_upgrade_active_target_major && -n $pg_upgrade_active_image && -n $pg_upgrade_active_cluster_major ]]; then
            rollback_side_by_side_postgres_upgrade \
                "$pg_upgrade_active_target_major" "$pg_upgrade_active_cluster_major" \
                "$pg_upgrade_active_image" "${pg_upgrade_active_data_vol:-oscar_postgres_data}" || true
            if [[ $pg_upgrade_active_source_was_running == true && -n $pg_upgrade_active_source_cid && -z $pg_upgrade_active_ephemeral_source_cid ]]; then
                docker start "$pg_upgrade_active_source_cid" >/dev/null 2>&1 || true
            fi
        fi
        [[ -z $pg_upgrade_active_stage_vol ]] || docker volume rm -f "$pg_upgrade_active_stage_vol" >/dev/null 2>&1 || true
    fi
    return "$status"
}

upgrade_postgres_major_if_needed() {
    local pg_image target_major cluster_major source_cid='' source_image='' source_was_running=false
    local ephemeral_source_cid='' target_cid='' ts stage_vol
    local bootstrap_pw_file="$script_dir/secrets/postgres-bootstrap-password.txt"
    local app_pw_file="$script_dir/secrets/oscar-db-password.txt"
    local data_vol='oscar_postgres_data' compose_project='oscar'
    if $storage_test_mode; then
        data_vol=${OSCAR_TEST_PG_DATA_VOLUME:-oscar_postgres_data}
        compose_project=${OSCAR_TEST_PG_PROJECT:-oscar}
        [[ -z ${OSCAR_TEST_PG_SECRETS_DIR:-} ]] || {
            bootstrap_pw_file="$OSCAR_TEST_PG_SECRETS_DIR/postgres-bootstrap-password.txt"
            app_pw_file="$OSCAR_TEST_PG_SECRETS_DIR/oscar-db-password.txt"
        }
    fi

    pg_upgrade_stage_volume=''
    pg_upgrade_source_major=''
    pg_upgrade_target_major=''
    pg_upgrade_active_target_cid=''
    pg_upgrade_active_ephemeral_source_cid=''
    pg_upgrade_active_source_cid=''
    pg_upgrade_active_source_was_running=false
    pg_upgrade_active_rollback_armed=false
    pg_upgrade_active_image=''
    pg_upgrade_active_stage_vol=''
    pg_upgrade_active_cluster_major=''
    pg_upgrade_active_target_major=''
    pg_upgrade_active_data_vol=$data_vol

    pg_image=$(postgres_image)
    require_local_image "$pg_image"
    target_major=$(postgres_image_major_version "$pg_image") ||
        fail "Could not determine PG_MAJOR from target PostGIS image: $pg_image"

    cluster_major=$(postgres_volume_major_version "$pg_image" "$data_vol")
    if [[ $cluster_major == LEGACY_FLAT_LAYOUT ]]; then
        fail "PostgreSQL data volume uses a pre-4.0 flat layout (/var/lib/postgresql/PG_VERSION). OSCAR 4.0.0+ requires a clean install ('oscar init') using the native versioned PGDATA layout (/var/lib/postgresql/<major>/docker)."
    fi
    if [[ $cluster_major == INTERRUPTED_UPGRADE:* ]]; then
        local rb_major=${cluster_major#INTERRUPTED_UPGRADE:}
        fail "PostgreSQL data volume ($data_vol) contains an interrupted major-version upgrade rollback directory (/var/lib/postgresql/.oscar-rollback-$rb_major). Refusing to start or continue automatically. Inspect $data_vol, remove any incomplete numbered cluster directory (do not assume it matches PG $target_major), move /var/lib/postgresql/.oscar-rollback-$rb_major back to /var/lib/postgresql/$rb_major, and retry upgrade — or restore from a verified backup."
    fi
    if [[ $cluster_major == INTERRUPTED_UPGRADE_INCOMPLETE:* ]]; then
        local rb_name=${cluster_major#INTERRUPTED_UPGRADE_INCOMPLETE:}
        fail "PostgreSQL data volume ($data_vol) contains an incomplete rollback directory (/var/lib/postgresql/.oscar-rollback-$rb_name without docker/PG_VERSION). Refusing to start or upgrade until inspected or restored from a verified backup."
    fi
    if [[ -z $cluster_major ]]; then
        printf 'PostgreSQL data volume is uninitialized; target PostgreSQL %s will initialize on startup.\n' "$target_major"
        return 0
    fi
    [[ $cluster_major =~ ^[1-9][0-9]*$ ]] ||
        fail "PostgreSQL data volume contains an invalid or inconsistent versioned cluster layout: $cluster_major"

    if ((cluster_major == target_major)); then
        printf 'PostgreSQL cluster is already at major version %s; no major-version migration needed.\n' "$target_major"
        return 0
    fi
    if ((cluster_major > target_major)); then
        fail "PostgreSQL data volume is major version $cluster_major, which is newer than target image major version $target_major. Refusing downgrade."
    fi

    heading "Upgrading PostgreSQL cluster side-by-side from major version $cluster_major to $target_major (zero-copy rollback-safe)"
    [[ -s $bootstrap_pw_file ]] || fail "Missing PostgreSQL bootstrap password secret: $bootstrap_pw_file"
    [[ -s $app_pw_file ]] || fail "Missing OSCAR database password secret: $app_pw_file"

    pg_upgrade_active_image=$pg_image
    pg_upgrade_active_cluster_major=$cluster_major
    pg_upgrade_active_target_major=$target_major

    local existing_pg_cid=''
    existing_pg_cid=$(docker ps -aq \
        --filter "label=com.docker.compose.project=$compose_project" \
        --filter label=com.docker.compose.service=postgres \
        --filter label=com.docker.compose.oneoff=False | head -n 1 || true)
    if [[ -n $existing_pg_cid ]]; then
        if [[ $(postgres_container_major_version "$existing_pg_cid" || true) == "$cluster_major" ]]; then
            source_cid=$existing_pg_cid
        fi
    fi

    ts=$(date -u +%Y%m%d%H%M%S)
    stage_vol="oscar_pg_upgrade_stage_${ts}_$$"
    target_cid="oscar-pg-upgrade-target-${ts}-$$"
    pg_upgrade_active_stage_vol=$stage_vol
    pg_upgrade_active_target_cid=$target_cid
    trap cleanup_pg_upgrade_on_exit EXIT
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM

    if [[ -n $source_cid ]]; then
        pg_upgrade_active_source_cid=$source_cid
        if [[ $(docker inspect --format '{{.State.Running}}' "$source_cid" 2>/dev/null || true) == true ]]; then
            source_was_running=true
            pg_upgrade_active_source_was_running=true
            printf 'Using running PostgreSQL %s container (%s) for logical export...\n' "$cluster_major" "${source_cid:0:12}"
        else
            printf 'Starting existing PostgreSQL %s container (%s) for logical export...\n' "$cluster_major" "${source_cid:0:12}"
            docker start "$source_cid" >/dev/null
        fi
    else
        if [[ -n $existing_pg_cid ]] && [[ $(docker inspect --format '{{.State.Running}}' "$existing_pg_cid" 2>/dev/null || true) == true ]]; then
            docker stop --timeout 60 "$existing_pg_cid" >/dev/null
        fi
        docker run --rm --network none --read-only --cap-drop ALL --security-opt no-new-privileges \
            --user 999:999 --entrypoint sh --volume "$data_vol:/var/lib/postgresql:ro" "$pg_image" -eu -c \
            'if [ -e "/var/lib/postgresql/$1/docker/postmaster.pid" ]; then echo "Refusing to start temporary PostgreSQL engine while postmaster.pid is still present." >&2; exit 1; fi' \
            pid-check "$cluster_major"
        source_image=$(find_local_postgres_image_for_major "$cluster_major" || true)
        [[ -n $source_image ]] ||
            fail "PostgreSQL data volume is major version $cluster_major, target is $target_major, and neither a PG $cluster_major container nor a local PG $cluster_major PostGIS image is available. Preserve oscar_postgres_data, load or start the prior PG $cluster_major OSCAR release image, and retry upgrade."
        ephemeral_source_cid="oscar-pg-upgrade-src-${ts}-$$"
        pg_upgrade_active_ephemeral_source_cid=$ephemeral_source_cid
        printf 'Starting temporary PostgreSQL %s engine for logical export...\n' "$cluster_major"
        docker run --detach --name "$ephemeral_source_cid" --network none --read-only \
            --user 999:999 --cap-drop ALL --security-opt no-new-privileges --shm-size 256m \
            --tmpfs /tmp:rw,noexec,nosuid,nodev \
            --tmpfs /var/run/postgresql:rw,noexec,nosuid,nodev,uid=999,gid=999,mode=0770 \
            --env "PGDATA=/var/lib/postgresql/${cluster_major}/docker" \
            --volume "$data_vol:/var/lib/postgresql" \
            --volume "$bootstrap_pw_file:/run/secrets/postgres_bootstrap_password:ro" \
            "$source_image" postgres -c archive_mode=off >/dev/null
        source_cid=$ephemeral_source_cid
    fi

    wait_postgres_container_ready "$source_cid" "$bootstrap_pw_file" false ||
        fail "Source PostgreSQL $cluster_major engine did not become ready for logical export."

    docker volume create "$stage_vol" >/dev/null
    # Mount the fresh empty stage volume once at /var/lib/postgresql so Docker's
    # copy-up automatically inherits postgres:postgres (999:999) mode 0700 with zero root helpers.
    docker run --rm --network none --read-only --user 999:999 --cap-drop ALL \
        --security-opt no-new-privileges --entrypoint sh \
        --volume "$stage_vol:/var/lib/postgresql" \
        "$pg_image" -eu -c 'find /var/lib/postgresql -mindepth 1 -maxdepth 1 -exec rm -rf -- {} +; test -w /var/lib/postgresql'

    # Check filesystem headroom (>= 3x source PGDATA or 1 GiB minimum) before initializing side-by-side target.
    docker run --rm --network none --read-only --cap-drop ALL --security-opt no-new-privileges \
        --user 999:999 --entrypoint sh \
        --volume "$data_vol:/var/lib/postgresql:ro" \
        --volume "$stage_vol:/stage" \
        "$pg_image" -eu -c '
            source_major=$1
            used_kb=$(du -sk "/var/lib/postgresql/$source_major" | awk "{print \$1}")
            avail_data_kb=$(df -Pk /var/lib/postgresql | awk "NR==2 {print \$4}")
            avail_stage_kb=$(df -Pk /stage | awk "NR==2 {print \$4}")
            avail_kb=$avail_data_kb
            [ "$avail_stage_kb" -lt "$avail_kb" ] && avail_kb=$avail_stage_kb
            need_kb=$((used_kb * 3))
            [ "$need_kb" -lt 1048576 ] && need_kb=1048576
            if [ "$avail_kb" -lt "$need_kb" ]; then
                printf "Insufficient free space for side-by-side PostgreSQL upgrade: need %s KiB, available %s KiB.\n" "$need_kb" "$avail_kb" >&2
                exit 1
            fi
            printf "PostgreSQL upgrade space check passed: cluster=%s KiB, required=%s KiB, available=%s KiB.\n" "$used_kb" "$need_kb" "$avail_kb"
        ' space-check "$cluster_major"

    # Export globals, filtered TOC, exact per-table row counts, and custom-format dump using PG target tools.
    docker run --rm --network "container:$source_cid" --read-only --cap-drop ALL --security-opt no-new-privileges \
        --tmpfs /tmp:rw,noexec,nosuid,nodev --user 999:999 \
        --entrypoint /usr/local/bin/oscar-upgrade-pg-cluster \
        --volume "$stage_vol:/stage" \
        --volume "$bootstrap_pw_file:/run/secrets/postgres_bootstrap_password:ro" \
        "$pg_image" dump "$cluster_major" /stage

    # Cleanly shut down source PG cluster; /var/lib/postgresql/<cluster_major>/docker stays untouched on disk.
    printf 'Stopping PostgreSQL %s cleanly before initializing side-by-side PostgreSQL %s...\n' "$cluster_major" "$target_major"
    docker stop --timeout 60 "$source_cid" >/dev/null
    if [[ -n $ephemeral_source_cid ]]; then
        docker rm -f "$ephemeral_source_cid" >/dev/null 2>&1 || true
        ephemeral_source_cid=''
        pg_upgrade_active_ephemeral_source_cid=''
    fi

    local running_pg=''
    running_pg=$(docker ps -q \
        --filter "label=com.docker.compose.project=$compose_project" \
        --filter label=com.docker.compose.service=postgres \
        --filter label=com.docker.compose.oneoff=False || true)
    [[ -z $running_pg ]] || fail "Refusing to initialize side-by-side PostgreSQL $target_major while source PostgreSQL container is still running: $running_pg"

    # Arm instant zero-copy rollback before creating /var/lib/postgresql/<target_major>.
    pg_upgrade_active_rollback_armed=true

    printf 'Initializing side-by-side PostgreSQL %s cluster at /var/lib/postgresql/%s/docker (data_checksums=on, scram-sha-256)...\n' \
        "$target_major" "$target_major"
    docker run --rm --network none --read-only --cap-drop ALL --security-opt no-new-privileges \
        --user 999:999 --entrypoint sh \
        --volume "$data_vol:/var/lib/postgresql" \
        "$pg_image" -eu -c '
            source_major=$1
            target_major=$2
            [ ! -e "/var/lib/postgresql/$source_major/docker/postmaster.pid" ] || {
                echo "Refusing to proceed: source postmaster.pid is still present." >&2; exit 1
            }
            [ -f "/var/lib/postgresql/$source_major/docker/PG_VERSION" ] &&
            [ "$(tr -d "[:space:]" <"/var/lib/postgresql/$source_major/docker/PG_VERSION")" = "$source_major" ] || {
                echo "Source PostgreSQL cluster PG_VERSION verification failed." >&2; exit 1
            }
            rm -rf -- "/var/lib/postgresql/$target_major" "/var/lib/postgresql/.oscar-rollback-$source_major"
            mv -- "/var/lib/postgresql/$source_major" "/var/lib/postgresql/.oscar-rollback-$source_major"
            install -d -m 0700 "/var/lib/postgresql/$target_major" "/var/lib/postgresql/$target_major/docker"
            sync -f /var/lib/postgresql 2>/dev/null || sync
        ' prepare-target "$cluster_major" "$target_major"

    docker run --detach --name "$target_cid" --network none --read-only \
        --user 999:999 --cap-drop ALL --security-opt no-new-privileges --shm-size 256m \
        --tmpfs /tmp:rw,noexec,nosuid,nodev \
        --tmpfs /var/run/postgresql:rw,noexec,nosuid,nodev,uid=999,gid=999,mode=0770 \
        --env "PGDATA=/var/lib/postgresql/${target_major}/docker" \
        --env POSTGRES_DB=gis \
        --env POSTGRES_USER=oscar_bootstrap \
        --env POSTGRES_PASSWORD_FILE=/run/secrets/postgres_bootstrap_password \
        --env OSCAR_DB_PASSWORD_FILE=/run/secrets/oscar_db_password \
        --env POSTGRES_INITDB_ARGS='--data-checksums --auth-local=scram-sha-256 --auth-host=scram-sha-256 -c max_parallel_workers_per_gather=0 -c max_parallel_workers=0' \
        --volume "$data_vol:/var/lib/postgresql" \
        --volume "$bootstrap_pw_file:/run/secrets/postgres_bootstrap_password:ro" \
        --volume "$app_pw_file:/run/secrets/oscar_db_password:ro" \
        "$pg_image" postgres \
            -c password_encryption=scram-sha-256 \
            -c max_connections=100 \
            -c shared_buffers=512MB \
            -c max_wal_size=4GB \
            -c archive_mode=off \
            -c shared_preload_libraries=pg_stat_statements >/dev/null

    wait_postgres_container_ready "$target_cid" "$bootstrap_pw_file" true ||
        fail "Target PostgreSQL $target_major container failed initialization."

    if [[ ${OSCAR_TEST_FAIL_PG_UPGRADE_AFTER_INIT:-0} == 1 ]]; then
        fail 'Simulated PostgreSQL major-upgrade failure (OSCAR_TEST_FAIL_PG_UPGRADE_AFTER_INIT=1) to prove automatic zero-copy rollback.'
    fi

    docker run --rm --network "container:$target_cid" --read-only --cap-drop ALL --security-opt no-new-privileges \
        --tmpfs /tmp:rw,noexec,nosuid,nodev --user 999:999 \
        --entrypoint /usr/local/bin/oscar-upgrade-pg-cluster \
        --volume "$stage_vol:/stage" \
        --volume "$bootstrap_pw_file:/run/secrets/postgres_bootstrap_password:ro" \
        --volume "$app_pw_file:/run/secrets/oscar_db_password:ro" \
        "$pg_image" restore /stage

    printf 'Refreshing PostgreSQL %s planner statistics (vacuumdb --analyze-in-stages --jobs=2)...\n' "$target_major"
    docker run --rm --network "container:$target_cid" --read-only --cap-drop ALL --security-opt no-new-privileges \
        --tmpfs /tmp:rw,noexec,nosuid,nodev --user 999:999 \
        --entrypoint sh \
        --volume "$bootstrap_pw_file:/run/secrets/postgres_bootstrap_password:ro" \
        "$pg_image" -eu -c '
            PGPASSWORD=$(cat /run/secrets/postgres_bootstrap_password)
            export PGPASSWORD
            exec vacuumdb --host=127.0.0.1 --port=5432 --username=oscar_bootstrap --dbname=gis --analyze-in-stages --jobs=2 --quiet
        ' </dev/null

    docker stop --timeout 60 "$target_cid" >/dev/null
    docker rm -f "$target_cid" >/dev/null 2>&1 || true
    pg_upgrade_active_target_cid=''

    docker run --rm --network none --read-only --cap-drop ALL --security-opt no-new-privileges \
        --user 999:999 --entrypoint sh --volume "$data_vol:/var/lib/postgresql:ro" "$pg_image" -eu -c \
        '[ -f "/var/lib/postgresql/$1/docker/PG_VERSION" ] && [ "$(tr -d "[:space:]" <"/var/lib/postgresql/$1/docker/PG_VERSION")" = "$1" ]' \
        verify-target "$target_major" || fail "Post-migration PG_VERSION verification failed."

    # Keep /var/lib/postgresql/<cluster_major> untouched until compose up --wait verifies all services healthy!
    pg_upgrade_active_rollback_armed=false
    trap - EXIT HUP INT TERM
    pg_upgrade_stage_volume=$stage_vol
    pg_upgrade_source_major=$cluster_major
    pg_upgrade_target_major=$target_major
}

upgrade_persistent_state() {
    # Keep the deployment-scoped storage-administration lock for the complete
    # offline transition so backups/restores cannot interleave during upgrade.
    heading 'Preparing persistent OSCAR state for this release'
    compose stop gateway
    compose stop oscar

    upgrade_postgres_major_if_needed

    cleanup_pg_post_upgrade_on_exit() {
        local status=$?
        set +e
        trap '' HUP INT TERM
        if ((status != 0)) && [[ -n $pg_upgrade_source_major && -n $pg_upgrade_target_major ]]; then
            printf 'ERROR: Release startup failed after PostgreSQL %s -> %s upgrade; performing instant zero-copy rollback.\n' \
                "$pg_upgrade_source_major" "$pg_upgrade_target_major" >&2
            stop_deployment_ordered >/dev/null 2>&1 || true
            rollback_side_by_side_postgres_upgrade \
                "$pg_upgrade_target_major" "$pg_upgrade_source_major" "$(postgres_image)" oscar_postgres_data || true
            [[ -z $pg_upgrade_stage_volume ]] || docker volume rm -f "$pg_upgrade_stage_volume" >/dev/null 2>&1 || true
        fi
        return "$status"
    }
    if [[ -n $pg_upgrade_source_major && -n $pg_upgrade_target_major ]]; then
        trap cleanup_pg_post_upgrade_on_exit EXIT
        trap 'exit 129' HUP
        trap 'exit 130' INT
        trap 'exit 143' TERM
    fi

    compose config --quiet
    # All release-local bind sources change when an upgrade is extracted into
    # a clean directory. Recreate every service without renewing named volumes
    # so mounts and Compose provenance point at this exact release.
    compose up --detach --force-recreate --no-build --pull never --wait --wait-timeout 240

    if [[ -n $pg_upgrade_source_major && -n $pg_upgrade_target_major ]]; then
        trap - EXIT HUP INT TERM
        remove_superseded_postgres_major_dir \
            "$pg_upgrade_source_major" "$pg_upgrade_target_major" "$(postgres_image)" oscar_postgres_data
        [[ -z $pg_upgrade_stage_volume ]] || docker volume rm -f "$pg_upgrade_stage_volume" >/dev/null 2>&1 || true
        printf 'PostgreSQL major-version upgrade %s -> %s verified and active across all services (superseded PG %s directory removed).\n' \
            "$pg_upgrade_source_major" "$pg_upgrade_target_major" "$pg_upgrade_source_major"
        printf 'Note: physical pg_basebackup snapshots from PostgreSQL %s are tied to that major version; take a fresh backup after upgrade if backups are enabled.\n' \
            "$pg_upgrade_source_major"
    fi
    cleanup_orphaned_usb_stage_volumes >/dev/null 2>&1 || true
}

build_daily_journal_extract_allowlist() {
    local image=$1 allowlist_file=$2
    : >"$allowlist_file"
    chmod 0600 "$allowlist_file"
    # Derive the exact allowlist that DailyFileBackupConfirmationCli inspects
    # from the quiesced live state volume (never extracting unrelated retained
    # media or 10-year historical daily CSVs onto scratch disk).
    docker run --rm --network none --read-only --cap-drop ALL --security-opt no-new-privileges \
        --workdir / --user 10001:10001 --entrypoint sh \
        --volume oscar_oscar_state:/var/lib/oscar:ro "$image" -eu -c '
        cfg=/var/lib/oscar/config.json
        root_dir=files
        journal_dir=.dailyfile-journal
        pub_dir=dailyfiles
        if [ -f "$cfg" ] && [ ! -L "$cfg" ]; then
            parsed=$(LC_ALL=C awk '\''
                BEGIN { RS = "\0"; FS = "" }
                {
                    text = $0
                    idx = index(text, "com.botts.impl.service.dailyfile.DailyFileJournalService")
                    if (idx == 0) exit 0
                    start = idx
                    while (start > 1 && substr(text, start, 1) != "{") start--
                    depth = 0; in_str = 0; esc = 0; end = length(text)
                    for (i = start; i <= length(text); i++) {
                        c = substr(text, i, 1)
                        if (in_str) {
                            if (esc) { esc = 0 }
                            else if (c == "\\") { esc = 1 }
                            else if (c == "\"") { in_str = 0 }
                        } else {
                            if (c == "\"") { in_str = 1 }
                            else if (c == "{") { depth++ }
                            else if (c == "}") { depth--; if (depth == 0) { end = i; break } }
                        }
                    }
                    block = substr(text, start, end - start + 1)
                    r = extract(block, "rootDirectory")
                    j = extract(block, "journalDirectory")
                    p = extract(block, "publicationDirectory")
                    printf "%s|%s|%s\n", r, j, p
                }
                function extract(s, key, pat, pos, rest) {
                    pat = "\"" key "\"[[:space:]]*:[[:space:]]*\"[^\"]*\""
                    if (match(s, pat)) {
                        rest = substr(s, RSTART, RLENGTH)
                        sub("^.*:[[:space:]]*\"", "", rest)
                        sub("\"$", "", rest)
                        return rest
                    }
                    return ""
                }
            '\'' "$cfg" 2>/dev/null || true)
            if [ -n "$parsed" ]; then
                IFS="|" read -r parsed_root parsed_journal parsed_pub <<EOF
$parsed
EOF
                [ -n "${parsed_root:-}" ] && root_dir=$parsed_root
                [ -n "${parsed_journal:-}" ] && journal_dir=$parsed_journal
                [ -n "${parsed_pub:-}" ] && pub_dir=$parsed_pub
            fi
        fi
        case "$root_dir" in
            /var/lib/oscar) root_dir="" ;;
            /var/lib/oscar/*) root_dir=${root_dir#/var/lib/oscar/} ;;
            /*) exit 1 ;;
        esac
        root_dir=${root_dir#./}; root_dir=${root_dir%/}
        journal_dir=${journal_dir#./}; journal_dir=${journal_dir%/}
        pub_dir=${pub_dir#./}; pub_dir=${pub_dir%/}
        if [ -n "$root_dir" ]; then
            storage_rel=$root_dir
            journal_rel="$root_dir/$journal_dir"
            pub_rel="$root_dir/$pub_dir"
        else
            storage_rel=""
            journal_rel=$journal_dir
            pub_rel=$pub_dir
        fi
        [ -n "$storage_rel" ] && printf "%s\n" "$storage_rel"
        printf "%s\n%s/*\n%s\n" "$journal_rel" "$journal_rel" "$pub_rel"
        ledger_root="/var/lib/oscar/$journal_rel/ledger"
        if [ -d "$ledger_root" ] && [ ! -L "$ledger_root" ]; then
            find "$ledger_root" -mindepth 2 -maxdepth 2 -type f -name "*.json" -print |
                while IFS= read -r ledger_file; do
                    LC_ALL=C awk -v pub="$pub_rel" '\''
                        BEGIN { RS = "\0" }
                        {
                            st = extract($0, "state")
                            if (st != "PUBLISHED") exit 0
                            day = extract($0, "day")
                            csv = extract($0, "dataFile")
                            man = extract($0, "manifestFile")
                            if (csv != "" && man != "") {
                                if (day ~ /^[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]$/) {
                                    yyyy = substr(day, 1, 4); mm = substr(day, 6, 2)
                                    printf "%s/%s/%s/%s\n", pub, yyyy, mm, csv
                                    printf "%s/%s/%s/%s\n", pub, yyyy, mm, man
                                }
                                printf "%s/%s\n", pub, csv
                                printf "%s/%s\n", pub, man
                            }
                        }
                        function extract(s, key, pat, rest) {
                            pat = "\"" key "\"[[:space:]]*:[[:space:]]*\"[^\"]*\""
                            if (match(s, pat)) {
                                rest = substr(s, RSTART, RLENGTH)
                                sub("^.*:[[:space:]]*\"", "", rest)
                                sub("\"$", "", rest)
                                return rest
                            }
                            return ""
                        }
                    '\'' "$ledger_file"
                done
        fi
    ' >"$allowlist_file" 2>/dev/null || true
    if [[ ! -s $allowlist_file ]]; then
        printf 'files\nfiles/.dailyfile-journal\nfiles/.dailyfile-journal/*\nfiles/dailyfiles\n' >"$allowlist_file"
    fi
}

confirm_daily_journal_backup() (
    backup_id=$1; root=$2; image=$3; oscar_state_sha=$4; prevalidated_snapshot=${5:-}
    resume_oscar=false; resume_gateway=false
    [[ $oscar_state_sha =~ ^[0-9a-f]{64}$ ]] || fail 'Authenticated oscar-state.tar.gz SHA-256 is missing.'
    use_prevalidated=false
    allowlist_file=''
    if [[ -n $prevalidated_snapshot && -d $prevalidated_snapshot && ! -L $prevalidated_snapshot &&
          ${_oscar_preverified_backup_id:-} == "$backup_id" &&
          ${_oscar_preverified_oscar_state_sha:-} == "$oscar_state_sha" &&
          ${_oscar_preverified_journal_snapshot:-} == "$prevalidated_snapshot" ]]; then
        use_prevalidated=true
        snapshot=$prevalidated_snapshot
    else
        snapshot=$(mktemp -d "$backup_dir/.journal-confirm-$backup_id.XXXXXX")
        chmod 0700 "$snapshot"
        allowlist_file=$(mktemp "${TMPDIR:-/tmp}/oscar-journal-allowlist.XXXXXX")
    fi
    cleanup_journal_confirmation() {
        local status=$?
        if [[ -n $allowlist_file ]]; then
            rm -f -- "$allowlist_file"
        fi
        case $snapshot in "$backup_dir"/.journal-confirm-"$backup_id".*) rm -rf -- "$snapshot" ;; esac
        if $resume_oscar || $resume_gateway; then
            local services=()
            $resume_oscar && services+=(oscar)
            $resume_gateway && services+=(gateway)
            compose up --detach --no-build --pull never "${services[@]}" >/dev/null 2>&1 || true
        fi
        return "$status"
    }
    trap cleanup_journal_confirmation EXIT

    compose ps --status running --services | grep -Fxq gateway && resume_gateway=true || true
    compose ps --status running --services | grep -Fxq oscar && resume_oscar=true || true
    $resume_gateway && compose stop gateway >/dev/null
    $resume_oscar && compose stop oscar >/dev/null

    if ! $use_prevalidated; then
        build_daily_journal_extract_allowlist "$image" "$allowlist_file"
        # Single-pass fail-closed SHA-256 authentication + full tar-member
        # validation + allowlisted daily-journal extraction: reads
        # oscar-state.tar.gz once, rejects any unsafe member anywhere in the
        # archive, and materializes only the daily-journal and active-ledger
        # subset (never extracting retained media or 10-year historical CSVs).
        docker run --rm --network none --read-only --cap-drop ALL --security-opt no-new-privileges --memory=2g \
            --tmpfs "$validator_scratch_tmpfs" --env TMPDIR=/tmp --workdir / --user 0 --entrypoint sh \
            --volume "$root/oscar-state.tar.gz:/oscar-state.tar.gz:ro" \
            --volume "$script_dir/validate-storage-archive.sh:/validate-storage-archive.sh:ro" \
            --volume "$allowlist_file:/extract-allowlist.txt:ro" \
            --volume "$snapshot:/snapshot" \
            "$image" -eu -c '
            umask 077
            exec sh /validate-storage-archive.sh \
                --expected-sha256 "$1" \
                --extract-allowlist /extract-allowlist.txt \
                --extract-dir /snapshot \
                oscar-state /oscar-state.tar.gz
        ' journal-extract "$oscar_state_sha"
    fi
    # Keep CAP_CHOWN out of the extractor. Preserve the scratch root as an
    # administrator-owned recovery object while granting only the application
    # group traversal; a crash at any following instruction remains safely
    # recognizable by the next locked storage command.
    chown 0:10001 "$snapshot"
    chmod 0710 "$snapshot"
    find "$snapshot" -mindepth 1 -exec chown -h 10001:10001 {} +
    docker run --rm --network none --read-only --cap-drop ALL --security-opt no-new-privileges \
        --tmpfs /tmp:rw,noexec,nosuid,nodev --user 10001:10001 --entrypoint java \
        --volume oscar_oscar_state:/var/lib/oscar --volume "$snapshot:/verified-snapshot:ro" "$image" \
        -cp '/opt/oscar/lib/*' com.botts.impl.service.dailyfile.DailyFileBackupConfirmationCli \
        /var/lib/oscar /verified-snapshot "$backup_id" "$oscar_state_sha"

    if $resume_oscar || $resume_gateway; then
        services=()
        $resume_oscar && services+=(oscar)
        $resume_gateway && services+=(gateway)
        compose up --detach --no-build --pull never --wait --wait-timeout 300 "${services[@]}"
        resume_oscar=false
        resume_gateway=false
    fi
)

accept_and_confirm_created_backup() {
    local backup_id=$1 root=$2 image=$3 oscar_state_sha=$4 prevalidated_snapshot=${5:-}
    # Retention authorization is intentionally last: the immutable core must
    # first pass its HMAC, inventory, archive, pg_verifybackup, and image checks
    # and commit both VERIFIED acceptance records. The post-verification audit
    # receipt is outside SHA256SUMS and carries its own backup-key HMAC.
    if [[ -n $prevalidated_snapshot &&
          ${_oscar_preverified_backup_id:-} == "$backup_id" &&
          ${_oscar_preverified_oscar_state_sha:-} == "$oscar_state_sha" ]]; then
        verify_backup "$backup_id" accept-preverified
    else
        verify_backup "$backup_id"
    fi
    confirm_daily_journal_backup "$backup_id" "$root" "$image" "$oscar_state_sha" "$prevalidated_snapshot"
    write_journal_confirmation_receipt "$root" "$backup_id" "$oscar_state_sha" "$image"
    validate_journal_confirmation_receipt "$root" "$backup_id" "$oscar_state_sha" "$image"
}

create_backup() (
    require_admin; require_configured; require_canonical_credential_bindings "$script_dir/.env"
    require_single_backup_mode
    require_backup_key; assert_deployment_volume_ownership; prepare_storage_directories
    local backup_id timestamp random work final lsn version template_version epoch_id image pg_image postgres_container
    local inventory_receipt generation_count generation_inventory_sha256 generation_inventory_bytes epoch_sha
    local state_created_sha='' archive_created_sha='' journal_allowlist='' journal_snapshot=''
    local _oscar_preverified_backup_id='' _oscar_preverified_oscar_state_sha='' _oscar_preverified_journal_snapshot=''
    local -a release_config_files
    resume_gateway=false; resume_oscar=false; resume_postgres=false
    timestamp=$(date -u +%Y%m%dT%H%M%SZ)
    random=$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n')
    backup_id="$timestamp-$random"
    work="$backup_dir/$backup_id.partial"
    final="$backup_dir/$backup_id"
    [[ ! -e $work && ! -e $final ]] || fail "Backup destination already exists: $backup_id"
    version=$(env_value OSCAR_VERSION unknown)
    template_version=$(release_template_version)
    [[ $version == "$required_release_version" && $template_version == "$required_release_version" ]] ||
        fail "Backup requires OSCAR $required_release_version in both .env and .env.example (current=$version, release-config=$template_version)."
    image="oscar:$version"
    pg_image=$(postgres_image)
    require_local_image "$image"
    require_local_image "$pg_image"
    recover_single_backup_state "$image"
    mkdir -p "$work/postgres"
    chown 0:0 "$work"
    chmod 0700 "$work"
    chown 999:999 "$work/postgres"
    chmod 0700 "$work/postgres"
    : >"$work/oscar-state.tar.gz"
    : >"$work/archive.tar.gz"
    chown 10001:10001 "$work/oscar-state.tar.gz" "$work/archive.tar.gz"
    chmod 0600 "$work/oscar-state.tar.gz" "$work/archive.tar.gz"

    heading "Creating coordinated backup $backup_id"
    compose ps --status running --services | grep -Fxq gateway && resume_gateway=true || true
    compose ps --status running --services | grep -Fxq oscar && resume_oscar=true || true
    compose ps --status running --services | grep -Fxq postgres && resume_postgres=true ||
        fail 'PostgreSQL must be running to create a coordinated backup.'
    cleanup_backup_services() {
        local status=$?
        [[ -n $journal_allowlist ]] && rm -f -- "$journal_allowlist"
        case $journal_snapshot in "$backup_dir"/.journal-confirm-"$backup_id".*) rm -rf -- "$journal_snapshot" ;; esac
        chown 0:0 "$backup_dir" >/dev/null 2>&1 || true
        chmod 0700 "$backup_dir" >/dev/null 2>&1 || true
        if $resume_postgres || $resume_oscar || $resume_gateway; then
            local services=()
            $resume_postgres && services+=(postgres)
            $resume_oscar && services+=(oscar)
            $resume_gateway && services+=(gateway)
            compose up --detach --no-build --pull never "${services[@]}" >/dev/null 2>&1 || true
        fi
        return "$status"
    }
    trap cleanup_backup_services EXIT
    $resume_gateway && compose stop gateway >/dev/null
    $resume_oscar && compose stop oscar >/dev/null

    # With OSCAR quiesced, prove that the catalog and immutable archive agree
    # before snapshotting either side. The authenticated backup checksums then
    # preserve this verified pair as one recovery point.
    local backup_start=$SECONDS phase_start
    phase_start=$SECONDS
    printf '[backup 1/6] Verifying archive catalog and object checksums...\n' >&2
    archive_verify reject-partials
    write_archive_generation_inventory "$work"
    printf '[backup 1/6] Archive verification completed (%ds).\n' $((SECONDS - phase_start)) >&2

    phase_start=$SECONDS
    printf '[backup 2/6] Streaming PostgreSQL base backup...\n' >&2
    lsn=$(psql_admin --tuples-only --no-align --command "SELECT pg_current_wal_lsn();" | tr -d '[:space:]')
    epoch_id=$(psql_admin --tuples-only --no-align --command "SELECT gen_random_uuid();" | tr -d '[:space:]')
    # The long-running database never receives the backup root. A capability-free
    # one-shot client shares only PostgreSQL's network namespace and receives only
    # the fresh output directory plus the exact bootstrap password file.
    postgres_container=$(compose ps --quiet postgres | tr -d '[:space:]')
    [[ $postgres_container =~ ^[0-9a-f]{12,64}$ ]] || fail 'Could not resolve the running PostgreSQL container for pg_basebackup.'
    docker run --rm --network "container:$postgres_container" --read-only --cap-drop ALL \
        --security-opt no-new-privileges --tmpfs /tmp:rw,noexec,nosuid,nodev \
        --user 999:999 --entrypoint sh --volume "$work/postgres:/backup" \
        --volume "$script_dir/secrets/postgres-bootstrap-password.txt:/run/secrets/postgres_bootstrap_password:ro" \
        "$pg_image" -eu -c '
        PGPASSWORD=$(cat /run/secrets/postgres_bootstrap_password)
        export PGPASSWORD
        exec pg_basebackup --pgdata=/backup --username=oscar_bootstrap \
            --dbname="host=127.0.0.1 port=5432 dbname=gis" --format=plain \
            --wal-method=stream --checkpoint=fast
    '
    # --wal-method=stream makes this recovery point self-contained. No external
    # cumulative WAL archive is copied into the snapshot.
    compose stop postgres >/dev/null
    printf '[backup 2/6] PostgreSQL base backup completed (%ds).\n' $((SECONDS - phase_start)) >&2
    phase_start=$SECONDS
    printf '[backup 3/6] Streaming oscar-state.tar.gz + SHA-256...\n' >&2
    state_created_sha=$(docker run --rm --network none --read-only --cap-drop ALL --security-opt no-new-privileges --memory=2g \
        --tmpfs /tmp:rw,noexec,nosuid,nodev,size=4m \
        --user 10001:10001 --entrypoint sh --volume oscar_oscar_state:/state:ro \
        --volume "$work/oscar-state.tar.gz:/output.tar.gz" "$image" -eu -c \
        'for entry in lib web rules models documentation trusted_certificates config logback.xml; do
             if [ -L "/state/$entry" ]; then
                 [ "$(readlink "/state/$entry")" = "/opt/oscar/$entry" ] || {
                     echo "Unexpected OSCAR state symlink target: $entry" >&2; exit 1;
                 }
             elif [ -e "/state/$entry" ]; then
                 echo "Reserved OSCAR image-owned state path is not the expected symlink: $entry" >&2; exit 1
             fi
         done
         gz_comp="gzip -1"
         if command -v pigz >/dev/null 2>&1; then
             procs=$(nproc 2>/dev/null || echo 1)
             case "$procs" in ""|*[!0-9]*) procs=1 ;; esac
             if [ "$procs" -lt 1 ]; then procs=1; elif [ "$procs" -gt 8 ]; then procs=8; fi
             # Operational/10-year portals store tens of GiB of already-compressed
             # retained JPEGs under /state/files/videos/retained-media; use RFC 1952
             # store-mode pigz -0 so backup writes avoid futile JPEG re-deflation
             # and subsequent pigz -dc verification/extract/restore runs at disk speed.
             if [ -d /state/files/videos/retained-media ] && [ "$(find /state/files/videos/retained-media -type f -name '*.jpg' 2>/dev/null | head -n 64 | wc -l | tr -d '[:space:]')" -ge 64 ]; then
                 gz_comp="pigz -0 -p $procs"
             else
                 gz_comp="pigz -1 -p $procs"
             fi
         fi
         (
             if tar --hard-dereference --exclude="./archive" --exclude="./backups" --exclude="./duckdb-tmp" --exclude="./lib" --exclude="./web" \
                 --exclude="./rules" --exclude="./models" --exclude="./documentation" --exclude="./trusted_certificates" \
                 --exclude="./config" --exclude="./logback.xml" --exclude="./.cache" --exclude="./.javacpp" -C /state -I "$gz_comp" -cf - .; then
                 echo 0 >/tmp/tar.rc
             else
                 echo "$?" >/tmp/tar.rc
             fi
         ) | (
             if tee /output.tar.gz; then
                 echo 0 >/tmp/tee.rc
             else
                 echo "$?" >/tmp/tee.rc
             fi
         ) | sha256sum | awk '\''{print $1}'\'' >/tmp/output.sha256
         [ -f /tmp/tar.rc ] && [ "$(cat /tmp/tar.rc)" = 0 ] || exit 1
         [ -f /tmp/tee.rc ] && [ "$(cat /tmp/tee.rc)" = 0 ] || exit 1
         cat /tmp/output.sha256' | tr -d '[:space:]')
    [[ $state_created_sha =~ ^[0-9a-f]{64}$ ]] || fail 'Could not compute creation-time SHA-256 for oscar-state.tar.gz.'
    printf '[backup 3/6] oscar-state.tar.gz completed (%ds).\n' $((SECONDS - phase_start)) >&2
    phase_start=$SECONDS
    printf '[backup 4/6] Streaming archive.tar.gz + SHA-256...\n' >&2
    archive_created_sha=$(docker run --rm --network none --read-only --cap-drop ALL --security-opt no-new-privileges --memory=2g \
        --tmpfs /tmp:rw,noexec,nosuid,nodev,size=4m \
        --user 10001:10001 --entrypoint sh --volume "$archive_dir:/archive:ro" \
        --volume "$work/archive.tar.gz:/output.tar.gz" "$image" -eu -c \
        'gz_comp="gzip -1"
         if command -v pigz >/dev/null 2>&1; then
             procs=$(nproc 2>/dev/null || echo 1)
             case "$procs" in ""|*[!0-9]*) procs=1 ;; esac
             if [ "$procs" -lt 1 ]; then procs=1; elif [ "$procs" -gt 8 ]; then procs=8; fi
             gz_comp="pigz -0 -p $procs"
         fi
         (
             if '"tar --hard-dereference --exclude='./.oscar-storage-root'"' -C /archive -I "$gz_comp" -cf - .; then
                 echo 0 >/tmp/tar.rc
             else
                 echo "$?" >/tmp/tar.rc
             fi
         ) | (
             if tee /output.tar.gz; then
                 echo 0 >/tmp/tee.rc
             else
                 echo "$?" >/tmp/tee.rc
             fi
         ) | sha256sum | awk '\''{print $1}'\'' >/tmp/output.sha256
         [ -f /tmp/tar.rc ] && [ "$(cat /tmp/tar.rc)" = 0 ] || exit 1
         [ -f /tmp/tee.rc ] && [ "$(cat /tmp/tee.rc)" = 0 ] || exit 1
         cat /tmp/output.sha256' | tr -d '[:space:]')
    [[ $archive_created_sha =~ ^[0-9a-f]{64}$ ]] || fail 'Could not compute creation-time SHA-256 for archive.tar.gz.'
    printf '[backup 4/6] archive.tar.gz completed (%ds).\n' $((SECONDS - phase_start)) >&2
    : >"$work/deployment-secrets.tar.gz.enc"
    chmod 0600 "$work/deployment-secrets.tar.gz.enc"
    local remote_access_src
    local -a secret_volumes=(
        --volume "$script_dir:/deployment:ro"
        --volume "$work/deployment-secrets.tar.gz.enc:/deployment-secrets.tar.gz.enc"
        --volume "$backup_key_file:/backup-key.txt:ro"
    )
    remote_access_src="$(dirname "$archive_dir")/remote-access"
    if [[ -d $remote_access_src && ! -L $remote_access_src && -f $remote_access_src/tunnel.env && ! -L $remote_access_src/tunnel.env ]]; then
        secret_volumes+=(--volume "$remote_access_src:/remote-access-src:ro")
    fi
    docker run --rm --network none --read-only --cap-drop ALL --security-opt no-new-privileges \
        --cap-add DAC_READ_SEARCH --tmpfs /tmp:rw,noexec,nosuid,nodev,size=16m \
        --workdir / --user 0 --entrypoint sh "${secret_volumes[@]}" \
        "$image" -eu -c \
        'mkdir -p /tmp/secret-stage/secrets /tmp/secret-stage/tls
         cp /deployment/.env /tmp/secret-stage/.env
         cp /deployment/secrets/backup-key.txt /deployment/secrets/oscar-admin-password.txt /deployment/secrets/oscar-db-password.txt /deployment/secrets/postgres-bootstrap-password.txt /tmp/secret-stage/secrets/
         cp /deployment/tls/server.crt /deployment/tls/server.key /tmp/secret-stage/tls/
         set -- .env secrets secrets/backup-key.txt secrets/oscar-admin-password.txt secrets/oscar-db-password.txt secrets/postgres-bootstrap-password.txt tls tls/server.crt tls/server.key
         if [ -f /deployment/tls/local-ca.crt ] && [ ! -L /deployment/tls/local-ca.crt ]; then
             cp /deployment/tls/local-ca.crt /tmp/secret-stage/tls/local-ca.crt
             set -- "$@" tls/local-ca.crt
         fi
         if [ -f /deployment/tls/local-ca.key ] && [ ! -L /deployment/tls/local-ca.key ]; then
             cp /deployment/tls/local-ca.key /tmp/secret-stage/tls/local-ca.key
             set -- "$@" tls/local-ca.key
         fi
         if [ -d /remote-access-src ] && [ -f /remote-access-src/tunnel.env ] && [ ! -L /remote-access-src/tunnel.env ]; then
             mkdir -p /tmp/secret-stage/remote-access
             cp /remote-access-src/tunnel.env /tmp/secret-stage/remote-access/tunnel.env
             set -- "$@" remote-access remote-access/tunnel.env
             if [ -f /remote-access-src/tunnel-auth-key.txt ] && [ ! -L /remote-access-src/tunnel-auth-key.txt ]; then
                 cp /remote-access-src/tunnel-auth-key.txt /tmp/secret-stage/remote-access/tunnel-auth-key.txt
                 set -- "$@" remote-access/tunnel-auth-key.txt
             fi
             if [ -f /remote-access-src/state/node/tailscaled.state ] && [ ! -L /remote-access-src/state/node/tailscaled.state ]; then
                 cp /remote-access-src/state/node/tailscaled.state /tmp/secret-stage/remote-access/tailscaled.state
                 set -- "$@" remote-access/tailscaled.state
             elif [ -f /remote-access-src/state/tailscaled.state ] && [ ! -L /remote-access-src/state/tailscaled.state ]; then
                 cp /remote-access-src/state/tailscaled.state /tmp/secret-stage/remote-access/tailscaled.state
                 set -- "$@" remote-access/tailscaled.state
             fi
         fi
         tar -C /tmp/secret-stage --no-recursion -czf /tmp/secrets.tar.gz "$@"
         rm -rf /tmp/secret-stage
         openssl enc -aes-256-cbc -pbkdf2 -salt -pass file:/backup-key.txt -in /tmp/secrets.tar.gz -out /deployment-secrets.tar.gz.enc
         rm -f /tmp/secrets.tar.gz'
    release_config_files=(
        .dockerignore .env.example DEPLOYMENT.md QUICKSTART.md compose.yaml
        docker/gateway/default.conf docker/oscar/archive-object-helper.sh docker/oscar/atomic-publish.c docker/oscar/tar-validate.c docker/oscar/Dockerfile docker/oscar/entrypoint.sh
        oscar-setup.ps1 oscar-setup.sh oscar-storage.ps1 oscar-storage.sh oscar.bat oscar.sh
        postgis/Dockerfile postgis/archive-wal.sh postgis/merge-wal-restore.sh postgis/prepare-restore.sh postgis/upgrade-pg-cluster.sh postgis/init-app-role.sh postgis/init-extensions.sql validate-storage-archive.sh
    )
    tar -C "$script_dir" -czf "$work/release-config.tar.gz" "${release_config_files[@]}"

    {
        printf '{\n'
        printf '  "format": "oscar-backup-epoch",\n'
        printf '  "version": 2,\n'
        printf '  "backupEpochId": "%s",\n' "$epoch_id"
        printf '  "backupId": "%s",\n' "$backup_id"
        printf '  "createdAt": "%s",\n' "${timestamp:0:4}-${timestamp:4:2}-${timestamp:6:2}T${timestamp:9:2}:${timestamp:11:2}:${timestamp:13:2}Z"
        printf '  "oscarVersion": "%s",\n' "$version"
        printf '  "postgresLsn": "%s",\n' "$lsn"
        printf '  "archiveRoot": "/var/lib/oscar/archive",\n'
        printf '  "secrets": "AES-256-CBC/PBKDF2 with HMAC-SHA-256 manifest authentication; key stored separately",\n'
        printf '  "state": "CREATED"\n'
        printf '}\n'
    } >"$work/epoch.json"

    write_image_inventory "$work"

    (
        cd "$work"
        find . -type f ! -name SHA256SUMS ! -name SHA256SUMS.hmac -print0 | sort -z |
            while IFS= read -r -d '' file; do
                case $file in
                    ./oscar-state.tar.gz) printf '%s  ./oscar-state.tar.gz\n' "$state_created_sha" ;;
                    ./archive.tar.gz) printf '%s  ./archive.tar.gz\n' "$archive_created_sha" ;;
                    *)
                        if command -v sha256sum >/dev/null 2>&1; then sha256sum "$file"; else shasum --algorithm 256 "$file"; fi
                        ;;
                esac
            done >SHA256SUMS
    )
    oscar_state_sha=$(awk '$2 == "./oscar-state.tar.gz" { print $1; exit }' "$work/SHA256SUMS")
    [[ $oscar_state_sha =~ ^[0-9a-f]{64}$ ]] || fail 'Could not resolve authenticated oscar-state.tar.gz checksum.'
    write_checksum_hmac "$work" "$image"
    chown -R 0:0 "$work"
    find "$work" -type d -exec chmod 0700 {} +
    find "$work" -type f -exec chmod 0600 {} +
    durably_flush_tree "$work"
    # Verify the complete immutable candidate after flushing to disk (single
    # sequential pass per archive) while simultaneously staging only the small
    # allowlisted daily-journal confirmation subset for post-publish receipting.
    phase_start=$SECONDS
    printf '[backup 5/6] Validating backup members and staging journal allowlist...\n' >&2
    journal_allowlist=$(mktemp "${TMPDIR:-/tmp}/oscar-journal-allowlist.XXXXXX")
    journal_snapshot=$(mktemp -d "$backup_dir/.journal-confirm-$backup_id.XXXXXX")
    chmod 0700 "$journal_snapshot"
    build_daily_journal_extract_allowlist "$image" "$journal_allowlist"
    verify_backup "$backup_id" read-only "$work" "$journal_allowlist" "$journal_snapshot"
    rm -f -- "$journal_allowlist"
    journal_allowlist=''
    printf '[backup 5/6] Pre-publish backup validation completed (%ds).\n' $((SECONDS - phase_start)) >&2
    phase_start=$SECONDS
    printf '[backup 6/6] Publishing snapshot, confirming daily journal, and committing CURRENT...\n' >&2
    _oscar_preverified_backup_id=$backup_id
    _oscar_preverified_oscar_state_sha=$oscar_state_sha
    _oscar_preverified_journal_snapshot=$journal_snapshot
    publish_export_directory "$work" "$final"
    fsync_path "$backup_dir"
    chown 0:0 "$backup_dir"
    chmod 0700 "$backup_dir"
    if $resume_postgres; then
        compose up --detach --no-deps --no-build --pull never --wait --wait-timeout 300 postgres
        resume_postgres=false
    fi
    inventory_receipt=$(validate_archive_generation_inventory "$final")
    IFS='|' read -r generation_count generation_inventory_sha256 generation_inventory_bytes <<<"$inventory_receipt"
    epoch_sha=$(sha256_file "$final/epoch.json")
    assert_deployment_volume_ownership
    if ! cat <<SQL | psql_admin >/dev/null; then
INSERT INTO oscar_backup_epoch(id,state,postgres_lsn,archive_generation_count,archive_generation_inventory_sha256,archive_generation_inventory_bytes,manifest_path,sha256)
VALUES ('$epoch_id','CREATED','$lsn',$generation_count,'$generation_inventory_sha256',$generation_inventory_bytes,'$backup_id/epoch.json','$epoch_sha');
SQL
        printf 'WARNING: backup payload is complete, but its live catalog receipt could not be inserted. Verification will continue.\n' >&2
    fi
    printf 'Backup created: %s\n' "$final"
    printf 'Store %s separately from the backup media; it is required to restore encrypted credentials.\n' "$backup_key_file"
    accept_and_confirm_created_backup "$backup_id" "$final" "$image" "$oscar_state_sha" "$journal_snapshot"
    journal_snapshot=''
    # CURRENT is the durable commit point. The previous recovery point remains
    # authoritative until this authenticated single-file replacement succeeds.
    write_current_backup_pointer "$backup_id" "$image"
    cleanup_noncurrent_backup_snapshots "$backup_id" "$image"
    printf '[backup 6/6] Backup committed as CURRENT (%ds phase, %ds total).\n' $((SECONDS - phase_start)) $((SECONDS - backup_start)) >&2
    if $resume_oscar || $resume_gateway; then
        services=()
        $resume_oscar && services+=(oscar)
        $resume_gateway && services+=(gateway)
        compose up --detach --no-build --pull never --wait --wait-timeout 300 "${services[@]}"
        resume_oscar=false
        resume_gateway=false
    fi
    trap - EXIT
)

verify_backup() {
    require_admin; require_configured; require_backup_key
    local backup_id=${1:?backup id required} verification_mode=${2:-accept} supplied_root=${3:-} extract_allowlist=${4:-} extract_dir=${5:-}
    local root image pg_image epoch_id epoch_version epoch_backup_id epoch_format epoch_schema_version epoch_state epoch_lsn line expected_hash relative actual_hash object
    local oscar_state_sha='' archive_sha='' release_config_sha='' wal_archive_sha=''
    local oscar_state_entries=0 archive_entries=0 generation_entries=0 secret_entries=0 epoch_entries=0 image_entries=0 release_entries=0 wal_entries=0 epoch_key
    local fused_tar_verify=false preverified_commit=false cleanup_metadata_only=false verify_start=$SECONDS verify_phase_start=$SECONDS
    valid_backup_id "$backup_id" || fail 'Invalid backup ID.'
    if [[ $verification_mode == accept-preverified || $verification_mode == read-only-preverified ]]; then
        [[ -z $supplied_root &&
           ${_oscar_preverified_backup_id:-} == "$backup_id" &&
           ${_oscar_preverified_oscar_state_sha:-} =~ ^[0-9a-f]{64}$ ]] ||
            fail 'Preverified acceptance is permitted only for the active backup creation lock.'
        preverified_commit=true
        root="$backup_dir/$backup_id"
    elif [[ $verification_mode == read-only-cleanup ]]; then
        cleanup_metadata_only=true
        if [[ -n $supplied_root ]]; then
            [[ $supplied_root == "$backup_dir/.deleting-$backup_id" ]] ||
                fail 'Cleanup metadata verification may inspect only its matching private final or .deleting directory.'
            root=$supplied_root
        else
            root="$backup_dir/$backup_id"
        fi
    elif [[ -n $supplied_root ]]; then
        [[ $verification_mode == read-only &&
           ($supplied_root == "$backup_dir/$backup_id.partial" ||
            $supplied_root == "$backup_dir/.deleting-$backup_id") ]] ||
            fail 'A recovery verifier may inspect only its matching private .partial or .deleting directory.'
        root=$supplied_root
    else
        root="$backup_dir/$backup_id"
    fi
    assert_private_backup_snapshot_directory "$root" || fail "Backup directory failed safety checks: $root"
    [[ -d $root && -s $root/SHA256SUMS ]] || fail "Backup is incomplete: $root"
    heading "Verifying backup $backup_id"
    image=$(oscar_image)
    pg_image=$(postgres_image)
    require_local_image "$image" || fail "Required local OSCAR image is unavailable: $image"
    require_local_image "$pg_image" || fail "Required local PostGIS image is unavailable: $pg_image"
    if ! $preverified_commit && ! $cleanup_metadata_only; then
        verify_phase_start=$SECONDS
        printf '[backup-verify 1/3] Checking HMAC, manifest inventory, and small payload checksums...\n' >&2
    fi
    verify_checksum_hmac "$root" "$image" || fail 'Backup HMAC verification failed.'
    validate_backup_manifest_inventory "$root" || fail 'Backup manifest inventory validation failed.'
    if ! $preverified_commit && ! $cleanup_metadata_only &&
       [[ -n ${_oscar_builtin_validate_backup_archive_members_def:-} &&
          -n ${_oscar_builtin_validate_release_config_archive_def:-} &&
          -n ${_oscar_builtin_sha256_file_def:-} &&
          $(declare -f validate_backup_archive_members) == "$_oscar_builtin_validate_backup_archive_members_def" &&
          $(declare -f validate_release_config_archive) == "$_oscar_builtin_validate_release_config_archive_def" &&
          $(declare -f sha256_file) == "$_oscar_builtin_sha256_file_def" ]]; then
        fused_tar_verify=true
    fi
    while IFS= read -r line || [[ -n $line ]]; do
        [[ ${line:64:4} == '  ./' ]] || fail "Invalid checksum entry: $line"
        expected_hash=${line:0:64}
        relative=${line:68}
        [[ $expected_hash =~ ^[0-9a-f]{64}$ && -n $relative ]] || fail "Invalid checksum entry: $line"
        object=$(backup_object_path "$root" "$relative") || fail "Backup object path validation failed: $relative"
        case $relative in
            oscar-state.tar.gz)
                oscar_state_sha=$expected_hash
                oscar_state_entries=$((oscar_state_entries + 1))
                ;;
            archive.tar.gz)
                archive_sha=$expected_hash
                archive_entries=$((archive_entries + 1))
                ;;
            archive-generation-ids.txt) generation_entries=$((generation_entries + 1)) ;;
            deployment-secrets.tar.gz.enc) secret_entries=$((secret_entries + 1)) ;;
            epoch.json) epoch_entries=$((epoch_entries + 1)) ;;
            image-inventory.txt) image_entries=$((image_entries + 1)) ;;
            release-config.tar.gz)
                release_config_sha=$expected_hash
                release_entries=$((release_entries + 1))
                ;;
            wal-archive.tar.gz)
                wal_archive_sha=$expected_hash
                wal_entries=$((wal_entries + 1))
                ;;
        esac
        if $preverified_commit; then
            continue
        fi
        if $cleanup_metadata_only; then
            case $relative in
                oscar-state.tar.gz|archive.tar.gz)
                    [[ -s $object ]] || fail "Backup payload archive is empty: $relative"
                    continue
                    ;;
                wal-archive.tar.gz)
                    [[ -s $object ]] || fail "Backup payload archive is empty: $relative"
                    continue
                    ;;
                postgres/backup_manifest|postgres/PG_VERSION)
                    ;;
                postgres/*)
                    continue
                    ;;
            esac
        fi
        if $fused_tar_verify; then
            case $relative in
                oscar-state.tar.gz|archive.tar.gz|release-config.tar.gz|wal-archive.tar.gz)
                    continue
                    ;;
            esac
        fi
        actual_hash=$(sha256_file "$object") || fail "Could not hash backup object: $relative"
        [[ $actual_hash == "$expected_hash" ]] || fail "Backup checksum mismatch: $relative"
    done <"$root/SHA256SUMS"
    epoch_schema_version=$(backup_schema_version "$root")
    [[ $epoch_schema_version == 1 || $epoch_schema_version == 2 ]] ||
        fail 'Backup epoch schema version must be 1 or 2.'
    ((oscar_state_entries == 1 && archive_entries == 1 && generation_entries == 1 && secret_entries == 1 && epoch_entries == 1 &&
      image_entries == 1 && release_entries == 1 &&
      ((epoch_schema_version == 1 && wal_entries == 1) || (epoch_schema_version == 2 && wal_entries == 0)))) ||
        fail 'Authenticated checksum manifest must contain each required recovery payload exactly once.'
    if $preverified_commit; then
        [[ $oscar_state_sha == "$_oscar_preverified_oscar_state_sha" ]] ||
            fail 'Published backup OSCAR-state checksum differs from the preverified candidate.'
    elif $cleanup_metadata_only; then
        # Prior accepted snapshots already passed full tar + pg_verifybackup verification
        # before receiving VERIFIED and HMAC-signed JOURNAL_CONFIRMED sidecars. Avoid
        # re-decompressing multi-gigabyte archives during pre-backup recovery or post-commit
        # deletion while still enforcing full HMAC, 1:1 manifest inventory, small-payload
        # SHA-256, epoch.json, and image-inventory integrity.
        validate_image_inventory "$root" false ||
            fail 'Backup image inventory validation failed.'
    else
        printf '[backup-verify 1/3] HMAC and manifest inventory passed (%ds).\n' $((SECONDS - verify_phase_start)) >&2
        verify_phase_start=$SECONDS
        printf '[backup-verify 2/3] Running PostgreSQL pg_verifybackup...\n' >&2
        validate_archive_generation_inventory "$root" >/dev/null ||
            fail 'Authenticated archive-generation inventory validation failed.'
        # The published backup is deliberately normalized to administrator-owned
        # mode-0600/0700 files. Docker Desktop can instead expose a freshly written
        # base backup as UID/GID 999. Use a networkless, read-only root verifier
        # with only DAC_READ_SEARCH so either private representation is readable
        # without granting write access or weakening the backup on the host.
        docker run --rm --network none --read-only --cap-drop ALL --security-opt no-new-privileges \
            --cap-add DAC_READ_SEARCH --workdir / --user 0:0 --entrypoint pg_verifybackup \
            --volume "$root/postgres:/backup:ro" "$pg_image" /backup ||
            fail 'PostgreSQL pg_verifybackup verification failed.'
        printf '[backup-verify 2/3] PostgreSQL pg_verifybackup passed (%ds).\n' $((SECONDS - verify_phase_start)) >&2
        verify_phase_start=$SECONDS
        printf '[backup-verify 3/3] Validating tar archives + SHA-256 stream...\n' >&2
        if $fused_tar_verify; then
            validate_backup_archive_members "$root" "$image" "$epoch_schema_version" \
                "$oscar_state_sha" "$archive_sha" "$release_config_sha" "$wal_archive_sha" \
                "$extract_allowlist" "$extract_dir" ||
                fail 'Backup archive member validation failed.'
        else
            validate_release_config_archive "$root" "$image" ||
                fail 'Release-config archive validation failed.'
            validate_backup_archive_members "$root" "$image" "$epoch_schema_version" ||
                fail 'Backup archive member validation failed.'
        fi
        validate_image_inventory "$root" false ||
            fail 'Backup image inventory validation failed.'
        printf '[backup-verify 3/3] Archive stream validation passed (%ds phase, %ds total).\n' $((SECONDS - verify_phase_start)) $((SECONDS - verify_start)) >&2
    fi
    epoch_id=$(awk -F'"' '/"backupEpochId"/ {print $4; exit}' "$root/epoch.json")
    epoch_version=$(backup_epoch_version "$root")
    epoch_backup_id=$(awk -F'"' '/"backupId"/ {print $4; exit}' "$root/epoch.json")
    epoch_format=$(awk -F'"' '/"format"/ {print $4; exit}' "$root/epoch.json")
    epoch_state=$(awk -F'"' '/"state"/ {print $4; exit}' "$root/epoch.json")
    epoch_lsn=$(awk -F'"' '/"postgresLsn"/ {print $4; exit}' "$root/epoch.json")
    [[ $(wc -l <"$root/epoch.json" | tr -d '[:space:]') == 12 ]] || fail 'Backup epoch must contain exactly the supported field set.'
    for epoch_key in format version backupEpochId backupId createdAt oscarVersion postgresLsn archiveRoot secrets state; do
        [[ $(grep -Ec "^[[:space:]]*\"${epoch_key}\"[[:space:]]*:" "$root/epoch.json") == 1 ]] ||
            fail "Backup epoch must contain exactly one $epoch_key field."
    done
    valid_uuid "$epoch_id" || fail 'Backup epoch manifest is invalid.'
    [[ $epoch_format == oscar-backup-epoch && ($epoch_schema_version == 1 || $epoch_schema_version == 2) &&
       $epoch_backup_id == "$backup_id" && $epoch_state == CREATED ]] ||
        fail 'Backup epoch identity, format version, or creation state does not match this recovery-point directory.'
    [[ $epoch_version == "$required_release_version" ]] || fail "Backup epoch must identify OSCAR $required_release_version."
    [[ $epoch_lsn =~ ^[0-9A-F]+/[0-9A-F]+$ ]] || fail 'Backup epoch PostgreSQL LSN is invalid.'
    if [[ -e $root/JOURNAL_CONFIRMED || -L $root/JOURNAL_CONFIRMED ]]; then
        if ! (validate_journal_confirmation_receipt "$root" "$backup_id" "$oscar_state_sha" "$image"); then
            printf 'WARNING: post-verification journal-confirmation audit sidecar is invalid; the authenticated recovery core remains usable.\n' >&2
        fi
    fi
    [[ $verification_mode =~ ^(accept|accept-preverified|read-only|read-only-preverified|read-only-cleanup)$ ]] ||
        fail "Unknown backup verification mode: $verification_mode"
    if [[ $verification_mode != read-only && $verification_mode != read-only-preverified && $verification_mode != read-only-cleanup ]]; then
        local postgres_running=false
        if compose ps --status running --services 2>/dev/null | grep -Fxq postgres; then
            postgres_running=true
            # backup-verify remains usable with PostgreSQL fully offline, but a
            # discovered live fixed-name project is never allowed to receive a
            # catalog receipt until its named volumes match this deployment.
            assert_deployment_volume_ownership
        fi
        write_verified_marker "$root"
        if $postgres_running; then
            if ! upsert_verified_backup_epoch "$root" "$backup_id" "$epoch_id" "$epoch_lsn"; then
                rm -f -- "$root/VERIFIED"
                fsync_path "$root"
                fail 'The live backup-verification catalog receipt could not be committed; VERIFIED was removed.'
            fi
        fi
        printf 'Backup verified: %s\n' "$root"
    fi
}

require_restore_compatibility() {
    local root=$1 current_version backup_version config_version image images
    current_version=$(env_value OSCAR_VERSION unknown)
    backup_version=$(backup_epoch_version "$root")
    image="oscar:$current_version"
    require_local_image "$image"
    validate_release_config_archive "$root" "$image" || fail 'Release-config archive validation failed.'
    config_version=$(release_config_version "$root" "$image")
    [[ $current_version == "$required_release_version" &&
       $backup_version == "$required_release_version" &&
       $config_version == "$required_release_version" ]] ||
        fail "Destructive restore requires exact $required_release_version identity (current=$current_version, backup=$backup_version, release-config=$config_version)."
    [[ -s $root/SHA256SUMS.hmac ]] ||
        fail "OSCAR $required_release_version restore requires SHA256SUMS.hmac; this backup is legacy or incomplete."
    images=$(compose config --images | sort -u)
    while IFS= read -r image; do
        [[ -n $image ]] && require_local_image "$image"
    done <<<"$images"
    validate_image_inventory "$root" true
}

restore_local_environment_keys() {
    printf '%s\n' \
        OSCAR_DEPLOYMENT_ID \
        OSCAR_POSTGIS_PLATFORM \
        OSCAR_HTTPS_PORT \
        OSCAR_HOSTNAME \
        OSCAR_SECRETS_DIR \
        OSCAR_TLS_DIR \
        OSCAR_ARCHIVE_DIR \
        OSCAR_BACKUP_MODE \
        OSCAR_BACKUP_DIR \
        OSCAR_BACKUP_KEY_FILE
}

require_canonical_credential_bindings() {
    local environment_file=$1 name expected count actual
    [[ -f $environment_file && ! -L $environment_file ]] ||
        fail "Deployment environment is not a regular file: $environment_file"
    while IFS=: read -r name expected; do
        count=$(awk -F= -v name="$name" '$1 == name { count++ } END { print count+0 }' "$environment_file")
        actual=$(awk -F= -v name="$name" '$1 == name { print substr($0, index($0, "=") + 1); exit }' "$environment_file")
        [[ $count == 1 && $actual == "$expected" ]] ||
            fail "$name must use the canonical supported binding $expected; no storage data or credentials were changed."
    done <<'EOF'
OSCAR_SECRETS_DIR:./secrets
OSCAR_TLS_DIR:./tls
OSCAR_BACKUP_KEY_FILE:./secrets/backup-key.txt
EOF
}

merge_restored_environment() {
    local restored=$1 target=$2 bindings temporary name count value
    [[ -f $restored && ! -L $restored ]] ||
        fail 'Restored credentials do not contain a regular .env file.'
    [[ -f $target && ! -L $target ]] ||
        fail 'The target deployment does not contain a regular .env file.'
    require_canonical_credential_bindings "$target"
    bindings=$(mktemp "${restored%/*}/.restore-local-bindings.XXXXXX")
    temporary=$(mktemp "${restored%/*}/.restore-environment.XXXXXX")
    chmod 0600 "$bindings" "$temporary"
    while IFS= read -r name; do
        count=$(awk -F= -v name="$name" '$1 == name { count++ } END { print count+0 }' "$target")
        [[ $count == 1 ]] || {
            rm -f -- "$bindings" "$temporary"
            fail "Target .env must contain exactly one $name binding before restore."
        }
        value=$(awk -F= -v name="$name" '$1 == name { print substr($0, index($0, "=") + 1); exit }' "$target")
        [[ -n $value ]] || {
            rm -f -- "$bindings" "$temporary"
            fail "Target .env has an empty $name binding; restore was not installed."
        }
        case $name in
            OSCAR_ARCHIVE_DIR|OSCAR_BACKUP_DIR)
                [[ $value == /* ]] || {
                    rm -f -- "$bindings" "$temporary"
                    fail "Target $name must be an absolute path before restore: $value"
                }
                ;;
        esac
        awk -F= -v name="$name" '$1 == name { print; exit }' "$target" >>"$bindings"
    done < <(restore_local_environment_keys)
    count=$(awk -F= '$1 == "OSCAR_WAL_ARCHIVE_DIR" { count++ } END { print count+0 }' "$target")
    ((count <= 1)) || {
        rm -f -- "$bindings" "$temporary"
        fail 'Target .env contains duplicate OSCAR_WAL_ARCHIVE_DIR bindings before restore.'
    }
    if ((count == 1)); then
        value=$(awk -F= '$1 == "OSCAR_WAL_ARCHIVE_DIR" { print substr($0, index($0, "=") + 1); exit }' "$target")
        [[ $value == /* ]] || {
            rm -f -- "$bindings" "$temporary"
            fail "Target OSCAR_WAL_ARCHIVE_DIR must be an absolute path before restore: $value"
        }
        awk -F= '$1 == "OSCAR_WAL_ARCHIVE_DIR" { print; exit }' "$target" >>"$bindings"
    fi
    value=$(awk -F= '$1 == "OSCAR_DEPLOYMENT_ID" { print substr($0, index($0, "=") + 1); exit }' "$bindings")
    valid_deployment_id "$value" || {
        rm -f -- "$bindings" "$temporary"
        fail 'Target OSCAR_DEPLOYMENT_ID is invalid; restore was not installed.'
    }
    awk -F= -v optional_name=OSCAR_WAL_ARCHIVE_DIR '
        NR == FNR {
            name=$1
            local_value[name]=$0
            order[++count]=name
            next
        }
        {
            name=$1
            if (name in local_value) {
                if (!written[name]++) print local_value[name]
                next
            }
            if (name == optional_name) next
            print
        }
        END {
            for (item=1; item<=count; item++)
                if (!written[order[item]]) print local_value[order[item]]
        }
    ' "$bindings" "$restored" >"$temporary"
    mv -f -- "$temporary" "$restored"
    rm -f -- "$bindings"
    require_canonical_credential_bindings "$restored"
}

validate_restored_credentials_exact() {
    local source=$1 entry
    [[ -d $source && ! -L $source ]] ||
        fail "Restored credential staging directory is invalid: $source"
    [[ -f $source/.env && ! -L $source/.env ]] ||
        fail 'Restored credentials do not contain a regular .env file.'
    for entry in secrets tls; do
        [[ -d $source/$entry && ! -L $source/$entry ]] ||
            fail "Restored credentials do not contain a regular $entry directory."
    done
    if [[ -n $(find "$source/secrets" "$source/tls" \! -type d \! -type f -print -quit) ]]; then
        fail 'Restored credential trees contain a link or unsupported file type.'
    fi
    if [[ -e $source/remote-access || -L $source/remote-access ]]; then
        [[ -d $source/remote-access && ! -L $source/remote-access ]] ||
            fail 'Restored remote-access entry is not a regular directory.'
        if [[ -n $(find "$source/remote-access" \! -type d \! -type f -print -quit) ]]; then
            fail 'Restored remote-access directory contains a link or unsupported file type.'
        fi
    fi
}

prepare_restored_credentials_exact() {
    local source=$1 destination=${2:-$script_dir}
    [[ -d $destination && ! -L $destination ]] ||
        fail "Deployment directory is invalid: $destination"
    merge_restored_environment "$source/.env" "$destination/.env"
    validate_restored_credentials_exact "$source"
}

install_prepared_credentials_exact() {
    local source=$1 destination=${2:-$script_dir} stage
    [[ -d $destination && ! -L $destination ]] ||
        fail "Deployment directory is invalid: $destination"
    require_canonical_credential_bindings "$destination/.env"
    validate_restored_credentials_exact "$source"
    require_canonical_credential_bindings "$source/.env"

    # Move the already-validated replacement set beside the live paths before
    # removing anything. The source and destination are both below script_dir,
    # so these renames stay on one filesystem. On a failed install the private
    # staging directory is deliberately retained alongside the pre-restore copy.
    stage=$(mktemp -d "$destination/.credential-install.XXXXXX")
    chmod 0700 "$stage"
    mv -- "$source/.env" "$source/secrets" "$source/tls" "$stage/"
    rm -rf -- "$destination/.env" "$destination/secrets" "$destination/tls"
    mv -- "$stage/.env" "$stage/secrets" "$stage/tls" "$destination/"
    rmdir "$stage"
    if [[ -d $source/remote-access && -f $source/remote-access/tunnel.env ]]; then
        local target_ra_dir="$(dirname "$archive_dir")/remote-access"
        local target_state_dir="$target_ra_dir/state"
        local ra_tmp_env=""
        assert_no_symlink_components "$target_ra_dir"
        install -d -m 0700 "$target_ra_dir" "$target_state_dir"
        assert_no_symlink_components "$target_state_dir"
        chmod 0700 "$target_ra_dir" "$target_state_dir"
        if [[ ${EUID:-$(id -u)} -eq 0 && $(uname -s) != Darwin ]]; then
            chown 10002:10002 "$target_state_dir" ||
                fail "Unable to assign remote-access tunnel state ownership: $target_state_dir"
        fi
        if [[ -f $source/remote-access/tunnel-auth-key.txt ]]; then
            local target_key="$target_ra_dir/tunnel-auth-key.txt"
            [[ ! -L $target_key ]] || fail "Refusing symlinked tunnel-auth-key.txt: $target_key"
            local tmp_key
            tmp_key=$(mktemp "$target_ra_dir/.tunnel-auth-key.tmp.XXXXXX")
            chmod 0400 "$tmp_key"
            cat -- "$source/remote-access/tunnel-auth-key.txt" >"$tmp_key"
            if [[ ${EUID:-$(id -u)} -eq 0 && $(uname -s) != Darwin ]]; then
                chown 10002:10002 "$tmp_key" || {
                    rm -f -- "$tmp_key"
                    fail "Unable to assign tunnel-auth-key ownership: $target_key"
                }
            fi
            chmod 0400 "$tmp_key"
            mv -f -- "$tmp_key" "$target_key"
        fi
        if [[ -f $source/remote-access/tailscaled.state ]]; then
            local target_node_dir="$target_state_dir/node"
            local target_ts_state="$target_node_dir/tailscaled.state"
            install -d -m 0700 "$target_node_dir"
            assert_no_symlink_components "$target_node_dir"
            [[ ! -L $target_ts_state ]] || fail "Refusing symlinked tailscaled.state: $target_ts_state"
            local tmp_ts
            tmp_ts=$(mktemp "$target_node_dir/.tailscaled.state.tmp.XXXXXX")
            chmod 0600 "$tmp_ts"
            cat -- "$source/remote-access/tailscaled.state" >"$tmp_ts"
            if [[ ${EUID:-$(id -u)} -eq 0 && $(uname -s) != Darwin ]]; then
                chown -R 10002:10002 "$target_state_dir" || {
                    rm -f -- "$tmp_ts"
                    fail "Unable to assign remote-access tunnel state ownership: $target_state_dir"
                }
            fi
            chmod 0600 "$tmp_ts"
            mv -f -- "$tmp_ts" "$target_ts_state"
        fi
        [[ ! -L "$target_ra_dir/tunnel.env" ]] || fail "Refusing symlinked tunnel.env: $target_ra_dir/tunnel.env"
        ra_tmp_env=$(mktemp "$target_ra_dir/.tunnel.env.tmp.XXXXXX")
        chmod 0600 "$ra_tmp_env"
        awk -F= -v keyf="$target_ra_dir/tunnel-auth-key.txt" -v sdir="$target_state_dir" '
            $1 == "TUNNEL_AUTH_KEY_FILE" { print "TUNNEL_AUTH_KEY_FILE=" keyf; next }
            $1 == "TUNNEL_STATE_DIR" { print "TUNNEL_STATE_DIR=" sdir; next }
            { print }
        ' "$source/remote-access/tunnel.env" >"$ra_tmp_env"
        chmod 0600 "$ra_tmp_env"
        mv -f -- "$ra_tmp_env" "$target_ra_dir/tunnel.env"
    fi
}

clear_restore_recovery_settings() {
    local setting
    for setting in restore_command recovery_target recovery_target_timeline recovery_target_action; do
        psql_admin --quiet --command "ALTER SYSTEM RESET $setting;" >/dev/null
    done
    psql_admin --quiet --command 'SELECT pg_reload_conf();' >/dev/null
}

assert_restore_settings_removed_from_data_volume() {
    local pg_image target_major
    pg_image=$(postgres_image)
    target_major=$(postgres_image_major_version "$pg_image") ||
        fail "Could not determine PG_MAJOR from release PostGIS image: $pg_image"
    docker run --rm --network none --read-only --cap-drop ALL --security-opt no-new-privileges \
        --user 999:999 --entrypoint sh --volume oscar_postgres_data:/var/lib/postgresql:ro \
        "$pg_image" -eu -c '
            pgdata="/var/lib/postgresql/$1/docker"
            test ! -e "$pgdata/recovery.signal"
            test ! -e "$pgdata/standby.signal"
            test ! -e "$pgdata/postgresql.auto.conf" ||
                ! grep -Eq "^[[:space:]]*(restore_command|recovery_target|recovery_target_timeline|recovery_target_action)[[:space:]]*=" "$pgdata/postgresql.auto.conf"
        ' check-restore-settings "$target_major"
}

confirm_clean_restored_postgres_runtime() {
    local expected_timeline=$1 expected_epoch_id=$2 status recovery timeline settings archive_mode receipt
    status=$(psql_admin --quiet --tuples-only --no-align --command \
        "SELECT CASE WHEN pg_is_in_recovery() THEN '1' ELSE '0' END||'|'||timeline_id FROM pg_control_checkpoint();")
    IFS='|' read -r recovery timeline <<<"$status"
    [[ $recovery == 0 && $timeline == "$expected_timeline" ]] ||
        fail "Restored PostgreSQL did not retain its promoted timeline across recovery cleanup (expected=$expected_timeline, status=$status)."

    settings=$(psql_admin --quiet --tuples-only --no-align --command \
        "SELECT count(*) FILTER (WHERE (name='restore_command' AND setting='') OR (name='recovery_target' AND setting='') OR (name='recovery_target_timeline' AND setting='latest') OR (name='recovery_target_action' AND setting='pause'))||'|'||CASE WHEN bool_and(NOT pending_restart) THEN '1' ELSE '0' END FROM pg_settings WHERE name IN ('restore_command','recovery_target','recovery_target_timeline','recovery_target_action');")
    [[ $settings == '4|1' ]] ||
        fail "Restored PostgreSQL retained recovery settings after its cleanup restart: $settings"

    archive_mode=$(psql_admin --quiet --tuples-only --no-align --command 'SHOW archive_mode;' | tr -d '[:space:]')
    [[ $archive_mode == off ]] || fail "Restored PostgreSQL unexpectedly enabled continuous WAL archiving: $archive_mode"
    receipt=$(psql_admin --quiet --tuples-only --no-align --command \
        "SELECT state FROM oscar_backup_epoch WHERE id='$expected_epoch_id'::uuid;" | tr -d '[:space:]')
    [[ $receipt == VERIFIED ]] ||
        fail 'The post-promotion VERIFIED receipt did not survive checkpoint and clean restart.'
}

prove_restored_postgres_timeline() {
    local source_timeline=$1 root=$2 backup_id=$3 epoch_id=$4 postgres_lsn=$5
    local status recovery current receipt
    [[ $source_timeline =~ ^[1-9][0-9]{0,9}$ ]] || fail 'Restore helper returned an invalid source PostgreSQL timeline.'

    status=$(psql_admin --quiet --tuples-only --no-align --command \
        "SELECT CASE WHEN pg_is_in_recovery() THEN '1' ELSE '0' END||'|'||timeline_id FROM pg_control_checkpoint();")
    IFS='|' read -r recovery current <<<"$status"
    [[ $recovery == 0 && $current =~ ^[1-9][0-9]{0,9}$ && $current -gt $source_timeline ]] ||
        fail "Restored PostgreSQL did not promote onto a fresh timeline (source=$source_timeline, status=$status)."

    # Reconstruct the authenticated backup-verification catalog row that could
    # not be present in the base backup itself.  This semantic post-promotion
    # write is deliberately made before checkpointing so the clean-restart
    # proof covers a semantic commit on the new timeline.
    upsert_verified_backup_epoch "$root" "$backup_id" "$epoch_id" "$postgres_lsn"
    receipt=$(psql_admin --quiet --tuples-only --no-align --command \
        "SELECT state FROM oscar_backup_epoch WHERE id='$epoch_id'::uuid;" | tr -d '[:space:]')
    [[ $receipt == VERIFIED ]] || fail 'Restored PostgreSQL did not commit the post-promotion VERIFIED receipt.'
    psql_admin --quiet --command 'CHECKPOINT;' >/dev/null
    clear_restore_recovery_settings
    restored_promoted_timeline=$current
}

restore_backup() (
    require_admin; require_configured; require_backup_key
    require_single_backup_mode
    local backup_id='' confirmation='' source_timeline restore_epoch_id restore_postgres_lsn restore_temp restore_stage
    local restored_promoted_timeline='' image current_id='' schema_version
    while (($#)); do
        case $1 in
            --backup) backup_id=${2:?missing backup id}; shift 2 ;;
            --confirm) confirmation=${2:?missing confirmation}; shift 2 ;;
            *) fail "Unknown restore option: $1" ;;
        esac
    done
    valid_backup_id "$backup_id" || fail 'A valid --backup ID is required.'
    [[ $confirmation == "$backup_id" ]] || fail "Restore is destructive. Re-run with --confirm $backup_id"
    assert_deployment_volume_ownership
    image=$(oscar_image)
    require_local_image "$image"
    if [[ -e $backup_dir/CURRENT || -L $backup_dir/CURRENT ]]; then
        current_id=$(validate_current_backup_pointer)
        [[ $current_id == "$backup_id" ]] ||
            fail 'Restore may use only the authenticated recovery point named by CURRENT.'
    fi
    recover_single_backup_state "$image" false
    if [[ -e $backup_dir/CURRENT || -L $backup_dir/CURRENT ]]; then
        current_id=$(validate_current_backup_pointer "$image")
        [[ $current_id == "$backup_id" ]] ||
            fail 'Restore may use only the authenticated recovery point named by CURRENT.'
    fi
    local root="$backup_dir/$backup_id"
    [[ -d $root ]] || fail "Backup does not exist: $root"
    require_restore_compatibility "$root"
    verify_backup "$backup_id" read-only
    schema_version=$(backup_schema_version "$root")
    if [[ $schema_version == 2 ]]; then
        [[ $current_id == "$backup_id" ]] ||
            fail 'Schema-version-2 restore requires its authenticated CURRENT pointer.'
        accepted_schema_v2_backup_for_cleanup "$backup_id" ||
            fail 'Schema-version-2 restore requires fully authenticated acceptance sidecars.'
    else
        # Schema v1 predates CURRENT/JOURNAL_CONFIRMED. Its immutable core must
        # still pass the complete v1 verifier before acceptance and restore.
        verify_backup "$backup_id"
    fi
    require_restore_compatibility "$root"
    assert_deployment_volume_ownership

    restore_temp=$(mktemp -d "$script_dir/.restore-secrets.XXXXXX")
    restore_stage=$(mktemp -d "$backup_dir/.restore-payload-$backup_id.XXXXXX")
    restored_postgres_running=false
    chmod 0700 "$restore_temp" "$restore_stage"
    mkdir "$restore_stage/postgres"
    cp -a "$root/postgres/." "$restore_stage/postgres/"
    cp -a "$root/oscar-state.tar.gz" "$root/archive.tar.gz" "$restore_stage/"
    chown -R 999:999 "$restore_stage/postgres"
    chown 10001:10001 "$restore_stage/oscar-state.tar.gz" "$restore_stage/archive.tar.gz"
    find "$restore_stage" -type d -exec chmod 0700 {} +
    find "$restore_stage" -type f -exec chmod 0600 {} +
    cleanup_restore_staging() {
        local status=$?
        if $restored_postgres_running; then compose stop postgres >/dev/null 2>&1 || true; fi
        rm -rf -- "$restore_temp" "$restore_stage"
        return "$status"
    }
    trap cleanup_restore_staging EXIT
    docker run --rm --network none --read-only --cap-drop ALL --security-opt no-new-privileges \
        --workdir / --user 0:0 --entrypoint sh \
        --volume "$root:/backup:ro" --volume "$restore_temp:/restore" --volume "$backup_key_file:/backup-key.txt:ro" \
        "oscar:$required_release_version" -eu -c \
        'openssl enc -d -aes-256-cbc -pbkdf2 -pass file:/backup-key.txt -in /backup/deployment-secrets.tar.gz.enc | tar -C /restore --no-same-owner --no-overwrite-dir -xzf -'
    prepare_restored_credentials_exact "$restore_temp" "$script_dir"

    local safety="$script_dir/pre-restore-$backup_id"
    heading "Restoring backup $backup_id"
    [[ ! -e $safety && ! -L $safety ]] ||
        fail "Pre-restore safety directory already exists; preserve or move it before retrying: $safety"
    mkdir "$safety"
    chmod 0700 "$safety"
    cp -a "$script_dir/.env" "$script_dir/secrets" "$script_dir/tls" "$safety/"
    assert_deployment_volume_ownership
    stop_deployment_ordered
    local pg_image target_major
    pg_image=$(postgres_image)
    target_major=$(postgres_image_major_version "$pg_image") ||
        fail "Could not determine PG_MAJOR from release PostGIS image: $pg_image"
    source_timeline=$(docker run --rm --network none --read-only --cap-drop ALL --security-opt no-new-privileges \
        --user 999:999 --entrypoint sh --volume oscar_postgres_data:/var/lib/postgresql \
        --volume "$restore_stage/postgres:/restore-source:ro" "$pg_image" -eu -c '
            target_major=$1
            [ -f /restore-source/PG_VERSION ] || { echo "Restored PostgreSQL backup is missing PG_VERSION." >&2; exit 1; }
            backup_major=$(tr -d "[:space:]" </restore-source/PG_VERSION)
            [ "$backup_major" = "$target_major" ] || {
                printf "Backup PostgreSQL major (%s) does not match release PostgreSQL major (%s).\n" "$backup_major" "$target_major" >&2
                exit 1
            }
            find /var/lib/postgresql -mindepth 1 -maxdepth 1 -exec rm -rf -- {} +
            install -d -m 0700 "/var/lib/postgresql/$target_major" "/var/lib/postgresql/$target_major/docker"
            cp -a /restore-source/. "/var/lib/postgresql/$target_major/docker/"
            exec /usr/local/bin/oscar-prepare-restore "/var/lib/postgresql/$target_major/docker"
        ' restore-pg "$target_major")
    [[ $source_timeline =~ ^[1-9][0-9]{0,9}$ ]] || fail 'PostgreSQL restore preparation did not emit the authenticated source timeline.'
    docker run --rm --network none --read-only --cap-drop ALL --security-opt no-new-privileges \
        --user 10001:10001 --entrypoint sh --volume oscar_oscar_state:/state \
        --volume "$restore_stage/oscar-state.tar.gz:/restore-state.tar.gz:ro" "oscar:$required_release_version" -eu -c \
        'find /state -mindepth 1 -maxdepth 1 ! -name archive -exec rm -rf -- {} +; gz_dec="gzip -dc"; if command -v pigz >/dev/null 2>&1; then gz_dec="pigz -dc"; fi; tar --no-same-owner --no-overwrite-dir --strip-components=1 -C /state -I "$gz_dec" -xf /restore-state.tar.gz'
    docker run --rm --network none --read-only --cap-drop ALL --security-opt no-new-privileges \
        --user 10001:10001 --entrypoint sh --volume "$archive_dir:/archive" \
        --volume "$restore_stage/archive.tar.gz:/restore-archive.tar.gz:ro" "oscar:$required_release_version" -eu -c \
        'find /archive -mindepth 1 -maxdepth 1 ! -name .oscar-storage-root -exec rm -rf -- {} +; gz_dec="gzip -dc"; if command -v pigz >/dev/null 2>&1; then gz_dec="pigz -dc"; fi; tar --no-same-owner --no-overwrite-dir --strip-components=1 -C /archive -I "$gz_dec" -xf /restore-archive.tar.gz'
    assert_storage_root_identities
    install_prepared_credentials_exact "$restore_temp" "$script_dir"
    assert_deployment_volume_ownership
    rm -rf -- "$restore_temp" "$restore_stage"
    compose up --detach --no-deps --no-build --pull never --wait --wait-timeout 300 postgres
    restored_postgres_running=true
    restore_epoch_id=$(awk -F'"' '/"backupEpochId"/ {print $4; exit}' "$root/epoch.json")
    restore_postgres_lsn=$(awk -F'"' '/"postgresLsn"/ {print $4; exit}' "$root/epoch.json")
    valid_uuid "$restore_epoch_id" && [[ $restore_postgres_lsn =~ ^[0-9A-F]+/[0-9A-F]+$ ]] ||
        fail 'Authenticated restore epoch fields are invalid.'
    prove_restored_postgres_timeline "$source_timeline" "$root" "$backup_id" "$restore_epoch_id" "$restore_postgres_lsn"
    compose stop postgres
    restored_postgres_running=false
    assert_restore_settings_removed_from_data_volume
    compose up --detach --no-deps --no-build --pull never --wait --wait-timeout 300 postgres
    restored_postgres_running=true
    confirm_clean_restored_postgres_runtime "$restored_promoted_timeline" "$restore_epoch_id"
    vacuumdb_analyze_in_stages
    restored_postgres_running=false
    compose up --detach --no-deps --no-build --pull never --wait --wait-timeout 300 oscar gateway
    if [[ ${OSCAR_STORAGE_TEST_MODE:-0} != 1 || ${OSCAR_REMOTE_ACCESS_TEST_ALLOW:-0} == 1 ]]; then
        if [[ -f "$script_dir/oscar-common.sh" && ! -L "$script_dir/oscar-common.sh" ]]; then
            # shellcheck source=oscar-common.sh
            source "$script_dir/oscar-common.sh"
        fi
        local ra_ctl=''
        if declare -F oscar_find_ctl_bin >/dev/null 2>&1 && ra_ctl=$(oscar_find_ctl_bin "$script_dir"); then
            OSCAR_RELEASE_DIR="$script_dir" "$ra_ctl" remote-access sync --dir "$script_dir" || true
        fi
    fi
    trap - EXIT
    printf 'Restore complete. Pre-restore deployment credentials were preserved at %s\n' "$safety"
)

archive_status() {
    require_configured
    psql_admin --command "SELECT g.store_key, g.id_scope, g.state, g.profile, count(*) generations, coalesce(sum(g.row_count),0) rows, pg_size_pretty(coalesce(sum(o.bytes),0)) bytes FROM oscar_archive_generation g LEFT JOIN oscar_archive_object o ON o.generation_id=g.id AND o.kind='OBSERVATIONS_PARQUET' GROUP BY g.store_key, g.id_scope, g.state, g.profile ORDER BY g.store_key, g.id_scope, g.state, g.profile;"
    psql_admin --command "SELECT store_key, id_scope, count(*) active_holds FROM oscar_retention_hold WHERE released_at IS NULL GROUP BY store_key, id_scope ORDER BY store_key, id_scope;"
    audit_archive_filesystem
}

archive_hold() {
    require_admin; require_configured
    local action=${1:-list}; (($#)) && shift
    case $action in
        list)
            psql_admin --command "SELECT id, store_key, id_scope, subject_type, subject_id, resolution_mode, reason, created_by, created_at, released_at, released_by FROM oscar_retention_hold ORDER BY (released_at IS NULL) DESC, store_key, id_scope, created_at DESC;"
            ;;
        create)
            local subject_type='' subject_id='' reason='' created_by=${SUDO_USER:-${USER:-administrator}} hold_id safe_reason numeric_subject=0 generation_subject=00000000-0000-4000-8000-000000000000
            local hold_result resolution_mode
            local store_key='' id_scope=''
            while (($#)); do
                case $1 in
                    --generation) subject_type=ARCHIVE_GENERATION; subject_id=${2:?missing generation}; shift 2 ;;
                    --observation) subject_type=OBSERVATION; subject_id=${2:?missing observation ID}; shift 2 ;;
                    --store-key) store_key=${2:?missing store key}; shift 2 ;;
                    --id-scope) id_scope=${2:?missing ID scope}; shift 2 ;;
                    --reason) reason=${2:?missing reason}; shift 2 ;;
                    --created-by) created_by=${2:?missing creator}; shift 2 ;;
                    *) fail "Unknown hold create option: $1" ;;
                esac
            done
            if [[ $subject_type == ARCHIVE_GENERATION ]]; then
                valid_uuid "$subject_id" || fail 'Specify exactly one valid --generation UUID or --observation numeric ID.'
            elif [[ $subject_type == OBSERVATION ]]; then
                valid_observation_id "$subject_id" || fail 'Specify exactly one valid --generation UUID or --observation numeric ID.'
            else
                fail 'Specify exactly one valid --generation UUID or --observation numeric ID.'
            fi
            valid_store_key "$store_key" || fail '--store-key must be the archive store/table identifier shown by archive status.'
            valid_id_scope "$id_scope" || fail '--id-scope must be a signed 32-bit integer shown by archive status.'
            [[ $reason =~ ^[A-Za-z0-9][A-Za-z0-9[:space:]._,:/@+()=-]{0,255}$ ]] || fail 'Reason contains unsupported characters or exceeds 256 characters.'
            [[ $created_by =~ ^[A-Za-z0-9_.@-]{1,128}$ ]] || fail 'Invalid creator.'
            safe_reason=${reason//\'/\'\'}
            [[ $subject_type == OBSERVATION ]] && numeric_subject=$subject_id
            [[ $subject_type == ARCHIVE_GENERATION ]] && generation_subject=$subject_id
            # ID blocks are coarse for sparse/interleaved generations.  An
            # exact hot row is authoritative; ranges are a cold-only fallback.
            hold_result=$(psql_admin --quiet --tuples-only --no-align --command "BEGIN;
                LOCK TABLE oscar_retention_hold IN SHARE ROW EXCLUSIVE MODE;
                WITH eligible AS (
                    SELECT CASE
                        WHEN '$subject_type'='ARCHIVE_GENERATION' AND EXISTS (
                            SELECT 1 FROM oscar_archive_generation
                            WHERE id='$generation_subject' AND store_key='$store_key' AND id_scope=$id_scope
                              AND state IN ('ACTIVE','SEALED')
                        ) THEN 'GENERATION_EXACT'
                        WHEN '$subject_type'='OBSERVATION' AND NOT EXISTS (
                                SELECT 1 FROM oscar_tombstone
                                WHERE subject_type='OBSERVATION' AND store_key='$store_key' AND id_scope=$id_scope
                                  AND subject_id='$subject_id'
                            ) THEN CASE
                                WHEN EXISTS (
                                    SELECT 1 FROM \"$store_key\" any_hot_row
                                    WHERE any_hot_row.id='$numeric_subject'::bigint
                                ) THEN CASE WHEN EXISTS (
                                        SELECT 1 FROM \"$store_key\" exact_hot_row
                                        WHERE exact_hot_row.id='$numeric_subject'::bigint
                                          AND (exact_hot_row.archivegenerationid IS NULL OR EXISTS (
                                              SELECT 1 FROM oscar_archive_generation exact_owner
                                              WHERE exact_owner.id=exact_hot_row.archivegenerationid
                                                AND exact_owner.store_key='$store_key' AND exact_owner.id_scope=$id_scope
                                                AND exact_owner.state IN ('ACTIVE','SEALED')
                                          ))
                                    ) THEN 'HOT_EXACT' END
                                WHEN EXISTS (
                                        SELECT 1 FROM oscar_archive_id_block active_block
                                        JOIN oscar_archive_generation active_generation ON active_generation.id=active_block.generation_id
                                        WHERE '$numeric_subject'::bigint BETWEEN active_block.min_id AND active_block.max_id
                                          AND active_generation.store_key='$store_key' AND active_generation.id_scope=$id_scope
                                          AND active_generation.state IN ('ACTIVE','SEALED')
                                    ) AND NOT EXISTS (
                                        SELECT 1 FROM oscar_archive_id_block retired_block
                                        JOIN oscar_archive_generation retired_generation ON retired_generation.id=retired_block.generation_id
                                        WHERE '$numeric_subject'::bigint BETWEEN retired_block.min_id AND retired_block.max_id
                                          AND retired_generation.store_key='$store_key' AND retired_generation.id_scope=$id_scope
                                          AND retired_generation.state IN ('DELETING','PURGED')
                                    ) THEN 'COLD_RANGE_CONSERVATIVE'
                            END
                    END AS resolution_mode
                ), inserted AS (
                    INSERT INTO oscar_retention_hold(id,store_key,id_scope,subject_type,subject_id,resolution_mode,reason,created_by)
                    SELECT gen_random_uuid(),'$store_key',$id_scope,'$subject_type','$subject_id',resolution_mode,'$safe_reason','$created_by'
                      FROM eligible WHERE resolution_mode IS NOT NULL
                    RETURNING id,resolution_mode
                )
                SELECT coalesce((SELECT id::text||chr(9)||resolution_mode FROM inserted),'REJECTED');
                COMMIT;" | tr -d '\r')
            [[ $hold_result != REJECTED ]] ||
                fail 'The hold target is unknown, already purged/tombstoned, or currently being deleted.'
            IFS=$'\t' read -r hold_id resolution_mode <<<"$hold_result"
            valid_uuid "$hold_id" || fail 'PostgreSQL did not return a valid hold ID.'
            [[ $resolution_mode == GENERATION_EXACT || $resolution_mode == HOT_EXACT ||
               $resolution_mode == COLD_RANGE_CONSERVATIVE ]] ||
                fail 'PostgreSQL did not return a valid hold resolution mode.'
            printf 'Retention hold created: %s (store=%s, id-scope=%s, resolution=%s)\n' \
                "$hold_id" "$store_key" "$id_scope" "$resolution_mode"
            ;;
        release)
            local hold_id='' released_by=${SUDO_USER:-${USER:-administrator}}
            while (($#)); do
                case $1 in
                    --id) hold_id=${2:?missing hold ID}; shift 2 ;;
                    --released-by) released_by=${2:?missing releaser}; shift 2 ;;
                    *) fail "Unknown hold release option: $1" ;;
                esac
            done
            valid_uuid "$hold_id" || fail 'A valid --id UUID is required.'
            [[ $released_by =~ ^[A-Za-z0-9_.@-]{1,128}$ ]] || fail 'Invalid releaser.'
            [[ $(psql_admin --quiet --tuples-only --no-align --command \
                "BEGIN; LOCK TABLE oscar_retention_hold IN SHARE ROW EXCLUSIVE MODE;
                 WITH changed AS (UPDATE oscar_retention_hold SET released_at=now(), released_by='$released_by' WHERE id='$hold_id' AND released_at IS NULL RETURNING 1) SELECT count(*) FROM changed;
                 COMMIT;" | tr -d '[:space:]') == 1 ]] ||
                fail 'Hold is unknown or already released.'
            printf 'Retention hold released: %s\n' "$hold_id"
            ;;
        *) fail "Unknown archive hold action: $action" ;;
    esac
}

archive_verify() (
    require_configured
    local partial_mode=${1:-allow-recent-partials} failures=0 catalog_failures=0 bad_hash_lines=0 hash_mismatches=0 hash_rc=0
    local row_type generation kind object_count object_state
    local relative expected generation_object_path generation_sha generation_manifest_path
    local actual path root_real catalog_sql catalog_snapshot catalog_after scratch has_stream_set schema_count_sql
    local expected_objects expected_sorted expected_paths_sorted fs_files_nul fs_files_lines anomalous_paths verified_paths verified_paths_nul
    local actual_hashes actual_formatted actual_sorted failed_paths
    local verified_count hash_procs shard_idx shard_in shard_out shard_rc pid
    local -a hash_cmd hash_pids=()
    [[ $partial_mode == allow-recent-partials || $partial_mode == reject-partials ]] ||
        fail "Unknown archive verification partial mode: $partial_mode"
    has_stream_set=$(psql_admin --tuples-only --no-align --command \
        "SELECT (to_regclass(current_schema()||'.oscar_archive_stream_set') IS NOT NULL)::int;" 2>/dev/null | tr -d '[:space:]' || true)
    if [[ $has_stream_set == 1 ]]; then
        schema_count_sql="CASE WHEN g.telemetry_stream_set_id IS NOT NULL
                         THEN coalesce((SELECT CASE WHEN cardinality(ss.datastream_ids) > 0
                                                     AND cardinality(ss.datastream_ids) = cardinality(ss.schema_sha256s)
                                                     AND NOT EXISTS (SELECT 1 FROM oscar_archive_schema schema_row
                                                                      WHERE schema_row.generation_id=g.id
                                                                        AND NOT (schema_row.datastream_id = ANY (ss.datastream_ids)))
                                                    THEN cardinality(ss.datastream_ids)::text ELSE '0' END
                                          FROM oscar_archive_stream_set ss
                                         WHERE ss.id=g.telemetry_stream_set_id), '0')
                         ELSE (SELECT count(*)::text FROM oscar_archive_schema schema_row
                                WHERE schema_row.generation_id=g.id) END"
    else
        schema_count_sql="(SELECT count(*)::text FROM oscar_archive_schema schema_row
                      WHERE schema_row.generation_id=g.id)"
    fi
    catalog_sql="WITH required(kind) AS (VALUES ('OBSERVATIONS_PARQUET'),('GENERATION_MANIFEST'),('DATASTREAM_SCHEMAS')),
         required_rows AS (
             SELECT 'REQUIRED'::text row_type, g.id::text generation_id, required.kind,
                    count(o.generation_id) object_count, coalesce(min(o.state),'') object_state,
                    coalesce(min(o.relative_path),'') relative_path, coalesce(min(o.sha256),'') object_sha,
                    coalesce(g.object_path,'') generation_object_path,
                    coalesce(g.sha256,'') generation_sha,
                    coalesce(g.manifest_path,'') generation_manifest_path
               FROM oscar_archive_generation g CROSS JOIN required
               LEFT JOIN oscar_archive_object o ON o.generation_id=g.id AND o.kind=required.kind
              WHERE g.state IN ('ACTIVE','SEALED')
              GROUP BY g.id, required.kind, g.object_path, g.sha256, g.manifest_path
         ), additional_rows AS (
             SELECT 'ADDITIONAL'::text, g.id::text, coalesce(o.kind,''), 1::bigint, o.state,
                    coalesce(o.relative_path,''), coalesce(o.sha256,''), coalesce(g.object_path,''),
                    coalesce(g.sha256,''), coalesce(g.manifest_path,'')
              FROM oscar_archive_object o JOIN oscar_archive_generation g ON g.id=o.generation_id
              WHERE o.state='ACTIVE'
                AND g.state IN ('ACTIVE','SEALED')
                AND (o.kind IS NULL OR o.kind NOT IN ('OBSERVATIONS_PARQUET','GENERATION_MANIFEST','DATASTREAM_SCHEMAS'))
         ), invalid_owner_rows AS (
             SELECT 'INVALID_OWNER'::text, g.id::text, coalesce(o.kind,''), 1::bigint, o.state,
                    coalesce(o.relative_path,''), coalesce(o.sha256,''), coalesce(g.object_path,''),
                    coalesce(g.sha256,''), coalesce(g.manifest_path,'')
               FROM oscar_archive_object o JOIN oscar_archive_generation g ON g.id=o.generation_id
              WHERE o.state='ACTIVE' AND g.state NOT IN ('ACTIVE','SEALED')
         ), integrity_rows AS (
             SELECT 'RELATIONAL'::text, g.id::text, 'ID_BLOCK_AND_SCHEMAS'::text,
                    (SELECT count(*) FROM oscar_archive_id_block block
                      WHERE block.generation_id=g.id)::bigint,
                    CASE WHEN (SELECT count(*) FROM oscar_archive_id_block block
                                WHERE block.generation_id=g.id)=1
                              AND EXISTS (SELECT 1 FROM oscar_archive_id_block block
                                           WHERE block.generation_id=g.id
                                             AND block.min_id=g.min_id AND block.max_id=g.max_id)
                         THEN 'MATCH' ELSE 'MISMATCH' END,
                    $schema_count_sql,
                    ''::text, coalesce(g.object_path,''), coalesce(g.sha256,''),
                    coalesce(g.manifest_path,'')
               FROM oscar_archive_generation g
              WHERE g.state IN ('ACTIVE','SEALED')
         )
         SELECT * FROM required_rows UNION ALL SELECT * FROM additional_rows
         UNION ALL SELECT * FROM invalid_owner_rows
         UNION ALL SELECT * FROM integrity_rows
         ORDER BY generation_id, row_type, kind, relative_path, object_sha;"
    umask 077
    scratch=$(mktemp -d "${TMPDIR:-/tmp}/oscar-archive-verify.XXXXXX")
    cleanup_verify_scratch() {
        trap '' HUP INT TERM
        local bg_pid
        for bg_pid in ${hash_pids[@]+"${hash_pids[@]}"}; do
            [[ -n $bg_pid ]] || continue
            kill "$bg_pid" >/dev/null 2>&1 || true
            wait "$bg_pid" >/dev/null 2>&1 || true
        done
        hash_pids=()
        case $scratch in "${TMPDIR:-/tmp}"/oscar-archive-verify.*) rm -rf -- "$scratch" ;; esac
    }
    trap cleanup_verify_scratch EXIT
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM
    catalog_snapshot=$scratch/catalog-before
    catalog_after=$scratch/catalog-after
    expected_objects=$scratch/expected-objects
    expected_sorted=$scratch/expected-sorted
    expected_paths_sorted=$scratch/expected-paths-sorted
    fs_files_nul=$scratch/fs-files-nul
    fs_files_lines=$scratch/fs-files-lines
    anomalous_paths=$scratch/anomalous-paths
    verified_paths=$scratch/verified-paths
    verified_paths_nul=$scratch/verified-paths-nul
    actual_hashes=$scratch/actual-hashes
    actual_formatted=$scratch/actual-formatted
    actual_sorted=$scratch/actual-sorted
    failed_paths=$scratch/failed-paths
    : >"$expected_objects"
    : >"$actual_hashes"
    : >"$actual_formatted"
    : >"$failed_paths"
    # One PostgreSQL statement provides a canonical catalog snapshot. Repeating
    # it after hashing/filesystem reconciliation detects background activation
    # and any concurrent purge without routinely stopping OSCAR.
    psql_admin --tuples-only --no-align --field-separator=$'\x1f' --command "$catalog_sql" \
        >"$catalog_snapshot"

    if [[ $(declare -f archive_object_path) == "$_oscar_builtin_archive_object_path_def" &&
          $(declare -f sha256_file) == "$_oscar_builtin_sha256_file_def" ]] &&
       find "$archive_dir" -maxdepth 0 -printf '' >/dev/null 2>&1; then
        # Single-pass O(N) catalog validation (POSIX/mawk/gawk compatible, zero per-row
        # Bash regex loops at Year-10 525k+ object scale).
        catalog_failures=$(LC_ALL=C awk -v out_file="$expected_objects" '
            BEGIN {
                FS = "\037"
                H = "[0-9a-fA-F]"; H3 = H H H; H4 = H3 H; H8 = H4 H4; H12 = H8 H4
                uuid_re = "^" H8 "-" H4 "-[1-5]" H3 "-[89abAB]" H3 "-" H12 "$"
                h = "[0-9a-f]"; h4 = h h h h; h8 = h4 h4; h16 = h8 h8
                sha_re = "^" h16 h16 h16 h16 "$"
                pos_int_re = "^[1-9][0-9]*$"
                rel_re = "^[A-Za-z0-9][A-Za-z0-9._/+=-]*$"
                failures = 0
            }
            {
                row_type = $1
                generation = $2
                kind = $3
                object_count = $4
                object_state = $5
                relative = $6
                expected = $7
                gen_obj_path = $8
                gen_sha = $9
                gen_manifest_path = $10
                if (generation == "") next
                if (row_type == "REQUIRED") {
                    if (generation !~ uuid_re ||
                        (kind != "OBSERVATIONS_PARQUET" && kind != "GENERATION_MANIFEST" && kind != "DATASTREAM_SCHEMAS") ||
                        object_count != "1" || object_state != "ACTIVE" || expected !~ sha_re ||
                        gen_obj_path == "" || gen_sha !~ sha_re || gen_manifest_path == "" ||
                        (kind == "OBSERVATIONS_PARQUET" && (relative != gen_obj_path || expected != gen_sha)) ||
                        (kind == "GENERATION_MANIFEST" && relative != gen_manifest_path)) {
                        printf "Incomplete query-visible archive generation: generation=%s kind=%s count=%s state=%s\n", \
                            generation, kind, object_count, object_state > "/dev/stderr"
                        failures++
                        next
                    }
                } else if (row_type == "ADDITIONAL") {
                    if (generation !~ uuid_re || kind == "" || object_count != "1" ||
                        object_state != "ACTIVE" || expected !~ sha_re) {
                        printf "Unsafe additional archive catalog row: generation=%s kind=%s\n", \
                            generation, kind > "/dev/stderr"
                        failures++
                        next
                    }
                } else if (row_type == "INVALID_OWNER") {
                    printf "Active archive object belongs to a non-query-visible generation: generation=%s kind=%s\n", \
                        generation, kind > "/dev/stderr"
                    failures++
                    next
                } else if (row_type == "RELATIONAL") {
                    if (generation !~ uuid_re || kind != "ID_BLOCK_AND_SCHEMAS" ||
                        object_count != "1" || object_state != "MATCH" || relative !~ pos_int_re) {
                        printf "Invalid archive relational metadata: generation=%s blocks=%s bounds=%s schemas=%s\n", \
                            generation, object_count, object_state, relative > "/dev/stderr"
                        failures++
                    }
                    next
                } else {
                    printf "Unsafe archive catalog snapshot row type: %s\n", row_type > "/dev/stderr"
                    failures++
                    next
                }
                if (relative !~ rel_re || substr(relative, 1, 1) == "/" || index(relative, "//") > 0 || index("/" relative "/", "/../") > 0) {
                    printf "ERROR: Catalog contains unsafe object path: %s\n", relative > "/dev/stderr"
                    failures++
                    next
                }
                printf "%s\t%s\n", relative, expected > out_file
            }
            END {
                printf "%d\n", failures + 0
            }
        ' "$catalog_snapshot") || fail 'Archive catalog snapshot validation failed.'
        failures=$((failures + catalog_failures))

        if [[ -s $expected_objects ]]; then
            root_real=$(realpath "$archive_dir") || fail "Archive root is unavailable: $archive_dir"
            [[ -d $root_real && ! -L $archive_dir ]] || fail "Archive root is not a regular directory: $archive_dir"

            # Non-following lstat tree walk confirms every verified file exists,
            # is a regular non-symlink file, and lies under real non-symlink
            # directories strictly confined inside root_real — eliminating
            # 1.5M+ per-file realpath forks before batched SHA-256 hashing.
            find "$root_real" -mindepth 1 -type f -printf '%P\0' >"$fs_files_nul"
            LC_ALL=C tr '\000\012' '\012\037' <"$fs_files_nul" >"$fs_files_lines"
            LC_ALL=C sort -u "$fs_files_lines" -o "$fs_files_lines"
            LC_ALL=C cut -f1 "$expected_objects" | LC_ALL=C sort -u >"$expected_paths_sorted"
            LC_ALL=C comm -23 "$expected_paths_sorted" "$fs_files_lines" >"$anomalous_paths"
            LC_ALL=C comm -12 "$expected_paths_sorted" "$fs_files_lines" >"$verified_paths"

            while IFS= read -r relative; do
                [[ -n $relative ]] || continue
                if ! path=$(archive_object_path "$relative" false); then
                    printf '%s\n' "$relative" >>"$failed_paths"
                    failures=$((failures + 1))
                    continue
                fi
                actual=$(sha256_file "$path")
                printf '%s  %s\n' "$actual" "$relative" >>"$actual_hashes"
            done <"$anomalous_paths"

            if [[ -s $verified_paths ]]; then
                if command -v sha256sum >/dev/null 2>&1; then
                    hash_cmd=(sha256sum --)
                else
                    hash_cmd=(shasum --algorithm 256 --)
                fi
                hash_rc=0
                verified_count=$(wc -l <"$verified_paths" | tr -d '[:space:]')
                hash_procs=$(nproc 2>/dev/null || getconf _NPROCESSORS_ONLN 2>/dev/null || echo 1)
                [[ $hash_procs =~ ^[0-9]+$ ]] || hash_procs=1
                if ((hash_procs < 1)); then
                    hash_procs=1
                elif ((hash_procs > 8)); then
                    hash_procs=8
                fi
                if ((verified_count >= 64 && hash_procs > 1)); then
                    LC_ALL=C awk -v n="$hash_procs" -v prefix="$scratch/hash-shard-" '
                        {
                            idx = (NR - 1) % n
                            out = prefix idx ".in"
                            opened[idx] = 1
                            print > out
                        }
                        END {
                            for (i = 0; i < n; i++) {
                                if (opened[i]) close(prefix i ".in")
                            }
                        }
                    ' "$verified_paths"
                    hash_pids=()
                    for ((shard_idx = 0; shard_idx < hash_procs; shard_idx++)); do
                        shard_in="$scratch/hash-shard-$shard_idx.in"
                        shard_out="$scratch/hash-shard-$shard_idx.out"
                        : >"$shard_out"
                        [[ -s $shard_in ]] || continue
                        (cd "$root_real" && LC_ALL=C tr '\012' '\000' <"$shard_in" | xargs -0 "${hash_cmd[@]}" >"$shard_out") &
                        hash_pids+=("$!")
                    done
                    for pid in ${hash_pids[@]+"${hash_pids[@]}"}; do
                        shard_rc=0
                        wait "$pid" || shard_rc=$?
                        if ((shard_rc != 0 && hash_rc == 0)); then
                            hash_rc=$shard_rc
                        fi
                    done
                    hash_pids=()
                    for ((shard_idx = 0; shard_idx < hash_procs; shard_idx++)); do
                        shard_in="$scratch/hash-shard-$shard_idx.in"
                        shard_out="$scratch/hash-shard-$shard_idx.out"
                        if [[ -s $shard_out ]]; then
                            cat "$shard_out" >>"$actual_hashes"
                        fi
                        rm -f -- "$shard_in" "$shard_out"
                    done
                else
                    LC_ALL=C tr '\012' '\000' <"$verified_paths" >"$verified_paths_nul"
                    (cd "$root_real" && xargs -0 "${hash_cmd[@]}" <"$verified_paths_nul") >>"$actual_hashes" || hash_rc=$?
                fi
                if ((hash_rc != 0)); then
                    printf 'Batched archive SHA-256 verification exited with status %d.\n' "$hash_rc" >&2
                    failures=$((failures + 1))
                fi
            fi

            bad_hash_lines=$(LC_ALL=C awk -v out_file="$actual_formatted" '
                BEGIN {
                    h = "[0-9a-f]"; h4 = h h h h; h8 = h4 h4; h16 = h8 h8
                    sha_re = "^" h16 h16 h16 h16 "$"
                    bad = 0
                }
                {
                    digest = substr($0, 1, 64)
                    sep = substr($0, 65, 2)
                    rel = substr($0, 67)
                    if (digest !~ sha_re || (sep != "  " && sep != " *") || rel == "") {
                        printf "Malformed checksum output line: %s\n", $0 > "/dev/stderr"
                        bad++
                        next
                    }
                    printf "%s\t%s\n", rel, digest > out_file
                }
                END {
                    printf "%d\n", bad + 0
                }
            ' "$actual_hashes") || fail 'Archive checksum output parsing failed.'
            failures=$((failures + bad_hash_lines))

            LC_ALL=C sort -t $'\t' -k1,1 "$expected_objects" >"$expected_sorted"
            LC_ALL=C sort -t $'\t' -k1,1 -u "$actual_formatted" >"$actual_sorted"
            hash_mismatches=$(LC_ALL=C awk \
                -v actual_file="$actual_sorted" \
                -v failed_file="$failed_paths" '
                BEGIN {
                    FS = "\t"
                    mismatches = 0
                    while ((getline fp < failed_file) > 0) {
                        if (fp != "") failed[fp] = 1
                    }
                    close(failed_file)
                    have_act = ((getline act_line < actual_file) > 0)
                    if (have_act) {
                        t = index(act_line, "\t")
                        act_rel = substr(act_line, 1, t - 1)
                        act_sha = substr(act_line, t + 1)
                    }
                }
                {
                    rel = $1
                    exp_sha = $2
                    if (rel in failed) next
                    while (have_act && act_rel < rel) {
                        have_act = ((getline act_line < actual_file) > 0)
                        if (have_act) {
                            t = index(act_line, "\t")
                            act_rel = substr(act_line, 1, t - 1)
                            act_sha = substr(act_line, t + 1)
                        }
                    }
                    if (!have_act || act_rel != rel || act_sha != exp_sha) {
                        printf "Checksum mismatch: %s\n", rel > "/dev/stderr"
                        mismatches++
                    }
                }
                END {
                    close(actual_file)
                    printf "%d\n", mismatches + 0
                }
            ' "$expected_sorted") || fail 'Archive checksum comparison failed.'
            failures=$((failures + hash_mismatches))
        fi
    else
        while IFS=$'\x1f' read -r row_type generation kind object_count object_state relative expected \
            generation_object_path generation_sha generation_manifest_path; do
            [[ -n $generation ]] || continue
            case $row_type in
                REQUIRED)
                    if ! valid_uuid "$generation" ||
                       [[ $kind != OBSERVATIONS_PARQUET && $kind != GENERATION_MANIFEST && $kind != DATASTREAM_SCHEMAS ]] ||
                       [[ $object_count != 1 || $object_state != ACTIVE || ! $expected =~ ^[0-9a-f]{64}$ ||
                          -z $generation_object_path || ! $generation_sha =~ ^[0-9a-f]{64}$ ||
                          -z $generation_manifest_path ]] ||
                       [[ $kind == OBSERVATIONS_PARQUET &&
                          ($relative != "$generation_object_path" || $expected != "$generation_sha") ]] ||
                       [[ $kind == GENERATION_MANIFEST && $relative != "$generation_manifest_path" ]]; then
                        printf 'Incomplete query-visible archive generation: generation=%s kind=%s count=%s state=%s\n' \
                            "$generation" "$kind" "$object_count" "$object_state" >&2
                        failures=$((failures+1))
                        continue
                    fi
                    ;;
                ADDITIONAL)
                    if ! valid_uuid "$generation" || [[ -z $kind || $object_count != 1 ||
                       $object_state != ACTIVE || ! $expected =~ ^[0-9a-f]{64}$ ]]; then
                        printf 'Unsafe additional archive catalog row: generation=%s kind=%s\n' \
                            "$generation" "$kind" >&2
                        failures=$((failures+1))
                        continue
                    fi
                    ;;
                INVALID_OWNER)
                    printf 'Active archive object belongs to a non-query-visible generation: generation=%s kind=%s\n' \
                        "$generation" "$kind" >&2
                    failures=$((failures+1))
                    continue
                    ;;
                RELATIONAL)
                    if ! valid_uuid "$generation" || [[ $kind != ID_BLOCK_AND_SCHEMAS ||
                       $object_count != 1 || $object_state != MATCH ||
                       ! $relative =~ ^[1-9][0-9]*$ ]]; then
                        printf 'Invalid archive relational metadata: generation=%s blocks=%s bounds=%s schemas=%s\n' \
                            "$generation" "$object_count" "$object_state" "$relative" >&2
                        failures=$((failures+1))
                    fi
                    continue
                    ;;
                *)
                    printf 'Unsafe archive catalog snapshot row type: %s\n' "$row_type" >&2
                    failures=$((failures+1))
                    continue
                    ;;
            esac
            if ! path=$(archive_object_path "$relative" false); then failures=$((failures+1)); continue; fi
            actual=$(sha256_file "$path")
            if [[ $actual != "$expected" ]]; then printf 'Checksum mismatch: %s\n' "$relative" >&2; failures=$((failures+1)); fi
        done <"$catalog_snapshot"
    fi
    if [[ $partial_mode == reject-partials ]]; then
        audit_archive_filesystem true
    else
        audit_archive_filesystem false
    fi
    psql_admin --tuples-only --no-align --field-separator=$'\x1f' --command "$catalog_sql" \
        >"$catalog_after"
    if ! cmp -s "$catalog_snapshot" "$catalog_after"; then
        printf 'Archive catalog changed during verification; no stable result was certified. Re-run archive verify.\n' >&2
        failures=$((failures+1))
    fi
    ((failures == 0)) || fail "$failures archive object verification failures"
    printf 'Every query-visible generation has exact ID-block bounds, schema rows, one required active object of each kind, and valid checksums.\n'
)

archive_dry_run() {
    require_admin; require_configured
    local before='' requested_by=${SUDO_USER:-${USER:-administrator}} store_key='' id_scope=''
    while (($#)); do
        case $1 in
            --before) before=${2:?missing UTC cutoff}; shift 2 ;;
            --store-key) store_key=${2:?missing store key}; shift 2 ;;
            --id-scope) id_scope=${2:?missing ID scope}; shift 2 ;;
            --requested-by) requested_by=${2:?missing requester}; shift 2 ;;
            *) fail "Unknown archive dry-run option: $1" ;;
        esac
    done
    valid_before "$before" || fail '--before must be UTC YYYY-MM-DDTHH:MM:SSZ.'
    valid_store_key "$store_key" || fail '--store-key must be the archive store/table identifier shown by archive status.'
    valid_id_scope "$id_scope" || fail '--id-scope must be a signed 32-bit integer shown by archive status.'
    [[ $requested_by =~ ^[A-Za-z0-9_.@-]{1,128}$ ]] || fail 'Invalid requester.'
    local plan token token_hash summary rows bytes holds
    plan=$(psql_admin --tuples-only --no-align --command "SELECT gen_random_uuid();" | tr -d '[:space:]')
    valid_uuid "$plan" || fail 'PostgreSQL did not return a valid deletion-plan ID.'
    token=$(od -An -N24 -tx1 /dev/urandom | tr -d ' \n')
    token_hash=$(printf '%s' "$token" | { if command -v sha256sum >/dev/null; then sha256sum; else shasum --algorithm 256; fi; } | awk '{print $1}')
    psql_admin --command "BEGIN;
        WITH candidate AS (
            SELECT g.id, g.row_count, coalesce(sum(o.bytes),0) AS bytes,
                   EXISTS (SELECT 1 FROM oscar_retention_hold h WHERE h.released_at IS NULL AND
                       h.store_key=g.store_key AND h.id_scope=g.id_scope AND
                       ((h.subject_type='ARCHIVE_GENERATION' AND h.subject_id=g.id::text) OR
                        (h.subject_type='OBSERVATION' AND h.subject_id ~ '^[0-9]+$' AND EXISTS (
                            SELECT 1 FROM oscar_archive_id_block held_block
                             WHERE held_block.generation_id=g.id
                               AND h.subject_id::bigint BETWEEN held_block.min_id AND held_block.max_id)))) AS held
            FROM oscar_archive_generation g
            LEFT JOIN oscar_archive_object o ON o.generation_id=g.id AND o.state='ACTIVE'
            WHERE g.store_key='$store_key' AND g.id_scope=$id_scope
              AND g.state='SEALED' AND g.window_end < '$before'::timestamptz
            GROUP BY g.id, g.store_key, g.id_scope, g.row_count
        ), inserted AS (
            INSERT INTO oscar_deletion_plan(id, store_key, id_scope, subject_type, subject_id, state, estimated_rows, estimated_bytes, hold_count, confirmation_hash, requested_by, expires_at)
            SELECT '$plan', '$store_key', $id_scope, 'ARCHIVE_BEFORE', '$before', 'PLANNED',
                   coalesce(sum(row_count) FILTER (WHERE NOT held),0),
                   coalesce(sum(bytes) FILTER (WHERE NOT held),0),
                   count(*) FILTER (WHERE held), '$token_hash', '$requested_by', now()+interval '24 hours'
            FROM candidate RETURNING id
        )
        INSERT INTO oscar_deletion_plan_item(plan_id, generation_id)
            SELECT inserted.id, candidate.id FROM inserted CROSS JOIN candidate WHERE NOT candidate.held;
        COMMIT;" >/dev/null
    summary=$(psql_admin --tuples-only --no-align --field-separator='|' --command \
        "SELECT estimated_rows, estimated_bytes, hold_count FROM oscar_deletion_plan WHERE id='$plan';")
    IFS='|' read -r rows bytes holds <<<"$summary"
    printf 'Deletion plan: %s\nStore: %s\nID scope: %s\nEligible rows: %s\nEligible bytes: %s\nHeld generations: %s\n' "$plan" "$store_key" "$id_scope" "$rows" "$bytes" "$holds"
    printf 'Confirmation token (shown once): %s\n' "$token"
    printf 'Review this plan, then run: archive purge --store-key %s --id-scope %s --plan %s --token <token>\n' "$store_key" "$id_scope" "$plan"
}

archive_purge() (
    require_admin; require_configured
    local plan='' token='' store_key='' id_scope=''
    while (($#)); do
        case $1 in
            --store-key) store_key=${2:?missing store key}; shift 2 ;;
            --id-scope) id_scope=${2:?missing ID scope}; shift 2 ;;
            --plan) plan=${2:?missing plan}; shift 2 ;;
            --token) token=${2:?missing token}; shift 2 ;;
            *) fail "Unknown purge option: $1" ;;
        esac
    done
    valid_store_key "$store_key" || fail '--store-key must be the archive store/table identifier shown by archive status.'
    valid_id_scope "$id_scope" || fail '--id-scope must be a signed 32-bit integer shown by archive status.'
    valid_uuid "$plan" || fail 'Invalid deletion plan ID.'
    [[ $token =~ ^[0-9a-f]{48}$ ]] || fail 'Invalid confirmation token.'
    local token_hash cutoff state expected confirmed_by plan_row preflight_rows delete_rows
    resume_oscar=false
    token_hash=$(printf '%s' "$token" | { if command -v sha256sum >/dev/null; then sha256sum; else shasum --algorithm 256; fi; } | awk '{print $1}')
    plan_row=$(psql_admin --tuples-only --no-align --field-separator='|' --command \
        "SELECT subject_id, state, confirmation_hash FROM oscar_deletion_plan WHERE id='$plan' AND store_key='$store_key' AND id_scope=$id_scope AND (state='CONFIRMED' OR expires_at>now());")
    IFS='|' read -r cutoff state expected <<<"$plan_row"
    [[ $state =~ ^(PLANNED|CONFIRMED)$ && $expected == "$token_hash" ]] || fail 'Plan is missing, expired, completed, or token does not match.'
    confirmed_by=${SUDO_USER:-administrator}
    [[ $confirmed_by =~ ^[A-Za-z0-9_.@-]{1,128}$ ]] || confirmed_by=administrator

    cleanup_archive_purge_services() {
        local status=$?
        if $resume_oscar; then
            compose up --detach --no-deps --no-build --pull never oscar >/dev/null 2>&1 || true
        fi
        return "$status"
    }
    resume_archive_purge_oscar() {
        if $resume_oscar; then
            compose up --detach --no-deps --no-build --pull never --wait --wait-timeout 300 oscar
            resume_oscar=false
        fi
    }
    compose ps --status running --services | grep -Fxq oscar && resume_oscar=true || true
    trap cleanup_archive_purge_services EXIT
    $resume_oscar && compose stop oscar >/dev/null

    # Preflight every file that is still ACTIVE before changing catalog visibility. A later
    # transaction rechecks holds under the same table lock used by hold creation, then makes the
    # whole generation non-queryable before any filesystem removal is attempted.
    local generation relative expected_sha object_state path delete_outcome
    preflight_rows=$(psql_admin --tuples-only --no-align --field-separator=$'\t' --command \
        "SELECT g.id, o.relative_path, o.sha256, o.state FROM oscar_deletion_plan_item i
         JOIN oscar_deletion_plan p ON p.id=i.plan_id
         JOIN oscar_archive_generation g ON g.id=i.generation_id AND g.store_key=p.store_key AND g.id_scope=p.id_scope
         JOIN oscar_archive_object o ON o.generation_id=g.id
         WHERE i.plan_id='$plan' AND p.store_key='$store_key' AND p.id_scope=$id_scope
           AND i.state='PLANNED' AND o.state IN ('ACTIVE','DELETING')
         ORDER BY g.id,o.relative_path;")
    while IFS=$'\t' read -r generation relative expected_sha object_state; do
        [[ -n $generation && -n $relative && -n $expected_sha ]] || continue
        if [[ $object_state == ACTIVE ]]; then
            archive_object_helper verify "$relative" "$expected_sha" ro
        else
            path=$(archive_object_path "$relative" true)
            if [[ -e $path || -L $path ]]; then
                archive_object_helper verify "$relative" "$expected_sha" ro
            fi
        fi
    done <<<"$preflight_rows"

    psql_admin --quiet --command "BEGIN;
        LOCK TABLE oscar_retention_hold IN SHARE ROW EXCLUSIVE MODE;
        UPDATE oscar_deletion_plan
           SET state='CONFIRMED', confirmed_by='$confirmed_by', confirmed_at=coalesce(confirmed_at,now())
         WHERE id='$plan' AND store_key='$store_key' AND id_scope=$id_scope
           AND state='PLANNED' AND expires_at>now();
        SELECT 1 / CASE WHEN EXISTS (
            SELECT 1 FROM oscar_deletion_plan WHERE id='$plan' AND store_key='$store_key'
              AND id_scope=$id_scope AND state='CONFIRMED'
        ) THEN 1 ELSE 0 END;
        UPDATE oscar_deletion_plan_item i
           SET state='HELD', detail='A retention hold was active at purge time', updated_at=now()
          FROM oscar_archive_generation g, oscar_deletion_plan p
         WHERE i.plan_id='$plan' AND p.id=i.plan_id
           AND p.store_key='$store_key' AND p.id_scope=$id_scope
           AND i.generation_id=g.id AND g.store_key=p.store_key AND g.id_scope=p.id_scope
           AND i.state='PLANNED' AND g.state='SEALED'
           AND EXISTS (SELECT 1 FROM oscar_retention_hold h WHERE h.released_at IS NULL AND
               h.store_key=g.store_key AND h.id_scope=g.id_scope AND
               ((h.subject_type='ARCHIVE_GENERATION' AND h.subject_id=g.id::text) OR
                (h.subject_type='OBSERVATION' AND h.subject_id ~ '^[0-9]+$' AND EXISTS (
                    SELECT 1 FROM oscar_archive_id_block held_block
                     WHERE held_block.generation_id=g.id
                       AND h.subject_id::bigint BETWEEN held_block.min_id AND held_block.max_id))));
        SELECT 1 / CASE WHEN EXISTS (
            SELECT 1 FROM oscar_deletion_plan_item i
            JOIN oscar_deletion_plan p ON p.id=i.plan_id
            JOIN oscar_archive_generation g ON g.id=i.generation_id AND g.store_key=p.store_key AND g.id_scope=p.id_scope
            WHERE i.plan_id='$plan' AND p.store_key='$store_key' AND p.id_scope=$id_scope AND i.state='PLANNED'
              AND NOT (g.state='SEALED' OR (g.state='DELETING' AND EXISTS (
                  SELECT 1 FROM oscar_deletion_ledger l
                  WHERE l.plan_id='$plan' AND l.store_key=p.store_key AND l.id_scope=p.id_scope
                    AND l.subject_type='ARCHIVE_GENERATION'
                    AND l.subject_id=g.id::text AND l.object_path IS NULL AND l.outcome='DELETING'
              )))
        ) THEN 0 ELSE 1 END;
        WITH changed AS (
            UPDATE oscar_archive_generation g SET state='DELETING'
              FROM oscar_deletion_plan_item i, oscar_deletion_plan p
             WHERE i.plan_id='$plan' AND p.id=i.plan_id
               AND p.store_key='$store_key' AND p.id_scope=$id_scope
               AND i.state='PLANNED' AND i.generation_id=g.id
               AND g.store_key=p.store_key AND g.id_scope=p.id_scope AND g.state='SEALED'
             RETURNING g.id
        )
        INSERT INTO oscar_deletion_ledger(plan_id,store_key,id_scope,subject_type,subject_id,object_path,outcome,detail)
            SELECT '$plan','$store_key',$id_scope,'ARCHIVE_GENERATION',id::text,NULL,'DELETING','Generation made non-queryable before filesystem deletion' FROM changed;
        WITH changed AS (
            UPDATE oscar_archive_object o SET state='DELETING'
              FROM oscar_deletion_plan_item i
              JOIN oscar_deletion_plan p ON p.id=i.plan_id
              JOIN oscar_archive_generation g ON g.id=i.generation_id AND g.store_key=p.store_key AND g.id_scope=p.id_scope
             WHERE i.plan_id='$plan' AND p.store_key='$store_key' AND p.id_scope=$id_scope
               AND i.state='PLANNED' AND o.generation_id=g.id
               AND g.state='DELETING' AND o.state='ACTIVE'
             RETURNING o.generation_id,o.relative_path
        )
        INSERT INTO oscar_deletion_ledger(plan_id,store_key,id_scope,subject_type,subject_id,object_path,outcome,detail)
            SELECT '$plan','$store_key',$id_scope,'ARCHIVE_GENERATION',generation_id::text,relative_path,'DELETING','Checksum verified; deletion intent persisted' FROM changed;
        COMMIT;" >/dev/null

    delete_rows=$(psql_admin --tuples-only --no-align --field-separator=$'\t' --command \
        "SELECT g.id, o.relative_path, o.sha256, o.state FROM oscar_deletion_plan_item i
         JOIN oscar_deletion_plan p ON p.id=i.plan_id
         JOIN oscar_archive_generation g ON g.id=i.generation_id AND g.store_key=p.store_key AND g.id_scope=p.id_scope
         JOIN oscar_archive_object o ON o.generation_id=g.id
         WHERE i.plan_id='$plan' AND p.store_key='$store_key' AND p.id_scope=$id_scope
           AND i.state='PLANNED' AND g.state='DELETING' AND o.state='DELETING'
         ORDER BY g.id,o.relative_path;")
    while IFS=$'\t' read -r generation relative expected_sha object_state; do
        [[ -n $generation && -n $relative && -n $expected_sha ]] || continue
        delete_outcome=$(archive_object_helper delete "$relative" "$expected_sha" rw </dev/null)
        [[ $delete_outcome == DELETED || $delete_outcome == ALREADY_ABSENT ]] ||
            fail "Archive deletion helper returned an invalid outcome for: $relative"
        psql_admin --command "WITH changed AS (
            UPDATE oscar_archive_object SET state='DELETED'
             WHERE generation_id='$generation' AND relative_path='$relative' AND state='DELETING'
             RETURNING 1
        ) INSERT INTO oscar_deletion_ledger(plan_id,store_key,id_scope,subject_type,subject_id,object_path,outcome)
            SELECT '$plan','$store_key',$id_scope,'ARCHIVE_GENERATION','$generation','$relative','$delete_outcome' FROM changed;" </dev/null >/dev/null
    done <<<"$delete_rows"
    psql_admin --command "BEGIN;
        UPDATE oscar_deletion_plan_item i SET state='COMPLETED', updated_at=now()
         FROM oscar_deletion_plan p, oscar_archive_generation g
         WHERE i.plan_id='$plan' AND p.id=i.plan_id AND p.store_key='$store_key' AND p.id_scope=$id_scope
           AND g.id=i.generation_id AND g.store_key=p.store_key AND g.id_scope=p.id_scope
           AND i.state='PLANNED' AND NOT EXISTS (SELECT 1 FROM oscar_archive_object o WHERE o.generation_id=i.generation_id AND o.state<>'DELETED');
        UPDATE oscar_archive_generation g SET state='PURGED'
         FROM oscar_deletion_plan_item i, oscar_deletion_plan p
         WHERE i.plan_id='$plan' AND p.id=i.plan_id AND p.store_key='$store_key' AND p.id_scope=$id_scope
           AND i.generation_id=g.id AND g.store_key=p.store_key AND g.id_scope=p.id_scope
           AND i.state='COMPLETED' AND g.state='DELETING';
        INSERT INTO oscar_tombstone(store_key,id_scope,subject_type,subject_id,reason,policy,generation_id)
            SELECT p.store_key,p.id_scope,'ARCHIVE_GENERATION',i.generation_id::text,'Cold archive generation deleted through confirmed plan','RETENTION_POLICY',i.generation_id
            FROM oscar_deletion_plan_item i
            JOIN oscar_deletion_plan p ON p.id=i.plan_id
            JOIN oscar_archive_generation g ON g.id=i.generation_id AND g.store_key=p.store_key AND g.id_scope=p.id_scope
            WHERE i.plan_id='$plan' AND p.store_key='$store_key' AND p.id_scope=$id_scope AND i.state='COMPLETED'
            ON CONFLICT (subject_type,store_key,id_scope,subject_id) DO NOTHING;
        DELETE FROM oscar_obs_overlay overlay_row
         USING oscar_deletion_plan_item item, oscar_deletion_plan p, oscar_archive_generation g
         WHERE item.plan_id='$plan' AND p.id=item.plan_id AND p.store_key='$store_key' AND p.id_scope=$id_scope
           AND g.id=item.generation_id AND g.store_key=p.store_key AND g.id_scope=p.id_scope
           AND item.state='COMPLETED' AND overlay_row.store_key=p.store_key AND overlay_row.id_scope=p.id_scope
           AND overlay_row.generation_id=item.generation_id;
        DELETE FROM oscar_obs_latest latest_row
         USING oscar_deletion_plan_item item, oscar_deletion_plan p, oscar_archive_generation g
         WHERE item.plan_id='$plan' AND p.id=item.plan_id AND p.store_key='$store_key' AND p.id_scope=$id_scope
           AND g.id=item.generation_id AND g.store_key=p.store_key AND g.id_scope=p.id_scope
           AND item.state='COMPLETED' AND latest_row.store_key=p.store_key AND latest_row.id_scope=p.id_scope
           AND latest_row.generation_id=item.generation_id;
        DELETE FROM oscar_event_locator locator_row
         USING oscar_deletion_plan_item item, oscar_deletion_plan p, oscar_archive_generation g
         WHERE item.plan_id='$plan' AND p.id=item.plan_id AND p.store_key='$store_key' AND p.id_scope=$id_scope
           AND g.id=item.generation_id AND g.store_key=p.store_key AND g.id_scope=p.id_scope
           AND item.state='COMPLETED' AND locator_row.store_key=p.store_key AND locator_row.id_scope=p.id_scope
           AND locator_row.generation_id=item.generation_id;
        DELETE FROM oscar_tombstone observation_tombstone
         USING oscar_deletion_plan_item item, oscar_deletion_plan p, oscar_archive_generation g
         WHERE item.plan_id='$plan' AND p.id=item.plan_id AND p.store_key='$store_key' AND p.id_scope=$id_scope
           AND g.id=item.generation_id AND g.store_key=p.store_key AND g.id_scope=p.id_scope
           AND item.state='COMPLETED' AND observation_tombstone.store_key=p.store_key AND observation_tombstone.id_scope=p.id_scope
           AND observation_tombstone.subject_type='OBSERVATION'
           AND observation_tombstone.generation_id=item.generation_id;
        UPDATE oscar_deletion_plan SET state=CASE WHEN EXISTS (SELECT 1 FROM oscar_deletion_plan_item WHERE plan_id='$plan' AND state='HELD') THEN 'COMPLETED_WITH_HOLDS' ELSE 'COMPLETED' END
         WHERE id='$plan' AND store_key='$store_key' AND id_scope=$id_scope
           AND NOT EXISTS (SELECT 1 FROM oscar_deletion_plan_item WHERE plan_id='$plan' AND state='PLANNED');
        COMMIT;" >/dev/null
    state=$(psql_admin --tuples-only --no-align --command "SELECT state FROM oscar_deletion_plan WHERE id='$plan' AND store_key='$store_key' AND id_scope=$id_scope;" | tr -d '[:space:]')
    [[ $state =~ ^COMPLETED(_WITH_HOLDS)?$ ]] || fail "Deletion stopped with plan $plan in state $state; rerun the same plan and token after correcting the reported problem."
    resume_archive_purge_oscar
    trap - EXIT
    printf 'Archive deletion plan %s completed. Minimal catalog and deletion-ledger records were retained.\n' "$plan"
)

archive_export() (
    require_configured
    local generation='' destination='' store_key='' id_scope=''
    while (($#)); do
        case $1 in
            --store-key) store_key=${2:?missing store key}; shift 2 ;;
            --id-scope) id_scope=${2:?missing ID scope}; shift 2 ;;
            --generation) generation=${2:?missing generation}; shift 2 ;;
            --destination) destination=${2:?missing destination}; shift 2 ;;
            *) fail "Unknown export option: $1" ;;
        esac
    done
    valid_store_key "$store_key" || fail '--store-key must be the archive store/table identifier shown by archive status.'
    valid_id_scope "$id_scope" || fail '--id-scope must be a signed 32-bit integer shown by archive status.'
    valid_uuid "$generation" || fail 'Invalid generation ID.'
    [[ -n $destination ]] || fail '--destination is required.'
    destination_parent=''; destination_name=''; partial=''; relative=''; expected_sha=''; rows=''; copied=0
    resume_oscar=false
    case $destination in
        */*) destination_parent=${destination%/*}; destination_name=${destination##*/} ;;
        *) destination_parent=.; destination_name=$destination ;;
    esac
    [[ -n $destination_name && $destination_name != . && $destination_name != .. ]] ||
        fail 'The archive export destination must name a new directory.'
    case $destination_parent in
        .) destination_parent=$PWD ;;
        /*) ;;
        *) destination_parent="$PWD/$destination_parent" ;;
    esac
    [[ "/$destination_parent/" != */../* && "/$destination_parent/" != */./* &&
       $destination_parent != *$'\n'* && $destination_parent != *$'\r'* ]] ||
        fail "Archive export parent must be a normalized path: $destination_parent"
    assert_safe_creatable_directory_path "$destination_parent"
    mkdir -p "$destination_parent"
    assert_no_symlink_components "$destination_parent"
    destination_parent=$(CDPATH= cd -- "$destination_parent" && pwd -P)
    destination="$destination_parent/$destination_name"
    for managed_root in "$archive_dir" "$backup_dir" "$wal_archive_dir" "$script_dir"; do
        path_contains "$managed_root" "$destination" &&
            fail "Archive export destination must be outside OSCAR managed and release roots: $destination"
    done
    [[ ! -e $destination ]] || fail "Archive export destination already exists: $destination"
    partial=$(mktemp -d "$destination_parent/.${destination_name}.partial.XXXXXX")
    chown 10001:10001 "$partial"
    chmod 0700 "$partial"
    cleanup_archive_export() {
        local status=$?
        case $partial in "$destination_parent"/."$destination_name".partial.*) rm -rf -- "$partial" || true ;; esac
        if $resume_oscar; then
            compose up --detach --no-deps --no-build --pull never oscar >/dev/null 2>&1 || true
        fi
        return "$status"
    }
    resume_archive_export_oscar() {
        if $resume_oscar; then
            compose up --detach --no-deps --no-build --pull never --wait --wait-timeout 300 oscar
            resume_oscar=false
        fi
    }
    trap cleanup_archive_export EXIT
    compose ps --status running --services | grep -Fxq oscar && resume_oscar=true || true
    $resume_oscar && compose stop oscar >/dev/null

    rows=$(psql_admin --tuples-only --no-align --field-separator=$'\t' --command \
        "SELECT o.relative_path,o.sha256 FROM oscar_archive_object o
         JOIN oscar_archive_generation g ON g.id=o.generation_id
         WHERE o.generation_id='$generation' AND g.store_key='$store_key' AND g.id_scope=$id_scope
           AND g.state IN ('ACTIVE','SEALED') AND o.state='ACTIVE'
           AND NOT EXISTS (SELECT 1 FROM oscar_archive_object unsafe
                            WHERE unsafe.generation_id=g.id AND unsafe.state<>'ACTIVE')
         ORDER BY o.relative_path;")
    while IFS=$'\t' read -r relative expected_sha; do
        [[ -n $relative ]] || continue
        archive_object_helper copy "$relative" "$expected_sha" ro "$partial"
        copied=$((copied + 1))
    done <<<"$rows"
    ((copied > 0)) || fail "No active objects exist for archive generation $generation"

    # The helper runs as the archive writer so it can traverse service-owned
    # 0700 directories and read 0600 objects without a DAC capability. Revoke
    # that temporary staging ownership before restarting OSCAR or publishing.
    chown -R 0:0 "$partial"
    find "$partial" -type d -exec chmod 0700 {} +
    find "$partial" -type f -exec chmod 0600 {} +

    psql_admin --tuples-only --no-align --command \
        "SELECT row_to_json(g) FROM oscar_archive_generation g WHERE id='$generation' AND store_key='$store_key' AND id_scope=$id_scope AND state IN ('ACTIVE','SEALED');" \
        >"$partial/catalog-$generation.json"
    psql_admin --tuples-only --no-align --command \
        "SELECT coalesce(json_agg(row_to_json(o) ORDER BY relative_path),'[]'::json) FROM oscar_archive_object o JOIN oscar_archive_generation g ON g.id=o.generation_id WHERE o.generation_id='$generation' AND g.store_key='$store_key' AND g.id_scope=$id_scope;" \
        >"$partial/objects-$generation.json"
    resume_archive_export_oscar
    printf '%s\n' \
        '-- OSCAR portable observation archive (DuckDB)' \
        "SELECT * FROM read_parquet('datasets/observations/**/*.parquet', union_by_name=true)" \
        'ORDER BY datastream_id, phenomenon_time, result_time, id_value;' \
        >"$partial/query.sql"
    printf '%s\n' \
        '# OSCAR portable archive export' \
        '' \
        'This directory is self-contained. Verify every file with `sha256sum --check SHA256SUMS` (or an equivalent SHA-256 tool), then query the Parquet data with DuckDB by running `duckdb < query.sql` from this directory.' \
        '' \
        'The generation manifest defines column types, sort order, compression, row count, ID bounds, and the SHA-256 of each primary object. The gzip schema snapshot preserves the OSH datastream schema used to decode `result_json`. Catalog JSON is retained for provenance.' \
        >"$partial/README.md"
    (
        cd "$partial"
        find . -type f ! -name SHA256SUMS -print0 | sort -z |
            while IFS= read -r -d '' file; do
                if command -v sha256sum >/dev/null 2>&1; then sha256sum "$file"; else shasum --algorithm 256 "$file"; fi
            done >SHA256SUMS
    )
    durably_flush_tree "$partial"
    publish_export_directory "$partial" "$destination"
    trap - EXIT
    printf 'Portable archive generation exported to %s\n' "$destination"
)

shard_legacy_buckets_worker_script() {
    cat <<'EOS'
set -Eeuo pipefail
state_root=$1
buckets_csv=$2
dry_run=$3
export TZ=UTC LC_ALL=C

scratch=$(mktemp -d "${TMPDIR:-/tmp}/oscar-shard-buckets.XXXXXX")
cleanup_shard_scratch() {
    local rc=$?
    set +e
    trap '' HUP INT TERM
    rm -rf -- "${scratch:-}"
    return "$rc"
}
trap cleanup_shard_scratch EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

IFS=',' read -r -a buckets <<<"$buckets_csv"
total_moved=0
total_skipped=0
total_would_move=0

for bucket in "${buckets[@]}"; do
    [[ -n $bucket ]] || continue
    case "$bucket" in
        dailyfiles|adjudication|reports) ;;
        *) printf 'ERROR: Unsupported bucket for shard-legacy-buckets: %s\n' "$bucket" >&2; exit 1 ;;
    esac
    bdir="$state_root/files/$bucket"
    if [[ ! -d $bdir || -L $bdir ]]; then
        printf 'Bucket %s: not present (%s); skipped.\n' "$bucket" "$bdir"
        continue
    fi
    plan="$scratch/${bucket}.plan.tsv"
    dirs="$scratch/${bucket}.dirs.txt"
    : >"$dirs"
    find "$bdir" -mindepth 1 -maxdepth 1 -type f ! -name '.*' -printf '%f\t%TY\t%Tm\n' |
    LC_ALL=C awk -F'\t' -v OFS='\t' -v dirs_out="$dirs" '
        function valid_ym(y, m,    yi, mi) {
            yi = y + 0; mi = m + 0
            return (yi >= 1990 && yi <= 2100 && mi >= 1 && mi <= 12)
        }
        {
            name = $1; fy = $2; fm = $3
            y = ""; m = ""
            if (match(name, /([12][0-9]{3})[-_](0[1-9]|1[0-2])[-_](0[1-9]|[12][0-9]|3[01])/)) {
                seg = substr(name, RSTART, RLENGTH)
                cand_y = substr(seg, 1, 4)
                cand_m = substr(seg, 6, 2)
                if (valid_ym(cand_y, cand_m)) { y = cand_y; m = cand_m }
            }
            if (y == "" && match(name, /(^|[^0-9])([12][0-9]{3})(0[1-9]|1[0-2])(0[1-9]|[12][0-9]|3[01])([^0-9]|$)/)) {
                seg = substr(name, RSTART, RLENGTH)
                if (substr(seg, 1, 1) !~ /[0-9]/) seg = substr(seg, 2)
                cand_y = substr(seg, 1, 4)
                cand_m = substr(seg, 5, 2)
                if (valid_ym(cand_y, cand_m)) { y = cand_y; m = cand_m }
            }
            if (y == "" && valid_ym(fy, fm)) {
                y = fy; m = fm
            }
            if (y != "" && m != "") {
                ym = y "/" m
                print name, ym
                if (!(ym in seen_ym)) {
                    seen_ym[ym] = 1
                    print ym > dirs_out
                }
            }
        }
    ' >"$plan"

    moved=0
    skipped=0
    would_move=0
    if [[ ! -s $plan ]]; then
        printf 'Bucket %s: 0 legacy flat files found (already sharded).\n' "$bucket"
        continue
    fi
    if [[ $dry_run == true ]]; then
        while IFS=$'\t' read -r fname ym; do
            [[ -n $fname && -n $ym ]] || continue
            src="$bdir/$fname"
            dst="$bdir/$ym/$fname"
            if [[ -e $dst || -L $dst ]]; then
                if [[ ! -L $dst && $src -ef $dst ]]; then
                    would_move=$((would_move + 1))
                else
                    skipped=$((skipped + 1))
                fi
            else
                would_move=$((would_move + 1))
            fi
        done <"$plan"
        total_would_move=$((total_would_move + would_move))
        total_skipped=$((total_skipped + skipped))
        printf 'Bucket %s [dry-run]: would_move=%s skipped_existing=%s\n' "$bucket" "$would_move" "$skipped"
        continue
    fi

    if [[ -s $dirs ]]; then
        while IFS= read -r ym; do
            [[ -n $ym ]] || continue
            y_part=${ym%/*}
            [[ ! -L "$bdir/$y_part" ]] || { printf 'ERROR: Refusing symlinked year directory: %s/%s\n' "$bdir" "$y_part" >&2; exit 1; }
            [[ ! -L "$bdir/$ym" ]] || { printf 'ERROR: Refusing symlinked month directory: %s/%s\n' "$bdir" "$ym" >&2; exit 1; }
            mkdir -p "$bdir/$ym"
        done <"$dirs"
    fi

    while IFS=$'\t' read -r fname ym; do
        [[ -n $fname && -n $ym ]] || continue
        src="$bdir/$fname"
        dst="$bdir/$ym/$fname"
        [[ -f $src && ! -L $src ]] || continue
        if [[ -e $dst || -L $dst ]]; then
            # Crash-resume idempotency: if a prior interrupted link+unlink left the exact same inode at src and dst, finish unlinking src.
            if [[ ! -L $dst && $src -ef $dst ]]; then
                rm -f -- "$src"
                moved=$((moved + 1))
            else
                skipped=$((skipped + 1))
            fi
            continue
        fi
        if ln -- "$src" "$dst" 2>/dev/null; then
            rm -f -- "$src"
            moved=$((moved + 1))
        elif [[ -e $dst || -L $dst ]]; then
            skipped=$((skipped + 1))
        elif mv -n -- "$src" "$dst" 2>/dev/null && [[ ! -e $src ]]; then
            moved=$((moved + 1))
        else
            skipped=$((skipped + 1))
        fi
    done <"$plan"
    total_moved=$((total_moved + moved))
    total_skipped=$((total_skipped + skipped))
    printf 'Bucket %s: moved=%s skipped_existing=%s\n' "$bucket" "$moved" "$skipped"
done

if [[ $dry_run == true ]]; then
    printf 'shard-legacy-buckets [dry-run] summary: would_move=%s skipped_existing=%s\n' "$total_would_move" "$total_skipped"
else
    printf 'shard-legacy-buckets complete: moved=%s skipped_existing=%s\n' "$total_moved" "$total_skipped"
fi
EOS
}

shard_legacy_buckets() {
    local dry_run=false buckets_csv='dailyfiles,adjudication,reports' state_dir_override=${OSCAR_SHARD_STATE_DIR:-}
    while (($#)); do
        case $1 in
            --dry-run) dry_run=true; shift ;;
            --buckets) buckets_csv=${2:?missing --buckets list}; shift 2 ;;
            --state-dir) state_dir_override=${2:?missing --state-dir path}; shift 2 ;;
            --help|-h)
                cat <<'EOF'
Usage:
  sudo ./oscar-storage.sh shard-legacy-buckets [--dry-run] [--buckets dailyfiles,adjudication,reports] [--state-dir PATH]

Atomically moves flat legacy files under files/{dailyfiles,adjudication,reports}
into YYYY/MM/ subdirectories derived from filename date (or UTC mtime fallback)
without ever overwriting an existing target. Safe to interrupt and re-run.
EOF
                return 0
                ;;
            *) fail "Unknown shard-legacy-buckets option: $1" ;;
        esac
    done

    local b
    IFS=',' read -r -a _check_buckets <<<"$buckets_csv"
    ((${#_check_buckets[@]} > 0)) || fail '--buckets must name at least one bucket (dailyfiles, adjudication, reports).'
    for b in "${_check_buckets[@]}"; do
        case "$b" in
            dailyfiles|adjudication|reports) ;;
            *) fail "Unsupported bucket '$b' for shard-legacy-buckets (allowed: dailyfiles, adjudication, reports)." ;;
        esac
    done

    local worker_src
    worker_src=$(shard_legacy_buckets_worker_script)
    if [[ -n $state_dir_override ]]; then
        [[ -d $state_dir_override && ! -L $state_dir_override ]] ||
            fail "State directory for shard-legacy-buckets is missing or unsafe symlink: $state_dir_override"
        bash -c "$worker_src" shard-legacy-buckets "$state_dir_override" "$buckets_csv" "$dry_run"
        return 0
    fi

    local image
    image=$(oscar_image)
    require_local_image "$image"
    docker run --rm --network none --read-only --cap-drop ALL --security-opt no-new-privileges \
        --memory=512m --pids-limit=256 --oom-score-adj=500 \
        --tmpfs /tmp:rw,noexec,nosuid,nodev,size=128m \
        --user 10001:10001 --entrypoint bash \
        --volume oscar_oscar_state:/state \
        "$image" -c "$worker_src" shard-legacy-buckets /state "$buckets_csv" "$dry_run"
}

usage() {
    cat <<'EOF'
OSCAR storage administration

  backup
  backup-verify <backup-id>
  restore --backup <backup-id> --confirm <backup-id>
  upgrade-state                 (internal upgrade workflow)
  shard-legacy-buckets [--dry-run] [--buckets dailyfiles,adjudication,reports]
  cleanup-orphaned-stage-volumes
  archive status
  archive verify
  archive hold list
  archive hold create --store-key KEY --id-scope INT (--generation UUID | --observation ID) --reason TEXT [--created-by NAME]
  archive hold release --id UUID [--released-by NAME]
  archive dry-run --store-key KEY --id-scope INT --before YYYY-MM-DDTHH:MM:SSZ [--requested-by NAME]
  archive purge --store-key KEY --id-scope INT --plan UUID --token TOKEN
  archive export --store-key KEY --id-scope INT --generation UUID --destination PATH
  archive shard-legacy-buckets [--dry-run] [--buckets dailyfiles,adjudication,reports]

Restore and archive purge are destructive and require explicit confirmation.
EOF
}

is_readonly_archive_command() {
    local sub=${1:-status} hold_action=${2:-list}
    [[ $storage_command == archive ]] || return 1
    case $sub in
        status) return 0 ;;
        hold) [[ $hold_action == list ]] && return 0 ;;
    esac
    return 1
}

if ! $storage_test_mode; then
    case "${storage_command}:${1:-}" in
        backup:-h|backup:--help|backup:help|\
        backup-verify:-h|backup-verify:--help|backup-verify:help|\
        restore:-h|restore:--help|restore:help|\
        archive:-h|archive:--help|archive:help)
            usage
            exit 0
            ;;
    esac
    if [[ $storage_command == archive && ( ${2:-} == -h || ${2:-} == --help ) ]]; then
        usage
        exit 0
    fi
fi

case $storage_command in
    help|-h|--help) ;;
    shard-legacy-buckets)
        if [[ -z ${OSCAR_SHARD_STATE_DIR:-} && " $* " != *" --state-dir "* ]]; then
            require_supported_storage_host
            require_admin
            require_configured
            acquire_storage_admin_lock
        fi
        ;;
    cleanup-orphaned-stage-volumes)
        if ! $storage_test_mode; then
            require_supported_storage_host
            require_admin
        fi
        ;;
    backup|backup-verify|restore)
        require_supported_storage_host
        require_admin
        require_configured
        require_single_backup_mode
        acquire_storage_admin_lock
        ;;
    archive)
        if [[ ${1:-} == shard-legacy-buckets && ( -n ${OSCAR_SHARD_STATE_DIR:-} || " $* " == *" --state-dir "* ) ]]; then
            :
        else
            require_supported_storage_host
            require_admin
            require_configured
            if ! is_readonly_archive_command "${1:-status}" "${2:-list}"; then
                acquire_storage_admin_lock
            fi
        fi
        ;;
    *) require_supported_storage_host; require_admin; require_configured; acquire_storage_admin_lock ;;
esac

case $storage_command in
    help|-h|--help|prepare-directories|cleanup-orphaned-stage-volumes) ;;
    shard-legacy-buckets)
        if [[ -z ${OSCAR_SHARD_STATE_DIR:-} && " $* " != *" --state-dir "* ]]; then
            assert_deployment_volume_ownership
        fi
        ;;
    backup-verify) validate_offline_backup_directory ;;
    backup|restore)
        validate_storage_directories
        assert_storage_root_identities
        assert_deployment_volume_ownership
        ;;
    archive)
        if [[ ${1:-} == shard-legacy-buckets ]]; then
            if [[ -z ${OSCAR_SHARD_STATE_DIR:-} && " $* " != *" --state-dir "* ]]; then
                assert_deployment_volume_ownership
            fi
        else
            validate_archive_directory
            assert_archive_root_identity
            assert_deployment_volume_ownership
        fi
        ;;
    upgrade-state)
        validate_archive_directory
        assert_archive_root_identity
        assert_deployment_volume_ownership
        ;;
esac

case $storage_command in
    backup) create_backup ;;
    backup-verify) verify_backup "${1:-}" ;;
    restore) restore_backup "$@" ;;
    prepare-directories) prepare_storage_directories "$@" ;;
    upgrade-state) upgrade_persistent_state ;;
    shard-legacy-buckets) shard_legacy_buckets "$@" ;;
    cleanup-orphaned-stage-volumes) cleanup_orphaned_usb_stage_volumes ;;
    archive)
        archive_subcommand=${1:-status}; (($#)) && shift
        case $archive_subcommand in
            status) archive_status ;;
            verify) archive_verify ;;
            hold) archive_hold "$@" ;;
            dry-run) archive_dry_run "$@" ;;
            purge) archive_purge "$@" ;;
            export) archive_export "$@" ;;
            shard-legacy-buckets) shard_legacy_buckets "$@" ;;
            *) fail "Unknown archive command: $archive_subcommand" ;;
        esac
        ;;
    help|-h|--help) usage ;;
    *) fail "Unknown storage command: $storage_command" ;;
esac
