#!/usr/bin/env bash
# Mason Core — Build Script
# Builds open5gs with only the 7 essential 5G SA NFs (mason_core=true).
# Tested on Raspberry Pi OS (Bookworm 64-bit) and Ubuntu 22.04 aarch64.
#
# Usage: ./mason-core/scripts/build.sh [--install]
#   --install   Run 'ninja install' after build (requires sudo)

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
OPEN5GS_DIR="${REPO_ROOT}/open5gs"
BUILD_DIR="${OPEN5GS_DIR}/build-mason"
INSTALL_PREFIX="/usr"

echo "==> Mason Core Build"
echo "    Source:  ${OPEN5GS_DIR}"
echo "    Build:   ${BUILD_DIR}"
echo "    Prefix:  ${INSTALL_PREFIX}"
echo ""

# ── Install dependencies (skip if already present) ────────────────────────────
install_deps() {
    echo "==> Installing build dependencies..."
    sudo apt-get update -qq
    sudo apt-get install -y --no-install-recommends \
        build-essential \
        git \
        cmake \
        meson \
        ninja-build \
        pkg-config \
        flex \
        bison \
        libgnutls28-dev \
        libgcrypt-dev \
        libssl-dev \
        libidn11-dev \
        libmongoc-dev \
        libbson-dev \
        libsctp-dev \
        libyaml-dev \
        libmicrohttpd-dev \
        libcurl4-gnutls-dev \
        libnghttp2-dev \
        libtins-dev \
        libtalloc-dev \
        python3-setuptools \
        python3-wheel
    echo "==> Dependencies installed."
}

# Detect if deps are available; offer to install them
if ! pkg-config --exists libmongoc-1.0 2>/dev/null; then
    read -r -p "Build dependencies not found. Install them now? [Y/n] " ans
    ans="${ans:-Y}"
    if [[ "${ans}" =~ ^[Yy]$ ]]; then
        install_deps
    else
        echo "ERROR: Please install dependencies manually and re-run." >&2
        exit 1
    fi
fi

# ── Fetch subprojects (freeDiameter etc.) if not already present ───────────────
if [ ! -d "${OPEN5GS_DIR}/subprojects/freeDiameter" ]; then
    echo "==> Fetching meson subprojects..."
    (cd "${OPEN5GS_DIR}" && meson subprojects download)
fi

# ── Configure with mason_core=true ────────────────────────────────────────────
echo "==> Configuring (mason_core=true)..."
meson setup "${BUILD_DIR}" "${OPEN5GS_DIR}" \
    --prefix="${INSTALL_PREFIX}" \
    -Dmason_core=true \
    -Dbuildtype=release \
    --wipe 2>/dev/null || \
meson setup "${BUILD_DIR}" "${OPEN5GS_DIR}" \
    --prefix="${INSTALL_PREFIX}" \
    -Dmason_core=true \
    -Dbuildtype=release

# ── Build ──────────────────────────────────────────────────────────────────────
echo "==> Building (this takes ~15–30 min on Raspberry Pi 4)..."
# Use all available cores; on Pi 4 that's 4
JOBS=$(nproc)
ninja -C "${BUILD_DIR}" -j"${JOBS}"

echo ""
echo "==> Build complete."
echo "    Binaries are in: ${BUILD_DIR}/src/"
echo ""
echo "    Built NFs:"
for nf in nrf udr udm ausf upf smf amf; do
    bin="${BUILD_DIR}/src/${nf}/open5gs-${nf}d"
    if [ -f "${bin}" ]; then
        size=$(du -sh "${bin}" | cut -f1)
        echo "      open5gs-${nf}d  (${size})"
    fi
done

# ── Optional install ───────────────────────────────────────────────────────────
if [[ "${1:-}" == "--install" ]]; then
    echo ""
    echo "==> Installing to ${INSTALL_PREFIX}..."
    sudo ninja -C "${BUILD_DIR}" install
    echo "==> Installed."
fi

echo ""
echo "Next step: sudo ./mason-core/scripts/install.sh"
