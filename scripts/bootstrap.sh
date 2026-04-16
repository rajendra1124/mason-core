#!/usr/bin/env bash
# Mason Core — One-Command Bootstrap
#
# Installs all dependencies, builds the 7 NF binaries, configures the system,
# and starts Mason Core 5G SA on a Raspberry Pi (Bookworm 64-bit).
#
# Usage (from repo root):
#   sudo ./mason-core/scripts/bootstrap.sh
#
# Optional env overrides (all have safe defaults):
#   MCC=999  MNC=70  TAC=1
#   ADMIN_USER=admin  ADMIN_PASS=mason5g
#   SECRET_KEY=<random>
#
# Re-run safely at any time — completed phases are skipped.
# Progress is logged to /var/log/mason-core/bootstrap.log

set -euo pipefail

# ── Guard: must be root ────────────────────────────────────────────────────────
if [[ "${EUID}" -ne 0 ]]; then
    echo "Run as root:  sudo $0" >&2
    exit 1
fi

# ── Paths ──────────────────────────────────────────────────────────────────────
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MASON_DIR="${SCRIPT_DIR}/.."
REPO_ROOT="$(cd "${MASON_DIR}/.." && pwd)"

STATE_DIR="/var/lib/mason-core/bootstrap"
LOG_FILE="/var/log/mason-core/bootstrap.log"
CONF_DIR="/etc/mason-core"

# ── User-configurable PLMN (override via env) ──────────────────────────────────
MCC="${MCC:-999}"
MNC="${MNC:-70}"
TAC="${TAC:-1}"
ADMIN_USER="${ADMIN_USER:-admin}"
ADMIN_PASS="${ADMIN_PASS:-mason5g}"
SECRET_KEY="${SECRET_KEY:-$(head -c 32 /dev/urandom | base64 | tr -dc 'a-zA-Z0-9' | head -c 32)}"

# ── Colour helpers ─────────────────────────────────────────────────────────────
BOLD='\033[1m'; GREEN='\033[0;32m'; YELLOW='\033[0;33m'
CYAN='\033[0;36m'; RED='\033[0;31m'; RESET='\033[0m'

banner()  { echo -e "\n${BOLD}${CYAN}━━━  $*  ━━━${RESET}"; }
ok()      { echo -e "  ${GREEN}✔${RESET}  $*"; }
info()    { echo -e "  ${YELLOW}→${RESET}  $*"; }
err()     { echo -e "  ${RED}✘${RESET}  $*" >&2; }
phase_done()  { touch "${STATE_DIR}/phase_${1}"; }
phase_skip()  { [[ -f "${STATE_DIR}/phase_${1}" ]]; }

# ── Logging (tee everything to log file) ───────────────────────────────────────
mkdir -p /var/log/mason-core "${STATE_DIR}"
exec > >(tee -a "${LOG_FILE}") 2>&1

echo ""
echo -e "${BOLD}╔══════════════════════════════════════════════════════╗${RESET}"
echo -e "${BOLD}║         Mason Core 5G SA  —  Bootstrap Installer     ║${RESET}"
echo -e "${BOLD}╚══════════════════════════════════════════════════════╝${RESET}"
echo "  Started: $(date)"
echo "  Log:     ${LOG_FILE}"
echo "  PLMN:    MCC=${MCC}  MNC=${MNC}  TAC=${TAC}"
echo ""

# ══════════════════════════════════════════════════════════════════════════════
# PHASE 0 — Detect hardware
# ══════════════════════════════════════════════════════════════════════════════
banner "Phase 0 — Detecting hardware"

PI_MODEL="$(tr -d '\0' < /proc/device-tree/model 2>/dev/null || echo 'unknown')"
ARCH="$(uname -m)"
RAM_KB="$(grep MemTotal /proc/meminfo | awk '{print $2}')"
RAM_MB=$((RAM_KB / 1024))

ok "Board:  ${PI_MODEL}"
ok "Arch:   ${ARCH}"
ok "RAM:    ${RAM_MB} MB"

