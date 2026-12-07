#!/usr/bin/env node
'use strict';
/**
 * axzora-node agent: turns an old Android phone/tablet (Termux) into a Mr Happy
 * cluster node. No npm dependencies.
 *
 *   GET  /health                 battery, RAM, CPU, role, busy, models
 *   POST /v1/chat/completions    (role ai) proxied to the local llama-server
 *   GET  /v1/models              (role ai) proxied
 *
 * Registers with every registry in config and heartbeats every 30 s, using the
 * Tailscale address when the Tailscale app is connected, else the LAN address.
 *
 * Config: ~/.axzora-node/config.json  (written by install.sh)
 */
const http = require('http');
const os = require('os');
const fs = require('fs');
const path = require('path');
const { execFile } = require('child_process');

const VERSION = '1.0.0';
const HOME = process.env.HOME || os.homedir();
const DIR = process.env.AXZORA_NODE_DIR || path.join(HOME, '.axzora-node');
const CFG_FILE = path.join(DIR, 'config.json');

function loadCfg() {
  let c = {};
  try { c = JSON.parse(fs.readFileSync(CFG_FILE, 'utf8')); } catch { /* defaults */ }
  let token = c.token || process.env.NODE_TOKEN || '';
  if (!token) { try { token = fs.readFileSync(path.join(DIR, 'token'), 'utf8').trim(); } catch { /* none */ } }
  return {
    id: c.id || `node-${os.hostname()}`,
    name: c.name || os.hostname(),
    role: c.role || 'screen',
    port: Number(process.env.AXZORA_NODE_PORT || c.port || 8700),
    llamaUrl: (c.llamaUrl || 'http://127.0.0.1:8780').replace(/\/+$/, ''),
    model: c.model || '',
    registries: (c.registries && c.registries.length ? c.registries : ['https://axzora-server-k39z.onrender.com'])
      .map((r) => r.replace(/\/+$/, '')),
    advertise: c.advertise || process.env.AXZORA_NODE_ADVERTISE || '',
    token,
    heartbeatSec: Number(c.heartbeatSec || 30),
  };
}
const cfg = loadCfg();
let busy = 0;
const started = Date.now();
const log = (...a) => console.log(new Date().toISOString(), ...a);

// ---- device facts ----------------------------------------------------------
function run(cmd, args, ms = 4000) {
  return new Promise((resolve) => {
    execFile(cmd, args, { timeout: ms }, (err, out) => resolve(err ? '' : String(out)));
  });
}

let batteryCache = { at: 0, v: { battery: -1, charging: null } };
async function battery() {
  if (Date.now() - batteryCache.at < 60000) return batteryCache.v;
  let v = { battery: -1, charging: null, tempC: null };
  // Termux:API app + `pkg install termux-api` gives the real numbers.
  const j = await run('termux-battery-status', [], 6000);
  try {
    const b = JSON.parse(j);
    v = { battery: b.percentage, charging: /CHARGING|FULL/i.test(b.status || '') || b.plugged !== 'UNPLUGGED', tempC: b.temperature };
  } catch {
    try {
      const base = '/sys/class/power_supply/battery';
      v.battery = Number(fs.readFileSync(`${base}/capacity`, 'utf8').trim());
      v.charging = /Charging|Full/i.test(fs.readFileSync(`${base}/status`, 'utf8'));
    } catch { /* not readable on this phone */ }
  }
  batteryCache = { at: Date.now(), v };
  return v;
}

function memory() {
  try {
    const m = fs.readFileSync('/proc/meminfo', 'utf8');
    const kb = (k) => Number((m.match(new RegExp(`^${k}:\\s+(\\d+)`, 'm')) || [])[1] || 0);
    return { ramTotalMb: Math.round(kb('MemTotal') / 1024), ramFreeMb: Math.round((kb('MemAvailable') || kb('MemFree')) / 1024) };
  } catch {
    return { ramTotalMb: Math.round(os.totalmem() / 1048576), ramFreeMb: Math.round(os.freemem() / 1048576) };
  }
}

function cpu() {
  const load = os.loadavg()[0];
  return { cpuLoad: Math.round(load * 100) / 100, cpus: (os.cpus() || []).length || 1 };
}

