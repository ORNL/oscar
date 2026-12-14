#!/usr/bin/env bash
# OSCAR Native UPS Monitoring & Graceful Controlled-Shutdown Host Agent (Linux)
#
# Polls local USB HID (sysfs), NUT (upsc), or apcupsd (apcaccess) UPS telemetry,
# publishes an atomic read-only JSON snapshot at ./ups/status.json for the
# OSCAR container (/run/oscar-ups/status.json), and executes an ordered,
# database-safe controlled shutdown before UPS battery exhaustion.
set -Eeuo pipefail

script_path=${BASH_SOURCE[0]}
case $script_path in */*) script_parent=${script_path%/*} ;; *) script_parent=. ;; esac
script_dir=$(CDPATH= cd -- "$script_parent" && pwd -P)

config_file=${OSCAR_UPS_CONFIG_FILE:-/etc/oscar/ups.env}
systemd_dir=${OSCAR_UPS_SYSTEMD_DIR:-/etc/systemd/system}
sysfs_root=${OSCAR_UPS_SYSFS_ROOT:-/sys/class/power_supply}
skip_systemd=${OSCAR_UPS_SKIP_SYSTEMD:-0}
allow_nonroot=${OSCAR_UPS_ALLOW_NONROOT:-0}
ups_dir="$script_dir/ups"
status_file="$ups_dir/status.json"
if [[ -n ${OSCAR_UPS_LOCK_DIR:-} ]]; then
    lock_dir=$OSCAR_UPS_LOCK_DIR
elif [[ ${EUID:-$(id -u)} -eq 0 ]]; then
    lock_dir=/run/oscar/ups-shutdown.lock
else
    lock_dir="${TMPDIR:-/tmp}/oscar-ups-shutdown-${EUID:-$(id -u)}.lock"
fi

_ups_active_tmp=''
_ups_owns_shutdown_lock=false

cleanup_ups_agent() {
    local rc=$?
    set +e
    trap '' HUP INT TERM
    if [[ -n ${_ups_active_tmp:-} ]]; then
        rm -f -- "$_ups_active_tmp" 2>/dev/null || true
    fi
    if [[ ${_ups_owns_shutdown_lock:-false} == true && -d ${lock_dir:-} ]]; then
        rm -rf -- "$lock_dir" 2>/dev/null || true
    fi
    return "$rc"
}
trap cleanup_ups_agent EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

fail() {
    printf 'ERROR: %s\n' "$*" >&2
    exit 1
}

warn() {
    printf 'WARNING: %s\n' "$*" >&2
}

heading() {
    printf '\n== %s ==\n' "$*"
}

require_root() {
    if [[ $allow_nonroot == 1 ]]; then
        return 0
    fi
    [[ ${EUID:-$(id -u)} -eq 0 ]] || fail 'Run this command as root (for example, with sudo).'
}

assert_no_symlink_components() {
    local value=$1 remainder=${1#/} current='' component
    [[ $value == /* ]] || fail "Path must be absolute: $value"
    IFS='/' read -r -a components <<<"$remainder"
    for component in "${components[@]}"; do
        [[ -n $component ]] || continue
        current="$current/$component"
        [[ ! -L $current ]] || fail "Path must not traverse symbolic links: $current"
        if [[ -e $current ]]; then
            [[ -d $current ]] || fail "Path component is not a directory: $current"
        else
            return 0
        fi
    done
}

assert_ups_paths_safe() {
    assert_no_symlink_components "$script_dir"
    [[ -d $script_dir && ! -L $script_dir ]] || fail "Release directory is unsafe: $script_dir"
    if [[ -e $ups_dir || -L $ups_dir ]]; then
        [[ -d $ups_dir && ! -L $ups_dir ]] || fail "UPS status directory must be a real directory, not a symlink: $ups_dir"
    fi
    if [[ -e $status_file || -L $status_file ]]; then
        [[ -f $status_file && ! -L $status_file ]] || fail "UPS status file must be a regular, non-symlink file: $status_file"
    fi
}

ensure_ups_dir() {
    assert_ups_paths_safe
    if [[ ! -d $ups_dir ]]; then
        mkdir -p "$ups_dir"
    fi
    chmod 0755 "$ups_dir" 2>/dev/null || true
    assert_ups_paths_safe
}

sync_path() {
    sync -f "$1" 2>/dev/null || sync 2>/dev/null || true
}

atomic_replace_file() {
    local source=$1 destination=$2
    if mv --help 2>&1 | grep -q -- '--no-target-directory'; then
        mv -fT -- "$source" "$destination"
    elif command -v perl >/dev/null 2>&1; then
        perl -e 'rename($ARGV[0], $ARGV[1]) or die "rename: $!\n"' "$source" "$destination"
    else
        mv -f -- "$source" "$destination"
    fi
}

json_escape() {
    local s=${1:-}
    # Strip ASCII control chars except tab/newline/cr, then escape JSON specials.
    s=${s//\\/\\\\}
    s=${s//\"/\\\"}
    s=${s//$'\t'/\\t}
    s=${s//$'\r'/}
    s=${s//$'\n'/\\n}
    printf '%s' "$s"
}

json_string_or_null() {
    local val=${1:-}
    if [[ -z $val ]]; then
        printf 'null'
    else
        printf '"%s"' "$(json_escape "$val")"
    fi
}

json_number_or_null() {
    local val=${1:-}
    if [[ $val =~ ^-?[0-9]+(\.[0-9]+)?$ ]]; then
        # Strip leading zeros on integer part (e.g. "05" -> "5", keeping "0" and "0.5").
        printf '%s' "$(awk -v n="$val" 'BEGIN {
            if (n ~ /\./) {
                s = sprintf("%.2f", n + 0)
                sub(/\.?0+$/, "", s)
                print s
            } else {
                printf "%d", n + 0
            }
        }')"
    else
        printf 'null'
    fi
}

json_bool() {
    if [[ ${1:-false} == true ]]; then
        printf 'true'
    else
        printf 'false'
    fi
}

is_valid_bool() {
    [[ ${1:-} == true || ${1:-} == false ]]
}

is_valid_int_range() {
    local val=${1:-} min=$2 max=$3
    [[ $val =~ ^[0-9]+$ ]] || return 1
    ((10#$val >= min && 10#$val <= max))
}

is_valid_target() {
    local val=${1:-}
    [[ ${#val} -le 256 ]] || return 1
    # Allow empty target (driver default / auto-discovery).
    [[ -n $val ]] || return 0
    # Reject control characters and shell metacharacters.
    [[ $val =~ ^[A-Za-z0-9._:@/+-]+$ ]] || return 1
    [[ $val != *..* ]] || return 1
    return 0
}

cfg_value() {
    local key=$1 default_val=${2:-} val=''
    if [[ -f $config_file && ! -L $config_file && -r $config_file ]]; then
        val=$(awk -F= -v k="$key" '$1 == k { print substr($0, index($0, "=") + 1); exit }' "$config_file" | tr -d '\r')
    fi
    if [[ -n $val ]]; then
        printf '%s' "$val"
    else
        printf '%s' "$default_val"
    fi
}

load_ups_config() {
    cfg_enabled=$(cfg_value OSCAR_UPS_ENABLED false)
    cfg_driver=$(cfg_value OSCAR_UPS_DRIVER auto)
    cfg_target=$(cfg_value OSCAR_UPS_TARGET '')
    cfg_auto_shutdown=$(cfg_value OSCAR_UPS_AUTO_SHUTDOWN true)
    cfg_min_battery_pct=$(cfg_value OSCAR_UPS_MIN_BATTERY_PCT 20)
    cfg_min_runtime_seconds=$(cfg_value OSCAR_UPS_MIN_RUNTIME_SECONDS 300)
    cfg_poweroff_host=$(cfg_value OSCAR_UPS_POWEROFF_HOST true)

    is_valid_bool "$cfg_enabled" || cfg_enabled=false
    case "$cfg_driver" in auto|nut|apcupsd|sysfs) ;; *) cfg_driver=auto ;; esac
    is_valid_target "$cfg_target" || cfg_target=''
    is_valid_bool "$cfg_auto_shutdown" || cfg_auto_shutdown=true
    is_valid_int_range "$cfg_min_battery_pct" 5 95 || cfg_min_battery_pct=20
    is_valid_int_range "$cfg_min_runtime_seconds" 60 7200 || cfg_min_runtime_seconds=300
    is_valid_bool "$cfg_poweroff_host" || cfg_poweroff_host=true
}

save_ups_config() {
    local enabled=$1 driver=$2 target=$3 auto_sd=$4 min_pct=$5 min_rt=$6 poweroff=$7
    local cfg_dir tmp_cfg
    cfg_dir=$(dirname "$config_file")
    assert_no_symlink_components "$cfg_dir"
    if [[ -e $config_file || -L $config_file ]]; then
        [[ -f $config_file && ! -L $config_file ]] || fail "UPS configuration file is unsafe (must not be a symlink): $config_file"
    fi
    mkdir -p "$cfg_dir"
    chmod 0755 "$cfg_dir" 2>/dev/null || true

    tmp_cfg=$(umask 077 && mktemp "$cfg_dir/.ups.env.tmp.XXXXXX") || fail "Could not create temporary UPS config file in $cfg_dir"
    _ups_active_tmp=$tmp_cfg
    {
        printf '# OSCAR Native UPS Monitoring Configuration (managed by oscar-ups.sh)\n'
        printf 'OSCAR_UPS_ENABLED=%s\n' "$enabled"
        printf 'OSCAR_UPS_DRIVER=%s\n' "$driver"
        printf 'OSCAR_UPS_TARGET=%s\n' "$target"
        printf 'OSCAR_UPS_AUTO_SHUTDOWN=%s\n' "$auto_sd"
        printf 'OSCAR_UPS_MIN_BATTERY_PCT=%s\n' "$min_pct"
        printf 'OSCAR_UPS_MIN_RUNTIME_SECONDS=%s\n' "$min_rt"
        printf 'OSCAR_UPS_POWEROFF_HOST=%s\n' "$poweroff"
    } >"$tmp_cfg"
    chmod 0600 "$tmp_cfg"
    sync_path "$tmp_cfg"
    atomic_replace_file "$tmp_cfg" "$config_file" || fail "Failed to atomically write $config_file"
    _ups_active_tmp=''
    chmod 0600 "$config_file"
    sync_path "$cfg_dir"
}

write_status_json() {
    local configured=$1
    local driver=$2
    local ups_name=$3
    local model=$4
    local state=$5
    local raw_status=$6
    local on_battery=$7
    local low_battery=$8
    local replace_battery=$9
    local overload=${10}
    local shutdown_in_progress=${11}
    local battery_pct=${12}
    local runtime_sec=${13}
    local load_pct=${14}
    local input_voltage=${15}
    local auto_sd=${16}
    local min_pct=${17}
    local min_rt=${18}
    local poweroff=${19}
    local message=${20}
    local updated_at
    updated_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)

    ensure_ups_dir
    local tmp_json
    tmp_json=$(mktemp "$ups_dir/.status.json.tmp.XXXXXX") || fail "Could not create temporary UPS status file in $ups_dir"
    _ups_active_tmp=$tmp_json
    cat >"$tmp_json" <<EOF
{
  "schemaVersion": 1,
  "configured": $(json_bool "$configured"),
  "driver": $(json_string_or_null "$driver"),
  "upsName": $(json_string_or_null "$ups_name"),
  "model": $(json_string_or_null "$model"),
  "status": "$(json_escape "$state")",
  "rawStatus": $(json_string_or_null "$raw_status"),
  "onBattery": $(json_bool "$on_battery"),
  "lowBattery": $(json_bool "$low_battery"),
  "replaceBattery": $(json_bool "$replace_battery"),
  "overload": $(json_bool "$overload"),
  "shutdownInProgress": $(json_bool "$shutdown_in_progress"),
  "batteryChargePct": $(json_number_or_null "$battery_pct"),
  "batteryRuntimeSeconds": $(json_number_or_null "$runtime_sec"),
  "loadPct": $(json_number_or_null "$load_pct"),
  "inputVoltage": $(json_number_or_null "$input_voltage"),
  "shutdownPolicy": {
    "autoShutdownEnabled": $(json_bool "$auto_sd"),
    "minBatteryPct": $(json_number_or_null "$min_pct"),
    "minRuntimeSeconds": $(json_number_or_null "$min_rt"),
    "powerOffHost": $(json_bool "$poweroff")
  },
  "updatedAt": "$updated_at",
  "message": "$(json_escape "$message")"
}
EOF
    chmod 0644 "$tmp_json"
    sync_path "$tmp_json"
    # Re-check destination symlink right before atomic rename.
    if [[ -e $status_file || -L $status_file ]]; then
        [[ -f $status_file && ! -L $status_file ]] || fail "UPS status destination became unsafe: $status_file"
    fi
    atomic_replace_file "$tmp_json" "$status_file" || fail "Could not atomically publish $status_file"
    _ups_active_tmp=''
    sync_path "$ups_dir"
}

run_with_timeout() {
    local seconds=$1
    shift
    if command -v timeout >/dev/null 2>&1; then
        # Redirect stdin from /dev/null: GNU timeout creates a new process group,
        # so commands such as `docker compose exec -T` that read stdin would
        # otherwise receive SIGTTIN and freeze indefinitely when invoked from a TTY.
        timeout --kill-after=10s "${seconds}s" "$@" </dev/null
    else
        "$@" </dev/null
    fi
}

# ---------------------------------------------------------------------------
# Driver probe implementations
# Each sets the global probe_* variables and returns 0 if the driver answered.
# ---------------------------------------------------------------------------
reset_probe_vars() {
    probe_driver=''
    probe_ups_name=''
    probe_model=''
    probe_status='COMMS_LOST'
    probe_raw_status=''
    probe_on_battery=false
    probe_low_battery=false
    probe_replace_battery=false
    probe_overload=false
    probe_fsd=false
    probe_battery_pct=''
    probe_runtime_sec=''
    probe_load_pct=''
    probe_input_voltage=''
    probe_message=''
}

probe_nut() {
    local target=${1:-} output line key val mfr='' mdl='' tok
    command -v upsc >/dev/null 2>&1 || return 1
    if [[ -z $target ]]; then
        local first_ups
        first_ups=$(run_with_timeout 5 upsc -l 2>/dev/null | awk 'NF { print $1; exit }' || true)
        if [[ -n $first_ups ]]; then
            target="${first_ups}@localhost"
        else
            target='ups@localhost'
        fi
    fi
    output=$(run_with_timeout 10 upsc "$target" 2>/dev/null) || return 1
    [[ -n $output ]] || return 1

    reset_probe_vars
    probe_driver='nut'
    probe_ups_name=$target

    while IFS= read -r line; do
        [[ $line == *:* ]] || continue
        key=${line%%:*}
        val=${line#*:}
        val=$(printf '%s' "$val" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
        case "$key" in
            ups.status) probe_raw_status=$val ;;
            battery.charge) probe_battery_pct=$val ;;
            battery.runtime) probe_runtime_sec=$val ;;
            ups.load) probe_load_pct=$val ;;
            input.voltage) probe_input_voltage=$val ;;
            ups.mfr|device.mfr) [[ -n $mfr ]] || mfr=$val ;;
            ups.model|device.model) [[ -n $mdl ]] || mdl=$val ;;
        esac
    done <<<"$output"

    if [[ -n $mfr && -n $mdl ]]; then
        if [[ $mdl == "$mfr"* ]]; then probe_model=$mdl; else probe_model="$mfr $mdl"; fi
    else
        probe_model=${mdl:-$mfr}
    fi

    local saw_ol=false saw_comm_bad=false
    for tok in $probe_raw_status; do
        case "$tok" in
            OL) saw_ol=true ;;
            OB|DISCHRG) probe_on_battery=true ;;
            LB) probe_low_battery=true ;;
            RB) probe_replace_battery=true ;;
            OVER) probe_overload=true ;;
            FSD) probe_fsd=true ;;
            COMMBAD|NOCOMM|OFF) saw_comm_bad=true ;;
        esac
    done

    if [[ $probe_fsd == true ]]; then
        probe_status='SHUTTING_DOWN'
        probe_message="UPS forced shutdown (FSD) signaled by NUT (${target})."
    elif [[ $saw_comm_bad == true || -z $probe_raw_status ]]; then
        probe_status='COMMS_LOST'
        probe_message="NUT reported communication loss with UPS (${target})."
    elif [[ $probe_on_battery == true && $probe_low_battery == true ]]; then
        probe_status='LOW_BATTERY'
        probe_message="UPS on battery with LOW BATTERY warning (${target})."
    elif [[ $probe_on_battery == true ]]; then
        probe_status='ON_BATTERY'
        probe_message="UPS running on battery power (${target})."
    elif [[ $saw_ol == true ]]; then
        probe_status='ONLINE'
        probe_message="UPS is online (AC utility power)."
    else
        probe_status='ONLINE'
        probe_message="UPS reporting status: ${probe_raw_status}."
    fi
    return 0
}

probe_apcupsd() {
    local target=${1:-} output line key val num
    command -v apcaccess >/dev/null 2>&1 || return 1
    target=${target:-127.0.0.1:3551}
    output=$(run_with_timeout 10 apcaccess status "$target" 2>/dev/null) || return 1
    [[ -n $output ]] || return 1

    reset_probe_vars
    probe_driver='apcupsd'
    probe_ups_name=$target

    while IFS= read -r line; do
        [[ $line == *:* ]] || continue
        key=$(printf '%s' "${line%%:*}" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
        val=$(printf '%s' "${line#*:}" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')
        case "$key" in
            STATUS) probe_raw_status=$val ;;
            UPSNAME) [[ -z $val ]] || probe_ups_name=$val ;;
            MODEL) probe_model=$val ;;
            BCHARGE)
                num=$(awk '{print $1}' <<<"$val")
                [[ $num =~ ^[0-9]+(\.[0-9]+)?$ ]] && probe_battery_pct=$num
                ;;
            TIMELEFT)
                num=$(awk '{print $1}' <<<"$val")
                if [[ $num =~ ^[0-9]+(\.[0-9]+)?$ ]]; then
                    probe_runtime_sec=$(awk -v m="$num" 'BEGIN { printf "%d", (m * 60) + 0.5 }')
                fi
                ;;
            LOADPCT)
                num=$(awk '{print $1}' <<<"$val")
                [[ $num =~ ^[0-9]+(\.[0-9]+)?$ ]] && probe_load_pct=$num
                ;;
            LINEV)
                num=$(awk '{print $1}' <<<"$val")
                [[ $num =~ ^[0-9]+(\.[0-9]+)?$ ]] && probe_input_voltage=$num
                ;;
        esac
    done <<<"$output"

    local upper
    upper=$(printf '%s' "$probe_raw_status" | tr '[:lower:]' '[:upper:]')
    [[ $upper == *ONBATT* ]] && probe_on_battery=true
    [[ $upper == *LOWBATT* ]] && probe_low_battery=true
    [[ $upper == *REPLACEBATT* ]] && probe_replace_battery=true
    [[ $upper == *OVERLOAD* ]] && probe_overload=true
    [[ $upper == *SHUTTING\ DOWN* ]] && probe_fsd=true

    if [[ $probe_fsd == true ]]; then
        probe_status='SHUTTING_DOWN'
        probe_message="UPS shutdown signaled by apcupsd (${probe_ups_name})."
    elif [[ $upper == *COMMLOST* || -z $upper ]]; then
        probe_status='COMMS_LOST'
        probe_message="apcupsd reported communication loss with UPS (${probe_ups_name})."
    elif [[ $probe_on_battery == true && $probe_low_battery == true ]]; then
        probe_status='LOW_BATTERY'
        probe_message="UPS on battery with LOW BATTERY warning (${probe_ups_name})."
    elif [[ $probe_on_battery == true ]]; then
        probe_status='ON_BATTERY'
        probe_message="UPS running on battery power (${probe_ups_name})."
    elif [[ $upper == *ONLINE* ]]; then
        probe_status='ONLINE'
        probe_message="UPS is online (AC utility power)."
    else
        probe_status='ONLINE'
        probe_message="UPS reporting status: ${probe_raw_status}."
    fi
    return 0
}

read_sysfs_attr() {
    local path=$1
    [[ -r $path ]] || return 0
    tr -d '\r\n' <"$path" 2>/dev/null || true
}

probe_sysfs() {
    local target=${1:-} supply_dir='' candidate s_type s_scope s_present
    [[ -d $sysfs_root ]] || return 1

    if [[ -n $target ]]; then
        if [[ $target == /* ]]; then
            # Enforce target stays inside sysfs_root.
            case "$target" in
                "$sysfs_root"/*) supply_dir=$target ;;
                *) return 1 ;;
            esac
        else
            supply_dir="$sysfs_root/$target"
        fi
        [[ -d $supply_dir ]] || return 1
    else
        # Prefer explicit type=UPS devices first, then USB HID UPS battery devices.
        for candidate in "$sysfs_root"/*; do
            [[ -d $candidate ]] || continue
            s_type=$(read_sysfs_attr "$candidate/type")
            if [[ $s_type == UPS ]]; then
                supply_dir=$candidate
                break
            fi
        done
        if [[ -z $supply_dir ]]; then
            for candidate in "$sysfs_root"/hid-*; do
                [[ -d $candidate ]] || continue
                s_type=$(read_sysfs_attr "$candidate/type")
                s_scope=$(read_sysfs_attr "$candidate/scope")
                s_present=$(read_sysfs_attr "$candidate/present")
                [[ -n $s_present ]] || s_present='1'
                if [[ ($s_type == Battery || $s_type == UPS) && $s_scope != Device && $s_present == 1 ]]; then
                    supply_dir=$candidate
                    break
                fi
            done
        fi
        [[ -n $supply_dir ]] || return 1
    fi

    reset_probe_vars
    probe_driver='sysfs'
    probe_ups_name=$(basename "$supply_dir")

    local s_status s_cap s_tte s_mfr s_mdl s_cap_level s_in_uv s_health
    s_status=$(read_sysfs_attr "$supply_dir/status")
    s_cap=$(read_sysfs_attr "$supply_dir/capacity")
    s_tte=$(read_sysfs_attr "$supply_dir/time_to_empty_now")
    [[ -n $s_tte ]] || s_tte=$(read_sysfs_attr "$supply_dir/time_to_empty_avg")
    s_mfr=$(read_sysfs_attr "$supply_dir/manufacturer")
    s_mdl=$(read_sysfs_attr "$supply_dir/model_name")
    s_cap_level=$(read_sysfs_attr "$supply_dir/capacity_level")
    s_in_uv=$(read_sysfs_attr "$supply_dir/input_voltage_now")
    s_health=$(read_sysfs_attr "$supply_dir/health")

    if [[ -n $s_mfr && -n $s_mdl ]]; then
        if [[ $s_mdl == "$s_mfr"* ]]; then probe_model=$s_mdl; else probe_model="$s_mfr $s_mdl"; fi
    else
        probe_model=${s_mdl:-$s_mfr}
    fi
    probe_raw_status=${s_status:-Unknown}
    [[ $s_cap =~ ^[0-9]+(\.[0-9]+)?$ ]] && probe_battery_pct=$s_cap
    [[ $s_tte =~ ^[0-9]+$ ]] && probe_runtime_sec=$s_tte
    if [[ $s_in_uv =~ ^[0-9]+$ ]]; then
        probe_input_voltage=$(awk -v uv="$s_in_uv" 'BEGIN { printf "%.1f", uv / 1000000.0 }')
    fi
    if [[ $s_health == Dead || $s_health == Replace || $s_health == "Safety timer expire" ]]; then
        probe_replace_battery=true
    fi
    if [[ $s_cap_level == Critical ]]; then
        probe_low_battery=true
    fi

    case "$s_status" in
        Discharging)
            probe_on_battery=true
            if [[ $probe_low_battery == true ]]; then
                probe_status='LOW_BATTERY'
                probe_message="USB HID UPS is on battery with critical charge (${probe_ups_name})."
            else
                probe_status='ON_BATTERY'
                probe_message="USB HID UPS is running on battery power (${probe_ups_name})."
            fi
            ;;
        Charging|Full|"Not charging")
            probe_status='ONLINE'
            probe_message="UPS is online (AC utility power)."
            ;;
        '')
            probe_status='COMMS_LOST'
            probe_message="USB HID UPS sysfs status unreadable (${probe_ups_name})."
            ;;
        *)
            probe_status='ONLINE'
            probe_message="UPS reporting status: ${s_status}."
            ;;
    esac
    return 0
}

numeric_le() {
    local a=${1:-} b=${2:-}
    [[ $a =~ ^-?[0-9]+(\.[0-9]+)?$ && $b =~ ^-?[0-9]+(\.[0-9]+)?$ ]] || return 1
    awk -v x="$a" -v y="$b" 'BEGIN { exit !((x + 0) <= (y + 0)) }'
}

# ---------------------------------------------------------------------------
# Compose / PostgreSQL helpers for controlled shutdown
# ---------------------------------------------------------------------------
ups_compose_timeout() {
    local seconds=$1
    shift
    local env_file="$script_dir/.env"
    local compose_file="$script_dir/compose.yaml"
    [[ -f $env_file && -f $compose_file ]] || return 1
    (
        cd "$script_dir"
        run_with_timeout "$seconds" env -u COMPOSE_FILE -u COMPOSE_PROJECT_NAME -u COMPOSE_ENV_FILES -u COMPOSE_PROFILES \
            docker compose --project-name oscar --env-file "$env_file" --file "$compose_file" "$@"
    )
}

compose_service_running() {
    local svc=$1
    command -v docker >/dev/null 2>&1 || return 1
    [[ -f $script_dir/.env && -f $script_dir/compose.yaml ]] || return 1
    ups_compose_timeout 10 ps --status running --services 2>/dev/null | grep -Fxq "$svc"
}

acquire_shutdown_lock() {
    local parent
    parent=$(dirname "$lock_dir")
    if [[ ${EUID:-$(id -u)} -eq 0 && $parent == /run/oscar ]]; then
        install -d -m 0700 "$parent" 2>/dev/null || true
    else
        mkdir -p "$parent" 2>/dev/null || true
    fi
    if mkdir "$lock_dir" 2>/dev/null; then
        printf '%s\n' "$$" >"$lock_dir/pid" 2>/dev/null || true
        _ups_owns_shutdown_lock=true
        return 0
    fi
    # Check if holder PID is still alive.
    local holder_pid=''
    [[ -f "$lock_dir/pid" ]] && IFS= read -r holder_pid <"$lock_dir/pid" || true
    if [[ $holder_pid =~ ^[0-9]+$ ]] && kill -0 "$holder_pid" 2>/dev/null; then
        return 1
    fi
    rm -rf -- "$lock_dir" 2>/dev/null || true
    if mkdir "$lock_dir" 2>/dev/null; then
        printf '%s\n' "$$" >"$lock_dir/pid" 2>/dev/null || true
        _ups_owns_shutdown_lock=true
        return 0
    fi
    return 1
}

read_existing_status_field() {
    local key=$1
    [[ -f $status_file && ! -L $status_file && -r $status_file ]] || return 0
    if command -v python3 >/dev/null 2>&1; then
        python3 - "$status_file" "$key" <<'PY' 2>/dev/null || true
import json, sys
try:
    data = json.load(open(sys.argv[1], encoding="utf-8"))
    val = data
    for part in sys.argv[2].split("."):
        if isinstance(val, dict):
            val = val.get(part)
        else:
            val = None
            break
    if val is None:
        pass
    elif isinstance(val, bool):
        print("true" if val else "false")
    else:
        print(val)
except Exception:
    pass
PY
    else
        awk -v k="\"$key\"" '
            index($0, k) {
                sub(/^[^:]*:[[:space:]]*/, "")
                sub(/,[[:space:]]*$/, "")
                if ($0 == "null") exit
                gsub(/^"|"$/, "")
                print
                exit
            }
        ' "$status_file" 2>/dev/null || true
    fi
}