# Pick MongoDB version based on CPU capability
# Pi 4 = Cortex-A72 (ARMv8.0-A) → MongoDB 4.4 max
# Pi 5 = Cortex-A76 (ARMv8.2-A) → MongoDB 7.x supported
if grep -q "Raspberry Pi 5" /proc/device-tree/model 2>/dev/null; then
    MONGO_VER="7.0"
    MONGO_REPO_SUITE="jammy"
    MONGO_REPO_URL="https://repo.mongodb.org/apt/ubuntu"
    MONGO_GPG_URL="https://www.mongodb.org/static/pgp/server-7.0.asc"
    MONGO_GPG_FILE="/usr/share/keyrings/mongodb-server-7.0.gpg"
    MONGO_LIST="/etc/apt/sources.list.d/mongodb-org-7.0.list"
    MONGO_LIST_ENTRY="deb [ arch=arm64 signed-by=${MONGO_GPG_FILE} ] ${MONGO_REPO_URL} ${MONGO_REPO_SUITE}/mongodb-org/7.0 multiverse"
    ok "MongoDB: 7.0 (Pi 5, ARMv8.2-A)"
else
    MONGO_VER="4.4"
    MONGO_REPO_URL="https://repo.mongodb.org/apt/ubuntu"
    MONGO_GPG_URL="https://www.mongodb.org/static/pgp/server-4.4.asc"
    MONGO_GPG_FILE=""   # uses legacy apt-key
    MONGO_LIST="/etc/apt/sources.list.d/mongodb-org-4.4.list"
    MONGO_LIST_ENTRY="deb [ arch=arm64 ] ${MONGO_REPO_URL} focal/mongodb-org/4.4 multiverse"
    ok "MongoDB: 4.4 (Pi 4 / ARMv8.0-A compatible)"
fi

# ══════════════════════════════════════════════════════════════════════════════
# PHASE 1 — Swap (prevent OOM during C++ link step on low-RAM boards)
# ══════════════════════════════════════════════════════════════════════════════
banner "Phase 1 — Swap file"

if phase_skip 1; then
    ok "Already configured — skipping"
else
    SWAP_FILE="/swapfile-mason"
    if [[ ! -f "${SWAP_FILE}" ]] && [[ ${RAM_MB} -lt 3000 ]]; then
        info "RAM < 3 GB — creating 1 GB swap file (prevents OOM during build)..."
        dd if=/dev/zero of="${SWAP_FILE}" bs=1M count=1024 status=none
        chmod 600 "${SWAP_FILE}"
        mkswap "${SWAP_FILE}" -q
        swapon "${SWAP_FILE}"
        echo "${SWAP_FILE} none swap sw 0 0" >> /etc/fstab
        ok "Swap created and activated: ${SWAP_FILE}"
    else
        ok "Sufficient RAM or swap already present — skipping"
    fi
    phase_done 1
fi

# ══════════════════════════════════════════════════════════════════════════════
# PHASE 2 — System update & apt build dependencies
# ══════════════════════════════════════════════════════════════════════════════
banner "Phase 2 — System update & build dependencies"

if phase_skip 2; then
    ok "Already installed — skipping"
else
    info "Updating package lists..."
    apt-get update -qq

    info "Installing build tools and C libraries..."
    apt-get install -y --no-install-recommends \
        git curl wget gnupg2 ca-certificates \
        build-essential cmake meson ninja-build pkg-config \
        flex bison python3-setuptools python3-wheel \
        libgnutls28-dev libgcrypt-dev libssl-dev libidn11-dev \
        libmongoc-dev libbson-dev libsctp-dev libyaml-dev \
        libmicrohttpd-dev libcurl4-gnutls-dev libnghttp2-dev \
        libtins-dev libtalloc-dev \
        iptables-persistent netfilter-persistent

    ok "All build dependencies installed"
    phase_done 2
fi

# ══════════════════════════════════════════════════════════════════════════════
# PHASE 3 — MongoDB
# ══════════════════════════════════════════════════════════════════════════════
banner "Phase 3 — MongoDB ${MONGO_VER}"

if phase_skip 3; then
    ok "Already installed — skipping"
else
    if ! command -v mongod &>/dev/null; then
        info "Adding MongoDB ${MONGO_VER} repository..."
        if [[ "${MONGO_VER}" == "7.0" ]]; then
            curl -fsSL "${MONGO_GPG_URL}" \
                | gpg --dearmor -o "${MONGO_GPG_FILE}" 2>/dev/null
        else
            wget -qO - "${MONGO_GPG_URL}" | apt-key add - 2>/dev/null
        fi
        echo "${MONGO_LIST_ENTRY}" > "${MONGO_LIST}"
        apt-get update -qq
        info "Installing mongodb-org..."
        apt-get install -y mongodb-org
        ok "MongoDB ${MONGO_VER} installed"
    else
        ok "mongod already present: $(mongod --version 2>&1 | head -1)"
    fi

    # Ensure system mongod.service is disabled — mason-mongod replaces it
    systemctl disable --now mongod.service 2>/dev/null || true
    ok "System mongod.service disabled (mason-mongod will manage the instance)"
    phase_done 3