/** Tailscale (100.64/10) first, then a private LAN address. */
async function address() {
  if (cfg.advertise) return { addr: cfg.advertise, network: 'manual' };
  const found = [];
  try {
    for (const [ifn, list] of Object.entries(os.networkInterfaces())) {
      for (const a of list || []) if (a.family === 'IPv4' && !a.internal) found.push({ ifn, ip: a.address });
    }
  } catch { /* Android may refuse */ }
  if (!found.length) {
    const out = await run('ip', ['-4', '-o', 'addr', 'show']);
    for (const line of out.split('\n')) {
      const m = line.match(/^\d+:\s+(\S+)\s+inet\s+([\d.]+)/);
      if (m && m[2] !== '127.0.0.1') found.push({ ifn: m[1], ip: m[2] });
    }
  }
  const ts = found.find((f) => /^100\.(6[4-9]|[7-9]\d|1[01]\d|12[0-7])\./.test(f.ip));
  if (ts) return { addr: ts.ip, network: 'tailscale' };
  const lan = found.find((f) => /^(192\.168|10\.|172\.(1[6-9]|2\d|3[01]))/.test(f.ip)) || found[0];
  return lan ? { addr: lan.ip, network: 'lan' } : { addr: '127.0.0.1', network: 'none' };
}

let aiState = { ready: false, models: [] };
async function checkAi() {
  if (cfg.role !== 'ai') return;
  try {
    const r = await fetch(`${cfg.llamaUrl}/v1/models`, { signal: AbortSignal.timeout(3000) });
    const j = await r.json();
    const models = (j.data || []).map((m) => path.basename(String(m.id || ''))).filter(Boolean);
    const was = aiState.ready;
    aiState = { ready: r.ok, models: models.length ? models : [cfg.model || 'local'] };
    // Tell the registries straight away when the model finishes loading,
    // rather than leaving the node marked not-ready until the next beat.
    if (r.ok && !was && registered.size) setTimeout(beat, 100);
  } catch { aiState = { ready: false, models: cfg.model ? [cfg.model] : [] }; }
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
    model: cfg.model || undefined,
    uptimeSec: Math.round((Date.now() - started) / 1000),
    ...(await battery()),
    ...memory(),
    ...cpu(),
  };
}

// ---- registry --------------------------------------------------------------
const registered = new Set();
async function beat() {
  if (!cfg.token) { log('no token: set one with install.sh --token, not registering'); return; }
  const h = await health();
  for (const reg of cfg.registries) {
    const ep = registered.has(reg) ? 'heartbeat' : 'register';
    try {
      const r = await fetch(`${reg}/nodes/${ep}`, {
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

// ---- HTTP ------------------------------------------------------------------
function send(res, status, body) {
  res.writeHead(status, { 'Content-Type': 'application/json', 'Access-Control-Allow-Origin': '*' });
  res.end(JSON.stringify(body));
}

function proxy(req, res, pathname) {
  busy += 1;
  const done = () => { busy = Math.max(0, busy - 1); };
  const target = new URL(cfg.llamaUrl + pathname);
  const up = http.request({
    hostname: target.hostname, port: target.port, path: target.pathname, method: req.method,
    headers: { 'content-type': req.headers['content-type'] || 'application/json' },
    timeout: 300000,
  }, (r) => {
    res.writeHead(r.statusCode || 502, { ...r.headers, 'access-control-allow-origin': '*' });
    r.pipe(res);
    r.on('end', done);
    r.on('error', done);
  });
  up.on('timeout', () => up.destroy(new Error('timeout')));
  up.on('error', (e) => { done(); if (!res.headersSent) send(res, 502, { ok: false, error: `ai backend: ${e.message}` }); });
  req.pipe(up);
}

const server = http.createServer(async (req, res) => {
  const url = new URL(req.url, 'http://x');
  if (req.method === 'OPTIONS') {
    res.writeHead(204, { 'Access-Control-Allow-Origin': '*', 'Access-Control-Allow-Headers': '*' });
    return res.end();
  }
  try {
    if (url.pathname === '/health' || url.pathname === '/') return send(res, 200, await health());
    if (cfg.role === 'ai' && (url.pathname === '/v1/chat/completions' || url.pathname === '/v1/models')) {
      return proxy(req, res, url.pathname);
    }
    return send(res, 404, { ok: false, error: 'not found' });
  } catch (e) {
    return send(res, 500, { ok: false, error: e.message });
  }
});

server.listen(cfg.port, '0.0.0.0', () => {
  log(`axzora-node ${VERSION} role=${cfg.role} on :${cfg.port}; registries: ${cfg.registries.join(', ')}`);
  beat();
  setInterval(beat, cfg.heartbeatSec * 1000);
});
process.on('SIGTERM', () => process.exit(0));