# ---------------------------------------------------------------------------
# Subcommands
# ---------------------------------------------------------------------------
cmd_poll() {
    local dry_run=false
    while (($#)); do
        case "$1" in
            --dry-run) dry_run=true; shift ;;
            --help|-h) usage; exit 0 ;;
            *) fail "Unknown poll option: $1" ;;
        esac
    done

    load_ups_config
    if [[ $cfg_enabled != true ]]; then
        write_status_json false "" "" "" "UNCONFIGURED" "" false false false false false "" "" "" "" \
            "$cfg_auto_shutdown" "$cfg_min_battery_pct" "$cfg_min_runtime_seconds" "$cfg_poweroff_host" \
            "UPS monitoring is not configured."
        return 0
    fi

    reset_probe_vars
    local probed=false
    case "$cfg_driver" in
        nut)
            probe_nut "$cfg_target" && probed=true || true
            ;;
        apcupsd)
            probe_apcupsd "$cfg_target" && probed=true || true
            ;;
        sysfs)
            probe_sysfs "$cfg_target" && probed=true || true
            ;;
        auto)
            if probe_nut "$cfg_target"; then
                probed=true
            elif probe_apcupsd "$cfg_target"; then
                probed=true
            elif probe_sysfs "$cfg_target"; then
                probed=true
            fi
            ;;
    esac

    if [[ $probed != true ]]; then
        probe_driver=$cfg_driver
        probe_ups_name=${cfg_target:-auto}
        probe_status='COMMS_LOST'
        probe_message="Unable to communicate with UPS via driver '${cfg_driver}'${cfg_target:+ (target: ${cfg_target})}."
    fi

    # Evaluate threshold breach when running on battery (or explicit NUT FSD).
    local threshold_reason=''
    if [[ $probe_fsd == true ]]; then
        threshold_reason="UPS signaled forced shutdown (FSD)"
    elif [[ $probe_on_battery == true ]]; then
        if [[ $probe_low_battery == true ]]; then
            threshold_reason="UPS reported low battery"
        elif numeric_le "$probe_battery_pct" "$cfg_min_battery_pct"; then
            probe_low_battery=true
            probe_status='LOW_BATTERY'
            threshold_reason="battery charge ${probe_battery_pct}% <= threshold ${cfg_min_battery_pct}%"
        elif numeric_le "$probe_runtime_sec" "$cfg_min_runtime_seconds"; then
            probe_low_battery=true
            probe_status='LOW_BATTERY'
            threshold_reason="estimated runtime ${probe_runtime_sec}s <= threshold ${cfg_min_runtime_seconds}s"
        fi
    fi

    local should_shutdown=false
    if [[ -n $threshold_reason && $cfg_auto_shutdown == true ]]; then
        should_shutdown=true
        if [[ $probe_status != SHUTTING_DOWN ]]; then
            probe_message="UPS threshold reached (${threshold_reason})."
        fi
    fi

    local sd_in_progress=false
    if [[ $probe_status == SHUTTING_DOWN ]]; then
        sd_in_progress=true
    fi

    write_status_json true "$probe_driver" "$probe_ups_name" "$probe_model" \
        "$probe_status" "$probe_raw_status" \
        "$probe_on_battery" "$probe_low_battery" "$probe_replace_battery" "$probe_overload" "$sd_in_progress" \
        "$probe_battery_pct" "$probe_runtime_sec" "$probe_load_pct" "$probe_input_voltage" \
        "$cfg_auto_shutdown" "$cfg_min_battery_pct" "$cfg_min_runtime_seconds" "$cfg_poweroff_host" \
        "$probe_message"

    if [[ $should_shutdown == true ]]; then
        if [[ $dry_run == true ]]; then
            printf '[DRY-RUN] UPS shutdown threshold breached (%s). Would execute controlled OSCAR shutdown (powerOffHost=%s).\n' \
                "$threshold_reason" "$cfg_poweroff_host"
            return 0
        fi
        cmd_shutdown --reason "$threshold_reason"
    fi
}

