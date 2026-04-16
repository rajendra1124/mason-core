#!/usr/bin/env bash
# Mason Core — Status Script
# Shows running state, pid, and memory usage for each NF.

PID_DIR="/run/mason-core"
LOG_DIR="${MASON_LOG_DIR:-/var/log/mason-core}"

NFS=(mongod nrf udr udm ausf upf smf amf)

echo "==> Mason Core NF Status"
echo ""
printf "%-10s %-8s %-10s %-8s %s\n" "NF" "STATUS" "PID" "MEM" "LAST LOG LINE"
printf "%-10s %-8s %-10s %-8s %s\n" "----------" "--------" "----------" "--------" "--------------------"

all_ok=true

for nf in "${NFS[@]}"; do
    pid_file="${PID_DIR}/${nf}.pid"
    status="STOPPED"
    pid="-"
    mem="-"
    last_log="-"

    if [ -f "${pid_file}" ]; then
        pid=$(cat "${pid_file}")
        if kill -0 "${pid}" 2>/dev/null; then
            status="RUNNING"
            # Memory from /proc (RSS in kB → MB)
            rss=$(awk '/VmRSS/{print $2}' "/proc/${pid}/status" 2>/dev/null || echo 0)
            mem="$((rss / 1024))MB"
            # Last non-empty log line
            log_file="${LOG_DIR}/${nf}.log"
            if [ -f "${log_file}" ]; then
                last_log=$(tail -n 1 "${log_file}" 2>/dev/null | cut -c1-60 || echo "-")
            fi
        else
            status="DEAD"
            all_ok=false
        fi
    else
        all_ok=false
    fi

    printf "%-10s %-8s %-10s %-8s %s\n" "${nf}" "${status}" "${pid}" "${mem}" "${last_log}"
done

echo ""

# ── TUN device ────────────────────────────────────────────────────────────────
if ip link show ogstun &>/dev/null 2>&1; then
    tun_info=$(ip addr show ogstun | grep "inet " | awk '{print $2}')
    echo "  ogstun:  UP  (${tun_info})"
else
    echo "  ogstun:  DOWN"
fi

echo ""

if ${all_ok}; then
    echo "  All NFs are RUNNING."
else
    echo "  Some NFs are not running. Check logs in ${LOG_DIR}/"
    exit 1
fi
