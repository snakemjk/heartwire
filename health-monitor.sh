#!/bin/bash
#
# health-monitor.sh
# Watches system health, hardware, and running services/ports on the EeePC
# home server. Services and ports are AUTO-DISCOVERED — add a new service or
# open a new port and it gets picked up and monitored automatically, no
# config edit needed. Sends Telegram alerts only on state CHANGE (so no
# repeat spam), plus a daily heartbeat so you know the monitor is alive.
#
# Usage:
#   health-monitor.sh                 run all checks (normal cron use)
#   health-monitor.sh --status        show everything currently tracked
#   health-monitor.sh --forget-port N     stop monitoring port N
#   health-monitor.sh --forget-service X  stop monitoring service X

# No -e: checks are meant to keep running and report what they can even if
# one command fails, rather than aborting the whole run.
set -uo pipefail

# ============================================================
# CONFIG — fill these in
# ============================================================
# Telegram credentials live in health-monitor.env (next to this script), not
# here — that file is gitignored so a real token never lands in git history.
# setup.sh creates it with placeholders on first install.
TELEGRAM_BOT_TOKEN="PUT_YOUR_BOT_TOKEN_HERE"
TELEGRAM_CHAT_ID="PUT_YOUR_CHAT_ID_HERE"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENV_FILE="${SCRIPT_DIR}/health-monitor.env"
[ -f "$ENV_FILE" ] && . "$ENV_FILE"

DISK_WARN_PCT=85
MEM_WARN_PCT=90
LOAD_MULTIPLIER=1.5
TEMP_WARN_C=75
DISKS_TO_CHECK="/"
PING_HOST="1.1.1.1"
DNS_TEST_DOMAIN="google.com"

# systemd services matching these patterns are never auto-tracked (noise).
# Remove entries here if you actually want them monitored too.
SERVICE_IGNORE_PATTERNS="systemd-* dbus* user@* getty@* serial-getty@*"

STATE_DIR="/var/lib/health-monitor"
LOG_FILE="/var/log/health-monitor.log"
HEARTBEAT_HOUR=8

# ============================================================
# INTERNALS
# ============================================================
mkdir -p "$STATE_DIR"
TODAY=$(date +%Y-%m-%d)
HOSTNAME_SHORT=$(hostname)
PROBLEMS_FOUND=0

# Prevent overlapping runs (e.g. cron firing again before a slow run finishes)
# from racing on the registry/state files.
LOCK_FILE="${STATE_DIR}/.lock"
exec 200>"$LOCK_FILE"
flock -n 200 || { echo "Another instance is already running, exiting."; exit 0; }

PORT_REGISTRY="${STATE_DIR}/known_ports.tsv"
PORT_IGNORE="${STATE_DIR}/ignored_ports.tsv"
SVC_REGISTRY="${STATE_DIR}/known_services.tsv"
SVC_IGNORE="${STATE_DIR}/ignored_services.tsv"
touch "$PORT_REGISTRY" "$PORT_IGNORE" "$SVC_REGISTRY" "$SVC_IGNORE"

log() { echo "$(date '+%Y-%m-%d %H:%M:%S') $1" >> "$LOG_FILE"; }

send_telegram() {
    local msg="$1"
    if [ "$TELEGRAM_BOT_TOKEN" = "PUT_YOUR_BOT_TOKEN_HERE" ] || [ "$TELEGRAM_CHAT_ID" = "PUT_YOUR_CHAT_ID_HERE" ]; then
        log "TELEGRAM NOT CONFIGURED — would have sent: $msg"
        return
    fi
    local http_code
    http_code=$(curl -s -m 10 -o /dev/null -w '%{http_code}' -X POST "https://api.telegram.org/bot${TELEGRAM_BOT_TOKEN}/sendMessage" \
        -d chat_id="${TELEGRAM_CHAT_ID}" -d parse_mode="Markdown" \
        --data-urlencode text="$msg")
    [ "$http_code" = "200" ] || log "TELEGRAM SEND FAILED (HTTP ${http_code:-?}): $msg"
}

get_state() { local f="${STATE_DIR}/${1}.state"; [ -f "$f" ] && cat "$f" || echo "UNKNOWN"; }
set_state() { echo "$2" > "${STATE_DIR}/${1}.state"; }

