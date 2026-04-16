'use strict';
// Mason Core Web NF — server.js
// Loads OTel tracing before everything else (no-op if OTEL_EXPORTER_OTLP_ENDPOINT unset)
require('./tracing');

const express  = require('express');
const session  = require('express-session');
const mongoose = require('mongoose');
const bcrypt   = require('bcryptjs');
const axios    = require('axios');
const path     = require('path');
const fs       = require('fs');
const client   = require('prom-client');
require('mongoose-long')(mongoose);

const DB_URI  = process.env.DB_URI       || 'mongodb://localhost/open5gs';
const PORT    = process.env.PORT         || 3000;
const HOST    = process.env.HOST         || '0.0.0.0';
const SECRET  = process.env.SECRET_KEY   || 'mason-change-me-in-production';
const LOG_DIR = process.env.LOG_DIR      || '/var/log/mason-core';

// Open5GS NF Prometheus endpoints
const PROM_AMF = process.env.PROM_AMF || 'http://127.0.0.5:9090';
const PROM_SMF = process.env.PROM_SMF || 'http://127.0.0.4:9090';
const PROM_UPF = process.env.PROM_UPF || 'http://127.0.0.7:9090';

// SMF subnet config (used for IP pool gauge).
// 10.45.0.0/26 = 62 usable addresses — enough headroom for 32 UEs.
const UE_SUBNET     = process.env.UE_SUBNET      || '10.45.0.0/26';
const UE_POOL_TOTAL = ipPoolSize(UE_SUBNET);

// ── Prometheus metrics registry ───────────────────────────────────────────────
const register = new client.Registry();
client.collectDefaultMetrics({ register, prefix: 'mason_process_' });

// -- Subscriber gauge (matches Ella's app_registered_subscribers)
const mRegisteredSubscribers = new client.Gauge({
  name: 'mason_registered_subscribers',
  help: 'Current number of subscribers provisioned in the UDR database',
  registers: [register],
});

// -- IP pool gauges (matches Ella's app_ip_addresses_total / allocated)
const mIpPoolTotal = new client.Gauge({
  name: 'mason_ip_addresses_total',
  help: 'Total IP addresses available in the UE session pool',
  registers: [register],
});
mIpPoolTotal.set(UE_POOL_TOTAL);

const mIpPoolAllocated = new client.Gauge({
  name: 'mason_ip_addresses_allocated_total',
  help: 'IP addresses currently allocated to active PDU sessions',
  registers: [register],
});

// -- API request counter (matches Ella's app_api_requests_total)
const mApiRequests = new client.Counter({
  name: 'mason_api_requests_total',
  help: 'Total HTTP requests received by the Mason Web NF',
  labelNames: ['method', 'endpoint', 'status'],
  registers: [register],
});

// -- API latency histogram (matches Ella's app_api_request_duration_seconds)
const mApiDuration = new client.Histogram({
  name: 'mason_api_request_duration_seconds',
  help: 'HTTP request latency histogram for the Mason Web NF',
  labelNames: ['method', 'endpoint'],
  buckets: [0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1, 2, 5],
  registers: [register],
});

// -- API authentication attempts (matches Ella's app_api_authentication_attempts_total)
const mAuthAttempts = new client.Counter({
  name: 'mason_api_authentication_attempts_total',
  help: 'Login attempts against the Mason Web NF',
  labelNames: ['result'],   // success | failure
  registers: [register],
});

// -- DB query counter (matches Ella's app_database_queries_total)
const mDbQueries = new client.Counter({
  name: 'mason_database_queries_total',
  help: 'MongoDB query count by collection and operation',
  labelNames: ['collection', 'operation'],
  registers: [register],
});

// -- DB query latency (matches Ella's app_database_query_duration_seconds)
const mDbDuration = new client.Histogram({
  name: 'mason_database_query_duration_seconds',
  help: 'MongoDB query latency',
  labelNames: ['collection', 'operation'],
  buckets: [0.001, 0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1],
  registers: [register],
});