cmd_shutdown() {
    local dry_run=false no_host_poweroff=false reason='UPS critical battery threshold reached'
    while (($#)); do
        case "$1" in
            --dry-run) dry_run=true; shift ;;
            --no-host-poweroff) no_host_poweroff=true; shift ;;
            --reason) reason=${2:?missing --reason value}; shift 2 ;;
            --help|-h) usage; exit 0 ;;
            *) fail "Unknown shutdown option: $1" ;;
        esac
    done

    if [[ $dry_run != true ]]; then
        require_root
    fi

    load_ups_config
    local effective_poweroff=$cfg_poweroff_host
    [[ $no_host_poweroff == true ]] && effective_poweroff=false

    if [[ $dry_run == true ]]; then
        heading 'OSCAR UPS Controlled Shutdown — Dry-Run Verification'
        printf 'Reason:             %s\n' "$reason"
        printf 'Release directory:  %s\n' "$script_dir"
        printf 'Config file:        %s (enabled=%s, driver=%s)\n' "$config_file" "$cfg_enabled" "$cfg_driver"
        printf 'Host power-off:     %s (config=%s, --no-host-poweroff=%s)\n' "$effective_poweroff" "$cfg_poweroff_host" "$no_host_poweroff"

        assert_ups_paths_safe
        local dir_writable=false
        if [[ -d $ups_dir && -w $ups_dir ]] || [[ ! -e $ups_dir && -w $script_dir ]]; then
            dir_writable=true
        fi
        printf '\nPrecondition checks:\n'
        printf '  [check] UPS status directory safe & writable (%s): %s\n' "$ups_dir" "$dir_writable"
        printf '  [check] compose.yaml present: %s\n' "$([[ -f $script_dir/compose.yaml ]] && echo true || echo false)"
        printf '  [check] .env present: %s\n' "$([[ -f $script_dir/.env ]] && echo true || echo false)"
        local docker_ok=false
        if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
            docker_ok=true
        fi
        printf '  [check] Docker daemon reachable: %s\n' "$docker_ok"
        if [[ $docker_ok == true && -f $script_dir/.env && -f $script_dir/compose.yaml ]]; then
            local svc
            for svc in gateway oscar postgres; do
                printf '  [check] Service %-8s running: %s\n' "$svc" "$(compose_service_running "$svc" && echo true || echo false)"
            done
        fi
        local poweroff_cmd='none'
        if command -v systemctl >/dev/null 2>&1; then
            poweroff_cmd='systemctl poweroff'
        elif command -v shutdown >/dev/null 2>&1; then
            poweroff_cmd='shutdown -h now'
        fi
        printf '  [check] Host power-off utility: %s\n' "$poweroff_cmd"

        printf '\nOrdered shutdown plan (not executed in --dry-run mode):\n'
        printf '  1. Publish %s with status="SHUTTING_DOWN", shutdownInProgress=true.\n' "$status_file"
        printf '  2. Stop oscar-sandbox (if active), oscar-remote-access (stop-if-enabled), and gateway.\n'
        printf '  3. Stop oscar (45s grace period to drain SensorHub modules, Parquet writers, and DB writes).\n'
        printf '  4. Run PostgreSQL CHECKPOINT; via bootstrap psql (30s bounded timeout).\n'
        printf '  5. Stop postgres (60s grace period).\n'
        if [[ $effective_poweroff == true ]]; then
            printf '  6. Flush host filesystems (sync) and power off host (%s).\n' "$poweroff_cmd"
        else
            printf '  6. Flush host filesystems (sync) — host power-off skipped (powerOffHost=false or --no-host-poweroff).\n'
        fi
        return 0
    fi

    if ! acquire_shutdown_lock; then
        printf 'UPS controlled shutdown is already in progress; exiting.\n' >&2
        return 0
    fi

    if command -v logger >/dev/null 2>&1; then
        logger -p daemon.crit -t oscar-ups "Initiating controlled OSCAR shutdown: $reason" 2>/dev/null || true
    fi
    heading "OSCAR UPS Controlled Shutdown ($reason)"

    # Step 1: Publish SHUTTING_DOWN status before stopping gateway so connected Viewer users see the alert.
    local last_driver last_name last_model last_raw last_pct last_rt last_load last_volt last_rb last_ov
    last_driver=$(read_existing_status_field driver)
    last_name=$(read_existing_status_field upsName)
    last_model=$(read_existing_status_field model)
    last_raw=$(read_existing_status_field rawStatus)
    last_pct=$(read_existing_status_field batteryChargePct)
    last_rt=$(read_existing_status_field batteryRuntimeSeconds)
    last_load=$(read_existing_status_field loadPct)
    last_volt=$(read_existing_status_field inputVoltage)
    last_rb=$(read_existing_status_field replaceBattery)
    last_ov=$(read_existing_status_field overload)

    printf '[1/6] Publishing SHUTTING_DOWN telemetry snapshot...\n'
    write_status_json true "${last_driver:-$cfg_driver}" "${last_name:-${cfg_target:-ups}}" "$last_model" \
        "SHUTTING_DOWN" "${last_raw:-OB LB FSD}" \
        true true "${last_rb:-false}" "${last_ov:-false}" true \
        "$last_pct" "$last_rt" "$last_load" "$last_volt" \
        "$cfg_auto_shutdown" "$cfg_min_battery_pct" "$cfg_min_runtime_seconds" "$effective_poweroff" \
        "Controlled OSCAR shutdown in progress: $reason"

    if compose_service_running gateway; then
        sleep 2
    fi

    # Step 2: Stop sandbox, remote-access tunnel, and HTTPS gateway.
    printf '[2/6] Stopping oscar-sandbox, remote-access, and gateway...\n'
    if [[ -f "$script_dir/oscar-sandbox.sh" ]]; then
        if docker ps -q --filter label=com.docker.compose.project=oscar-sandbox 2>/dev/null | grep -q .; then
            run_with_timeout 30 bash "$script_dir/oscar-sandbox.sh" stop >/dev/null 2>&1 || warn 'oscar-sandbox stop returned non-zero; continuing shutdown.'
        fi
    fi
    if [[ -f "$script_dir/oscar-remote-access.sh" ]]; then
        run_with_timeout 20 bash "$script_dir/oscar-remote-access.sh" stop-if-enabled >/dev/null 2>&1 || true
    fi
    if compose_service_running gateway; then
        ups_compose_timeout 30 stop gateway || warn 'gateway stop returned non-zero; continuing shutdown.'
    fi

    # Step 3: Stop OSCAR JVM cleanly while PostgreSQL remains up (45s grace period).
    printf '[3/6] Stopping oscar application container (draining writers while PostgreSQL stays up)...\n'
    if compose_service_running oscar; then
        ups_compose_timeout 60 stop oscar || warn 'oscar stop returned non-zero; continuing shutdown.'
    fi

    # Step 4: Flush PostgreSQL dirty buffers with a bounded 30s CHECKPOINT.
    printf '[4/6] Executing PostgreSQL CHECKPOINT (bounded 30s timeout)...\n'
    if compose_service_running postgres; then
        ups_compose_timeout 30 exec -T postgres sh -eu -c '
            IFS= read -r PGPASSWORD </run/secrets/postgres_bootstrap_password || true
            export PGPASSWORD
            exec psql --set=ON_ERROR_STOP=1 --username oscar_bootstrap --dbname gis -c "CHECKPOINT;"
        ' >/dev/null 2>&1 || warn 'PostgreSQL CHECKPOINT timed out or failed; proceeding to stop postgres.'
    fi

    # Step 5: Stop PostgreSQL cleanly.
    printf '[5/6] Stopping postgres container...\n'
    if compose_service_running postgres; then
        ups_compose_timeout 75 stop postgres || warn 'postgres stop returned non-zero; continuing shutdown.'
    fi

    # Step 6: Sync filesystems and optionally power off host.
    printf '[6/6] Syncing host filesystems...\n'
    sync || true
    if [[ $effective_poweroff == true ]]; then
        printf 'Powering off host now...\n'
        if command -v systemctl >/dev/null 2>&1; then
            systemctl poweroff --no-wall || systemctl poweroff || shutdown -h now
        elif command -v shutdown >/dev/null 2>&1; then
            shutdown -h now
        else
            fail 'Neither systemctl nor shutdown is available to power off host.'
        fi
    else
        printf 'OSCAR services stopped cleanly. Host power-off skipped (powerOffHost=%s).\n' "$effective_poweroff"
    fi
}

