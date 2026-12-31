#!/usr/bin/env node
'use strict';
/**
 * axzora-node agent: turns an old Android phone/tablet (Termux) into a Mr Happy
 * cluster node. No npm dependencies.
 *
 *   GET  /health                 battery, RAM, CPU, role, busy, models
 *   POST /v1/chat/completions    (role ai) proxied to a local llama-server; the
 *                                request's "model" picks which one (e.g. Qwen or
 *                                MedGemma when the node serves both)
 *   GET  /v1/models              (role ai) every ready backend's models, merged
 *
 * Registers with every registry in config and heartbeats every 30 s, using the
 * Tailscale address when the Tailscale app is connected, else the LAN address.
 *
 * Config: ~/.axzora-node/config.json  (written by install.sh)
 */
const http = require('http');
const https = require('https');
const crypto = require('crypto');
const os = require('os');
const fs = require('fs');
const path = require('path');
const { execFile } = require('child_process');

const VERSION = '1.2.0';
const AUTH_HMAC_KEY = crypto.randomBytes(32);
const RFC1918_RE = /^(192\.168\.|10\.|172\.(1[6-9]|2\d|3[01])\.)/;
const TAILSCALE_RE = /^100\.(6[4-9]|[7-9]\d|1[01]\d|12[0-7])\./;

function parsePort(raw, defaultPort = 8700) {
  if (raw === undefined || raw === null || raw === '') return defaultPort;
  const s = String(raw).trim();
  if (!/^\d+$/.test(s)) throw new Error(`invalid port: ${raw} (must be integer 1..65535)`);
  const n = Number(s);
  if (!Number.isInteger(n) || n < 1 || n > 65535) {
    throw new Error(`invalid port: ${raw} (must be integer 1..65535)`);
  }
  return n;
}

function parseHeartbeatSec(raw, defaultSec = 30) {
  if (raw === undefined || raw === null || raw === '') return defaultSec;
  const n = Number(raw);
  if (!Number.isFinite(n) || n < 5) {
    throw new Error(`invalid heartbeatSec: ${raw} (must be >= 5)`);
  }
  return n;
}

function isPrivateLanIp(ip) {
  return typeof ip === 'string' && RFC1918_RE.test(ip);
}

function isTailscaleIp(ip) {
  return typeof ip === 'string' && TAILSCALE_RE.test(ip);
}

function parseTermuxBattery(b) {
  return {
    battery: b.percentage,
    charging: /^(CHARGING|FULL)$/i.test(String(b.status || '').trim()) || Boolean(b.plugged && b.plugged !== 'UNPLUGGED'),
    tempC: b.temperature,
  };
}

function isAuthorized(req, expectedToken) {
  if (typeof expectedToken !== 'string' || !expectedToken) return false;
  const raw = req && req.headers ? req.headers.authorization : '';
  if (typeof raw !== 'string') return false;
  const m = raw.match(/^Bearer\s+(.+)$/i);
  if (!m) return false;
  const provided = m[1].trim();
  if (!provided) return false;
  const a = crypto.createHmac('sha256', AUTH_HMAC_KEY).update(provided).digest();
  const b = crypto.createHmac('sha256', AUTH_HMAC_KEY).update(expectedToken).digest();
  return crypto.timingSafeEqual(a, b);
}

