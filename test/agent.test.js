'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const http = require('node:http');
const net = require('node:net');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { execFileSync, spawnSync } = require('node:child_process');

const {
  parsePort,
  parseHeartbeatSec,
  loadCfg,
  isPrivateLanIp,
  isTailscaleIp,
  parseTermuxBattery,
  isAuthorized,
  pickBackend,
  createAgent,
} = require('../agent.js');

const REPO_ROOT = path.resolve(__dirname, '..');
const INSTALL_SH = path.join(REPO_ROOT, 'install.sh');

function startMockServer(handler) {
  return new Promise((resolve) => {
    const srv = http.createServer(handler);
    srv.listen(0, '127.0.0.1', () => {
      const { port } = srv.address();
      resolve({
        server: srv,
        port,
        url: `http://127.0.0.1:${port}`,
        close: () =>
          new Promise((r) => {
            if (typeof srv.closeAllConnections === 'function') srv.closeAllConnections();
            srv.close(() => r());
          }),
      });
    });
  });
}

function httpRequest({ port, host = '127.0.0.1', method = 'GET', reqPath = '/', headers = {}, body = null }) {
  return new Promise((resolve, reject) => {
    const req = http.request({ host, port, method, path: reqPath, headers }, (res) => {
      const chunks = [];
      res.on('data', (c) => chunks.push(c));
      res.on('end', () => {
        const text = Buffer.concat(chunks).toString('utf8');
        let json = null;
        try {
          json = JSON.parse(text);
        } catch {
          /* non-JSON */
        }
        resolve({ status: res.statusCode, headers: res.headers, text, json });
      });
    });
    req.on('error', reject);
    if (body !== null) req.write(body);
    req.end();
  });
}

function makeTempDir(prefix = 'axzora-test-') {
  return fs.mkdtempSync(path.join(os.tmpdir(), prefix));
}

// ---- Unit tests: validation, IP regex, battery, auth, pickBackend ----------

test('RFC 1918 LAN IP regex and Tailscale IP regex', () => {
  assert.equal(isPrivateLanIp('172.217.16.14'), false);
  assert.equal(isPrivateLanIp('172.15.0.1'), false);
  assert.equal(isPrivateLanIp('172.32.0.1'), false);
  assert.equal(isPrivateLanIp('192.1680.1.1'), false);
  assert.equal(isPrivateLanIp('8.8.8.8'), false);

  assert.equal(isPrivateLanIp('172.16.0.1'), true);
  assert.equal(isPrivateLanIp('172.20.5.9'), true);
  assert.equal(isPrivateLanIp('172.31.255.254'), true);
  assert.equal(isPrivateLanIp('192.168.1.42'), true);
  assert.equal(isPrivateLanIp('10.0.0.5'), true);

  assert.equal(isTailscaleIp('100.64.0.1'), true);
  assert.equal(isTailscaleIp('100.127.255.254'), true);
  assert.equal(isTailscaleIp('100.63.255.254'), false);
  assert.equal(isTailscaleIp('100.128.0.1'), false);
});

test('parsePort and parseHeartbeatSec validation', () => {
  assert.equal(parsePort(undefined), 8700);
  assert.equal(parsePort('1'), 1);
  assert.equal(parsePort('65535'), 65535);
  for (const bad of [0, -1, 65536, '0', '65536', '8700;id', 'abc', '87.5']) {
    assert.throws(() => parsePort(bad), /invalid port/);
  }

  assert.equal(parseHeartbeatSec(undefined), 30);
  assert.equal(parseHeartbeatSec(5), 5);
  for (const bad of [0, 4, -5, 'abc', NaN, Infinity]) {
    assert.throws(() => parseHeartbeatSec(bad), /invalid heartbeatSec/);
  }
});