cmd_install_agent() {
    require_root
    load_ups_config
    ensure_ups_dir

    if [[ $cfg_enabled != true ]]; then
        cmd_remove_agent --quiet
        if [[ ! -f $status_file ]]; then
            write_status_json false "" "" "" "UNCONFIGURED" "" false false false false false "" "" "" "" \
                "$cfg_auto_shutdown" "$cfg_min_battery_pct" "$cfg_min_runtime_seconds" "$cfg_poweroff_host" \
                "UPS monitoring is not configured."
        fi
        return 0
    fi

    if [[ $skip_systemd != 1 ]] && command -v systemctl >/dev/null 2>&1 && [[ -d $systemd_dir ]]; then
        cat >"$systemd_dir/oscar-ups-monitor.service" <<EOF
[Unit]
Description=OSCAR Native UPS Status Poller & Controlled Shutdown Agent
After=docker.service

[Service]
Type=oneshot
ExecStart=/usr/bin/env bash "$script_dir/oscar-ups.sh" poll
Nice=10
EOF
        chmod 0644 "$systemd_dir/oscar-ups-monitor.service"

        cat >"$systemd_dir/oscar-ups-monitor.timer" <<'EOF'
[Unit]
Description=Periodic OSCAR UPS Telemetry Poll (every 10s)

[Timer]
OnBootSec=10s
OnUnitActiveSec=10s
AccuracySec=2s

[Install]
WantedBy=timers.target
EOF
        chmod 0644 "$systemd_dir/oscar-ups-monitor.timer"

        systemctl daemon-reload
        systemctl enable --now oscar-ups-monitor.timer >/dev/null
        printf 'Installed and enabled systemd timer oscar-ups-monitor.timer (10s interval).\n'
    fi

    # Perform an immediate poll to populate ./ups/status.json (never fail setup if UPS is unreachable).
    cmd_poll --dry-run >/dev/null 2>&1 || true
}

