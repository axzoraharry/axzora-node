# axzora-node — Mr Happy device cluster

Turn an old Android phone or tablet into an always-on node that Mr Happy
(AxzoraOS) sends work to. Runs in [Termux](https://f-droid.org/packages/com.termux/).

## Install (one command in Termux)

Pin a specific release tag or commit SHA instead of mutable `main` (recommended),
or download and inspect `install.sh` before running it:

```sh
# Recommended: pin to a commit SHA or release tag and use --token-file
REF=<commit-sha-or-tag>
curl -fsSL "https://raw.githubusercontent.com/axzoraharry/axzora-node/${REF}/install.sh" -o install.sh
less install.sh   # inspect before running
bash install.sh --ref "$REF" --role ai --token-file ~/axzora-server/config/node_token
```

Or install directly by role (replace `<commit-sha-or-tag>` with a pinned tag or
commit SHA, or `main` if you intentionally want the latest branch tip):

```sh
REF=<commit-sha-or-tag>

# AI node: llama.cpp + Qwen2.5 (0.5B under 3.5 GB RAM, else 1.5B), OpenAI-compatible
curl -fsSL "https://raw.githubusercontent.com/axzoraharry/axzora-node/${REF}/install.sh" \
  | bash -s -- --ref "$REF" --role ai --token-file ~/axzora-server/config/node_token

# Health node: Google MedGemma 2 E4B for health Q&A (5.65 GB download, needs 10 GB+ RAM)
curl -fsSL "https://raw.githubusercontent.com/axzoraharry/axzora-node/${REF}/install.sh" \
  | bash -s -- --ref "$REF" --role ai --model medgemma --token-file ~/axzora-server/config/node_token

# Server node: runs axzora-server on :8800 (needs `gh auth login` first, the repo is private)
curl -fsSL "https://raw.githubusercontent.com/axzoraharry/axzora-node/${REF}/install.sh" \
  | bash -s -- --ref "$REF" --role server --token-file ~/axzora-server/config/node_token

# Screen / spare node: just the agent
curl -fsSL "https://raw.githubusercontent.com/axzoraharry/axzora-node/${REF}/install.sh" \
  | bash -s -- --ref "$REF" --role screen --token-file ~/axzora-server/config/node_token
```

### Cluster token

Prefer `--token-file <path>` over `--token <value>` so the cluster token does not
appear in shell history or process listings (`ps`). On a phone that already has
`~/axzora-server/config/node_token` (or an existing `~/.axzora-node/token`), you
can omit both flags and the installer reads the token automatically. Token and
config files are stored with `0600` permissions.

### Installer options

- `--role ai|server|screen` — node role (default `screen`).
- `--ref REF` — git tag, branch, or commit SHA to fetch `agent.js` from (default `main`; sets the download base to `https://raw.githubusercontent.com/axzoraharry/axzora-node/${REF}` unless `AXZORA_NODE_RAW` is explicitly set).
- `--token-file F` — read the cluster token from a file (preferred).
- `--token T` — pass the cluster token directly (avoid on shared shells).
- `--name N` — display name (default: Android device model / hostname).
- `--model auto|0.5b|1.5b|medgemma|medgemma-only` — AI model selection (default `auto`).
- `--force-model` — skip the MedGemma RAM check (may crash the device).
- `--registry URL` — registry URL (repeatable; default `https://axzora-server-k39z.onrender.com`). Only `https://` and loopback `http://` URLs are allowed unless `--allow-insecure-registry` is passed.
- `--allow-insecure-registry` — opt in to non-loopback `http://` `--registry` URLs.
- `--allow-insecure-raw` — opt in to an `http://` `AXZORA_NODE_RAW` base URL (or set `AXZORA_NODE_ALLOW_INSECURE_RAW=1`).
- `--host H` — HTTP bind address for `agent.js` (default `127.0.0.1`; pass your Tailscale IP, LAN IP, or `0.0.0.0` to accept cluster traffic from other devices; also configurable via `"host"` in `~/.axzora-node/config.json` or `AXZORA_NODE_HOST`).
- `--port P` — agent HTTP port, `1..65535` (default `8700`).
- `--llama-port P` — base `llama-server` loopback port, `1..65535` (default `8780`).
- `--no-pkg` — skip Termux `pkg` installs (for testing off Termux).
- `--no-start` — install and configure without starting services.

## Security & authentication

- **Bearer authentication:** When a cluster token is configured, every endpoint
  (`GET /health`, `GET /v1/models`, `POST /v1/chat/completions`) requires
  `Authorization: Bearer <token>` verified with constant-time comparison
  (`crypto.timingSafeEqual`). Missing or invalid tokens receive `401 Unauthorized`.
- **Fail closed:** If no token is configured, `/v1/*` endpoints fail closed with
  `503 Service Unavailable`, and `/health` returns only minimal liveness metadata.
- **Loopback bind by default:** `agent.js` binds to `127.0.0.1` by default. To
  serve requests from your cluster over Tailscale or LAN, explicitly bind with
  `--host <tailscale-ip>` (recommended) or `--host 0.0.0.0`, or set
  `AXZORA_NODE_HOST`.
- **No wildcard CORS:** Wildcard `Access-Control-Allow-Origin: *` and
  `Access-Control-Allow-Headers: *` headers are never emitted.
- **Verified downloads:** MedGemma downloads fail closed on byte size and
  SHA-256 verification (requires `sha256sum` or `shasum`).

## What it sets up

- `~/.axzora-node/agent.js` (default `127.0.0.1:8700`):
  - `GET /health` — battery, RAM, CPU, role, busy count, ready models, and per-backend readiness.
  - `GET /v1/models` — (role `ai`) lists only models currently loaded and ready on local `llama-server` backends.
  - `POST /v1/chat/completions` — (role `ai`) proxies OpenAI-compatible chat requests to the matching ready `llama-server` on `127.0.0.1:8780+`. General chat requests never fall back onto `health`-tagged MedGemma backends.
- Registers and heartbeats every 30 s to the registry with its Tailscale
  (`100.64.0.0/10`) address when Tailscale is connected, else its RFC 1918 LAN address.
- `supervise.sh` tracks managed PIDs in `~/.axzora-node/run/*.pid`, restarts
  processes that exit, and rotates logs in place via copy-truncate; `stop.sh`
  stops the supervisor, agent, `axzora-server`, and all managed `llama-server` PIDs.
- On Termux, sets `termux-wake-lock` and creates `~/.termux/boot/axzora-node.sh`
  for auto-start after reboot (needs Termux:Boot).
- `axzora-node status | logs | restart | stop`.

## Live install status

The installer reports what it is doing to every registry
(`POST /nodes/status`, same cluster token): the stage (start, packages, agent,
download, verify, configure, starting, loading, done, failed), the model
download percentage every 5 %, and any error. The Devices screen in AxzoraOS
(18.56+) shows it per device, and `GET /nodes` returns it as `install`. It is
best-effort: if no registry answers, the install carries on (it stops trying
after three misses in a row), and nothing is sent without a token.

## Keep it always on

1. Install the **Tailscale** app and sign in to the same tailnet as your main phone, then install with `--host <your-tailscale-ip>` (or set `AXZORA_NODE_HOST`).
2. Settings › Apps › Termux (and Tailscale) › Battery › **Unrestricted**.
3. Install **Termux:Boot** (F-Droid) and open it once.
4. Leave it on a charger.
5. Optional: **Termux:API** (F-Droid) for battery/temperature.

## MedGemma (health model)

`--model medgemma` adds [MedGemma 2 E4B](https://huggingface.co/google/medgemma-2-E4B-it)
(Google, Gemma 4 based, released 2026-12-03) using the `ggml-org` Q4_K_M GGUF
(5.65 GB, size + SHA-256 verified fail-closed). It is text-only here (no vision/audio files are downloaded).

- **RAM:** about 9 GB resident once loaded, so the installer refuses below 10 GB
  of total RAM (`--force-model` overrides). It also needs ~7 GB of free storage.
- **One node, two models:** with `>= 11000 MB` reported RAM (Android 12 GB
  devices report ~11.2–11.6 GB usable in `/proc/meminfo`), Qwen2.5 1.5B is kept
  beside it (two `llama-server`s, ports 8780 and 8781; the agent routes on the
  request's `model`). `--model medgemma-only` skips Qwen. Below 11000 MB it is
  MedGemma only.
- `/health` lists only ready `models` (including `medgemma-2-e4b-it-q4_k_m` once
  loaded) and `topics: ["health"]`.
- Runs with `--reasoning off`; with thinking on, MedGemma spends hundreds of
  tokens before answering, which is far too slow on a phone.
- Needs a llama.cpp with Gemma 4 support (April 2026 or later). The installer
  runs `pkg upgrade llama-cpp` on Termux first.
- The registry (axzora-server) sends `/ai/chat` with `"topic":"health"` to such a node.

### Licence

MedGemma is not Apache/MIT. It is governed by the
[Health AI Developer Foundations Terms of Use](https://developers.google.com/health-ai-developer-foundations/terms)
and its [Prohibited Use Policy](https://developers.google.com/health-ai-developer-foundations/prohibited-use-policy).
In short: no Clinical Use (diagnosis or treatment of patients), nothing that could
make Google a medical-device manufacturer, and anyone you give the model or a
hosted API to must get the same restrictions. Answers can be wrong; it is for
general information only. The installer writes `models/NOTICE-medgemma.txt` with the
required notice.