function loadCfg(opts = {}) {
  const env = opts.env || process.env;
  const home = env.HOME || os.homedir();
  const dir = opts.dir || env.AXZORA_NODE_DIR || path.join(home, '.axzora-node');
  const cfgFile = opts.cfgFile || path.join(dir, 'config.json');

  let c = {};
  try {
    c = JSON.parse(fs.readFileSync(cfgFile, 'utf8'));
  } catch {
    /* defaults */
  }

  let token = String(c.token || env.NODE_TOKEN || '').trim();
  if (!token) {
    try {
      token = fs.readFileSync(path.join(dir, 'token'), 'utf8').trim();
    } catch {
      /* none */
    }
  }

  const port = parsePort(
    env.AXZORA_NODE_PORT !== undefined && env.AXZORA_NODE_PORT !== '' ? env.AXZORA_NODE_PORT : c.port,
    8700
  );
  const heartbeatSec = parseHeartbeatSec(c.heartbeatSec, 30);
  const host = String(env.AXZORA_NODE_HOST || c.host || '127.0.0.1').trim() || '127.0.0.1';
  const llamaUrl = String(c.llamaUrl || 'http://127.0.0.1:8780').replace(/\/+$/, '');
  const backends = (Array.isArray(c.backends) && c.backends.length
    ? c.backends
    : [{ url: llamaUrl, model: c.model || '', tags: [] }]
  ).map((b) => ({
    url: String(b.url).replace(/\/+$/, ''),
    model: String(b.model || ''),
    tags: Array.isArray(b.tags) ? b.tags.map(String) : [],
  }));
  const registries = (Array.isArray(c.registries) && c.registries.length
    ? c.registries
    : ['https://axzora-server-k39z.onrender.com']
  ).map((r) => String(r).replace(/\/+$/, ''));

  return {
    id: c.id || `node-${os.hostname()}`,
    name: c.name || os.hostname(),
    role: c.role || 'screen',
    host,
    port,
    llamaUrl,
    model: c.model || '',
    backends,
    registries,
    advertise: c.advertise || env.AXZORA_NODE_ADVERTISE || '',
    token,
    heartbeatSec,
  };
}

/**
 * Pick the llama-server for a chat request. `wanted` is the request's "model":
 * a backend whose model id contains it (or the reverse) wins; otherwise the
 * first ready general backend (never silently falling back onto a `health`-tagged
 * backend such as MedGemma). Asking for a health model this node does not serve
 * also returns null instead of falling back to a general model.
 */
function pickBackend(wanted, backendsList = []) {
  if (wanted !== undefined && wanted !== null && typeof wanted !== 'string') return null;
  const w = typeof wanted === 'string' ? wanted.trim().toLowerCase() : '';
  const up = backendsList.filter((x) => x.ready);
  if (w) {
    const hit = backendsList.find((x) =>
      (x.ids || []).some((id) => {
        const i = String(id || '').toLowerCase();
        return i && (i === w || i.includes(w) || w.includes(i));
      })
    );
    if (hit) return hit.ready ? hit : null;
    if (/medgemma|health/.test(w)) return null;
  }
  const generalUp = up.filter((x) => !(x.tags || []).includes('health'));
  return generalUp.find((x) => !(x.tags || []).length) || generalUp[0] || null;
}

function readBody(req, limit = 4 * 1024 * 1024) {
  const cl = Number(req.headers['content-length']);
  if (Number.isFinite(cl) && cl > limit) {
    req.pause();
    const err = new Error('body too large');
    err.statusCode = 413;
    return Promise.reject(err);
  }
  return new Promise((resolve, reject) => {
    const chunks = [];
    let n = 0;
    let settled = false;
    const onData = (c) => {
      if (settled) return;
      n += c.length;
      if (n > limit) {
        settled = true;
        req.off('data', onData);
        req.off('end', onEnd);
        req.off('error', onError);
        req.pause();
        const err = new Error('body too large');
        err.statusCode = 413;
        reject(err);
        return;
      }
      chunks.push(c);
    };
    const onEnd = () => {
      if (settled) return;
      settled = true;
      resolve(Buffer.concat(chunks));
    };
    const onError = (e) => {
      if (settled) return;
      settled = true;
      reject(e);
    };
    req.on('data', onData);
    req.on('end', onEnd);
    req.on('error', onError);
  });
}

function filterUpstreamHeaders(headers) {
  const out = {};
  for (const [k, v] of Object.entries(headers || {})) {
    const lk = k.toLowerCase();
    if (lk.startsWith('access-control-')) continue;
    if (lk === 'connection' || lk === 'keep-alive' || lk === 'transfer-encoding') continue;
    out[k] = v;
  }
  return out;
}

