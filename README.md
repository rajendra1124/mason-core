# Mason Core — Lightweight 5G SA Core for Raspberry Pi

Mason Core is a stripped-down 5G Standalone (SA) core built on top of [Open5GS](https://open5gs.org).
It removes every NF that is not essential for basic 5G SA operation, making it deployable on
low-resource hardware such as a **Raspberry Pi 4** (4 GB RAM recommended).

---

## Architecture

Open5GS has **17 network functions**. Mason Core keeps **7**.

| NF | Address | Role | Kept? |
|----|---------|------|-------|
| NRF | 127.0.0.10:7777 | Service registry | ✅ |
| AMF | 127.0.0.5:7777 | Access & mobility (N1/N2) | ✅ |
| SMF | 127.0.0.4:7777 | Session management (N4/PFCP) | ✅ |
| UPF | 127.0.0.7 | User plane forwarding (N3/GTP-U) | ✅ |
| AUSF | 127.0.0.11:7777 | 5G AKA authentication | ✅ |
| UDM | 127.0.0.12:7777 | Subscriber data management | ✅ |
| UDR | 127.0.0.20:7777 | MongoDB data repository | ✅ |
| SCP | 127.0.0.200:7777 | Service proxy | ❌ removed |
| SEPP | — | Inter-operator security | ❌ removed |
| PCF | 127.0.0.13:7777 | Policy control | ❌ removed |
| NSSF | — | Network slice selection | ❌ removed |
| BSF | 127.0.0.15:7777 | Binding support | ❌ removed |
| MME | — | LTE mobility (4G) | ❌ removed |
| HSS | — | LTE subscriber DB (4G) | ❌ removed |
| SGW-C | — | LTE serving GW control | ❌ removed |
| SGW-U | — | LTE serving GW user plane | ❌ removed |
| PCRF | — | LTE policy control | ❌ removed |

**Removed NFs reduce:**
- Compile time by ~40%
- Binary + library disk footprint by ~40%
- Runtime memory by ~200–400 MB
- Startup time by ~5 seconds

---

## What was changed vs vanilla Open5GS

| File | Change |
|------|--------|
| `open5gs/meson_options.txt` | Added `mason_core` boolean build option |
| `open5gs/src/meson.build` | Gate LTE NFs and optional 5G NFs behind `mason_core=true` |
| `mason-core/configs/*.yaml` | Pi-optimised configs: max_ue=128, no SCP, no metrics, IPv4-only, log=warn |

The open5gs source itself is untouched — no C code changes, no API changes.
Mason Core is purely a build-time + config-time selection.

---

## Raspberry Pi Hardware Requirements

| Item | Minimum | Recommended |
|------|---------|-------------|
| Model | Pi 3B+ | Pi 4 4GB |
| OS | Raspberry Pi OS Bookworm 64-bit | same |
| Storage | 16 GB SD (Class 10) | 32 GB SD or USB SSD |
| RAM | 2 GB | 4 GB |
| Cooling | Passive | Active (fan) |

---

## Build

```bash
# 1. Clone and enter the project
cd /path/to/gmu-private-5g

# 2. Build (installs deps if missing, ~15-30 min on Pi 4)
sudo ./mason-core/scripts/build.sh

# 3. Install binaries, configs, systemd units, hnet keys
sudo ./mason-core/scripts/install.sh
```

The build script calls:
```
meson setup build-mason open5gs/ -Dmason_core=true -Dbuildtype=release
ninja -C open5gs/build-mason
```

---

## Configuration

All config files are installed to `/etc/mason-core/`.

### PLMN / IMSI customisation

Edit `/etc/mason-core/amf.yaml`:
```yaml
guami:
  - plmn_id:
      mcc: 001   # ← your MCC
      mnc: 01    # ← your MNC
    amf_id:
      region: 2
      set: 1
tai:
  - plmn_id:
      mcc: 001
      mnc: 01
    tac: 1       # ← your TAC
plmn_support:
  - plmn_id:
      mcc: 001
      mnc: 01
    s_nssai:
      - sst: 1
```

Mirror the same MCC/MNC in `nrf.yaml` under `nrf.serving`.

### gNB connection

The AMF listens on `0.0.0.0:38412` (SCTP). Point your gNB's AMF address at the Pi's
LAN IP. For srsRAN / OAI gNB, set:
```
amf_addr = <Pi LAN IP>
```

### MongoDB cache (Pi RAM saving)

The install script automatically appends to `/etc/mongod.conf`:
```yaml
storage:
  wiredTiger:
    engineConfig:
      cacheSizeGB: 0.25   # 256 MB — safe for Pi 4 4 GB
```

---

## Running

### With systemd (production)
```bash
sudo systemctl start mason-core.target
sudo systemctl status mason-amf mason-smf mason-upf
```

### Without systemd (development / testing)
```bash
sudo ./mason-core/scripts/start.sh
./mason-core/scripts/status.sh
sudo ./mason-core/scripts/stop.sh
```

### With supervisord (alternative process manager)
```bash
sudo apt install supervisor
sudo cp mason-core/supervisord.conf /etc/supervisor/conf.d/mason-core.conf
sudo supervisorctl reread && sudo supervisorctl update
sudo supervisorctl start mason-core:*
```

---

## Startup order

Mason Core enforces this startup sequence so each NF finds its dependencies ready:

```
NRF → UDR → UDM → AUSF
                        ↘
                    UPF → SMF → AMF
```

---

## NF startup diagram

```
                     ┌──────────────────────────────────────────┐
                     │           Mason Core 5G SA               │
                     │                                          │
  gNB ─(NGAP/SCTP)─► AMF ─(SBI)─► AUSF ─(SBI)─► UDM ─(SBI)─► UDR
        N2           │                                │         │
                     │ (SBI N11)                      │         │ MongoDB
                     ▼                                │         │
                    SMF ◄──────────────────(NRF discovery)      │
                     │                               NRF ◄──────┘
                     │ (PFCP N4)
                     ▼
  gNB ─(GTP-U N3)─► UPF ─(TUN ogstun)─► Internet
```

---

## Subscriber management

Add subscribers via the Open5GS WebUI (also works with Mason Core UDR):

```bash
cd open5gs/webui
npm ci && npm run dev   # opens http://localhost:3000
```

Or use the open5gs-dbctl CLI tool.

---

## Differences from Ella Core

| Feature | Ella Core | Mason Core |
|---------|-----------|-----------|
| Base | OAI 5GC | Open5GS |
| NF count | 6 | 7 |
| PCF | Integrated | Removed |
| Build | Docker only | Native + Docker |
| ARM64 | Yes | Yes |
| Config format | JSON | YAML |
| License | Apache 2.0 | AGPL-3.0 |