fi

# ══════════════════════════════════════════════════════════════════════════════
# PHASE 4 — Node.js 20 LTS
# ══════════════════════════════════════════════════════════════════════════════
banner "Phase 4 — Node.js 20 LTS"

if phase_skip 4; then
    ok "Already installed — skipping"
else
    if ! command -v node &>/dev/null || [[ "$(node -e 'process.stdout.write(process.version.split(".")[0].slice(1))')" -lt 20 ]]; then
        info "Installing Node.js 20..."
        curl -fsSL https://deb.nodesource.com/setup_20.x | bash - >/dev/null 2>&1
        apt-get install -y nodejs
        ok "Node.js $(node --version) installed"
    else
        ok "Node.js $(node --version) already present"
    fi
    phase_done 4
fi

# ══════════════════════════════════════════════════════════════════════════════
# PHASE 5 — Prometheus + Node Exporter
# ══════════════════════════════════════════════════════════════════════════════
banner "Phase 5 — Prometheus & Node Exporter"

if phase_skip 5; then
    ok "Already installed — skipping"
else
    PROM_VER="2.51.2"
    NE_VER="1.8.0"

    if ! command -v prometheus &>/dev/null; then
        info "Downloading Prometheus ${PROM_VER} (arm64)..."
        TMP=$(mktemp -d)
        wget -q -O "${TMP}/prom.tar.gz" \
            "https://github.com/prometheus/prometheus/releases/download/v${PROM_VER}/prometheus-${PROM_VER}.linux-arm64.tar.gz"
        tar xzf "${TMP}/prom.tar.gz" -C "${TMP}"
        install -m 755 "${TMP}/prometheus-${PROM_VER}.linux-arm64/prometheus"  /usr/local/bin/
        install -m 755 "${TMP}/prometheus-${PROM_VER}.linux-arm64/promtool"    /usr/local/bin/
        mkdir -p /usr/share/prometheus
        cp -r "${TMP}/prometheus-${PROM_VER}.linux-arm64/consoles"             /usr/share/prometheus/
        cp -r "${TMP}/prometheus-${PROM_VER}.linux-arm64/console_libraries"    /usr/share/prometheus/
        rm -rf "${TMP}"
        useradd --no-create-home --shell /bin/false prometheus 2>/dev/null || true
        mkdir -p /var/lib/mason-core/prometheus
        chown prometheus:prometheus /var/lib/mason-core/prometheus
        ok "Prometheus ${PROM_VER} installed"
    else
        ok "Prometheus already present: $(prometheus --version 2>&1 | head -1)"
    fi

    if ! command -v node_exporter &>/dev/null; then
        info "Downloading Node Exporter ${NE_VER} (arm64)..."
        TMP=$(mktemp -d)
        wget -q -O "${TMP}/ne.tar.gz" \
            "https://github.com/prometheus/node_exporter/releases/download/v${NE_VER}/node_exporter-${NE_VER}.linux-arm64.tar.gz"
        tar xzf "${TMP}/ne.tar.gz" -C "${TMP}"
        install -m 755 "${TMP}/node_exporter-${NE_VER}.linux-arm64/node_exporter" /usr/local/bin/
        rm -rf "${TMP}"

        # Systemd unit for node exporter
        cat > /etc/systemd/system/node-exporter.service << 'EOF'
[Unit]
Description=Prometheus Node Exporter
After=network.target

[Service]
Type=simple
User=nobody
ExecStart=/usr/local/bin/node_exporter
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
        systemctl daemon-reload
        systemctl enable --now node-exporter.service
        ok "Node Exporter ${NE_VER} installed and started"
    else
        ok "Node Exporter already present"
    fi
    phase_done 5
fi

# ══════════════════════════════════════════════════════════════════════════════
# PHASE 6 — Grafana
# ══════════════════════════════════════════════════════════════════════════════
banner "Phase 6 — Grafana OSS"