cmd_remove_agent() {
    local quiet=false
    if [[ ${1:-} == --quiet ]]; then
        quiet=true
    else
        require_root
    fi
    if [[ $skip_systemd != 1 ]] && command -v systemctl >/dev/null 2>&1; then
        systemctl --no-ask-password disable --now oscar-ups-monitor.timer oscar-ups-monitor.service >/dev/null 2>&1 || true
        rm -f -- "$systemd_dir/oscar-ups-monitor.timer" "$systemd_dir/oscar-ups-monitor.service"
        systemctl daemon-reload >/dev/null 2>&1 || true
    else
        rm -f -- "$systemd_dir/oscar-ups-monitor.timer" "$systemd_dir/oscar-ups-monitor.service" 2>/dev/null || true
    fi
    if [[ $quiet != true ]]; then
        printf 'Removed OSCAR UPS monitoring agent units.\n'
    fi
}

cmd_configure() {
    require_root
    load_ups_config

    local disable=false
    local driver=$cfg_driver
    local target=$cfg_target
    local auto_sd=$cfg_auto_shutdown
    local min_pct=$cfg_min_battery_pct
    local min_rt=$cfg_min_runtime_seconds
    local poweroff=$cfg_poweroff_host

    while (($#)); do
        case "$1" in
            --disable) disable=true; shift ;;
            --driver) driver=${2:?missing --driver value}; shift 2 ;;
            --target) target=${2:?missing --target value}; shift 2 ;;
            --min-battery-pct) min_pct=${2:?missing --min-battery-pct value}; shift 2 ;;
            --min-runtime-seconds) min_rt=${2:?missing --min-runtime-seconds value}; shift 2 ;;
            --auto-shutdown) auto_sd=${2:?missing --auto-shutdown value}; shift 2 ;;
            --poweroff-host) poweroff=${2:?missing --poweroff-host value}; shift 2 ;;
            --help|-h) usage; exit 0 ;;
            *) fail "Unknown configure option: $1" ;;
        esac
    done

    case "$driver" in
        auto|nut|apcupsd|sysfs) ;;
        *) fail "--driver must be one of: auto, nut, apcupsd, sysfs." ;;
    esac
    is_valid_target "$target" || fail "Invalid --target value: $target"
    is_valid_bool "$auto_sd" || fail "--auto-shutdown must be true or false."
    is_valid_int_range "$min_pct" 5 95 || fail "--min-battery-pct must be an integer between 5 and 95."
    is_valid_int_range "$min_rt" 60 7200 || fail "--min-runtime-seconds must be an integer between 60 and 7200."
    is_valid_bool "$poweroff" || fail "--poweroff-host must be true or false."

    if [[ $disable == true ]]; then
        save_ups_config false "$driver" "$target" "$auto_sd" "$min_pct" "$min_rt" "$poweroff"
        cmd_remove_agent --quiet
        write_status_json false "" "" "" "UNCONFIGURED" "" false false false false false "" "" "" "" \
            "$auto_sd" "$min_pct" "$min_rt" "$poweroff" \
            "UPS monitoring is disabled."
        printf 'UPS monitoring disabled (saved %s).\n' "$config_file"
        return 0
    fi

    save_ups_config true "$driver" "$target" "$auto_sd" "$min_pct" "$min_rt" "$poweroff"
    cmd_install_agent
    cmd_poll --dry-run
    printf 'UPS monitoring configured (driver=%s, target=%s, autoShutdown=%s, minBattery=%s%%, minRuntime=%ss, powerOffHost=%s).\n' \
        "$driver" "${target:-auto}" "$auto_sd" "$min_pct" "$min_rt" "$poweroff"
}

