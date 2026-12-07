# axzora-node — Mr Happy device cluster

Turn an old Android phone or tablet into an always-on node that Mr Happy
(AxzoraOS) sends work to. Runs in [Termux](https://f-droid.org/packages/com.termux/).

## Install (one command in Termux)

```sh
# AI node: llama.cpp + Qwen2.5 (0.5B under 3.5 GB RAM, else 1.5B), OpenAI-compatible
curl -fsSL https://raw.githubusercontent.com/axzoraharry/axzora-node/main/install.sh | bash -s -- --role ai --token YOUR_NODE_TOKEN

# Server node: runs axzora-server on :8800 (needs `gh auth login` first, the repo is private)
curl -fsSL https://raw.githubusercontent.com/axzoraharry/axzora-node/main/install.sh | bash -s -- --role server --token YOUR_NODE_TOKEN

# Screen / spare node: just the agent
curl -fsSL https://raw.githubusercontent.com/axzoraharry/axzora-node/main/install.sh | bash -s -- --role screen --token YOUR_NODE_TOKEN
```

The token is the cluster token in the private axzora-server repo,
`config/node_token`. On a phone that already has `~/axzora-server`, `--token`
can be left out: the installer reads it from there.

Other options: `--name "Old Tab"`, `--model 0.5b|1.5b`, `--registry URL`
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

## Keep it always on

1. Install the **Tailscale** app and sign in to the same tailnet as your main phone.
2. Settings › Apps › Termux (and Tailscale) › Battery › **Unrestricted**.
3. Install **Termux:Boot** (F-Droid) and open it once.
4. Leave it on a charger.
5. Optional: **Termux:API** (F-Droid) for battery/temperature.