if phase_skip 6; then
    ok "Already installed — skipping"
else
    if ! command -v grafana-server &>/dev/null; then
        info "Adding Grafana APT repository..."
        curl -fsSL https://apt.grafana.com/gpg.key \
            | gpg --dearmor -o /usr/share/keyrings/grafana.gpg 2>/dev/null
        echo "deb [signed-by=/usr/share/keyrings/grafana.gpg] https://apt.grafana.com stable main" \
            > /etc/apt/sources.list.d/grafana.list
        apt-get update -qq
        info "Installing Grafana..."
        apt-get install -y grafana
        mkdir -p /var/lib/mason-core/grafana
        chown grafana:grafana /var/lib/mason-core/grafana
        ok "Grafana $(grafana-server -v 2>&1 | head -1) installed"
    else
        ok "Grafana already present: $(grafana-server -v 2>&1 | head -1)"
    fi
    phase_done 6
fi

# ══════════════════════════════════════════════════════════════════════════════
# PHASE 7 — Kernel modules
# ══════════════════════════════════════════════════════════════════════════════
banner "Phase 7 — Kernel modules (tun, sctp)"

if phase_skip 7; then
    ok "Already configured — skipping"
else
    for mod in tun sctp; do
        modprobe "${mod}"
        grep -qx "${mod}" /etc/modules 2>/dev/null || echo "${mod}" >> /etc/modules
        ok "${mod} loaded and persisted"
    done
    phase_done 7
fi

# ══════════════════════════════════════════════════════════════════════════════
# PHASE 8 — Build Mason Core NF binaries
# ══════════════════════════════════════════════════════════════════════════════
banner "Phase 8 — Build Mason Core (this takes ~20–30 min on Pi 4)"

BUILD_DIR="${REPO_ROOT}/open5gs/build-mason"

if phase_skip 8; then
    ok "Already built — skipping"
else
    # Fetch meson subprojects if missing
    if [[ ! -d "${REPO_ROOT}/open5gs/subprojects/freeDiameter" ]]; then
        info "Fetching Meson subprojects (freeDiameter, etc.)..."
        (cd "${REPO_ROOT}/open5gs" && meson subprojects download)
    fi

    info "Configuring build (mason_core=true, release)..."
    meson setup "${BUILD_DIR}" "${REPO_ROOT}/open5gs" \
        --prefix=/usr \
        -Dmason_core=true \
        -Dbuildtype=release \
        --wipe 2>/dev/null \
    || meson setup "${BUILD_DIR}" "${REPO_ROOT}/open5gs" \
        --prefix=/usr \
        -Dmason_core=true \
        -Dbuildtype=release

    JOBS=$(nproc)
    info "Compiling with -j${JOBS} (started at $(date '+%H:%M'))..."
    ninja -C "${BUILD_DIR}" -j"${JOBS}"
    ok "Build complete at $(date '+%H:%M')"
    phase_done 8
fi

# ══════════════════════════════════════════════════════════════════════════════
# PHASE 9 — Install binaries, configs, keys, systemd units
# ══════════════════════════════════════════════════════════════════════════════
banner "Phase 9 — Install NF binaries & configs"

if phase_skip 9; then
    ok "Already installed — skipping"
else
    bash "${MASON_DIR}/scripts/install.sh"
    phase_done 9
fi

# ══════════════════════════════════════════════════════════════════════════════
# PHASE 10 — Configure PLMN (amf.yaml + nrf.yaml)
# ══════════════════════════════════════════════════════════════════════════════
banner "Phase 10 — Configuring PLMN (MCC=${MCC} MNC=${MNC} TAC=${TAC})"

if phase_skip 10; then
    ok "Already configured — skipping"
else
    AMF_YAML="${CONF_DIR}/amf.yaml"
    NRF_YAML="${CONF_DIR}/nrf.yaml"

    # Patch MCC/MNC/TAC in amf.yaml using sed (safe: only changes numeric values)
    sed -i "s/mcc: [0-9]*/mcc: ${MCC}/g"  "${AMF_YAML}"
    sed -i "s/mnc: [0-9]*/mnc: ${MNC}/g"  "${AMF_YAML}"
    sed -i "s/tac: [0-9]*/tac: ${TAC}/g"  "${AMF_YAML}"

    # Patch NRF
    sed -i "s/mcc: [0-9]*/mcc: ${MCC}/g"  "${NRF_YAML}"
    sed -i "s/mnc: [0-9]*/mnc: ${MNC}/g"  "${NRF_YAML}"

    ok "PLMN written to ${AMF_YAML} and ${NRF_YAML}"
    phase_done 10