cmd_simulate() {
    local state='ONLINE' battery_pct='' runtime_sec='' load_pct='' input_voltage=''
    local model='Simulated UPS 1500VA' ups_name='sim-ups@localhost' driver='simulated'
    local replace_battery=false overload=false message=''

    while (($#)); do
        case "$1" in
            --state) state=${2:?missing --state value}; shift 2 ;;
            --battery-pct) battery_pct=${2:?missing --battery-pct value}; shift 2 ;;
            --runtime-seconds) runtime_sec=${2:?missing --runtime-seconds value}; shift 2 ;;
            --load-pct) load_pct=${2:?missing --load-pct value}; shift 2 ;;
            --input-voltage) input_voltage=${2:?missing --input-voltage value}; shift 2 ;;
            --model) model=${2:?missing --model value}; shift 2 ;;
            --ups-name) ups_name=${2:?missing --ups-name value}; shift 2 ;;
            --driver) driver=${2:?missing --driver value}; shift 2 ;;
            --replace-battery) replace_battery=true; shift ;;
            --overload) overload=true; shift ;;
            --message) message=${2:?missing --message value}; shift 2 ;;
            --help|-h) usage; exit 0 ;;
            *) fail "Unknown simulate option: $1" ;;
        esac
    done

    case "$state" in
        ONLINE|ON_BATTERY|LOW_BATTERY|SHUTTING_DOWN|COMMS_LOST|UNCONFIGURED) ;;
        *) fail "--state must be one of: ONLINE, ON_BATTERY, LOW_BATTERY, SHUTTING_DOWN, COMMS_LOST, UNCONFIGURED." ;;
    esac
    if [[ -n $battery_pct ]]; then
        [[ $battery_pct =~ ^[0-9]+(\.[0-9]+)?$ ]] && numeric_le "$battery_pct" 100 || fail "--battery-pct must be between 0 and 100."
    fi
    if [[ -n $runtime_sec ]]; then
        [[ $runtime_sec =~ ^[0-9]+$ ]] || fail "--runtime-seconds must be a non-negative integer."
    fi
    if [[ -n $load_pct ]]; then
        [[ $load_pct =~ ^[0-9]+(\.[0-9]+)?$ ]] && numeric_le "$load_pct" 100 || fail "--load-pct must be between 0 and 100."
    fi
    if [[ -n $input_voltage ]]; then
        [[ $input_voltage =~ ^[0-9]+(\.[0-9]+)?$ ]] || fail "--input-voltage must be a non-negative number."
    fi

    load_ups_config
    local configured=true on_batt=false low_batt=false sd_prog=false raw=''
    case "$state" in
        UNCONFIGURED)
            configured=false; driver=''; ups_name=''; model=''; raw=''
            [[ -n $message ]] || message='UPS monitoring is not configured.'
            ;;
        ONLINE)
            raw='OL'
            [[ -n $battery_pct ]] || battery_pct='100'
            [[ -n $runtime_sec ]] || runtime_sec='2400'
            [[ -n $load_pct ]] || load_pct='24'
            [[ -n $input_voltage ]] || input_voltage='120.0'
            [[ -n $message ]] || message='Simulated UPS is online (AC utility power).'
            ;;
        ON_BATTERY)
            on_batt=true; raw='OB DISCHRG'
            [[ -n $battery_pct ]] || battery_pct='72'
            [[ -n $runtime_sec ]] || runtime_sec='900'
            [[ -n $load_pct ]] || load_pct='28'
            [[ -n $input_voltage ]] || input_voltage='0.0'
            [[ -n $message ]] || message='Simulated utility power outage: UPS running on battery.'
            ;;
        LOW_BATTERY)
            on_batt=true; low_batt=true; raw='OB LB'
            [[ -n $battery_pct ]] || battery_pct='15'
            [[ -n $runtime_sec ]] || runtime_sec='180'
            [[ -n $load_pct ]] || load_pct='30'
            [[ -n $input_voltage ]] || input_voltage='0.0'
            [[ -n $message ]] || message='Simulated UPS low battery warning.'
            ;;
        SHUTTING_DOWN)
            on_batt=true; low_batt=true; sd_prog=true; raw='OB LB FSD'
            [[ -n $battery_pct ]] || battery_pct='10'
            [[ -n $runtime_sec ]] || runtime_sec='90'
            [[ -n $load_pct ]] || load_pct='30'
            [[ -n $input_voltage ]] || input_voltage='0.0'
            [[ -n $message ]] || message='Simulated controlled OSCAR shutdown in progress (no containers stopped).'
            ;;
        COMMS_LOST)
            raw='COMMBAD'
            [[ -n $message ]] || message='Simulated UPS communication loss.'
            ;;
    esac

    write_status_json "$configured" "$driver" "$ups_name" "$model" \
        "$state" "$raw" "$on_batt" "$low_batt" "$replace_battery" "$overload" "$sd_prog" \
        "$battery_pct" "$runtime_sec" "$load_pct" "$input_voltage" \
        "$cfg_auto_shutdown" "$cfg_min_battery_pct" "$cfg_min_runtime_seconds" "$cfg_poweroff_host" \
        "$message"
    printf 'Published simulated UPS state %s to %s (no shutdown triggered).\n' "$state" "$status_file"
}

