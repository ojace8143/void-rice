#!/usr/bin/env bash
# fan-watch - notify when the ASUS fan state changes underneath you.
#
# Fn+F5 cycles the ACPI platform profile (quiet -> balanced -> performance) and
# that silently rewrites the firmware fan curve. fanctl can independently park
# the fans in manual mode. Both are easy to trigger by accident and neither
# announces itself, which is how "why are my fans suddenly maxed out" happens.
#
# This watches the two discrete states that actually matter and stays quiet
# otherwise. Fan RPM is deliberately NOT a trigger: it drifts constantly and
# would notify you every couple of seconds.
#
# Usage:
#   fan-watch              watch until killed (mango autostarts this)
#   fan-watch --once       print the current state and exit
#   fan-watch --no-notify  watch and log only, no desktop notifications
#
# Environment:
#   FAN_WATCH_INTERVAL     poll interval in seconds (default 2)
#   FAN_WATCH_PROFILE_PATH override for the platform_profile sysfs node (testing)
#   FAN_WATCH_POLICY_PATH  override for throttle_thermal_policy sysfs node (testing)
#   FAN_WATCH_HWMON_ROOT   override for the hwmon root (testing)
set -euo pipefail

###############################################################################
# constants
###############################################################################

readonly PROFILE_PATH=${FAN_WATCH_PROFILE_PATH:-/sys/firmware/acpi/platform_profile}
readonly POLICY_PATH=${FAN_WATCH_POLICY_PATH:-/sys/devices/platform/asus-nb-wmi/throttle_thermal_policy}
readonly HWMON_ROOT=${FAN_WATCH_HWMON_ROOT:-/sys/class/hwmon}

# hwmon device names (see `for h in /sys/class/hwmon/hwmon*; do cat $h/name; done`)
readonly SENSOR_HWMON=asus
readonly CURVE_HWMON=asus_custom_fan_curve
readonly CPU_TEMP_HWMON=k10temp

# fanctl.sh labels channel 1 as the CPU fan and channel 2 as the GPU fan.
readonly FAN_CPU=1
readonly FAN_GPU=2

readonly NOTIFY_APP=fan-watch
readonly NOTIFY_TIMEOUT_MS=6000
# Reuse one notification id so rapid changes replace rather than stack.
readonly NOTIFY_REPLACE_ID=9911

readonly POLL_INTERVAL=${FAN_WATCH_INTERVAL:-2}
readonly STATE_DIR=${XDG_CACHE_HOME:-$HOME/.cache}/fan-watch
readonly LOG_FILE=$STATE_DIR/fan-watch.log
readonly STATE_FILE=$STATE_DIR/fan-watch.state

DO_NOTIFY=1
ONCE=0

###############################################################################
# helpers
###############################################################################

notify() {
        local title=$1
        local body=$2
        local urgency=${3:-normal}

        [ "$DO_NOTIFY" = 1 ] || return 0

        if command -v dunstify >/dev/null 2>&1; then
                dunstify -a "$NOTIFY_APP" -u "$urgency" -t "$NOTIFY_TIMEOUT_MS" \
                        -r "$NOTIFY_REPLACE_ID" "$title" "$body" >/dev/null 2>&1 || true
        elif command -v notify-send >/dev/null 2>&1; then
                notify-send -a "$NOTIFY_APP" -u "$urgency" -t "$NOTIFY_TIMEOUT_MS" \
                        "$title" "$body" >/dev/null 2>&1 || true
        fi
        return 0
}

logLine() {
        mkdir -p "$STATE_DIR" 2>/dev/null || return 0
        printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >> "$LOG_FILE" 2>/dev/null || true
        return 0
}

findHwmon() {
        local name=$1
        local dir overhead
        for dir in "$HWMON_ROOT"/hwmon*; do
                [ -r "$dir/name" ] || continue
                overhead=$(cat "$dir/name" 2>/dev/null || true)
                [ "$overhead" = "$name" ] || continue
                printf '%s\n' "$dir"
                return 0
        done
        return 1
}

###############################################################################
# state readers
###############################################################################

readProfile() {
        local value
        value=$(cat "$PROFILE_PATH" 2>/dev/null || true)
        printf '%s\n' "${value:-unknown}"
}