fi

# ══════════════════════════════════════════════════════════════════════════════
# PHASE 11 — Monitoring configs (Prometheus + Grafana)
# ══════════════════════════════════════════════════════════════════════════════
banner "Phase 11 — Monitoring configuration"

if phase_skip 11; then
    ok "Already configured — skipping"
else
    # Prometheus
    install -m 644 -o prometheus -g prometheus \
        "${MASON_DIR}/monitoring/prometheus.yml" "${CONF_DIR}/prometheus.yml"
    install -m 644 -o prometheus -g prometheus \
        "${MASON_DIR}/monitoring/alert-rules.yml" "${CONF_DIR}/alert-rules.yml"
    ok "Prometheus config installed"

    # Grafana provisioning
    mkdir -p "${CONF_DIR}/grafana/provisioning/datasources"
    mkdir -p "${CONF_DIR}/grafana/provisioning/dashboards"
    mkdir -p "${CONF_DIR}/grafana/provisioning/alerting"
    mkdir -p "${CONF_DIR}/grafana/dashboards"

    cp "${MASON_DIR}/monitoring/grafana/provisioning/datasources/prometheus.yml" \
        "${CONF_DIR}/grafana/provisioning/datasources/"
    cp "${MASON_DIR}/monitoring/grafana/provisioning/dashboards/mason-core.yml" \
        "${CONF_DIR}/grafana/provisioning/dashboards/"
    cp "${MASON_DIR}/monitoring/grafana/provisioning/alerting/mason-alerts.yml" \
        "${CONF_DIR}/grafana/provisioning/alerting/"
    cp "${MASON_DIR}/monitoring/grafana/dashboards/mason-core-overview.json" \
        "${CONF_DIR}/grafana/dashboards/"
    chown -R grafana:grafana "${CONF_DIR}/grafana/"
    ok "Grafana provisioning config installed"
    phase_done 11
fi

# ══════════════════════════════════════════════════════════════════════════════
# PHASE 12 — Web NF (Node.js dependencies)
# ══════════════════════════════════════════════════════════════════════════════
banner "Phase 12 — Web NF (subscriber portal)"

if phase_skip 12; then
    ok "Already configured — skipping"
else
    WEBUI_DEST="/opt/mason-core/webui"
    mkdir -p "${WEBUI_DEST}"
    cp -r "${MASON_DIR}/webui/"* "${WEBUI_DEST}/"

    info "Installing Node.js dependencies (npm ci)..."
    (cd "${WEBUI_DEST}" && npm ci --omit=dev --silent)
    ok "Web NF dependencies installed"

    # Write environment file only if not already customised
    ENV_FILE="${CONF_DIR}/webui.env"
    if [[ ! -f "${ENV_FILE}" ]]; then
        cat > "${ENV_FILE}" << EOF
ADMIN_USER=${ADMIN_USER}
ADMIN_PASS=${ADMIN_PASS}
SECRET_KEY=${SECRET_KEY}
DB_URI=mongodb://localhost/open5gs
PORT=3000
EOF
        chmod 600 "${ENV_FILE}"
        ok "webui.env written"
    else
        ok "webui.env already exists — preserving"
    fi
    phase_done 12
fi

# ══════════════════════════════════════════════════════════════════════════════
# PHASE 13 — IP forwarding & NAT
# ══════════════════════════════════════════════════════════════════════════════
banner "Phase 13 — IP forwarding & NAT"

if phase_skip 13; then
    ok "Already configured — skipping"
else
    if ! grep -q "net.ipv4.ip_forward=1" /etc/sysctl.conf 2>/dev/null; then
        echo "net.ipv4.ip_forward=1" >> /etc/sysctl.conf
        sysctl -p /etc/sysctl.conf -q
        ok "IPv4 forwarding enabled"
    else
        ok "IPv4 forwarding already enabled"
    fi

    # NAT rule for UE subnet (10.45.0.0/26 matches smf.yaml)
    if ! iptables -t nat -C POSTROUTING -s 10.45.0.0/26 ! -o ogstun -j MASQUERADE 2>/dev/null; then
        iptables -t nat -A POSTROUTING -s 10.45.0.0/26 ! -o ogstun -j MASQUERADE
        ok "NAT masquerade rule added (10.45.0.0/26)"
    else
        ok "NAT masquerade rule already present"
    fi

    netfilter-persistent save -q 2>/dev/null || true
    phase_done 13