cmd_status() {
    local json_mode=false
    while (($#)); do
        case "$1" in
            --json) json_mode=true; shift ;;
            --help|-h) usage; exit 0 ;;
            *) fail "Unknown status option: $1" ;;
        esac
    done

    assert_ups_paths_safe
    load_ups_config

    if [[ $json_mode == true ]]; then
        if [[ -f $status_file && ! -L $status_file && -r $status_file ]]; then
            cat "$status_file"
        else
            printf '{"schemaVersion":1,"configured":false,"status":"UNCONFIGURED","message":"UPS monitoring is not configured."}\n'
        fi
        return 0
    fi

    local file_configured='' file_status=''
    if [[ -f $status_file && ! -L $status_file && -r $status_file ]]; then
        file_configured=$(read_existing_status_field configured)
        file_status=$(read_existing_status_field status)
    fi

    if [[ $cfg_enabled != true && $file_configured != true ]]; then
        printf 'UPS monitoring: not configured\n'
        return 0
    fi

    local drv uname mdl pct rt ld volt upd msg
    drv=$(read_existing_status_field driver)
    uname=$(read_existing_status_field upsName)
    mdl=$(read_existing_status_field model)
    pct=$(read_existing_status_field batteryChargePct)
    rt=$(read_existing_status_field batteryRuntimeSeconds)
    ld=$(read_existing_status_field loadPct)
    volt=$(read_existing_status_field inputVoltage)
    upd=$(read_existing_status_field updatedAt)
    msg=$(read_existing_status_field message)

    local pol_auto="$cfg_auto_shutdown" pol_min_pct="$cfg_min_battery_pct"
    local pol_min_rt="$cfg_min_runtime_seconds" pol_poweroff="$cfg_poweroff_host"
    if [[ $cfg_enabled != true && $file_configured == true ]]; then
        local f_auto f_pct f_rt f_pw
        f_auto=$(read_existing_status_field shutdownPolicy.autoShutdownEnabled)
        f_pct=$(read_existing_status_field shutdownPolicy.minBatteryPct)
        f_rt=$(read_existing_status_field shutdownPolicy.minRuntimeSeconds)
        f_pw=$(read_existing_status_field shutdownPolicy.powerOffHost)
        [[ -z $f_auto ]] || pol_auto=$f_auto
        [[ -z $f_pct ]] || pol_min_pct=$f_pct
        [[ -z $f_rt ]] || pol_min_rt=$f_rt
        [[ -z $f_pw ]] || pol_poweroff=$f_pw
    fi

    printf 'UPS monitoring: %s (driver=%s, ups=%s%s)\n' \
        "${file_status:-UNKNOWN}" "${drv:-$cfg_driver}" "${uname:-${cfg_target:-auto}}" \
        "${mdl:+, model=${mdl}}"
    printf '  Battery: %s%% | Runtime: %ss | Load: %s%% | Input: %sV\n' \
        "${pct:-n/a}" "${rt:-n/a}" "${ld:-n/a}" "${volt:-n/a}"
    printf '  Policy:  autoShutdown=%s, minBattery=%s%%, minRuntime=%ss, powerOffHost=%s\n' \
        "$pol_auto" "$pol_min_pct" "$pol_min_rt" "$pol_poweroff"
    [[ -z $upd ]] || printf '  Updated: %s\n' "$upd"
    [[ -z $msg ]] || printf '  Message: %s\n' "$msg"
}