report() {
    local key="$1" status="$2" detail="$3" prev
    prev=$(get_state "$key")
    # No prior state means this is the first time we've ever checked this
    # key — establish the baseline silently. A FAIL right out of the gate is
    # still worth alerting on; a bare OK is not a "recovery" from anything.
    if [ "$prev" = "UNKNOWN" ]; then
        set_state "$key" "$status"
        if [ "$status" = "FAIL" ]; then
            send_telegram "🔴 *${HOSTNAME_SHORT}*: ${key} problem
${detail}"
            log "ALERT [$key] -> FAIL (initial): $detail"
        else
            log "BASELINE [$key] -> OK"
        fi
        return
    fi
    if [ "$status" != "$prev" ]; then
        if [ "$status" = "FAIL" ]; then
            send_telegram "🔴 *${HOSTNAME_SHORT}*: ${key} problem
${detail}"
            log "ALERT [$key] -> FAIL: $detail"
        else
            send_telegram "🟢 *${HOSTNAME_SHORT}*: ${key} recovered"
            log "RECOVERED [$key]"
        fi
        set_state "$key" "$status"
    fi
}

# ---------- CLI commands ----------
if [ "${1:-}" = "--forget-port" ]; then
    port="${2:-}"
    [ -z "$port" ] && { echo "Usage: $0 --forget-port <port>"; exit 1; }
    case "$port" in ''|*[!0-9]*) echo "Port must be numeric"; exit 1 ;; esac
    echo "$port" >> "$PORT_IGNORE"
    sort -u -o "$PORT_IGNORE" "$PORT_IGNORE"
    awk -F'\t' -v k="$port" '$1 != k' "$PORT_REGISTRY" > "${PORT_REGISTRY}.tmp"
    mv "${PORT_REGISTRY}.tmp" "$PORT_REGISTRY"
    rm -f "${STATE_DIR}/port_${port}.state"
    echo "Port ${port} will no longer be monitored."
    exit 0
fi
if [ "${1:-}" = "--forget-service" ]; then
    svc="${2:-}"
    [ -z "$svc" ] && { echo "Usage: $0 --forget-service <name>"; exit 1; }
    echo "$svc" >> "$SVC_IGNORE"
    sort -u -o "$SVC_IGNORE" "$SVC_IGNORE"
    awk -F'\t' -v k="$svc" '$1 != k' "$SVC_REGISTRY" > "${SVC_REGISTRY}.tmp"
    mv "${SVC_REGISTRY}.tmp" "$SVC_REGISTRY"
    rm -f "${STATE_DIR}/service_${svc}.state"
    echo "Service '${svc}' will no longer be monitored."
    exit 0
fi
if [ "${1:-}" = "--status" ]; then
    echo "=== Ports currently tracked ==="
    while IFS=$'\t' read -r p pr; do
        [ -z "$p" ] && continue
        echo "  port $p ($pr): $(get_state "port_${p}")"
    done < "$PORT_REGISTRY"
    echo "=== Services currently tracked ==="
    while IFS=$'\t' read -r s _; do
        [ -z "$s" ] && continue
        echo "  service $s: $(get_state "service_${s}")"
    done < "$SVC_REGISTRY"
    echo "=== Ignored ports ==="; cat "$PORT_IGNORE" 2>/dev/null
    echo "=== Ignored services ==="; cat "$SVC_IGNORE" 2>/dev/null
    exit 0
fi

