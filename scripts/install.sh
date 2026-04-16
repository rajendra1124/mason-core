#!/usr/bin/env bash
# Mason Core — Install Script
# Installs NF binaries, configs, hnet keys, systemd units, and log dirs.
# Sets up the dedicated mason-mongod (NOT the system mongod.service).
# Must run as root (or with sudo).
#
# Usage: sudo ./mason-core/scripts/install.sh

set -euo pipefail

if [[ "${EUID}" -ne 0 ]]; then
    echo "ERROR: Please run as root: sudo $0" >&2
    exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MASON_DIR="${SCRIPT_DIR}/.."
REPO_ROOT="$(cd "${MASON_DIR}/.." && pwd)"
BUILD_DIR="${REPO_ROOT}/open5gs/build-mason"

CONF_DIR="/etc/mason-core"
HNET_DIR="${CONF_DIR}/hnet"
LOG_DIR="/var/log/mason-core"
DATA_DIR="/var/lib/mason-core"
SYSTEMD_DIR="/etc/systemd/system"

echo "==> Mason Core Install (max UEs: 32)"

# ── Binaries ──────────────────────────────────────────────────────────────────
echo "--> Installing NF binaries to /usr/bin/..."
for nf in nrf udr udm ausf upf smf amf; do
    bin="${BUILD_DIR}/src/${nf}/open5gs-${nf}d"
    if [ ! -f "${bin}" ]; then
        echo "ERROR: Binary not found: ${bin}" >&2
        echo "       Run ./mason-core/scripts/build.sh first." >&2
        exit 1
    fi
    install -m 755 "${bin}" /usr/bin/
    echo "    open5gs-${nf}d"
done

# ── Config directories and files ──────────────────────────────────────────────
echo "--> Installing configs to ${CONF_DIR}/..."
install -d -m 755 "${CONF_DIR}"
install -d -m 755 "${CONF_DIR}/mongod"

for nf in nrf amf smf upf ausf udm udr; do
    src="${MASON_DIR}/configs/${nf}.yaml"
    dst="${CONF_DIR}/${nf}.yaml"
    if [ -f "${dst}" ]; then
        echo "    Skipping ${nf}.yaml (already exists)"
    else
        install -m 644 "${src}" "${dst}"
        echo "    ${nf}.yaml"
    fi
done

# Install dedicated mongod config
if [ -f "${CONF_DIR}/mongod/mongod.conf" ]; then
    echo "    Skipping mongod/mongod.conf (already exists)"
else
    install -m 644 "${MASON_DIR}/mongod/mongod.conf" "${CONF_DIR}/mongod/mongod.conf"
    echo "    mongod/mongod.conf"
fi

# ── MongoDB data directory ─────────────────────────────────────────────────────
echo "--> Creating MongoDB data directory ${DATA_DIR}/mongodb..."
install -d -m 755 "${DATA_DIR}"
install -d -m 750 "${DATA_DIR}/mongodb"
# mongodb user must own it
if id mongodb &>/dev/null; then
    chown mongodb:mongodb "${DATA_DIR}/mongodb"
    echo "    Ownership set to mongodb:mongodb"
else
    echo "    WARNING: 'mongodb' user not found — install mongodb-org first."
fi

# ── HomeNet keys (SUCI concealment) ───────────────────────────────────────────
echo "--> Setting up HomeNet keys in ${HNET_DIR}/..."
install -d -m 750 "${HNET_DIR}"

if [ ! -f "${HNET_DIR}/curve25519-1.key" ]; then
    echo "    Generating curve25519-1.key (ECIES profile A)..."
    openssl genpkey -algorithm X25519 -out "${HNET_DIR}/curve25519-1.key"
    chmod 640 "${HNET_DIR}/curve25519-1.key"
else
    echo "    curve25519-1.key already exists — skipping."
fi

if [ ! -f "${HNET_DIR}/secp256r1-2.key" ]; then
    echo "    Generating secp256r1-2.key (ECIES profile B)..."
    openssl ecparam -name prime256v1 -genkey -conv_form compressed \
        -out "${HNET_DIR}/secp256r1-2.key"
    chmod 640 "${HNET_DIR}/secp256r1-2.key"
else
    echo "    secp256r1-2.key already exists — skipping."
fi

# ── Log directory ──────────────────────────────────────────────────────────────
echo "--> Creating log directory ${LOG_DIR}/..."
install -d -m 755 "${LOG_DIR}"

# ── Systemd units ──────────────────────────────────────────────────────────────
echo "--> Installing systemd units..."
for f in "${MASON_DIR}/systemd/"*.{service,target}; do
    [ -f "${f}" ] || continue
    name="$(basename "${f}")"
    install -m 644 "${f}" "${SYSTEMD_DIR}/${name}"
    echo "    ${name}"
done

systemctl daemon-reload
systemctl enable mason-core.target
for unit in mason-mongod mason-nrf mason-udr mason-udm mason-ausf \
            mason-upf mason-smf mason-amf mason-webui \
            mason-prometheus mason-grafana; do
    systemctl enable "${unit}.service"
done

# ── Disable system mongod to avoid port conflict ──────────────────────────────
if systemctl is-enabled mongod.service &>/dev/null; then
    echo "--> Disabling system mongod.service (mason-mongod replaces it)..."
    systemctl disable --now mongod.service || true
fi

# ── IP forwarding ──────────────────────────────────────────────────────────────
if ! grep -q "net.ipv4.ip_forward=1" /etc/sysctl.conf 2>/dev/null; then
    echo "--> Enabling IPv4 forwarding..."
    echo "net.ipv4.ip_forward=1" >> /etc/sysctl.conf
    sysctl -p /etc/sysctl.conf
fi

echo ""
echo "==> Mason Core installed."
echo ""
echo "  MongoDB:  dedicated mason-mongod.service (NOT system mongod)"
echo "  Data dir: ${DATA_DIR}/mongodb"
echo "  Config:   ${CONF_DIR}/mongod/mongod.conf"
echo "  Max UEs:  32"
echo ""
echo "Start:   sudo systemctl start mason-core.target"
echo "Status:  sudo ./mason-core/scripts/status.sh"
echo ""
echo "NOTE: Edit /etc/mason-core/amf.yaml to set your PLMN (mcc/mnc/tac)"
echo "      before starting."