usage() {
    cat <<'EOF'
OSCAR Native UPS Monitoring & Controlled Shutdown (Linux)

Usage:
  sudo ./oscar.sh ups configure [--driver auto|nut|apcupsd|sysfs] [--target TARGET]
      [--min-battery-pct 20] [--min-runtime-seconds 300]
      [--auto-shutdown true|false] [--poweroff-host true|false]
  sudo ./oscar.sh ups configure --disable
  sudo ./oscar.sh ups poll [--dry-run]
  sudo ./oscar.sh ups shutdown [--dry-run] [--no-host-poweroff] [--reason TEXT]
  ./oscar.sh ups status [--json]
  sudo ./oscar.sh ups install-agent
  sudo ./oscar.sh ups remove-agent
  ./oscar.sh ups simulate --state ONLINE|ON_BATTERY|LOW_BATTERY|SHUTTING_DOWN|COMMS_LOST|UNCONFIGURED
      [--battery-pct N] [--runtime-seconds N] [--load-pct N] [--input-voltage N]
      [--model TEXT] [--ups-name TEXT] [--replace-battery] [--overload] [--message TEXT]
EOF
}

subcommand=${1:-status}
if (($#)); then shift; fi

case "$subcommand" in
    configure)     cmd_configure "$@" ;;
    poll)          cmd_poll "$@" ;;
    shutdown)      cmd_shutdown "$@" ;;
    status)        cmd_status "$@" ;;
    install-agent) cmd_install_agent "$@" ;;
    remove-agent)  cmd_remove_agent "$@" ;;
    simulate)      cmd_simulate "$@" ;;
    help|--help|-h) usage ;;
    *) fail "Unknown ups subcommand: $subcommand (run './oscar.sh ups help')" ;;
esac