# ---------- generic registry sync: discovers new items, alerts on loss ----------
# Args: label, registry_file, ignore_file, name-of-global-assoc-array-of-current-items, first_run(0/1), discovery_ok(0/1)
sync_registry() {
    local label="$1" registry_file="$2" ignore_file="$3"
    local -n current_ref="$4"
    local first_run="$5"
    local discovery_ok="${6:-1}"

    # If the discovery command itself failed this run, an empty result means
    # "we don't know", not "everything disappeared" — skip rather than
    # firing a FAIL alert for every previously-tracked item.
    if [ "$discovery_ok" -eq 0 ]; then
        log "Skipping ${label} sync — discovery command failed this run"
        return
    fi

    declare -A known=()
    declare -A ignored=()
    while IFS=$'\t' read -r k v; do [ -n "$k" ] && known["$k"]="$v"; done < "$registry_file"
    while IFS= read -r k; do [ -n "$k" ] && ignored["$k"]=1; done < "$ignore_file"

    for key in "${!current_ref[@]}"; do
        [ -n "${ignored[$key]:-}" ] && continue
        if [ -z "${known[$key]:-}" ] && [ "$first_run" -eq 0 ]; then
            send_telegram "🔵 *${HOSTNAME_SHORT}*: new ${label} detected — ${current_ref[$key]} (${key}). Now monitoring it."
            log "NEW ${label}: ${key} (${current_ref[$key]})"
        fi
        report "${label}_${key}" "OK" ""
    done

    for key in "${!known[@]}"; do
        [ -n "${ignored[$key]:-}" ] && continue
        if [ -z "${current_ref[$key]:-}" ]; then
            report "${label}_${key}" "FAIL" "${label} '${known[$key]}' (${key}) is no longer running/listening"
            PROBLEMS_FOUND=1
        fi
    done

    {
        for key in "${!current_ref[@]}"; do
            [ -n "${ignored[$key]:-}" ] && continue
            printf '%s\t%s\n' "$key" "${current_ref[$key]}"
        done
        for key in "${!known[@]}"; do
            [ -n "${ignored[$key]:-}" ] && continue
            [ -z "${current_ref[$key]:-}" ] && printf '%s\t%s\n' "$key" "${known[$key]}"
        done
    } | sort -u > "$registry_file"
}

# ---------- discover listening ports (skip loopback-only) ----------
declare -A PORTS_SEEN=()
PORTS_OK=1
ss_output=$(ss -H -ltnp 2>/dev/null) || PORTS_OK=0
if [ "$PORTS_OK" -eq 1 ]; then
    while IFS= read -r line; do
        [ -z "$line" ] && continue
        local_addr=$(echo "$line" | awk '{print $4}')
        port="${local_addr##*:}"
        addr="${local_addr%:*}"
        case "$port" in ''|*[!0-9]*) continue ;; esac
        case "$addr" in 127.*|::1|*%lo|"[::1]") continue ;; esac
        # Relies on GNU grep's -P (PCRE); on grep without PCRE support this
        # silently yields no match and proc falls back to "unknown" below.
        proc=$(echo "$line" | grep -oP '(?<=\(\(")[^"]+' | head -1)
        [ -z "$proc" ] && proc="unknown"
        PORTS_SEEN["$port"]="$proc"
    done <<< "$ss_output"
else
    log "WARNING: 'ss' failed — skipping port discovery this run"
fi

FIRST_RUN_PORTS=0
[ -s "$PORT_REGISTRY" ] || FIRST_RUN_PORTS=1
sync_registry "port" "$PORT_REGISTRY" "$PORT_IGNORE" PORTS_SEEN "$FIRST_RUN_PORTS" "$PORTS_OK"

# ---------- discover running systemd services ----------
declare -A SERVICES_SEEN=()
should_ignore_service() {
    local name="$1" pat
    for pat in $SERVICE_IGNORE_PATTERNS; do
        case "$name" in $pat) return 0 ;; esac
    done
    return 1
}
SERVICES_OK=1
systemctl_output=$(systemctl list-units --type=service --state=running --no-legend --plain 2>/dev/null | awk '{print $1}') || SERVICES_OK=0
if [ "$SERVICES_OK" -eq 1 ]; then
    while IFS= read -r unit; do
        [ -z "$unit" ] && continue
        unit="${unit%.service}"
        should_ignore_service "$unit" && continue
        SERVICES_SEEN["$unit"]="$unit"
    done <<< "$systemctl_output"
else
    log "WARNING: 'systemctl' failed — skipping service discovery this run"
fi

FIRST_RUN_SVC=0
[ -s "$SVC_REGISTRY" ] || FIRST_RUN_SVC=1
sync_registry "service" "$SVC_REGISTRY" "$SVC_IGNORE" SERVICES_SEEN "$FIRST_RUN_SVC" "$SERVICES_OK"

# ---------- Disk ----------
for mount in $DISKS_TO_CHECK; do
    usage=$(df --output=pcent "$mount" 2>/dev/null | tail -1 | tr -dc '0-9')
    key="disk_$(echo "$mount" | tr '/' '_')"
    if [ -z "$usage" ]; then
        report "$key" "FAIL" "Could not read disk usage for $mount"; PROBLEMS_FOUND=1; continue
    fi
    if [ "$usage" -ge "$DISK_WARN_PCT" ]; then
        report "$key" "FAIL" "Disk $mount is ${usage}% full (threshold ${DISK_WARN_PCT}%)"; PROBLEMS_FOUND=1
    else
        report "$key" "OK" ""
    fi