// -- DB storage (matches Ella's app_database_storage_bytes)
const mDbStorage = new client.Gauge({
  name: 'mason_database_storage_bytes',
  help: 'MongoDB database storage size in bytes',
  registers: [register],
});

// ── Mongoose models ────────────────────────────────────────────────────────────
const SubscriberSchema = new mongoose.Schema({
  imsi:     { type: String, unique: true, required: true },
  msisdn:   [String],
  security: {
    k: String, opc: String, op: String,
    amf: { type: String, default: '8000' },
    sqn: { type: mongoose.Schema.Types.Long, default: 0 }
  },
  ambr: {
    downlink: { value: { type: Number, default: 1 }, unit: { type: Number, default: 3 } },
    uplink:   { value: { type: Number, default: 1 }, unit: { type: Number, default: 3 } }
  },
  slice: [{
    sst: { type: Number, required: true },
    sd: String,
    default_indicator: Boolean,
    session: [{
      name: { type: String, required: true },
      type: { type: Number, default: 3 },
      qos: {
        index: { type: Number, default: 9 },
        arp: { priority_level: { type: Number, default: 8 },
               pre_emption_capability: { type: Number, default: 1 },
               pre_emption_vulnerability: { type: Number, default: 1 } }
      },
      ambr: {
        downlink: { value: { type: Number, default: 1 }, unit: { type: Number, default: 3 } },
        uplink:   { value: { type: Number, default: 1 }, unit: { type: Number, default: 3 } }
      }
    }]
  }],
  subscriber_status:           { type: Number, default: 0 },
  operator_determined_barring: { type: Number, default: 0 },
  access_restriction_data:     { type: Number, default: 32 },
  network_access_mode:         { type: Number, default: 0 },
  schema_version:              { type: Number, default: 1 }
}, { typeKey: '$type', collection: 'subscribers' });

const Subscriber = mongoose.model('Subscriber', SubscriberSchema);

// Audit log — every subscriber create/delete/update action is recorded here
const AuditSchema = new mongoose.Schema({
  ts:        { type: Date, default: Date.now, index: true },
  actor:     { type: String, required: true },   // admin username
  action:    { type: String, required: true },   // CREATE | DELETE | UPDATE | LOGIN | LOGOUT
  resource:  String,                             // IMSI or 'session'
  detail:    String,                             // free-text
  ip:        String,
  success:   { type: Boolean, default: true }
}, { collection: 'mason_audit_logs' });

const AuditLog = mongoose.model('AuditLog', AuditSchema);

// ── Helpers ────────────────────────────────────────────────────────────────────
function ipPoolSize(cidr) {
  try {
    const bits = parseInt(cidr.split('/')[1], 10);
    return Math.pow(2, 32 - bits) - 2; // subtract network + broadcast
  } catch { return 0; }
}

async function audit(actor, action, resource, detail, ip, success = true) {
  try {
    await AuditLog.create({ actor, action, resource, detail, ip, success });
  } catch { /* non-fatal */ }
}

async function dbQuery(collection, operation, fn) {
  const end = mDbDuration.startTimer({ collection, operation });
  try {
    const result = await fn();
    mDbQueries.inc({ collection, operation });
    return result;
  } finally {
    end();
  }
}

async function refreshGauges() {
  try {
    const count = await Subscriber.countDocuments();
    mRegisteredSubscribers.set(count);

    // DB storage from MongoDB stats
    const stats = await mongoose.connection.db.stats();
    if (stats) mDbStorage.set(stats.dataSize || 0);

    // Approximate allocated IPs from SMF active UEs
    const smfText = await axios.get(`${PROM_SMF}/metrics`, { timeout: 1500 })
      .then(r => r.data).catch(() => '');
    const m = smfText.match(/^ues_active\s+(\S+)/m);
    if (m) mIpPoolAllocated.set(parseFloat(m[1]) || 0);
  } catch { /* best-effort */ }
}

