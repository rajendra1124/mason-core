# Mason Core — Complete Raspberry Pi Installation Guide

This guide takes you from a fresh Raspberry Pi OS image to a fully running Mason Core 5G SA
with subscriber management portal and live Grafana monitoring.

---

## Hardware & OS Requirements

| Item | Minimum | Recommended |
|------|---------|-------------|
| Board | Raspberry Pi 4 (2 GB) | Raspberry Pi 4 (4 GB) or Pi 5 |
| OS | Raspberry Pi OS Bookworm 64-bit | same |
| Storage | 16 GB SD Card (Class 10) | 32 GB SD or USB SSD |
| Network | Ethernet | Ethernet (WiFi for backhaul only) |

**Download OS:** https://www.raspberrypi.com/software/ — choose "Raspberry Pi OS (64-bit)"

---

## STEP 1 — Flash and boot the Raspberry Pi

Using Raspberry Pi Imager:

1. Select **Raspberry Pi OS (64-bit) Bookworm**
2. Under the gear icon, set:
   - Hostname: `mason-pi`
   - Enable SSH with password authentication
   - Username: `pi`, Password: *(your choice)*
3. Flash to SD card, insert, and boot

SSH into the Pi:
```bash
ssh pi@mason-pi.local
```

---

## STEP 2 — System update and base packages

```bash
sudo apt-get update && sudo apt-get upgrade -y

sudo apt-get install -y \
    git curl wget gnupg2 ca-certificates \
    build-essential cmake meson ninja-build pkg-config \
    flex bison python3-setuptools python3-wheel \
    libgnutls28-dev libgcrypt-dev libssl-dev libidn11-dev \
    libmongoc-dev libbson-dev libsctp-dev libyaml-dev \
    libmicrohttpd-dev libcurl4-gnutls-dev libnghttp2-dev \
    libtins-dev libtalloc-dev iptables-persistent
```

---

## STEP 3 — Install MongoDB

Mason Core runs a **dedicated** `mason-mongod` instance with a Pi-tuned config
(`wiredTigerCacheSizeGB: 0.1`). You only need the `mongodb-org` package for the
`mongod` binary — **do not enable the system `mongod.service`**.

### Pi 4 (ARMv8.0 — MongoDB 4.4 max)

```bash
# Import the MongoDB 4.4 GPG key
wget -qO - https://www.mongodb.org/static/pgp/server-4.4.asc | sudo apt-key add -

# Add the repository
echo "deb [ arch=arm64 ] https://repo.mongodb.org/apt/ubuntu focal/mongodb-org/4.4 multiverse" \
  | sudo tee /etc/apt/sources.list.d/mongodb-org-4.4.list

sudo apt-get update
sudo apt-get install -y mongodb-org

# Do NOT enable the system mongod — mason-mongod manages its own instance
sudo systemctl disable --now mongod || true
```

### Pi 5 (ARMv8.2 — MongoDB 7.x works)

```bash
curl -fsSL https://www.mongodb.org/static/pgp/server-7.0.asc \
  | sudo gpg -o /usr/share/keyrings/mongodb-server-7.0.gpg --dearmor

echo "deb [ arch=arm64 signed-by=/usr/share/keyrings/mongodb-server-7.0.gpg ] \
  https://repo.mongodb.org/apt/ubuntu jammy/mongodb-org/7.0 multiverse" \
  | sudo tee /etc/apt/sources.list.d/mongodb-org-7.0.list

sudo apt-get update
sudo apt-get install -y mongodb-org

# Do NOT enable the system mongod — mason-mongod manages its own instance
sudo systemctl disable --now mongod || true
```

> **No manual tuning needed.** `mason-core/mongod/mongod.conf` already sets
> `cacheSizeGB: 0.1`, `snappy` compression, and `bindIp: 127.0.0.1`.
> The `install.sh` script copies this config to `/etc/mason-core/mongod/` and
> creates the data directory `/var/lib/mason-core/mongodb`.

---

## STEP 4 — Install Node.js 20

```bash
curl -fsSL https://deb.nodesource.com/setup_20.x | sudo -E bash -
sudo apt-get install -y nodejs
node --version   # should print v20.x.x
```

---

## STEP 5 — Install Prometheus

```bash
# Download the arm64 build (check https://github.com/prometheus/prometheus/releases for latest)
PROM_VER="2.51.2"
wget https://github.com/prometheus/prometheus/releases/download/v${PROM_VER}/prometheus-${PROM_VER}.linux-arm64.tar.gz
tar xzf prometheus-${PROM_VER}.linux-arm64.tar.gz

sudo cp prometheus-${PROM_VER}.linux-arm64/prometheus     /usr/local/bin/
sudo cp prometheus-${PROM_VER}.linux-arm64/promtool       /usr/local/bin/
sudo cp -r prometheus-${PROM_VER}.linux-arm64/consoles    /usr/share/prometheus/
sudo cp -r prometheus-${PROM_VER}.linux-arm64/console_libraries /usr/share/prometheus/

# Create prometheus system user
sudo useradd --no-create-home --shell /bin/false prometheus

# Data directory
sudo mkdir -p /var/lib/mason-core/prometheus
sudo chown prometheus:prometheus /var/lib/mason-core/prometheus

rm -rf prometheus-${PROM_VER}.linux-arm64*
prometheus --version
```