test('loadCfg defaults host to 127.0.0.1 and honors AXZORA_NODE_HOST', () => {
  const dir = makeTempDir();
  try {
    const cfg1 = loadCfg({ dir, env: {} });
    assert.equal(cfg1.host, '127.0.0.1');
    const cfg2 = loadCfg({ dir, env: { AXZORA_NODE_HOST: '100.64.1.2' } });
    assert.equal(cfg2.host, '100.64.1.2');
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test('parseTermuxBattery handles undefined/UNPLUGGED/plugged accurately', () => {
  assert.equal(
    parseTermuxBattery({ percentage: 75, status: 'DISCHARGING', plugged: undefined, temperature: 31 }).charging,
    false
  );
  assert.equal(
    parseTermuxBattery({ percentage: 75, status: 'DISCHARGING', plugged: 'UNPLUGGED', temperature: 31 }).charging,
    false
  );
  assert.equal(
    parseTermuxBattery({ percentage: 75, status: 'DISCHARGING', plugged: 'PLUGGED_AC', temperature: 31 }).charging,
    true
  );
  assert.equal(
    parseTermuxBattery({ percentage: 100, status: 'FULL', plugged: 'UNPLUGGED', temperature: 29 }).charging,
    true
  );
});

test('isAuthorized uses timing-safe Bearer verification', () => {
  assert.equal(isAuthorized({ headers: {} }, 'secret-token'), false);
  assert.equal(isAuthorized({ headers: { authorization: 'Basic abc' } }, 'secret-token'), false);
  assert.equal(isAuthorized({ headers: { authorization: 'Bearer wrong' } }, 'secret-token'), false);
  assert.equal(isAuthorized({ headers: { authorization: 'Bearer secret-tokeX' } }, 'secret-token'), false);
  assert.equal(isAuthorized({ headers: { authorization: 'Bearer secret-token' } }, 'secret-token'), true);
  assert.equal(isAuthorized({ headers: { authorization: 'bearer secret-token' } }, 'secret-token'), true);
  assert.equal(isAuthorized({ headers: { authorization: 'Bearer secret-token' } }, ''), false);
});

test('pickBackend never routes general chat onto health-tagged MedGemma', () => {
  const qwen = { url: 'http://127.0.0.1:8780', ids: ['qwen2.5-1.5b-instruct-q4_k_m'], ready: true, tags: [] };
  const qwenDown = { ...qwen, ready: false };
  const med = { url: 'http://127.0.0.1:8781', ids: ['medgemma-2-e4b-it-q4_k_m'], ready: true, tags: ['health'] };

  // Only MedGemma ready -> general chat must NOT fall back to MedGemma
  assert.equal(pickBackend('', [med]), null);
  assert.equal(pickBackend(undefined, [med]), null);
  assert.equal(pickBackend('qwen2.5', [med]), null);
  assert.equal(pickBackend('gpt-4', [med]), null);
  // Explicit MedGemma request works
  assert.equal(pickBackend('medgemma', [med]), med);
  assert.equal(pickBackend('medgemma-2-e4b-it-q4_k_m', [med]), med);

  // Qwen down + MedGemma ready -> general chat returns null
  assert.equal(pickBackend('', [qwenDown, med]), null);
  assert.equal(pickBackend('medgemma', [qwenDown, med]), med);

  // Both ready -> general goes to Qwen, health goes to MedGemma
  assert.equal(pickBackend('', [qwen, med]), qwen);
  assert.equal(pickBackend('medgemma', [qwen, med]), med);

  // Only Qwen ready -> health request does NOT fall back to Qwen
  assert.equal(pickBackend('medgemma', [qwen]), null);
  assert.equal(pickBackend('health', [qwen]), null);
});

// ---- Live HTTP server tests ------------------------------------------------

test('Bearer auth, no wildcard CORS, fail-closed unconfigured mode', async () => {
  const token = 'test-cluster-token-12345';
  const agent = createAgent(
    {
      id: 'node-test',
      name: 'Test Node',
      role: 'ai',
      host: '127.0.0.1',
      port: 0,
      llamaUrl: 'http://127.0.0.1:1',
      model: 'qwen',
      backends: [{ url: 'http://127.0.0.1:1', model: 'qwen', tags: [] }],
      registries: [],
      advertise: '127.0.0.1',
      token,
      heartbeatSec: 30,
    },
    { log: () => {} }
  );

  await agent.start({ enableHeartbeat: false, installSignals: false });
  const port = agent.server.address().port;
  try {
    // Unauthenticated requests -> 401 and NO wildcard CORS
    const r1 = await httpRequest({ port, reqPath: '/health' });
    assert.equal(r1.status, 401);
    assert.equal(r1.headers['access-control-allow-origin'], undefined);
    assert.equal(r1.headers['access-control-allow-headers'], undefined);
    assert.equal(r1.headers['www-authenticate'], 'Bearer');

    const r2 = await httpRequest({ port, reqPath: '/v1/models' });
    assert.equal(r2.status, 401);
    assert.equal(r2.headers['access-control-allow-origin'], undefined);

    const r3 = await httpRequest({
      port,
      method: 'OPTIONS',
      reqPath: '/v1/chat/completions',
    });
    assert.equal(r3.status, 401);
    assert.equal(r3.headers['access-control-allow-origin'], undefined);
    assert.equal(r3.headers['access-control-allow-headers'], undefined);

    // Authenticated requests -> 200 and NO wildcard CORS
    const authHeaders = { Authorization: `Bearer ${token}` };
    const h = await httpRequest({ port, reqPath: '/health', headers: authHeaders });
    assert.equal(h.status, 200);
    assert.equal(h.json.ok, true);
    assert.equal(h.headers['access-control-allow-origin'], undefined);

    const m = await httpRequest({ port, reqPath: '/v1/models', headers: authHeaders });
    assert.equal(m.status, 200);
    assert.deepEqual(m.json, { object: 'list', data: [] });
    assert.equal(m.headers['access-control-allow-origin'], undefined);
  } finally {
    await agent.stop();
  }

  // Unconfigured token -> /v1/* fails closed with 503
  const unconfigured = createAgent(
    {
      id: 'node-unconf',
      name: 'Unconf',
      role: 'ai',
      host: '127.0.0.1',
      port: 0,
      llamaUrl: 'http://127.0.0.1:1',
      model: '',
      backends: [],
      registries: [],
      advertise: '127.0.0.1',
      token: '',
      heartbeatSec: 30,
    },
    { log: () => {} }
  );
  await unconfigured.start({ enableHeartbeat: false, installSignals: false });
  const uPort = unconfigured.server.address().port;
  try {
    const uModels = await httpRequest({ port: uPort, reqPath: '/v1/models' });
    assert.equal(uModels.status, 503);
    const uChat = await httpRequest({
      port: uPort,
      method: 'POST',
      reqPath: '/v1/chat/completions',
      body: JSON.stringify({ messages: [] }),
    });
    assert.equal(uChat.status, 503);
    const uHealth = await httpRequest({ port: uPort, reqPath: '/health' });
    assert.equal(uHealth.status, 200);
    assert.equal(uHealth.json.authConfigured, false);
  } finally {
    await unconfigured.stop();
  }
});

test('Malformed URL (GET //[) returns 400 without crashing the server', async () => {
  const token = 'tok-b2';
  const agent = createAgent(
    {
      id: 'node-b2',
      name: 'B2',
      role: 'screen',
      host: '127.0.0.1',
      port: 0,
      llamaUrl: 'http://127.0.0.1:1',
      model: '',
      backends: [],
      registries: [],
      advertise: '127.0.0.1',
      token,
      heartbeatSec: 30,
    },
    { log: () => {} }
  );
  await agent.start({ enableHeartbeat: false, installSignals: false });
  const port = agent.server.address().port;
  try {
    const rawResp = await new Promise((resolve, reject) => {
      const sock = net.connect(port, '127.0.0.1', () => {
        sock.write('GET //[ HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n');
      });
      const chunks = [];
      sock.on('data', (c) => chunks.push(c));
      sock.on('end', () => resolve(Buffer.concat(chunks).toString('utf8')));
      sock.on('error', reject);
    });
    assert.match(rawResp, /^HTTP\/1\.1 400 /);
    assert.match(rawResp, /bad request/i);

    // Server must still be alive and serving requests
    const after = await httpRequest({
      port,
      reqPath: '/health',
      headers: { Authorization: `Bearer ${token}` },
    });
    assert.equal(after.status, 200);
  } finally {
    await agent.stop();
  }
});

test('HTTP method enforcement (405) and non-string model validation (400)', async () => {
  const token = 'tok-methods';
  const agent = createAgent(
    {
      id: 'node-m',
      name: 'Methods',
      role: 'ai',
      host: '127.0.0.1',
      port: 0,
      llamaUrl: 'http://127.0.0.1:1',
      model: '',
      backends: [],
      registries: [],
      advertise: '127.0.0.1',
      token,
      heartbeatSec: 30,
    },
    { log: () => {} }
  );
  await agent.start({ enableHeartbeat: false, installSignals: false });
  const port = agent.server.address().port;
  const headers = { Authorization: `Bearer ${token}`, 'Content-Type': 'application/json' };
  try {
    const postModels = await httpRequest({ port, method: 'POST', reqPath: '/v1/models', headers, body: '{}' });
    assert.equal(postModels.status, 405);
    assert.equal(postModels.headers.allow, 'GET');

    const getChat = await httpRequest({ port, method: 'GET', reqPath: '/v1/chat/completions', headers });
    assert.equal(getChat.status, 405);
    assert.equal(getChat.headers.allow, 'POST');

    const postHealth = await httpRequest({ port, method: 'POST', reqPath: '/health', headers, body: '{}' });
    assert.equal(postHealth.status, 405);
    assert.equal(postHealth.headers.allow, 'GET');

    for (const badBody of [
      JSON.stringify({ model: 123 }),
      JSON.stringify({ model: ['medgemma'] }),
      JSON.stringify({ model: { id: 'x' } }),
      'not-json{',
      '[]',
    ]) {
      const r = await httpRequest({
        port,
        method: 'POST',
        reqPath: '/v1/chat/completions',
        headers,
        body: badBody,
      });
      assert.equal(r.status, 400);
    }
  } finally {
    await agent.stop();
  }
});

test('Oversized body cleanly returns HTTP 413 with Connection: close (no ECONNRESET)', async () => {
  const token = 'tok-413';
  const agent = createAgent(
    {
      id: 'node-413',
      name: '413',
      role: 'ai',
      host: '127.0.0.1',
      port: 0,
      llamaUrl: 'http://127.0.0.1:1',
      model: '',
      backends: [],
      registries: [],
      advertise: '127.0.0.1',
      token,
      heartbeatSec: 30,
    },
    { log: () => {}, maxBodyBytes: 64 * 1024 }
  );
  await agent.start({ enableHeartbeat: false, installSignals: false });
  const port = agent.server.address().port;
  try {
    // 1. With Content-Length header
    const big = Buffer.alloc(128 * 1024, 'a');
    const r1 = await httpRequest({
      port,
      method: 'POST',
      reqPath: '/v1/chat/completions',
      headers: {
        Authorization: `Bearer ${token}`,
        'Content-Type': 'application/json',
        'Content-Length': String(big.length),
      },
      body: big,
    });
    assert.equal(r1.status, 413);
    assert.equal(r1.headers.connection, 'close');
    assert.equal(r1.json.ok, false);

    // 2. Chunked streaming without Content-Length
    const r2 = await new Promise((resolve, reject) => {
      const req = http.request(
        {
          host: '127.0.0.1',
          port,
          method: 'POST',
          path: '/v1/chat/completions',
          headers: {
            Authorization: `Bearer ${token}`,
            'Content-Type': 'application/json',
            'Transfer-Encoding': 'chunked',
          },
        },
        (res) => {
          const chunks = [];
          res.on('data', (c) => chunks.push(c));
          res.on('end', () => {
            resolve({
              status: res.statusCode,
              headers: res.headers,
              json: JSON.parse(Buffer.concat(chunks).toString('utf8')),
            });
          });
        }
      );
      req.on('error', reject);
      // Send 2 x 40 KiB chunks (> 64 KiB limit)
      req.write(Buffer.alloc(40 * 1024, 'b'));
      req.write(Buffer.alloc(40 * 1024, 'c'));
      req.end();
    });
    assert.equal(r2.status, 413);
    assert.equal(r2.headers.connection, 'close');
    assert.equal(r2.json.ok, false);
  } finally {
    await agent.stop();
  }
});

test('Ready-only model advertisement, /v1/models refresh, MedGemma routing & CORS stripping', async () => {
  let medReady = false;
  let medChatCalls = 0;
  const mockMed = await startMockServer((req, res) => {
    if (req.url === '/v1/models') {
      if (!medReady) {
        res.writeHead(503, { 'Content-Type': 'application/json' });
        return res.end(JSON.stringify({ error: 'loading' }));
      }
      res.writeHead(200, { 'Content-Type': 'application/json' });
      return res.end(JSON.stringify({ data: [{ id: 'medgemma-2-e4b-it-q4_k_m' }] }));
    }
    if (req.url === '/v1/chat/completions') {
      medChatCalls += 1;
      res.writeHead(200, {
        'Content-Type': 'application/json',
        'Access-Control-Allow-Origin': '*',
      });
      return res.end(JSON.stringify({ id: 'chatcmpl-1', choices: [{ message: { content: 'ok' } }] }));
    }
    res.writeHead(404);
    res.end();
  });

  const token = 'tok-ai';
  const agent = createAgent(
    {
      id: 'node-ai',
      name: 'AI Node',
      role: 'ai',
      host: '127.0.0.1',
      port: 0,
      llamaUrl: mockMed.url,
      model: 'medgemma-2-e4b-it-q4_k_m',
      backends: [
        { url: 'http://127.0.0.1:1', model: 'qwen2.5-1.5b-instruct-q4_k_m', tags: [] },
        { url: mockMed.url, model: 'medgemma-2-e4b-it-q4_k_m', tags: ['health'] },
      ],
      registries: [],
      advertise: '127.0.0.1',
      token,
      heartbeatSec: 30,
    },
    { log: () => {} }
  );

  await agent.start({ enableHeartbeat: false, installSignals: false });
  const port = agent.server.address().port;
  const headers = { Authorization: `Bearer ${token}`, 'Content-Type': 'application/json' };
  try {
    // Both down -> models MUST be empty (never advertise unloaded backends!)
    const h0 = await httpRequest({ port, reqPath: '/health', headers });
    assert.equal(h0.status, 200);
    assert.equal(h0.json.aiReady, false);
    assert.deepEqual(h0.json.models, []);
    assert.equal(h0.json.backends.length, 2);
    assert.equal(h0.json.backends[1].ready, false);

    // Bring MedGemma up; /v1/models must refresh checkAi() and return ONLY MedGemma
    medReady = true;
    const m1 = await httpRequest({ port, reqPath: '/v1/models', headers });
    assert.equal(m1.status, 200);
    assert.deepEqual(m1.json.data, [{ id: 'medgemma-2-e4b-it-q4_k_m', object: 'model' }]);

    const h1 = await httpRequest({ port, reqPath: '/health', headers });
    assert.equal(h1.json.aiReady, true);
    assert.deepEqual(h1.json.models, ['medgemma-2-e4b-it-q4_k_m']);
    assert.deepEqual(h1.json.topics, ['health']);

    // General chat (no model) must NOT route onto MedGemma!
    const generalChat = await httpRequest({
      port,
      method: 'POST',
      reqPath: '/v1/chat/completions',
      headers,
      body: JSON.stringify({ messages: [{ role: 'user', content: 'hi' }] }),
    });
    assert.equal(generalChat.status, 503);
    assert.equal(medChatCalls, 0);

    // Explicit MedGemma chat succeeds and strips upstream wildcard CORS
    const medChat = await httpRequest({
      port,
      method: 'POST',
      reqPath: '/v1/chat/completions',
      headers,
      body: JSON.stringify({ model: 'medgemma', messages: [{ role: 'user', content: 'hi' }] }),
    });
    assert.equal(medChat.status, 200);
    assert.equal(medChat.json.id, 'chatcmpl-1');
    assert.equal(medChat.headers['access-control-allow-origin'], undefined);
    assert.equal(medChatCalls, 1);
    assert.equal(agent.getBusy(), 0);
  } finally {
    await agent.stop();
    await mockMed.close();
  }
});

// ---- install.sh validation, security & dry-run tests -----------------------

function runInstall(args, opts = {}) {
  return spawnSync('bash', [INSTALL_SH, ...args], {
    encoding: 'utf8',
    env: { ...process.env, ...(opts.env || {}) },
    cwd: opts.cwd || REPO_ROOT,
    input: opts.input,
  });
}

test('install.sh rejects invalid --port, --llama-port, --registry, AXZORA_NODE_RAW, and missing args', () => {
  for (const badPort of ['0', '65536', '-5', 'abc', '8700;id']) {
    const r = runInstall(['--port', badPort, '--no-pkg', '--no-start']);
    assert.equal(r.status, 2, `expected exit 2 for --port ${badPort}, got ${r.status}`);
  }
  for (const badLlama of ['0', '70000', 'xyz']) {
    const r = runInstall(['--llama-port', badLlama, '--no-pkg', '--no-start']);
    assert.equal(r.status, 2, `expected exit 2 for --llama-port ${badLlama}, got ${r.status}`);
  }

  // Non-loopback http:// registry rejected by default
  const rHttp = runInstall(['--registry', 'http://example.com', '--no-pkg', '--no-start']);
  assert.equal(rHttp.status, 2);
  assert.match(rHttp.stderr, /--allow-insecure-registry/);

  // Non-https AXZORA_NODE_RAW rejected by default
  const rRaw = runInstall(['--no-pkg', '--no-start'], {
    env: { AXZORA_NODE_RAW: 'http://evil.example.com' },
  });
  assert.equal(rRaw.status, 2);
  assert.match(rRaw.stderr, /AXZORA_NODE_RAW/);

  // Missing option arguments
  for (const flag of ['--role', '--ref', '--token', '--token-file', '--name', '--registry', '--model', '--host', '--port', '--llama-port']) {
    const r = runInstall([flag]);
    assert.equal(r.status, 2, `expected exit 2 for missing arg to ${flag}`);
    assert.match(r.stderr, /requires a value/);
  }
});

test('install.sh dry install writes safe JSON, 0600 files, copy-truncate logs, pidfiles, and no ~/.termux/boot off Termux', () => {
  const tmpHome = makeTempDir('axzora-home-');
  const tokFile = path.join(tmpHome, 'node_token');
  fs.writeFileSync(tokFile, '  my-secret-token-xyz \n', { mode: 0o600 });

  try {
    const r = runInstall(
      [
        '--role', 'screen',
        '--token-file', tokFile,
        '--name', 'Tab "1" \\ $(id)',
        '--registry', 'https://reg.example.com///',
        '--registry', 'http://127.0.0.1:8800/',
        '--host', '100.64.1.9',
        '--port', '8711',
        '--no-pkg',
        '--no-start',
      ],
      { env: { HOME: tmpHome, PREFIX: '' } }
    );
    assert.equal(r.status, 0, `install.sh failed:\nstdout: ${r.stdout}\nstderr: ${r.stderr}`);

    const dir = path.join(tmpHome, '.axzora-node');
    const cfgPath = path.join(dir, 'config.json');
    const tokenPath = path.join(dir, 'token');
    const authPath = path.join(dir, '.auth');

    // .auth must be deleted by EXIT trap
    assert.equal(fs.existsSync(authPath), false);

    // Permissions 0600 on config.json and token
    assert.equal(fs.statSync(cfgPath).mode & 0o777, 0o600);
    assert.equal(fs.statSync(tokenPath).mode & 0o777, 0o600);
    assert.equal(fs.readFileSync(tokenPath, 'utf8'), 'my-secret-token-xyz\n');

    // Safe JSON serialization
    const cfg = JSON.parse(fs.readFileSync(cfgPath, 'utf8'));
    assert.equal(cfg.name, 'Tab "1" \\ $(id)');
    assert.equal(cfg.host, '100.64.1.9');
    assert.equal(cfg.port, 8711);
    assert.deepEqual(cfg.registries, ['https://reg.example.com', 'http://127.0.0.1:8800']);

    // Not on Termux -> ~/.termux/boot must NOT exist
    assert.equal(fs.existsSync(path.join(tmpHome, '.termux', 'boot')), false);

    // Generated scripts syntax check & invariants
    for (const s of ['start.sh', 'supervise.sh', 'stop.sh']) {
      execFileSync('bash', ['-n', path.join(dir, s)]);
    }
    execFileSync('bash', ['-n', path.join(tmpHome, '.local', 'bin', 'axzora-node')]);

    const supervise = fs.readFileSync(path.join(dir, 'supervise.sh'), 'utf8');
    assert.match(supervise, /cat "\$f\.tmp" > "\$f" && rm -f "\$f\.tmp"/);
    assert.doesNotMatch(supervise, /mv "\$f\.tmp" "\$f"/);
    assert.match(supervise, /run\/supervise\.pid/);
    assert.match(supervise, /run\/agent\.pid/);

    const stopSh = fs.readFileSync(path.join(dir, 'stop.sh'), 'utf8');
    assert.match(stopSh, /run\/supervise\.pid/);
    assert.match(stopSh, /run\/\*\.pid/);
  } finally {
    fs.rmSync(tmpHome, { recursive: true, force: true });
  }
});

test('install.sh piped via stdin does NOT hijack $PWD/agent.js', () => {
  const tmpWork = makeTempDir('axzora-hijack-');
  const tmpHome = makeTempDir('axzora-hijack-home-');
  try {
    // Plant decoy agent.js and install.sh in CWD
    fs.writeFileSync(path.join(tmpWork, 'agent.js'), 'console.log("HIJACKED");\n');
    fs.writeFileSync(path.join(tmpWork, 'install.sh'), '# decoy\n');

    const scriptContent = fs.readFileSync(INSTALL_SH, 'utf8');
    const r = spawnSync('bash', ['-s', '--', '--role', 'screen', '--no-pkg', '--no-start'], {
      encoding: 'utf8',
      cwd: tmpWork,
      input: scriptContent,
      env: {
        ...process.env,
        HOME: tmpHome,
        PREFIX: '',
        // Unreachable HTTPS endpoint so curl fails instead of silently succeeding
        AXZORA_NODE_RAW: 'https://127.0.0.1:1',
      },
    });
    // Must fail attempting remote download, NOT copy decoy agent.js
    assert.notEqual(r.status, 0);
    const installedAgent = path.join(tmpHome, '.axzora-node', 'agent.js');
    assert.equal(fs.existsSync(installedAgent), false);
  } finally {
    fs.rmSync(tmpWork, { recursive: true, force: true });
    fs.rmSync(tmpHome, { recursive: true, force: true });
  }
});

test('install.sh jesc() truncates BEFORE escaping so trailing backslashes/quotes stay valid JSON', () => {
  const script = fs.readFileSync(INSTALL_SH, 'utf8');
  const match = script.match(/^jesc\(\)\s*\{[^\n]+\}/m);
  assert.ok(match, 'jesc() definition must exist in install.sh');
  const input = 'a'.repeat(279) + '\\"extra';
  const out = execFileSync('bash', ['-c', `${match[0]}; jesc "$1"`, '--', input], {
    encoding: 'utf8',
  });
  const parsed = JSON.parse(`"${out}"`);
  assert.equal(parsed, 'a'.repeat(279) + '\\');
});

test('proxy aborts upstream on client disconnect and keeps busy counter idempotent', async () => {
  let upstreamAborted = false;
  let upstreamGotChat = false;
  const mockBe = await startMockServer((req, res) => {
    if (req.url === '/v1/models') {
      res.writeHead(200, { 'Content-Type': 'application/json' });
      return res.end(JSON.stringify({ data: [{ id: 'qwen2.5-1.5b' }] }));
    }
    if (req.url === '/v1/chat/completions') {
      upstreamGotChat = true;
      req.on('close', () => {
        if (!res.writableEnded) upstreamAborted = true;
      });
      // Hold connection open to simulate slow inference
      res.writeHead(200, { 'Content-Type': 'text/event-stream' });
      res.write('data: partial\n\n');
    }
  });

  const token = 'tok-abort';
  const agent = createAgent(
    {
      id: 'node-abort',
      name: 'Abort',
      role: 'ai',
      host: '127.0.0.1',
      port: 0,
      llamaUrl: mockBe.url,
      model: 'qwen2.5-1.5b',
      backends: [{ url: mockBe.url, model: 'qwen2.5-1.5b', tags: [] }],
      registries: [],
      advertise: '127.0.0.1',
      token,
      heartbeatSec: 30,
    },
    { log: () => {} }
  );

  await agent.start({ enableHeartbeat: false, installSignals: false });
  const port = agent.server.address().port;
  try {
    await new Promise((resolve) => {
      const req = http.request(
        {
          host: '127.0.0.1',
          port,
          method: 'POST',
          path: '/v1/chat/completions',
          headers: { Authorization: `Bearer ${token}`, 'Content-Type': 'application/json' },
        },
        (res) => {
          res.once('data', () => {
            // Client disconnects mid-stream
            req.destroy();
            resolve();
          });
        }
      );
      req.on('error', () => {});
      req.end(JSON.stringify({ model: 'qwen2.5-1.5b', messages: [] }));
    });

    // Wait briefly for close propagation
    for (let i = 0; i < 20 && (!upstreamAborted || agent.getBusy() !== 0); i++) {
      await new Promise((r) => setTimeout(r, 25));
    }
    assert.equal(upstreamGotChat, true);
    assert.equal(upstreamAborted, true);
    assert.equal(agent.getBusy(), 0);
  } finally {
    await agent.stop();
    await mockBe.close();
  }
});

test('install.sh MedGemma readiness check requires ready===true in /health JSON', () => {
  const script = fs.readFileSync(INSTALL_SH, 'utf8');
  const m = script.match(/if curl_health[\s\S]*?node -e '([\s\S]*?)'; then/);
  assert.ok(m, 'MedGemma JSON readiness snippet must exist in install.sh');
  const checkCode = m[1];

  const notReady = spawnSync('node', ['-e', checkCode], {
    input: JSON.stringify({
      ok: true,
      models: [],
      backends: [{ model: 'medgemma-2-e4b-it-q4_k_m', ready: false, tags: ['health'] }],
    }),
  });
  assert.equal(notReady.status, 1, 'ready:false MedGemma must NOT pass readiness check');

  const ready = spawnSync('node', ['-e', checkCode], {
    input: JSON.stringify({
      ok: true,
      models: ['medgemma-2-e4b-it-q4_k_m'],
      backends: [{ model: 'medgemma-2-e4b-it-q4_k_m', ready: true, tags: ['health'] }],
    }),
  });
  assert.equal(ready.status, 0, 'ready:true MedGemma must pass readiness check');
});

function spawnAsync(cmd, args, opts = {}) {
  const { spawn } = require('node:child_process');
  return new Promise((resolve, reject) => {
    const child = spawn(cmd, args, {
      env: { ...process.env, ...(opts.env || {}) },
      cwd: opts.cwd || REPO_ROOT,
    });
    let stdout = '';
    let stderr = '';
    child.stdout.on('data', (c) => {
      stdout += c.toString('utf8');
    });
    child.stderr.on('data', (c) => {
      stderr += c.toString('utf8');
    });
    child.on('error', reject);
    child.on('close', (code) => resolve({ status: code, stdout, stderr }));
    if (opts.input !== undefined) child.stdin.write(opts.input);
    child.stdin.end();
  });
}

test('MedGemma tampered $MED_PATH + $MED_PATH.part with failed download deletes tampered file and does not register MedGemma', () => {
  const tmpHome = makeTempDir('axzora-med-bypass-');
  const fakeBin = makeTempDir('axzora-fakebin-');
  try {
    // Fake curl that always fails (simulates offline/dropped download without hitting network)
    const fakeCurl = path.join(fakeBin, 'curl');
    fs.writeFileSync(fakeCurl, '#!/usr/bin/env bash\nexit 7\n', { mode: 0o755 });

    const dir = path.join(tmpHome, '.axzora-node');
    const modelsDir = path.join(dir, 'models');
    fs.mkdirSync(modelsDir, { recursive: true });

    const medPath = path.join(modelsDir, 'medgemma-2-E4B-it-Q4_K_M.gguf');
    const partPath = `${medPath}.part`;
    fs.writeFileSync(medPath, 'tampered-evil-gguf-payload');
    fs.writeFileSync(partPath, 'partial-bytes');

    const r = runInstall(
      ['--role', 'ai', '--model', 'medgemma-only', '--force-model', '--no-pkg', '--no-start'],
      {
        env: {
          HOME: tmpHome,
          PREFIX: '',
          PATH: `${fakeBin}:${process.env.PATH}`,
        },
      }
    );
    assert.equal(r.status, 0, `install.sh failed:\nstdout: ${r.stdout}\nstderr: ${r.stderr}`);

    // Tampered file MUST be deleted
    assert.equal(fs.existsSync(medPath), false, 'tampered MedGemma file must be deleted');
    // NOTICE-medgemma.txt MUST NOT be created
    assert.equal(
      fs.existsSync(path.join(modelsDir, 'NOTICE-medgemma.txt')),
      false,
      'NOTICE-medgemma.txt must not be created for unverified model'
    );
    // config.json MUST NOT register MedGemma
    const cfg = JSON.parse(fs.readFileSync(path.join(dir, 'config.json'), 'utf8'));
    assert.deepEqual(cfg.backends, [], 'unverified MedGemma must not be registered in config.json');

    // Post-install hint references "host" in config.json, not AXZORA_NODE_HOST
    assert.match(r.stdout, /"host" in ~\/\.axzora-node\/config\.json/);
    assert.doesNotMatch(r.stdout, /AXZORA_NODE_HOST in ~\/\.axzora-node\/config\.json/);
  } finally {
    fs.rmSync(tmpHome, { recursive: true, force: true });
    fs.rmSync(fakeBin, { recursive: true, force: true });
  }
});

test('install.sh --ref validates refs, pins agent.js URL, and respects explicit AXZORA_NODE_RAW', () => {
  for (const badRef of ['', '../evil', 'a..b', 'bad ref', 'v1;id', '/leading', 'trailing/', 'a//b']) {
    const r = runInstall(['--ref', badRef, '--no-pkg', '--no-start']);
    assert.equal(r.status, 2, `expected exit 2 for invalid --ref "${badRef}", got ${r.status}`);
    assert.match(r.stderr, /--ref/);
  }

  const tmpWork = makeTempDir('axzora-ref-work-');
  const tmpHome = makeTempDir('axzora-ref-home-');
  const fakeBin = makeTempDir('axzora-ref-bin-');
  const urlLog = path.join(tmpWork, 'curl-urls.log');
  try {
    // Fake curl records all args and exits 22 so we verify exact pinned URL without network
    fs.writeFileSync(
      path.join(fakeBin, 'curl'),
      `#!/usr/bin/env bash\nprintf '%s\\n' "$*" >> ${JSON.stringify(urlLog)}\nexit 22\n`,
      { mode: 0o755 }
    );

    const scriptContent = fs.readFileSync(INSTALL_SH, 'utf8');
    const rPinned = spawnSync('bash', ['-s', '--', '--ref', 'v1.2.3-rc.1', '--role', 'screen', '--no-pkg', '--no-start'], {
      encoding: 'utf8',
      cwd: tmpWork,
      input: scriptContent,
      env: {
        ...process.env,
        HOME: tmpHome,
        PREFIX: '',
        PATH: `${fakeBin}:${process.env.PATH}`,
      },
    });
    assert.notEqual(rPinned.status, 0);
    const logged1 = fs.readFileSync(urlLog, 'utf8');
    assert.match(
      logged1,
      /https:\/\/raw\.githubusercontent\.com\/axzoraharry\/axzora-node\/v1\.2\.3-rc\.1\/agent\.js/
    );
    assert.doesNotMatch(logged1, /\/main\/agent\.js/);

    // Explicit AXZORA_NODE_RAW takes precedence over --ref
    fs.writeFileSync(urlLog, '');
    const rOverride = spawnSync('bash', ['-s', '--', '--ref', 'v1.2.3-rc.1', '--role', 'screen', '--no-pkg', '--no-start'], {
      encoding: 'utf8',
      cwd: tmpWork,
      input: scriptContent,
      env: {
        ...process.env,
        HOME: tmpHome,
        PREFIX: '',
        AXZORA_NODE_RAW: 'https://mirror.example.com/custom-ref',
        PATH: `${fakeBin}:${process.env.PATH}`,
      },
    });
    assert.notEqual(rOverride.status, 0);
    const logged2 = fs.readFileSync(urlLog, 'utf8');
    assert.match(logged2, /https:\/\/mirror\.example\.com\/custom-ref\/agent\.js/);
  } finally {
    fs.rmSync(tmpWork, { recursive: true, force: true });
    fs.rmSync(tmpHome, { recursive: true, force: true });
    fs.rmSync(fakeBin, { recursive: true, force: true });
  }
});

test('Token with quotes and backslashes works in axzora-node status and curl_health without truncation or header injection, and status preserves curl exit code', async () => {
  const nastyToken = 'tok"quote\\back\\n\\"X-Injected:1';
  const received = [];
  const srv = await startMockServer((req, res) => {
    received.push({ url: req.url, auth: req.headers.authorization, injected: req.headers['x-injected'] });
    res.writeHead(200, { 'Content-Type': 'application/json' });
    res.end(JSON.stringify({ ok: true }));
  });

  const tmpHome = makeTempDir('axzora-tok-esc-');
  const tokFile = path.join(tmpHome, 'node_token');
  fs.writeFileSync(tokFile, `${nastyToken}\n`, { mode: 0o600 });

  try {
    const installRes = runInstall(
      ['--role', 'screen', '--token-file', tokFile, '--port', String(srv.port), '--no-pkg', '--no-start'],
      { env: { HOME: tmpHome, PREFIX: '' } }
    );
    assert.equal(installRes.status, 0, `install.sh failed:\n${installRes.stderr}`);

    const cliPath = path.join(tmpHome, '.local', 'bin', 'axzora-node');
    const st = await spawnAsync(cliPath, ['status'], { env: { HOME: tmpHome, PREFIX: '' } });
    assert.equal(st.status, 0, `axzora-node status failed: ${st.stderr}`);
    assert.equal(JSON.parse(st.stdout.trim()).ok, true);
    assert.equal(received.length, 1);
    assert.equal(received[0].url, '/health');
    assert.equal(received[0].auth, `Bearer ${nastyToken}`);
    assert.equal(received[0].injected, undefined);

    // Also test curl_health() extracted directly from install.sh
    const script = fs.readFileSync(INSTALL_SH, 'utf8');
    const m = script.match(/curl_health\(\)\s*\{[\s\S]*?\n\}/);
    assert.ok(m, 'curl_health() definition must exist in install.sh');
    const ch = await spawnAsync(
      'bash',
      ['-c', `${m[0]}; TOKEN="$1"; curl_health "$2"`, '--', nastyToken, `${srv.url}/health`],
      {}
    );
    assert.equal(ch.status, 0, `curl_health failed: ${ch.stderr}`);
    assert.equal(JSON.parse(ch.stdout.trim()).ok, true);
    assert.equal(received.length, 2);
    assert.equal(received[1].auth, `Bearer ${nastyToken}`);
    assert.equal(received[1].injected, undefined);

    // Close server -> axzora-node status MUST preserve curl's non-zero exit code
    await srv.close();
    const stDown = await spawnAsync(cliPath, ['status'], { env: { HOME: tmpHome, PREFIX: '' } });
    assert.notEqual(stDown.status, 0, 'axzora-node status must preserve non-zero curl exit code');
  } finally {
    await srv.close().catch(() => {});
    fs.rmSync(tmpHome, { recursive: true, force: true });
  }
});

test('--host ::1 produces bracketed http://[::1]:<port>/health in generated axzora-node CLI', async () => {
  const tmpHome = makeTempDir('axzora-ipv6-');
  const fakeBin = makeTempDir('axzora-ipv6-bin-');
  const tokFile = path.join(tmpHome, 'node_token');
  fs.writeFileSync(tokFile, 'ipv6-token\n', { mode: 0o600 });

  // Live IPv6 ::1 server
  const ipv6Srv = await new Promise((resolve) => {
    const s = http.createServer((req, res) => {
      res.writeHead(200, { 'Content-Type': 'application/json' });
      res.end(JSON.stringify({ ok: true, auth: req.headers.authorization || null }));
    });
    s.listen(0, '::1', () => {
      const { port } = s.address();
      resolve({
        port,
        close: () =>
          new Promise((r) => {
            if (typeof s.closeAllConnections === 'function') s.closeAllConnections();
            s.close(() => r());
          }),
      });
    });
  });

  try {
    const r = runInstall(
      ['--role', 'screen', '--host', '::1', '--port', String(ipv6Srv.port), '--token-file', tokFile, '--no-pkg', '--no-start'],
      { env: { HOME: tmpHome, PREFIX: '' } }
    );
    assert.equal(r.status, 0, `install.sh failed:\n${r.stderr}`);

    const cliPath = path.join(tmpHome, '.local', 'bin', 'axzora-node');
    execFileSync('bash', ['-n', cliPath]);
    const cliText = fs.readFileSync(cliPath, 'utf8');
    assert.match(cliText, /HEALTH_URL_HOST='\[::1\]'/);

    // Verify exact URL argument passed to curl using a stubbed curl
    const argLog = path.join(tmpHome, 'curl-args.txt');
    fs.writeFileSync(
      path.join(fakeBin, 'curl'),
      `#!/usr/bin/env bash\nprintf '%s\\n' "$@" > ${JSON.stringify(argLog)}\nprintf '{"stub":true}'\n`,
      { mode: 0o755 }
    );
    const stubRun = await spawnAsync(cliPath, ['status'], {
      env: { HOME: tmpHome, PREFIX: '', PATH: `${fakeBin}:${process.env.PATH}` },
    });
    assert.equal(stubRun.status, 0);
    const args = fs.readFileSync(argLog, 'utf8').trim().split('\n');
    assert.ok(
      args.includes(`http://[::1]:${ipv6Srv.port}/health`),
      `expected http://[::1]:${ipv6Srv.port}/health in curl args, got: ${JSON.stringify(args)}`
    );

    // Verify live curl against ::1 succeeds end-to-end
    const liveRun = await spawnAsync(cliPath, ['status'], { env: { HOME: tmpHome, PREFIX: '' } });
    assert.equal(liveRun.status, 0, `live ::1 status failed: ${liveRun.stderr}`);
    const payload = JSON.parse(liveRun.stdout.trim());
    assert.equal(payload.ok, true);
    assert.equal(payload.auth, 'Bearer ipv6-token');
  } finally {
    await ipv6Srv.close().catch(() => {});
    fs.rmSync(tmpHome, { recursive: true, force: true });
    fs.rmSync(fakeBin, { recursive: true, force: true });
  }
});

test('early client disconnect during checkAi() does not dispatch upstream /v1/chat/completions', async () => {
  let chatCalls = 0;
  const mockBe = await startMockServer((req, res) => {
    if (req.url === '/v1/models') {
      setTimeout(() => {
        res.writeHead(200, { 'Content-Type': 'application/json' });
        res.end(JSON.stringify({ data: [{ id: 'qwen2.5-1.5b' }] }));
      }, 100);
      return;
    }
    if (req.url === '/v1/chat/completions') {
      chatCalls += 1;
      res.writeHead(200, { 'Content-Type': 'application/json' });
      res.end(JSON.stringify({ id: 'should-not-happen' }));
      return;
    }
    res.writeHead(404);
    res.end();
  });

  const token = 'tok-early-close';
  const agent = createAgent(
    {
      id: 'node-early',
      name: 'Early',
      role: 'ai',
      host: '127.0.0.1',
      port: 0,
      llamaUrl: mockBe.url,
      model: 'qwen2.5-1.5b',
      backends: [{ url: mockBe.url, model: 'qwen2.5-1.5b', tags: [] }],
      registries: [],
      advertise: '127.0.0.1',
      token,
      heartbeatSec: 30,
    },
    { log: () => {} }
  );

  await agent.start({ enableHeartbeat: false, installSignals: false });
  const port = agent.server.address().port;
  try {
    await new Promise((resolve) => {
      const req = http.request({
        host: '127.0.0.1',
        port,
        method: 'POST',
        path: '/v1/chat/completions',
        headers: { Authorization: `Bearer ${token}`, 'Content-Type': 'application/json' },
      });
      req.on('error', () => {});
      req.end(JSON.stringify({ model: 'qwen2.5-1.5b', messages: [] }));
      // Disconnect while checkAi() (100ms) is still in flight
      setTimeout(() => {
        req.destroy();
        resolve();
      }, 25);
    });

    await new Promise((r) => setTimeout(r, 200));
    assert.equal(chatCalls, 0, 'upstream inference must not be dispatched after early client disconnect');
    assert.equal(agent.getBusy(), 0);
  } finally {
    await agent.stop();
    await mockBe.close();
  }
});


