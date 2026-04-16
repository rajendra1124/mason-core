#!/usr/bin/env bash
# Mason Core — Stop Script
# Stops all NFs in reverse order, then shuts down the dedicated mongod.

set -euo pipefail

PID_DIR="/run/mason-core"
CONF_DIR="${MASON_CONF_DIR:-/etc/mason-core}"

stop_nf() {
    local name="$1"
    local pid_file="${PID_DIR}/${name}.pid"

    if [ -f "${pid_file}" ]; then
        local pid
        pid=$(cat "${pid_file}")
        if kill -0 "${pid}" 2>/dev/null; then
            echo "  Stopping ${name} (pid ${pid})..."
            kill "${pid}"
            local i=0
            while kill -0 "${pid}" 2>/dev/null && [[ $i -lt 5 ]]; do sleep 1; ((i++)); done
            kill -0 "${pid}" 2>/dev/null && kill -9 "${pid}" || true
        else
            echo "  ${name}: not running (stale pid file)"
        fi
        rm -f "${pid_file}"
    else
        echo "  ${name}: no pid file"
    fi
}

stop_mongod() {
    local pid_file="${PID_DIR}/mongod.pid"
    if [ -f "${pid_file}" ]; then
        local pid
        pid=$(cat "${pid_file}")
        if kill -0 "${pid}" 2>/dev/null; then
            echo "  Stopping mongod (pid ${pid}) — flushing journal..."
            mongod --config "${CONF_DIR}/mongod/mongod.conf" --shutdown 2>/dev/null || kill "${pid}"
            local i=0
            while kill -0 "${pid}" 2>/dev/null && [[ $i -lt 10 ]]; do sleep 1; ((i++)); done
            kill -0 "${pid}" 2>/dev/null && kill -9 "${pid}" || true
        else
            echo "  mongod: not running (stale pid file)"
        fi
        rm -f "${pid_file}"
    else
        echo "  mongod: no pid file"
    fi
}

echo "==> Stopping Mason Core (reverse order)..."

# Stop NFs first (reverse dependency order)
for nf in amf smf upf ausf udm udr nrf; do
    stop_nf "${nf}"
done

# Stop mongod last (after UDR has released its connections)
stop_mongod

# ── Tear down TUN interface ───────────────────────────────────────────────────
if ip link show ogstun &>/dev/null; then
    echo "  Removing ogstun TUN device..."
    iptables -t nat -D POSTROUTING -s 10.45.0.0/16 ! -o ogstun -j MASQUERADE 2>/dev/null || true
    ip tuntap del name ogstun mode tun 2>/dev/null || true
fi

echo "==> Mason Core stopped."