function send(res, status, body, extraHeaders = {}) {
  res.writeHead(status, { 'Content-Type': 'application/json', ...extraHeaders });
  res.end(JSON.stringify(body));
}

function createAgent(cfg, deps = {}) {
  const fetchImpl = deps.fetch || global.fetch;
  const maxBodyBytes = deps.maxBodyBytes || 4 * 1024 * 1024;
  const log = deps.log || ((...a) => console.log(new Date().toISOString(), ...a));

  let busy = 0;
  const started = Date.now();
  let shuttingDown = false;
  let beatTimer = null;
  let beatInFlight = false;
  let beatPending = false;
  const registered = new Set();

  // ---- device facts --------------------------------------------------------
  function run(cmd, args, ms = 4000) {
    return new Promise((resolve) => {
      execFile(cmd, args, { timeout: ms }, (err, out) => resolve(err ? '' : String(out)));
    });
  }

  let batteryCache = { at: 0, v: { battery: -1, charging: null, tempC: null } };
  let batteryInFlight = null;
  async function battery() {
    if (Date.now() - batteryCache.at < 60000) return batteryCache.v;
    if (batteryInFlight) return batteryInFlight;
    batteryInFlight = (async () => {
      let v = { battery: -1, charging: null, tempC: null };
      // Termux:API app + `pkg install termux-api` gives the real numbers.
      const j = await run('termux-battery-status', [], 6000);
      try {
        const b = JSON.parse(j);
        v = parseTermuxBattery(b);
      } catch {
        try {
          const base = '/sys/class/power_supply/battery';
          v.battery = Number(fs.readFileSync(`${base}/capacity`, 'utf8').trim());
          v.charging = /^(Charging|Full)$/i.test(fs.readFileSync(`${base}/status`, 'utf8').trim());
        } catch {
          /* not readable on this phone */
        }
      }
      batteryCache = { at: Date.now(), v };
      return v;
    })().finally(() => {
      batteryInFlight = null;
    });
    return batteryInFlight;
  }

  function memory() {
    try {
      const m = fs.readFileSync('/proc/meminfo', 'utf8');
      const kb = (k) => Number((m.match(new RegExp(`^${k}:\\s+(\\d+)`, 'm')) || [])[1] || 0);
      return {
        ramTotalMb: Math.round(kb('MemTotal') / 1024),
        ramFreeMb: Math.round((kb('MemAvailable') || kb('MemFree')) / 1024),
      };
    } catch {
      return {
        ramTotalMb: Math.round(os.totalmem() / 1048576),
        ramFreeMb: Math.round(os.freemem() / 1048576),
      };
    }
  }

  function cpu() {
    const load = os.loadavg()[0];
    return { cpuLoad: Math.round(load * 100) / 100, cpus: (os.cpus() || []).length || 1 };
  }

  /** Tailscale (100.64/10) first, then a private RFC 1918 LAN address. */
  async function address() {
    if (cfg.advertise) return { addr: cfg.advertise, network: 'manual' };
    const found = [];
    try {
      for (const [ifn, list] of Object.entries(os.networkInterfaces())) {
        for (const a of list || []) {
          if (a.family === 'IPv4' && !a.internal) found.push({ ifn, ip: a.address });
        }
      }
    } catch {
      /* Android may refuse */
    }
    if (!found.length) {
      const out = await run('ip', ['-4', '-o', 'addr', 'show']);
      for (const line of out.split('\n')) {
        const m = line.match(/^\d+:\s+(\S+)\s+inet\s+([\d.]+)/);
        if (m && m[2] !== '127.0.0.1') found.push({ ifn: m[1], ip: m[2] });
      }
    }
    const ts = found.find((f) => isTailscaleIp(f.ip));
    if (ts) return { addr: ts.ip, network: 'tailscale' };
    const lan = found.find((f) => isPrivateLanIp(f.ip));
    if (lan) return { addr: lan.ip, network: 'lan' };
    if (found[0]) return { addr: found[0].ip, network: 'other' };
    return { addr: '127.0.0.1', network: 'none' };
  }

  // Per-backend state: {ready, models:[ids the llama-server reports]}
  let aiState = { ready: false, models: [], topics: [], backends: [], be: [] };
  let lastAiSig = '';

  async function checkAi() {
    if (cfg.role !== 'ai') return aiState;
    const was = aiState.ready;
    const backends = await Promise.all(
      cfg.backends.map(async (be) => {
        try {
          const r = await fetchImpl(`${be.url}/v1/models`, { signal: AbortSignal.timeout(3000) });
          if (!r.ok) return { ...be, ready: false, ids: be.model ? [be.model] : [] };
          const j = await r.json().catch(() => ({}));
          const ids = (j.data || []).map((m) => path.basename(String(m.id || ''))).filter(Boolean);
          return { ...be, ready: true, ids: ids.length ? ids : [be.model || 'local'] };
        } catch {
          return { ...be, ready: false, ids: be.model ? [be.model] : [] };
        }
      })
    );
    const up = backends.filter((x) => x.ready);
    aiState = {
      ready: up.length > 0,
      // Advertise ONLY ready models that are loaded and answering.
      models: [...new Set(up.flatMap((x) => x.ids))],
      topics: [...new Set(up.flatMap((x) => x.tags))],
      backends: backends.map((x) => ({ model: x.ids[0] || x.model, ready: x.ready, tags: x.tags })),
      be: backends,
    };
    const sig = up.map((x) => x.ids.join()).join('|');
    if (up.length && (!was || sig !== lastAiSig) && registered.size) {
      scheduleBeat(100);
    }
    lastAiSig = sig;
    return aiState;
  }

  async function health() {
    await checkAi();
    const net = await address();
    return {
      ok: true,
      id: cfg.id,
      name: cfg.name,
      role: cfg.role,
      agentVersion: VERSION,
      url: `http://${net.addr}:${cfg.port}`,
      ...net,
      busy,
      aiReady: cfg.role === 'ai' ? aiState.ready : undefined,
      models: aiState.models,
      topics: cfg.role === 'ai' ? aiState.topics : undefined,
      backends: cfg.role === 'ai' ? aiState.backends : undefined,
      model: cfg.model || undefined,
      uptimeSec: Math.round((Date.now() - started) / 1000),
      ...(await battery()),
      ...memory(),
      ...cpu(),
    };
  }

  // ---- registry ------------------------------------------------------------
  async function beat() {
    if (!cfg.token) {
      log('no token: set one with install.sh --token-file, not registering');
      return;
    }
    const h = await health();
    for (const reg of cfg.registries) {
      const ep = registered.has(reg) ? 'heartbeat' : 'register';
      try {
        const r = await fetchImpl(`${reg}/nodes/${ep}`, {
          method: 'POST',
          headers: { 'Content-Type': 'application/json', Authorization: `Bearer ${cfg.token}` },
          body: JSON.stringify(h),
          signal: AbortSignal.timeout(60000), // a sleeping Render host takes a while
        });
        const j = await r.json().catch(() => ({}));
        if (r.ok && j.ok) {
          if (!registered.has(reg)) log(`registered with ${reg} as ${h.url} (${h.network})`);
          registered.add(reg);
        } else {
          registered.delete(reg);
          log(`${reg} ${ep}: ${r.status} ${j.error || ''}`);
        }
      } catch (e) {
        registered.delete(reg);
        log(`${reg} unreachable: ${e.message}`);
      }
    }
  }

  function scheduleBeat(delayMs) {
    if (shuttingDown) return;
    if (beatTimer) {
      clearTimeout(beatTimer);
      beatTimer = null;
    }
    beatTimer = setTimeout(runBeat, delayMs);
  }

  async function runBeat() {
    if (shuttingDown) return;
    if (beatInFlight) {
      beatPending = true;
      return;
    }
    beatInFlight = true;
    try {
      await beat();
    } finally {
      beatInFlight = false;
      if (!shuttingDown) {
        const nextDelay = beatPending ? 100 : cfg.heartbeatSec * 1000;
        beatPending = false;
        scheduleBeat(nextDelay);
      }
    }
  }

  // ---- HTTP proxy ----------------------------------------------------------
  async function proxyChat(req, res, pathname) {
    let body;
    try {
      body = await readBody(req, maxBodyBytes);
    } catch (e) {
      if (e && e.statusCode === 413) {
        res.writeHead(413, { 'Content-Type': 'application/json', Connection: 'close' });
        res.end(JSON.stringify({ ok: false, error: e.message }));
        return;
      }
      if (!res.headersSent) send(res, 400, { ok: false, error: e ? e.message : 'bad request' });
      return;
    }

    let parsed;
    try {
      parsed = JSON.parse(body.toString('utf8') || '{}');
    } catch {
      return send(res, 400, { ok: false, error: 'invalid JSON body' });
    }
    if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) {
      return send(res, 400, { ok: false, error: 'JSON body must be an object' });
    }
    if (parsed.model !== undefined && typeof parsed.model !== 'string') {
      return send(res, 400, { ok: false, error: 'model must be a string' });
    }
    const wanted = parsed.model || '';

    await checkAi(); // a model that just finished loading should count
    if (res.destroyed || res.writableEnded) return;
    const target = pickBackend(wanted, aiState.be);
    if (!target) {
      return send(res, 503, { ok: false, error: wanted ? `model_not_ready: ${wanted}` : 'ai_not_ready' });
    }

    busy += 1;
    let finished = false;
    const done = () => {
      if (finished) return;
      finished = true;
      busy = Math.max(0, busy - 1);
    };

    const u = new URL(target.url + pathname);
    const transport = u.protocol === 'https:' ? https : http;
    const up = transport.request(
      {
        hostname: u.hostname,
        port: u.port || (u.protocol === 'https:' ? 443 : 80),
        path: u.pathname + u.search,
        method: 'POST',
        headers: {
          'content-type': req.headers['content-type'] || 'application/json',
          'content-length': body.length,
        },
        timeout: 600000, // a phone running a 4B model is slow
      },
      (r) => {
        if (res.destroyed || res.writableEnded) {
          r.destroy();
          done();
          return;
        }
        res.writeHead(r.statusCode || 502, filterUpstreamHeaders(r.headers));
        r.pipe(res);
        r.on('end', done);
        r.on('close', done);
        r.on('error', (e) => {
          done();
          if (!res.writableEnded) res.destroy(e);
        });
      }
    );

    res.on('close', () => {
      if (!res.writableEnded) {
        up.destroy();
      }
      done();
    });
    res.on('error', () => {
      up.destroy();
      done();
    });
    up.on('timeout', () => up.destroy(new Error('timeout')));
    up.on('error', (e) => {
      done();
      if (!res.headersSent) {
        send(res, 502, { ok: false, error: `ai backend: ${e.message}` });
      } else if (!res.writableEnded) {
        res.destroy(e);
      }
    });
    up.end(body);
  }

  const server = http.createServer(async (req, res) => {
    let url;
    try {
      if (typeof req.url !== 'string') throw new Error('missing url');
      url = new URL(req.url, 'http://x');
    } catch {
      return send(res, 400, { ok: false, error: 'bad request' });
    }

    const pathname = url.pathname;
    const isHealth = pathname === '/health' || pathname === '/';
    const isV1 = pathname === '/v1/chat/completions' || pathname === '/v1/models';

    if (isV1) {
      if (!cfg.token) {
        return send(res, 503, { ok: false, error: 'node_token_not_configured' });
      }
      if (!isAuthorized(req, cfg.token)) {
        return send(res, 401, { ok: false, error: 'unauthorized' }, { 'WWW-Authenticate': 'Bearer' });
      }
    } else if (cfg.token && !isAuthorized(req, cfg.token)) {
      return send(res, 401, { ok: false, error: 'unauthorized' }, { 'WWW-Authenticate': 'Bearer' });
    }

    try {
      if (isHealth) {
        if (req.method !== 'GET') {
          return send(res, 405, { ok: false, error: 'method not allowed' }, { Allow: 'GET' });
        }
        if (!cfg.token) {
          return send(res, 200, {
            ok: true,
            id: cfg.id,
            role: cfg.role,
            agentVersion: VERSION,
            authConfigured: false,
          });
        }
        return send(res, 200, await health());
      }

      if (cfg.role === 'ai' && pathname === '/v1/models') {
        if (req.method !== 'GET') {
          return send(res, 405, { ok: false, error: 'method not allowed' }, { Allow: 'GET' });
        }
        await checkAi();
        const data = aiState.be
          .filter((x) => x.ready)
          .flatMap((x) => x.ids.map((id) => ({ id, object: 'model' })));
        return send(res, 200, { object: 'list', data });
      }

      if (cfg.role === 'ai' && pathname === '/v1/chat/completions') {
        if (req.method !== 'POST') {
          return send(res, 405, { ok: false, error: 'method not allowed' }, { Allow: 'POST' });
        }
        return await proxyChat(req, res, pathname);
      }

      return send(res, 404, { ok: false, error: 'not found' });
    } catch (e) {
      if (!res.headersSent) return send(res, 500, { ok: false, error: e.message });
      if (!res.writableEnded) res.destroy(e);
    }
  });

  function stop() {
    shuttingDown = true;
    if (beatTimer) {
      clearTimeout(beatTimer);
      beatTimer = null;
    }
    return new Promise((resolve) => {
      if (!server.listening) return resolve();
      if (typeof server.closeIdleConnections === 'function') {
        server.closeIdleConnections();
      }
      server.close(() => resolve());
    });
  }

  function start({ enableHeartbeat = true, installSignals = true } = {}) {
    return new Promise((resolve, reject) => {
      const onError = (err) => reject(err);
      server.once('error', onError);
      server.listen(cfg.port, cfg.host, () => {
        server.off('error', onError);
        const addr = server.address();
        const boundPort = typeof addr === 'object' && addr ? addr.port : cfg.port;
        log(
          `axzora-node ${VERSION} role=${cfg.role} on ${cfg.host}:${boundPort}; registries: ${cfg.registries.join(', ')}`
        );
        if (enableHeartbeat) {
          runBeat();
        }
        if (installSignals) {
          const shutdown = (sig) => {
            if (shuttingDown) return;
            log(`received ${sig}, shutting down`);
            const forceTimer = setTimeout(() => process.exit(0), 5000);
            forceTimer.unref();
            stop().finally(() => process.exit(0));
          };
          process.once('SIGTERM', () => shutdown('SIGTERM'));
          process.once('SIGINT', () => shutdown('SIGINT'));
        }
        resolve(server);
      });
    });
  }

  return {
    server,
    cfg,
    checkAi,
    health,
    beat,
    battery,
    address,
    getBusy: () => busy,
    getAiState: () => aiState,
    start,
    stop,
  };
}

if (require.main === module) {
  const cfg = loadCfg();
  const agent = createAgent(cfg);
  agent.start().catch((err) => {
    console.error(err.message || err);
    process.exit(1);
  });
}

module.exports = {
  VERSION,
  parsePort,
  parseHeartbeatSec,
  loadCfg,
  isPrivateLanIp,
  isTailscaleIp,
  parseTermuxBattery,
  isAuthorized,
  pickBackend,
  readBody,
  createAgent,
};