done

# ---------- Memory ----------
mem_total=$(free -m | awk '/^Mem:/{print $2}')
mem_used=$(free -m | awk '/^Mem:/{print $3}')
if [ -n "$mem_total" ] && [ "$mem_total" -gt 0 ]; then
    mem_pct=$(( 100 * mem_used / mem_total ))
    if [ "$mem_pct" -ge "$MEM_WARN_PCT" ]; then
        report "memory" "FAIL" "Memory usage at ${mem_pct}% (${mem_used}MB/${mem_total}MB)"; PROBLEMS_FOUND=1
    else
        report "memory" "OK" ""
    fi
fi

# ---------- CPU load ----------
cores=$(nproc)
load5=$(awk '{print $2}' /proc/loadavg)
over=$(awk -v l="$load5" -v c="$cores" -v m="$LOAD_MULTIPLIER" 'BEGIN{print (l > c*m) ? 1 : 0}')
if [ "$over" -eq 1 ]; then
    report "cpu_load" "FAIL" "5-min load average is ${load5} across ${cores} cores"; PROBLEMS_FOUND=1
else
    report "cpu_load" "OK" ""
fi

# ---------- CPU temperature ----------
temp_c=""
if command -v vcgencmd >/dev/null 2>&1; then
    temp_c=$(vcgencmd measure_temp 2>/dev/null | grep -oP '[0-9.]+')
elif [ -f /sys/class/thermal/thermal_zone0/temp ]; then
    # Assumes zone0 is the CPU package, true on the EeePC this targets but
    # not guaranteed on multi-zone hardware.
    raw=$(cat /sys/class/thermal/thermal_zone0/temp 2>/dev/null)
    [ -n "$raw" ] && temp_c=$(awk -v r="$raw" 'BEGIN{printf "%.1f", r/1000}')
fi
if [ -n "$temp_c" ]; then
    over=$(awk -v t="$temp_c" -v w="$TEMP_WARN_C" 'BEGIN{print (t > w) ? 1 : 0}')
    if [ "$over" -eq 1 ]; then
        report "cpu_temp" "FAIL" "CPU temperature is ${temp_c}°C (threshold ${TEMP_WARN_C}°C)"; PROBLEMS_FOUND=1
    else
        report "cpu_temp" "OK" ""
    fi
else
    log "Could not read CPU temperature (no sensor found)"
fi

# ---------- Internet reachability ----------
if ping -c1 -W3 "$PING_HOST" >/dev/null 2>&1; then
    report "internet" "OK" ""
else
    report "internet" "FAIL" "Cannot reach ${PING_HOST} — internet connectivity may be down"; PROBLEMS_FOUND=1
fi

# ---------- DNS resolution through Pi-hole ----------
if command -v getent >/dev/null 2>&1 && getent hosts "$DNS_TEST_DOMAIN" >/dev/null 2>&1; then
    report "dns" "OK" ""
else
    report "dns" "FAIL" "DNS resolution for ${DNS_TEST_DOMAIN} failed — check Pi-hole FTL"; PROBLEMS_FOUND=1
fi

# ---------- Daily heartbeat ----------
HEARTBEAT_FILE="${STATE_DIR}/last_heartbeat_date"
current_hour=$(date +%H)
last_heartbeat=$( [ -f "$HEARTBEAT_FILE" ] && cat "$HEARTBEAT_FILE" || echo "" )
if [ "$current_hour" -eq "$HEARTBEAT_HOUR" ] && [ "$last_heartbeat" != "$TODAY" ]; then
    uptime_str=$(uptime -p)
    tracked_ports=$(wc -l < "$PORT_REGISTRY" | tr -d ' ')
    tracked_svcs=$(wc -l < "$SVC_REGISTRY" | tr -d ' ')
    send_telegram "✅ *${HOSTNAME_SHORT}* daily check-in: monitor is alive, uptime ${uptime_str}. Tracking ${tracked_ports} ports / ${tracked_svcs} services. $([ "$PROBLEMS_FOUND" -eq 1 ] && echo 'Note: one or more issues currently active.' || echo 'All checks healthy.')"
    echo "$TODAY" > "$HEARTBEAT_FILE"
fi

log "Check run complete. Problems found: ${PROBLEMS_FOUND}"
exit 0
