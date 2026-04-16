#!/usr/bin/env bash
# Mason Core — Start Script
# Starts dedicated mongod then all 7 NFs in dependency order.
# Works without systemd (e.g. during development/testing).
#
# Usage: sudo ./mason-core/scripts/start.sh [--foreground]
#   --foreground   Keep last NF (AMF) in the foreground (useful for testing)

set -euo pipefail

CONF_DIR="${MASON_CONF_DIR:-/etc/mason-core}"
LOG_DIR="${MASON_LOG_DIR:-/var/log/mason-core}"
PID_DIR="/run/mason-core"
MONGO_CONF="${CONF_DIR}/mongod/mongod.conf"
MONGO_DATA="/var/lib/mason-core/mongodb"

mkdir -p "${LOG_DIR}" "${PID_DIR}" "${MONGO_DATA}"
chown -f mongodb:mongodb "${MONGO_DATA}" 2>/dev/null || true

# ── Start dedicated mongod ─────────────────────────────────────────────────────
start_mongod() {
    local pid_file="${PID_DIR}/mongod.pid"

    if [ -f "${pid_file}" ] && kill -0 "$(cat "${pid_file}")" 2>/dev/null; then
        echo "  mongod: already running (pid $(cat "${pid_file}"))"
        return 0
    fi

    echo "  Starting dedicated mongod (wiredTigerCacheSizeGB=0.1)..."
    mongod --config "${MONGO_CONF}" --fork
    # mongod --fork writes its own PID to the lock file; capture it
    sleep 2
    local pid
    pid=$(pgrep -f "mongod --config ${MONGO_CONF}" | head -1)
    if [ -n "${pid}" ]; then
        echo "${pid}" > "${pid_file}"
        echo "  mongod: started (pid ${pid})"
    else
        echo "  ERROR: mongod failed to start. Check ${LOG_DIR}/mongod.log" >&2
        exit 1
    fi
}

start_nf() {
    local name="$1"
    local bin="/usr/bin/open5gs-${name}d"
    local conf="${CONF_DIR}/${name}.yaml"
    local log="${LOG_DIR}/${name}.log"
    local pid_file="${PID_DIR}/${name}.pid"

    if [ -f "${pid_file}" ] && kill -0 "$(cat "${pid_file}")" 2>/dev/null; then
        echo "  ${name}: already running (pid $(cat "${pid_file}"))"
        return 0
    fi

    echo "  Starting ${name}..."
    "${bin}" -c "${conf}" >> "${log}" 2>&1 &
    echo $! > "${pid_file}"
    sleep 1
    echo "  ${name}: started (pid $!)"
}

echo "==> Starting Mason Core (max UEs: 32)"
echo "    Configs: ${CONF_DIR}"
echo "    Logs:    ${LOG_DIR}"
echo ""

# ── 0. Dedicated mongod (must come before UDR) ────────────────────────────────
start_mongod

# ── TUN interface for UPF ─────────────────────────────────────────────────────
if ! ip link show ogstun &>/dev/null; then
    echo "  Setting up ogstun TUN device..."
    ip tuntap add name ogstun mode tun
    ip addr add 10.45.0.1/16 dev ogstun
    ip link set ogstun up
    iptables -t nat -A POSTROUTING -s 10.45.0.0/16 ! -o ogstun -j MASQUERADE
fi

# ── Start NFs in dependency order ─────────────────────────────────────────────
start_nf nrf    # 1. Service registry
sleep 1
start_nf udr    # 2. Data repository (needs mongod)
start_nf udm    # 3. Data management
start_nf ausf   # 4. Authentication
start_nf upf    # 5. User plane
start_nf smf    # 6. Session management
if [[ "${1:-}" == "--foreground" ]]; then
    echo ""
    echo "  Starting AMF in foreground (Ctrl-C to stop all)..."
    trap 'echo "Stopping..."; ./mason-core/scripts/stop.sh' INT TERM
    /usr/bin/open5gs-amfd -c "${CONF_DIR}/amf.yaml"
else
    start_nf amf  # 7. Access & mobility
fi

echo ""
echo "==> All Mason Core services running."
echo "    Check status: ./mason-core/scripts/status.sh"
echo "    View logs:    tail -f ${LOG_DIR}/*.log"