# throttle_thermal_policy mirrors the profile: 0 balanced, 1 performance, 2 quiet.
readPolicy() {
        local value
        value=$(cat "$POLICY_PATH" 2>/dev/null || true)
        case ${value:-} in
                0) printf 'balanced\n' ;;
                1) printf 'performance\n' ;;
                2) printf 'quiet\n' ;;
                '') printf 'unknown\n' ;;
                *) printf '%s\n' "$value" ;;
        esac
}

# pwm_enable: 1 = manual curve (fanctl), 2 = firmware automatic.
readFanMode() {
        local curve_dir=$1
        local index=$2
        local value
        value=$(cat "$curve_dir/pwm${index}_enable" 2>/dev/null || true)
        case ${value:-} in
                1) printf 'manual\n' ;;
                2) printf 'auto\n' ;;
                '') printf 'unknown\n' ;;
                *) printf '%s\n' "$value" ;;
        esac
}

# Deliberately not a trigger; context for the notification body only.
readFanRpm() {
        local sensor_dir=$1
        local index=$2
        local value
        if [ -z "$sensor_dir" ] || [ ! -r "$sensor_dir/fan${index}_input" ]; then
                printf '?'
                return 0
        fi
        value=$(cat "$sensor_dir/fan${index}_input" 2>/dev/null || true)
        printf '%s' "${value:-?}"
}

readCpuTemp() {
        local temp_dir
        temp_dir=$(findHwmon "$CPU_TEMP_HWMON" || true)
        if [ -z "$temp_dir" ] || [ ! -r "$temp_dir/temp1_input" ]; then
                printf '?'
                return 0
        fi
        local milli
        milli=$(cat "$temp_dir/temp1_input" 2>/dev/null || true)
        case ${milli:-} in
                ''|*[!0-9]*) printf '?'; return 0 ;;
        esac
        printf '%s' "$(( milli / 1000 ))"
}

###############################################################################
# snapshot + diff
###############################################################################

# Canonical one-key-per-line state. Compared as an opaque string, so any change
# to any watched field shows up as exactly one transition.
buildSnapshot() {
        local curve_dir
        printf 'profile=%s\n' "$(readProfile)"
        printf 'policy=%s\n' "$(readPolicy)"

        curve_dir=$(findHwmon "$CURVE_HWMON" || true)
        if [ -n "$curve_dir" ]; then
                local index
                for index in "$FAN_CPU" "$FAN_GPU"; do
                        [ -e "$curve_dir/pwm${index}_enable" ] || continue
                        printf 'fan%s=%s\n' "$index" "$(readFanMode "$curve_dir" "$index")"
                done
        fi
        return 0
}

loadSnapshot() {
        local -n target=$1
        local line key value
        target=()
        while IFS= read -r line; do
                [ -n "$line" ] || continue
                key=${line%%=*}
                value=${line#*=}
                # shellcheck disable=SC2034  # nameref write into the caller's map
                target["$key"]=$value
        done
        return 0
}

fanLabel() {
        case $1 in
                1) printf 'CPU fan' ;;
                2) printf 'GPU fan' ;;
                *) printf 'Fan %s' "$1" ;;
        esac
}

describeChange() {
        local key=$1
        local old_value=$2
        local new_value=$3
        case $key in
                profile)
                        printf 'Platform profile: %s -> %s\n' "$old_value" "$new_value"
                        ;;
                policy)
                        printf 'Thermal policy: %s -> %s\n' "$old_value" "$new_value"
                        ;;
                fan*)
                        printf '%s: %s -> %s\n' \
                                "$(fanLabel "${key#fan}")" "$old_value" "$new_value"
                        ;;
                *)
                        printf '%s: %s -> %s\n' "$key" "$old_value" "$new_value"
                        ;;
        esac
        return 0
}

# One-line human summary of the current state, for notification context.
summarize() {
        local sensor_dir curve_dir profile summary cpu_temp
        sensor_dir=$(findHwmon "$SENSOR_HWMON" || true)
        curve_dir=$(findHwmon "$CURVE_HWMON" || true)

        profile=$(readProfile)
        cpu_temp=$(readCpuTemp)
        summary="Profile: ${profile}"
        summary+=" | $(readFanRpm "$sensor_dir" "$FAN_CPU")/$(readFanRpm "$sensor_dir" "$FAN_GPU") RPM"
        summary+=" | CPU ${cpu_temp}C"

        if [ -n "$curve_dir" ]; then
                local index modes=''
                for index in "$FAN_CPU" "$FAN_GPU"; do
                        [ -e "$curve_dir/pwm${index}_enable" ] || continue
                        [ -n "$modes" ] && modes+=', '
                        modes+="$(fanLabel "$index"): $(readFanMode "$curve_dir" "$index")"
                done
                [ -n "$modes" ] && summary+=" [${modes}]"
        fi
        printf '%s\n' "$summary"
}