// ── Express app ───────────────────────────────────────────────────────────────
const app = express();

app.use(express.json());
app.use(express.urlencoded({ extended: true }));
app.use(session({
  secret: SECRET,
  resave: false,
  saveUninitialized: false,
  cookie: { maxAge: 8 * 60 * 60 * 1000 }
}));

// ── Prometheus metrics middleware ─────────────────────────────────────────────
app.use((req, res, next) => {
  if (req.path === '/api/metrics') return next(); // don't instrument the metrics endpoint itself
  const end = mApiDuration.startTimer({ method: req.method, endpoint: normalizeRoute(req.path) });
  res.on('finish', () => {
    mApiRequests.inc({ method: req.method, endpoint: normalizeRoute(req.path), status: res.statusCode });
    end();
  });
  next();
});

function normalizeRoute(p) {
  // Collapse IMSI values so cardinality stays bounded
  return p.replace(/\/subscribers\/\d+/, '/subscribers/:imsi')
          .replace(/\/audit_logs\/.*/, '/audit_logs/:id');
}

// Static frontend
app.use(express.static(path.join(__dirname, 'public')));

// ── Auth middleware ────────────────────────────────────────────────────────────
const ADMIN_USER      = process.env.ADMIN_USER || 'admin';
const ADMIN_PASS_HASH = bcrypt.hashSync(process.env.ADMIN_PASS || 'mason5g', 10);

function requireAuth(req, res, next) {
  if (req.session && req.session.loggedIn) return next();
  res.status(401).json({ error: 'Not authenticated' });
}

// ── Auth routes ────────────────────────────────────────────────────────────────
app.post('/api/login', async (req, res) => {
  const { username, password } = req.body;
  const ip = req.headers['x-forwarded-for'] || req.socket.remoteAddress;
  if (username === ADMIN_USER && bcrypt.compareSync(password, ADMIN_PASS_HASH)) {
    req.session.loggedIn = true;
    req.session.username = username;
    mAuthAttempts.inc({ result: 'success' });
    await audit(username, 'LOGIN', 'session', 'Login successful', ip);
    return res.json({ ok: true });
  }
  mAuthAttempts.inc({ result: 'failure' });
  await audit(username || 'unknown', 'LOGIN', 'session', 'Invalid credentials', ip, false);
  res.status(401).json({ error: 'Invalid credentials' });
});

app.post('/api/logout', async (req, res) => {
  const actor = req.session.username || 'unknown';
  const ip = req.headers['x-forwarded-for'] || req.socket.remoteAddress;
  await audit(actor, 'LOGOUT', 'session', 'Logged out', ip);
  req.session.destroy();
  res.json({ ok: true });
});

app.get('/api/me', (req, res) => {
  if (req.session && req.session.loggedIn)
    return res.json({ username: req.session.username });
  res.status(401).json({ error: 'Not authenticated' });
});

// ── Prometheus metrics endpoint (Ella: /api/metrics/) ─────────────────────────
app.get('/api/metrics', async (req, res) => {
  res.set('Content-Type', register.contentType);
  res.end(await register.metrics());
});

// ── Subscriber routes ──────────────────────────────────────────────────────────
app.get('/api/subscribers', requireAuth, async (req, res) => {
  try {
    const subs = await dbQuery('subscribers', 'find', () =>
      Subscriber.find({}, 'imsi msisdn security.k security.opc slice subscriber_status').lean()
    );
    res.json(subs);
  } catch (err) { res.status(500).json({ error: err.message }); }
});

app.get('/api/subscribers/:imsi', requireAuth, async (req, res) => {
  try {
    const sub = await dbQuery('subscribers', 'findOne', () =>
      Subscriber.findOne({ imsi: req.params.imsi }).lean()
    );
    if (!sub) return res.status(404).json({ error: 'Not found' });
    res.json(sub);
  } catch (err) { res.status(500).json({ error: err.message }); }
});