---

## STEP 6 — Install Grafana

```bash
# Add Grafana OSS repository
curl -fsSL https://apt.grafana.com/gpg.key \
  | sudo gpg --dearmor -o /usr/share/keyrings/grafana.gpg

echo "deb [signed-by=/usr/share/keyrings/grafana.gpg] https://apt.grafana.com stable main" \
  | sudo tee /etc/apt/sources.list.d/grafana.list

sudo apt-get update
sudo apt-get install -y grafana

# Create data directory
sudo mkdir -p /var/lib/mason-core/grafana
sudo chown grafana:grafana /var/lib/mason-core/grafana
```

---

## STEP 7 — Install Node Exporter (Pi system metrics for Grafana)

```bash
NODE_EXP_VER="1.8.0"
wget https://github.com/prometheus/node_exporter/releases/download/v${NODE_EXP_VER}/node_exporter-${NODE_EXP_VER}.linux-arm64.tar.gz
tar xzf node_exporter-${NODE_EXP_VER}.linux-arm64.tar.gz
sudo cp node_exporter-${NODE_EXP_VER}.linux-arm64/node_exporter /usr/local/bin/
rm -rf node_exporter-${NODE_EXP_VER}.linux-arm64*

# Systemd unit
sudo tee /etc/systemd/system/node-exporter.service << 'EOF'
[Unit]
Description=Node Exporter
After=network.target

[Service]
Type=simple
User=nobody
ExecStart=/usr/local/bin/node_exporter
Restart=on-failure

[Install]
WantedBy=multi-user.target
EOF

sudo systemctl daemon-reload
sudo systemctl enable --now node-exporter
```

---

## STEP 8 — Get the Mason Core source

```bash
# On the Pi (or transfer from your development machine)
cd ~
git clone https://github.com/YOUR-ORG/gmu-private-5g.git
cd gmu-private-5g

# Fetch open5gs subprojects (freeDiameter etc.)
cd open5gs
meson subprojects download
cd ..
```

---

## STEP 9 — Build Mason Core (5G NFs only)

This step compiles the 7 NF binaries. It takes ~20–30 minutes on a Pi 4.

```bash
cd ~/gmu-private-5g

meson setup open5gs/build-mason open5gs/ \
    --prefix=/usr \
    -Dmason_core=true \
    -Dbuildtype=release

ninja -C open5gs/build-mason -j4
```

If the build succeeds you will see 7 binaries:
```
open5gs/build-mason/src/nrf/open5gs-nrfd
open5gs/build-mason/src/amf/open5gs-amfd
open5gs/build-mason/src/smf/open5gs-smfd
open5gs/build-mason/src/upf/open5gs-upfd
open5gs/build-mason/src/ausf/open5gs-ausfd
open5gs/build-mason/src/udm/open5gs-udmd
open5gs/build-mason/src/udr/open5gs-udrd
```

---

## STEP 10 — Install NF binaries and configs

```bash
cd ~/gmu-private-5g

# Install binaries
sudo ninja -C open5gs/build-mason install

# Create config and log directories
sudo mkdir -p /etc/mason-core/hnet /etc/mason-core/mongod /var/log/mason-core

# Copy the optimized NF configs
sudo cp mason-core/configs/*.yaml /etc/mason-core/

# Copy the dedicated mongod config (Pi-tuned: 100 MB WiredTiger cache)
sudo cp mason-core/mongod/mongod.conf /etc/mason-core/mongod/mongod.conf

# Create the MongoDB data directory and hand it to the mongodb user
sudo mkdir -p /var/lib/mason-core/mongodb
sudo chown mongodb:mongodb /var/lib/mason-core/mongodb

# Generate HomeNet keys (SUCI concealment for AUSF/UDM)
sudo openssl genpkey -algorithm X25519 \
  -out /etc/mason-core/hnet/curve25519-1.key
sudo openssl ecparam -name prime256v1 -genkey -conv_form compressed \
  -out /etc/mason-core/hnet/secp256r1-2.key
sudo chmod 640 /etc/mason-core/hnet/*.key
```

---

## STEP 11 — Configure your PLMN

Edit the AMF config to match your SIM card / gNB PLMN settings:

```bash
sudo nano /etc/mason-core/amf.yaml
```