fi

# ══════════════════════════════════════════════════════════════════════════════
# PHASE 14 — Start all services
# ══════════════════════════════════════════════════════════════════════════════
banner "Phase 14 — Starting Mason Core"

systemctl daemon-reload
systemctl start mason-core.target

info "Waiting 15 s for NFs to complete NRF registration..."
sleep 15

# ── Health check ───────────────────────────────────────────────────────────────
banner "Health check"

ALL_OK=true
for unit in mason-mongod mason-nrf mason-udr mason-udm mason-ausf \
            mason-upf mason-smf mason-amf mason-webui \
            mason-prometheus mason-grafana; do
    state=$(systemctl is-active "${unit}.service" 2>/dev/null || echo "failed")
    if [[ "${state}" == "active" ]]; then
        ok "${unit}"
    else
        err "${unit}  (${state})"
        ALL_OK=false
    fi
done

echo ""
if ip link show ogstun &>/dev/null; then
    TUN_ADDR=$(ip addr show ogstun | grep "inet " | awk '{print $2}' || echo "?")
    ok "ogstun UP  (${TUN_ADDR})"
else
    err "ogstun NOT found — UPF may not have started"
    ALL_OK=false
fi

# ── Get Pi IP for summary ──────────────────────────────────────────────────────
PI_IP=$(ip route get 1.1.1.1 2>/dev/null | awk 'NR==1{print $7}' || echo "<pi-ip>")

# ══════════════════════════════════════════════════════════════════════════════
# DONE — Print summary
# ══════════════════════════════════════════════════════════════════════════════
echo ""
if ${ALL_OK}; then
    echo -e "${BOLD}${GREEN}╔══════════════════════════════════════════════════════╗${RESET}"
    echo -e "${BOLD}${GREEN}║          Mason Core is UP and running!               ║${RESET}"
    echo -e "${BOLD}${GREEN}╚══════════════════════════════════════════════════════╝${RESET}"
else
    echo -e "${BOLD}${YELLOW}╔══════════════════════════════════════════════════════╗${RESET}"
    echo -e "${BOLD}${YELLOW}║   Mason Core started with warnings — check above     ║${RESET}"
    echo -e "${BOLD}${YELLOW}╚══════════════════════════════════════════════════════╝${RESET}"
fi

echo ""
echo -e "  ${BOLD}Access Points${RESET}"
echo "  ─────────────────────────────────────────────────────"
echo "  Web NF (subscriber portal)   http://${PI_IP}:3000"
echo "  Grafana dashboard            http://${PI_IP}:3001"
echo "  Prometheus                   http://${PI_IP}:9090"
echo ""
echo -e "  ${BOLD}Web NF Login${RESET}"
echo "  Username:  ${ADMIN_USER}"
echo "  Password:  ${ADMIN_PASS}"
echo ""
echo -e "  ${BOLD}gNB Configuration${RESET}"
echo "  AMF address:  ${PI_IP}:38412 (SCTP)"
echo "  PLMN:         MCC=${MCC}  MNC=${MNC}  TAC=${TAC}"
echo "  Slice:        SST=1 (eMBB)    DNN=internet"
echo ""
echo -e "  ${BOLD}Operations${RESET}"
echo "  Status:   sudo ./mason-core/scripts/status.sh"
echo "  Stop:     sudo systemctl stop  mason-core.target"
echo "  Start:    sudo systemctl start mason-core.target"
echo "  Logs:     journalctl -u mason-amf -f"
echo "  Bootstrap log: ${LOG_FILE}"
echo ""
echo "  Completed: $(date)"
echo ""

# ── Remind user to change the default password ────────────────────────────────
if [[ "${ADMIN_PASS}" == "mason5g" ]]; then
    echo -e "  ${YELLOW}NOTE: Change the default Web NF password before connecting to a network.${RESET}"
    echo "        Edit ${CONF_DIR}/webui.env then: sudo systemctl restart mason-webui"
    echo ""
fi