app.post('/api/subscribers', requireAuth, async (req, res) => {
  const ip = req.headers['x-forwarded-for'] || req.socket.remoteAddress;
  try {
    const {
      imsi, msisdn, k, opc, op,
      dl_value = 1, dl_unit = 3, ul_value = 1, ul_unit = 3,
      sst = 1, sd, dnn = 'internet'
    } = req.body;

    if (!imsi || !k || (!opc && !op))
      return res.status(400).json({ error: 'imsi, k, and opc/op are required' });

    const sub = new Subscriber({
      imsi,
      msisdn: msisdn ? [msisdn] : [],
      security: { k, opc: opc || undefined, op: op || undefined },
      ambr: {
        downlink: { value: Number(dl_value), unit: Number(dl_unit) },
        uplink:   { value: Number(ul_value), unit: Number(ul_unit) }
      },
      slice: [{
        sst: Number(sst), sd: sd || undefined, default_indicator: true,
        session: [{
          name: dnn, type: 3,
          qos: { index: 9, arp: { priority_level: 8, pre_emption_capability: 1, pre_emption_vulnerability: 1 } },
          ambr: {
            downlink: { value: Number(dl_value), unit: Number(dl_unit) },
            uplink:   { value: Number(ul_value), unit: Number(ul_unit) }
          }
        }]
      }]
    });

    await dbQuery('subscribers', 'insertOne', () => sub.save());
    mRegisteredSubscribers.inc();
    await audit(req.session.username, 'CREATE', imsi, `K=${k.slice(0,8)}… SST=${sst} DNN=${dnn}`, ip);
    res.status(201).json({ ok: true, imsi });
  } catch (err) {
    if (err.code === 11000) return res.status(409).json({ error: 'IMSI already exists' });
    res.status(500).json({ error: err.message });
  }
});

app.delete('/api/subscribers/:imsi', requireAuth, async (req, res) => {
  const ip = req.headers['x-forwarded-for'] || req.socket.remoteAddress;
  try {
    const result = await dbQuery('subscribers', 'deleteOne', () =>
      Subscriber.deleteOne({ imsi: req.params.imsi })
    );
    if (result.deletedCount === 0) return res.status(404).json({ error: 'Not found' });
    mRegisteredSubscribers.dec();
    await audit(req.session.username, 'DELETE', req.params.imsi, 'Subscriber deleted', ip);
    res.json({ ok: true });
  } catch (err) { res.status(500).json({ error: err.message }); }
});

app.patch('/api/subscribers/:imsi/status', requireAuth, async (req, res) => {
  const ip = req.headers['x-forwarded-for'] || req.socket.remoteAddress;
  try {
    const { status } = req.body;
    const sub = await dbQuery('subscribers', 'findOneAndUpdate', () =>
      Subscriber.findOneAndUpdate(
        { imsi: req.params.imsi },
        { subscriber_status: Number(status) },
        { new: true }
      )
    );
    if (!sub) return res.status(404).json({ error: 'Not found' });
    const label = Number(status) === 0 ? 'activated' : 'barred';
    await audit(req.session.username, 'UPDATE', req.params.imsi, `Status → ${label}`, ip);
    res.json({ ok: true, subscriber_status: sub.subscriber_status });
  } catch (err) { res.status(500).json({ error: err.message }); }
});

// ── Audit logs API (Ella: /api/audit_logs/) ───────────────────────────────────
app.get('/api/audit_logs', requireAuth, async (req, res) => {
  try {
    const limit  = Math.min(parseInt(req.query.limit  || '100'), 500);
    const offset = parseInt(req.query.offset || '0');
    const logs = await dbQuery('mason_audit_logs', 'find', () =>
      AuditLog.find().sort({ ts: -1 }).skip(offset).limit(limit).lean()
    );
    const total = await AuditLog.countDocuments();
    res.json({ total, logs });
  } catch (err) { res.status(500).json({ error: err.message }); }
});