Change these values:
```yaml
guami:
  - plmn_id:
      mcc: 999    # ← your Mobile Country Code
      mnc: 70     # ← your Mobile Network Code
    amf_id:
      region: 2
      set: 1
tai:
  - plmn_id:
      mcc: 999
      mnc: 70
    tac: 1        # ← your Tracking Area Code
plmn_support:
  - plmn_id:
      mcc: 999
      mnc: 70
    s_nssai:
      - sst: 1    # eMBB slice
network_name:
  full: MasonCore
  short: Mason
```

Also update `/etc/mason-core/nrf.yaml` `nrf.serving.plmn_id` to the same MCC/MNC.

---

## STEP 12 — Install Prometheus config

```bash
sudo cp mason-core/monitoring/prometheus.yml /etc/mason-core/prometheus.yml
sudo chown prometheus:prometheus /etc/mason-core/prometheus.yml
```

---

## STEP 13 — Install Grafana config and dashboard

```bash
sudo mkdir -p /etc/mason-core/grafana/provisioning/{datasources,dashboards}
sudo mkdir -p /etc/mason-core/grafana/dashboards

sudo cp mason-core/monitoring/grafana/provisioning/datasources/prometheus.yml \
  /etc/mason-core/grafana/provisioning/datasources/

sudo cp mason-core/monitoring/grafana/provisioning/dashboards/mason-core.yml \
  /etc/mason-core/grafana/provisioning/dashboards/

sudo cp mason-core/monitoring/grafana/dashboards/mason-core-overview.json \
  /etc/mason-core/grafana/dashboards/

sudo chown -R grafana:grafana /etc/mason-core/grafana/
```

---

## STEP 14 — Install the Mason Web NF

```bash
sudo mkdir -p /opt/mason-core/webui
sudo cp -r mason-core/webui/* /opt/mason-core/webui/

cd /opt/mason-core/webui
sudo npm ci --omit=dev

# Create environment file (change the admin password!)
sudo tee /etc/mason-core/webui.env << 'EOF'
ADMIN_USER=admin
ADMIN_PASS=mason5g
SECRET_KEY=change-this-to-a-random-string
DB_URI=mongodb://localhost/open5gs
PORT=3000
EOF
sudo chmod 600 /etc/mason-core/webui.env
```

---

## STEP 15 — Install systemd units

```bash
cd ~/gmu-private-5g

sudo cp mason-core/systemd/*.service /etc/systemd/system/
sudo cp mason-core/systemd/*.target  /etc/systemd/system/

sudo systemctl daemon-reload

# Enable all services (mason-mongod must come before mason-udr)
for unit in mason-mongod mason-nrf mason-udr mason-udm mason-ausf mason-upf mason-smf mason-amf \
            mason-webui mason-prometheus mason-grafana; do
  sudo systemctl enable ${unit}.service
done
sudo systemctl enable mason-core.target
```

---

## STEP 16 — Enable IP forwarding (UE internet access)

```bash
# Persist across reboots
echo "net.ipv4.ip_forward=1" | sudo tee -a /etc/sysctl.conf
sudo sysctl -p

# NAT rule — must match the UE subnet in smf.yaml (10.45.0.0/26)
sudo iptables -t nat -A POSTROUTING -s 10.45.0.0/26 ! -o ogstun -j MASQUERADE
sudo netfilter-persistent save
```

---

## STEP 17 — Start everything

```bash
sudo systemctl start mason-core.target

# Check status of all NFs
for unit in mason-mongod mason-nrf mason-udr mason-udm mason-ausf mason-upf mason-smf mason-amf \
            mason-webui mason-prometheus mason-grafana; do
  echo -n "${unit}: "
  systemctl is-active ${unit}.service
done
```

Expected output:
```
mason-mongod: active
mason-nrf: active
mason-udr: active
mason-udm: active
mason-ausf: active
mason-upf: active
mason-smf: active
mason-amf: active
mason-webui: active
mason-prometheus: active
mason-grafana: active
```

If any service fails:
```bash
sudo journalctl -u mason-amf.service -n 50 --no-pager
```

---

## STEP 18 — Access the Web NF

Open a browser and navigate to:

```
http://mason-pi.local:3000
```

Default login:
- **Username:** `admin`
- **Password:** `mason5g`

> Change the password in `/etc/mason-core/webui.env` and restart the service.

---

## STEP 19 — Register your first subscriber (SIM card)

In the Mason Core Web NF, click **"Register UE"** and fill in:

| Field | Example | Notes |
|-------|---------|-------|
| IMSI | `999700000000001` | Must match your SIM IMSI |
| K | `465B5CE8B199B49FAA5F0A2EE238A6BC` | 128-bit auth key (hex) |
| OPc | `E8ED289DEBA952E4283B54E88E6183CA` | Operator code (not OP) |
| Slice SST | `1` (eMBB) | Must match gNB slice config |
| DNN | `internet` | Must match gNB DNN |

