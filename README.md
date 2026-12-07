# axzora-node — Mr Happy device cluster

Turn an old Android phone or tablet into an always-on node that Mr Happy
(AxzoraOS) sends work to. Runs in [Termux](https://f-droid.org/packages/com.termux/).

## Install (one command in Termux)

```sh
# AI node: llama.cpp + Qwen2.5 (0.5B under 3.5 GB RAM, else 1.5B), OpenAI-compatible
curl -fsSL https://raw.githubusercontent.com/axzoraharry/axzora-node/main/install.sh | bash -s -- --role ai --token YOUR_NODE_TOKEN

# Health node: Google MedGemma 2 E4B for health Q&A (5.65 GB download, needs 10 GB+ RAM)
curl -fsSL https://raw.githubusercontent.com/axzoraharry/axzora-node/main/install.sh | bash -s -- --role ai --model medgemma --token-file ~/axzora-server/config/node_token

# Server node: runs axzora-server on :8800 (needs `gh auth login` first, the repo is private)
curl -fsSL https://raw.githubusercontent.com/axzoraharry/axzora-node/main/install.sh | bash -s -- --role server --token YOUR_NODE_TOKEN

# Screen / spare node: just the agent
curl -fsSL https://raw.githubusercontent.com/axzoraharry/axzora-node/main/install.sh | bash -s -- --role screen --token YOUR_NODE_TOKEN
```

The token is the cluster token in the private axzora-server repo,
`config/node_token`. On a phone that already has `~/axzora-server`, `--token`
can be left out: the installer reads it from there.

Other options: `--name "Old Tab"`, `--model auto|0.5b|1.5b|medgemma|medgemma-only`, `--registry URL`
(repeatable, default https://axzora-server-k39z.onrender.com), `--port 8700`.

## What it sets up

- `~/.axzora-node/agent.js` on :8700 — `GET /health` (battery, RAM, CPU, role,
  busy, models); for AI nodes `POST /v1/chat/completions` proxied to
  `llama-server` on 127.0.0.1:8780.
- Registers and heartbeats every 30 s to the registry with its Tailscale
  (100.x) address when the Tailscale app is connected, else its LAN address.
- `supervise.sh` restarts anything that dies; `termux-wake-lock`;
  `~/.termux/boot/axzora-node.sh` starts it after a reboot (needs Termux:Boot).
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

1. Install the **Tailscale** app and sign in to the same tailnet as your main phone.
2. Settings › Apps › Termux (and Tailscale) › Battery › **Unrestricted**.
3. Install **Termux:Boot** (F-Droid) and open it once.
4. Leave it on a charger.
5. Optional: **Termux:API** (F-Droid) for battery/temperature.

## MedGemma (health model)

`--model medgemma` adds [MedGemma 2 E4B](https://huggingface.co/google/medgemma-2-E4B-it)
(Google, Gemma 4 based, released 2026-12-03) using the `ggml-org` Q4_K_M GGUF
(5.65 GB, sha256 checked). It is text-only here (no vision/audio files are downloaded).

- **RAM:** about 9 GB resident once loaded, so the installer refuses below 10 GB
  of total RAM (`--force-model` overrides). It also needs ~7 GB of free storage.
- **One node, two models:** with 12 GB+ RAM, Qwen2.5 1.5B is kept beside it
  (two `llama-server`s, ports 8780 and 8781; the agent routes on the request's
  `model`). `--model medgemma-only` skips Qwen. Below 12 GB it is MedGemma only.
- `/health` lists `models` (including `medgemma-2-e4b-it-q4_k_m`) and `topics: ["health"]`.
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