// ── Radio / NGAP logs API ─────────────────────────────────────────────────────
// Reads the last N lines of the AMF log file and returns lines that contain
// NGAP or registration keywords. This gives the same "Radio Logs" view as Ella.
app.get('/api/radio_logs', requireAuth, async (req, res) => {
  const limit   = Math.min(parseInt(req.query.limit || '200'), 1000);
  const amfLog  = path.join(LOG_DIR, 'amf.log');
  try {
    if (!fs.existsSync(amfLog))
      return res.json({ lines: [], note: `AMF log not found at ${amfLog}` });

    // Read last ~50 KB of the log file
    const stat = fs.statSync(amfLog);
    const readSize = Math.min(stat.size, 51200);
    const fd  = fs.openSync(amfLog, 'r');
    const buf = Buffer.alloc(readSize);
    fs.readSync(fd, buf, 0, readSize, Math.max(0, stat.size - readSize));
    fs.closeSync(fd);

    const keywords = /NGAP|Registration|PDU Session|Auth|Handover|UE-|AMF-UE|RAN-UE/i;
    const lines = buf.toString('utf8')
      .split('\n')
      .filter(l => l.trim() && keywords.test(l))
      .slice(-limit)
      .map(l => l.trim());

    res.json({ lines, source: amfLog });
  } catch (err) { res.status(500).json({ error: err.message }); }
});

// ── Stats endpoint (used by dashboard) ───────────────────────────────────────
app.get('/api/stats', requireAuth, async (req, res) => {
  const parseMetric = (text, name) => {
    const re = new RegExp(`^${name}(?:\\{[^}]*\\})? (\\S+)`, 'm');
    const m  = text.match(re);
    return m ? parseFloat(m[1]) : null;
  };
  const fetch = async (url) => {
    try { return (await axios.get(`${url}/metrics`, { timeout: 2000 })).data; }
    catch { return ''; }
  };

  const [amf, smf, upf] = await Promise.all([fetch(PROM_AMF), fetch(PROM_SMF), fetch(PROM_UPF)]);
  const totalSubs = await Subscriber.countDocuments();

  const allocated = parseMetric(smf, 'ues_active') || 0;
  mIpPoolAllocated.set(allocated);

  res.json({
    registered_subscribers: totalSubs,
    ip_pool_total:          UE_POOL_TOTAL,
    ip_pool_allocated:      allocated,
    ran_ue:                 parseMetric(amf, 'ran_ue'),
    amf_session:            parseMetric(amf, 'amf_session'),
    gnb:                    parseMetric(amf, 'gnb'),
    pfcp_sessions_active:   parseMetric(smf, 'pfcp_sessions_active'),
    ues_active_smf:         parseMetric(smf, 'ues_active'),
    upf_sessions:           parseMetric(upf, 'fivegs_upfunction_upf_sessionnbr'),
    uplink_pkts:            parseMetric(upf, 'fivegs_upfunction_gtp_indatapktn3upf'),
    downlink_pkts:          parseMetric(upf, 'fivegs_upfunction_gtp_outdatapktn3upf')
  });
});

// Serve frontend for all non-API routes
app.get('*', (req, res) => {
  res.sendFile(path.join(__dirname, 'public', 'index.html'));
});

// ── Start ─────────────────────────────────────────────────────────────────────
async function start() {
  try {
    await mongoose.connect(DB_URI, { serverSelectionTimeoutMS: 5000 });
    console.log(`[mason-webui] MongoDB: ${DB_URI}`);
  } catch (err) {
    console.error('[mason-webui] MongoDB failed:', err.message);
    process.exit(1);
  }

  // Seed the subscriber gauge from DB on startup
  await refreshGauges();
  // Refresh gauges every 15 seconds
  setInterval(refreshGauges, 15000);

  app.listen(PORT, HOST, () => {
    console.log(`[mason-webui] http://${HOST}:${PORT}`);
    console.log(`[mason-webui] Metrics: http://${HOST}:${PORT}/api/metrics`);
  });
}

start();