Click **Register Subscriber**. The subscriber is written directly to MongoDB (UDR's database).

> If you're using a test SIM from Waveshare / sysmoSIM, the K and OPc values
> are printed on the SIM card packaging or provided in a CSV file.

---

## STEP 20 — Access Grafana Dashboard

```
http://mason-pi.local:3001
```

Default login:
- **Username:** `admin`
- **Password:** `mason5g`

The **"Mason Core 5G Overview"** dashboard is pre-provisioned and shows:
- Live attached UEs
- AMF sessions and gNB count
- Registration rates (requests / sec)
- Authentication success/failure counters
- GTP-U packet rate and throughput by QFI
- PDU session creation rate
- Raspberry Pi CPU, RAM, and temperature

---

## STEP 21 — Connect your gNB

Point your gNB's AMF address to the Pi's LAN IP (not 127.0.0.5).

### srsRAN gNB example (`gnb.yml`):
```yaml
amf:
  addr: 192.168.1.100   # ← Pi's LAN IP
  bind_addr: 0.0.0.0
cell_cfg:
  plmn: "99970"         # MCC+MNC
  tac: 1
  nof_antennas_dl: 1
  nof_antennas_ul: 1
  ...
slicing:
  - sst: 1
```

### OAI gNB example:
```
AMF_IP_ADDRESS = ( { ipv4 = "192.168.1.100"; } );
NETWORK_INTERFACES:
{
  GNB_INTERFACE_NAME_FOR_NG_AMF = "eth0";
  GNB_IPV4_ADDRESS_FOR_NG_AMF = "192.168.1.x/24";
};
```

---

## Port Reference

| Service | Address | Port | Protocol |
|---------|---------|------|----------|
| AMF NGAP (for gNB) | `0.0.0.0` | 38412 | SCTP |
| UPF GTP-U (N3) | `0.0.0.0` | 2152 | UDP |
| Mason Web NF | `0.0.0.0` | 3000 | HTTP |
| Prometheus | `0.0.0.0` | 9090 | HTTP |
| Grafana | `0.0.0.0` | 3001 | HTTP |
| MongoDB | `127.0.0.1` | 27017 | TCP |
| NRF SBI | `127.0.0.10` | 7777 | HTTP/2 |
| AMF SBI | `127.0.0.5` | 7777 | HTTP/2 |
| SMF SBI | `127.0.0.4` | 7777 | HTTP/2 |
| UPF PFCP | `127.0.0.7` | 8805 | UDP |
| AUSF SBI | `127.0.0.11` | 7777 | HTTP/2 |
| UDM SBI | `127.0.0.12` | 7777 | HTTP/2 |
| UDR SBI | `127.0.0.20` | 7777 | HTTP/2 |

---

## Troubleshooting

### UPF fails to start — "cannot open tun device"
```bash
# Check tun module is loaded
lsmod | grep tun
sudo modprobe tun
echo "tun" | sudo tee -a /etc/modules
```

### AMF fails to start — "SCTP not available"
```bash
sudo modprobe sctp
echo "sctp" | sudo tee -a /etc/modules
```

### MongoDB fails on Pi 4 — "Illegal instruction"
You are running MongoDB 5+ on an ARMv8.0 CPU. Downgrade to 4.4 (Step 3).

### Web NF shows "MongoDB connection failed"
```bash
# Mason Core uses mason-mongod, NOT the system mongod.service
sudo systemctl status mason-mongod
# If stopped:
sudo systemctl start mason-mongod
sudo journalctl -u mason-mongod -n 30 --no-pager
```

### NFs show "no NRF connection"
NRF must start before other NFs. Check:
```bash
sudo systemctl status mason-nrf
sudo journalctl -u mason-nrf --no-pager -n 30
```

### View all logs
```bash
# Live combined log
sudo journalctl -f -u mason-amf -u mason-smf -u mason-upf

# All mason core logs
sudo journalctl -u "mason-*" -n 100 --no-pager
```

### Check UE IP pool
```bash
ip addr show ogstun
# Should show 10.45.0.1/26 UP  (62 addresses for up to 32 UEs)
```

---

## Useful Commands

```bash
# Start / stop all NFs at once
sudo systemctl start  mason-core.target
sudo systemctl stop   mason-core.target
sudo systemctl restart mason-core.target

# Check if UE is attached (appears in AMF log)
sudo journalctl -u mason-amf --no-pager | grep "Registration"

# Watch live GTP-U traffic
sudo tcpdump -i ogstun -n

# MongoDB: list subscribers
mongosh open5gs --eval "db.subscribers.find({}, {imsi:1, _id:0}).pretty()"

# Prometheus: check targets are UP
curl -s http://localhost:9090/api/v1/targets | python3 -m json.tool | grep '"health"'
```