handleTransition() {
        local old_snapshot=$1
        local new_snapshot=$2
        local -A before=()
        local -A after=()
        local body='' key line urgency=normal

        loadSnapshot before <<< "$old_snapshot"
        loadSnapshot after <<< "$new_snapshot"

        for key in "${!after[@]}"; do
                [ "${before[$key]:-}" != "${after[$key]:-}" ] || continue
                line=$(describeChange "$key" "${before[$key]:-?}" "${after[$key]:-?}")
                body+="$line"$'\n'

                # A jump straight into performance is the noisy/thermal case.
                if [ "$key" = profile ] && [ "${after[$key]}" = performance ]; then
                        urgency=normal
                fi
                if [ "$key" = profile ] && [ "${before[$key]}" = performance ]; then
                        urgency=low
                fi
        done

        [ -n "$body" ] || return 0

        local title
        if [ "${before[profile]:-}" != "${after[profile]:-}" ]; then
                title="Fan mode: ${after[profile]}"
        else
                title="Fan mode changed"
        fi

        body+=$'\n'"$(summarize)"

        notify "$title" "$body" "$urgency"
        # Snapshots are multi-line; keep the log to one record per change.
        logLine "CHANGE ${new_snapshot//$'\n'/ }"
        return 0
}

###############################################################################
# commands
###############################################################################

cmdOnce() {
        local sensor_dir curve_dir
        sensor_dir=$(findHwmon "$SENSOR_HWMON" || true)
        curve_dir=$(findHwmon "$CURVE_HWMON" || true)

        printf 'profile:      %s\n' "$(readProfile)"
        printf 'policy:       %s\n' "$(readPolicy)"
        printf 'cpu temp:     %s C\n' "$(readCpuTemp)"

        if [ -n "$curve_dir" ]; then
                local index
                for index in "$FAN_CPU" "$FAN_GPU"; do
                        [ -e "$curve_dir/pwm${index}_enable" ] || continue
                        printf '%-13s %s (%s RPM)\n' \
                                "$(fanLabel "$index"):" \
                                "$(readFanMode "$curve_dir" "$index")" \
                                "$(readFanRpm "$sensor_dir" "$index")"
                done
        else
                printf 'fan control:  %s hwmon not present\n' "$CURVE_HWMON"
        fi
        return 0
}

cmdWatch() {
        local baseline current

        # Refuse to spin silently if the machine simply has no ASUS fans.
        if ! findHwmon "$CURVE_HWMON" >/dev/null 2>&1 && [ ! -r "$PROFILE_PATH" ]; then
                logLine "no ASUS fan controls or platform_profile found; nothing to watch"
                printf 'fan-watch: no ASUS fan controls or platform_profile found\n' >&2
                exit 1
        fi

        baseline=$(buildSnapshot)
        mkdir -p "$STATE_DIR" 2>/dev/null || true
        printf '%s\n' "$baseline" > "$STATE_FILE" 2>/dev/null || true
        logLine "watching every ${POLL_INTERVAL}s (baseline: $(summarize))"

        trap 'logLine "stopped"; exit 0' INT TERM

        while :; do
                sleep "$POLL_INTERVAL"
                current=$(buildSnapshot)
                if [ "$current" != "$baseline" ]; then
                        handleTransition "$baseline" "$current" || true
                        baseline=$current
                        printf '%s\n' "$baseline" > "$STATE_FILE" 2>/dev/null || true
                fi
        done
}

usage() {
        printf 'usage: %s [--once] [--no-notify]\n' "${0##*/}" >&2
        printf '  --once       print current fan state and exit\n' >&2
        printf '  --no-notify  log changes without desktop notifications\n' >&2
        exit 2
}

###############################################################################
# entry point
###############################################################################

main() {
        while [ "$#" -gt 0 ]; do
                case $1 in
                        --once)      ONCE=1 ;;
                        --no-notify) DO_NOTIFY=0 ;;
                        -h|--help)   usage ;;
                        *)           usage ;;
                esac
                shift
        done

        if [ "$ONCE" = 1 ]; then
                cmdOnce
                return 0
        fi
        cmdWatch
}

main "$@"
