#!/usr/bin/env bash
# axzora-node installer: turns an old Android phone/tablet (Termux) into a
# Mr Happy cluster node.
#
#   curl -fsSL https://raw.githubusercontent.com/axzoraharry/axzora-node/main/install.sh \
#     | bash -s -- --role ai --token YOUR_NODE_TOKEN
#
# Options:
#   --role ai|server|screen  ai: local LLM (llama.cpp + Qwen2.5 GGUF) for Mr Happy
#                            server: runs axzora-server on :8800 (OTA + backend)
#                            screen: just the agent (dashboard / spare device)
#   --token T                cluster token (must match the server's NODE_TOKEN)
#   --token-file F           read the token from a file instead
#   --name N                 display name (default: device model)
#   --registry URL           registry to report to (repeatable; default Render)
#   --model auto|0.5b|1.5b   AI model size (auto picks by RAM)
#   --port P                 agent port (default 8700)
#   --llama-port P           llama-server port, loopback only (default 8780)
#   --no-pkg                 skip pkg installs (testing off Termux)
#   --no-start               install only
set -euo pipefail

# Everything is inside main so `curl | bash` reads the whole script before any
# command runs (a child reading stdin would otherwise eat the rest of it).
main() {

RAW="${AXZORA_NODE_RAW:-https://raw.githubusercontent.com/axzoraharry/axzora-node/main}"
ROLE=screen TOKEN="" TOKEN_FILE="" NAME="" MODEL=auto PORT=8700 LLAMA_PORT=8780 NO_PKG=0 NO_START=0
REGISTRIES=()
while [ $# -gt 0 ]; do
  case "$1" in
    --role) ROLE="$2"; shift 2;;
    --token) TOKEN="$2"; shift 2;;
    --token-file) TOKEN_FILE="$2"; shift 2;;
    --name) NAME="$2"; shift 2;;
    --registry) REGISTRIES+=("$2"); shift 2;;
    --model) MODEL="$2"; shift 2;;
    --port) PORT="$2"; shift 2;;
    --llama-port) LLAMA_PORT="$2"; shift 2;;
    --no-pkg) NO_PKG=1; shift;;
    --no-start) NO_START=1; shift;;
    -h|--help) sed -n 2,22p "$0" 2>/dev/null || true; exit 0;;
    *) echo "unknown option: $1" >&2; exit 2;;
  esac
done
case "$ROLE" in ai|server|screen) ;; *) echo "--role must be ai, server or screen" >&2; exit 2;; esac

say() { printf '\n\033[1;36m==> %s\033[0m\n' "$*"; }
warn() { printf '\033[1;33m[!] %s\033[0m\n' "$*"; }
DIR="$HOME/.axzora-node"
mkdir -p "$DIR/models" "$DIR/logs"
IS_TERMUX=0; [ -n "${PREFIX:-}" ] && [[ "$PREFIX" == *com.termux* ]] && IS_TERMUX=1

# ---- token -----------------------------------------------------------------
if [ -z "$TOKEN" ] && [ -n "$TOKEN_FILE" ]; then TOKEN="$(head -n1 "$TOKEN_FILE" | tr -d '[:space:]')"; fi
if [ -z "$TOKEN" ]; then
  for f in "$DIR/token" "$HOME/axzora-server/config/node_token"; do
    [ -s "$f" ] && { TOKEN="$(head -n1 "$f" | tr -d '[:space:]')"; break; }
  done
fi
if [ -n "$TOKEN" ]; then (umask 077; printf '%s\n' "$TOKEN" > "$DIR/token"); else
  warn "No --token given: the agent runs but cannot join the cluster until you rerun with --token."
fi

# ---- packages --------------------------------------------------------------
if [ "$NO_PKG" = 0 ]; then
  if [ "$IS_TERMUX" = 1 ]; then
    say "Installing packages (nodejs, curl, git, termux-api, iproute2)"
    yes | pkg update -y >/dev/null 2>&1 || true
    pkg install -y nodejs-lts curl git termux-api iproute2 procps </dev/null >/dev/null 2>&1 \
      || pkg install -y nodejs curl git termux-api iproute2 procps
  else
    command -v node >/dev/null || { echo "node is required" >&2; exit 1; }
  fi
fi
command -v termux-wake-lock >/dev/null && termux-wake-lock || true

# ---- agent -----------------------------------------------------------------
say "Installing the node agent"
SRC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd || echo /nonexistent)"
if [ -f "$SRC_DIR/agent.js" ] && [ -f "$SRC_DIR/install.sh" ]; then cp "$SRC_DIR/agent.js" "$DIR/agent.js"
else curl -fsSL "$RAW/agent.js" -o "$DIR/agent.js.new" && mv "$DIR/agent.js.new" "$DIR/agent.js"; fi

if [ -z "$NAME" ]; then
  NAME="$(getprop ro.product.model 2>/dev/null || true)"; [ -n "$NAME" ] || NAME="$(hostname)"
fi
ID_FILE="$DIR/id"
[ -s "$ID_FILE" ] || { echo "node-$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n')" > "$ID_FILE"; }
NODE_ID="$(cat "$ID_FILE")"
[ ${#REGISTRIES[@]} -gt 0 ] || REGISTRIES=("https://axzora-server-k39z.onrender.com")
[ "$ROLE" = server ] && REGISTRIES+=("http://127.0.0.1:8800")

# ---- role: ai ----------------------------------------------------------------
LLAMA_BIN="" MODEL_FILE="" MODEL_NAME=""
if [ "$ROLE" = ai ]; then
  RAM_MB=$(awk '/MemTotal/ {print int($2/1024)}' /proc/meminfo)
  if [ "$MODEL" = auto ]; then [ "$RAM_MB" -ge 3500 ] && MODEL=1.5b || MODEL=0.5b; fi
  case "$MODEL" in
    1.5b) MODEL_NAME=qwen2.5-1.5b-instruct-q4_k_m; REPO=Qwen/Qwen2.5-1.5B-Instruct-GGUF;;
    *)    MODEL_NAME=qwen2.5-0.5b-instruct-q4_k_m; REPO=Qwen/Qwen2.5-0.5B-Instruct-GGUF; MODEL=0.5b;;
  esac
  say "AI role: ${RAM_MB} MB RAM -> Qwen2.5 ${MODEL} (Q4_K_M)"
  if ! command -v llama-server >/dev/null; then
    if [ "$IS_TERMUX" = 1 ] && [ "$NO_PKG" = 0 ]; then
      pkg install -y llama-cpp >/dev/null 2>&1 || {
        warn "llama-cpp package unavailable; building from source (10-30 min)"
        pkg install -y cmake clang make git
        rm -rf "$DIR/llama.cpp"; git clone --depth 1 https://github.com/ggml-org/llama.cpp "$DIR/llama.cpp"
        cmake -S "$DIR/llama.cpp" -B "$DIR/llama.cpp/build" -DLLAMA_CURL=OFF -DGGML_OPENMP=OFF
        cmake --build "$DIR/llama.cpp/build" --target llama-server -j "$(nproc)"
        mkdir -p "$PREFIX/bin"; cp "$DIR/llama.cpp/build/bin/llama-server" "$PREFIX/bin/"
      }
    fi
  fi
  LLAMA_BIN="$(command -v llama-server || true)"
  [ -n "$LLAMA_BIN" ] || warn "llama-server not found; the agent will report aiReady=false"
  MODEL_FILE="$DIR/models/$MODEL_NAME.gguf"
  if [ ! -s "$MODEL_FILE" ] || [ -f "$MODEL_FILE.part" ]; then
    say "Downloading $MODEL_NAME.gguf (this is the big step; it resumes if interrupted)"
    curl -fL -# -C - --retry 5 -o "$MODEL_FILE.part" "https://huggingface.co/$REPO/resolve/main/$MODEL_NAME.gguf" \
      && mv "$MODEL_FILE.part" "$MODEL_FILE"
  fi
fi

# ---- role: server ------------------------------------------------------------
if [ "$ROLE" = server ]; then
  if [ ! -f "$HOME/axzora-server/server.js" ]; then
    say "Fetching axzora-server (private repo: needs 'gh auth login' on this device)"
    if command -v gh >/dev/null; then gh repo clone axzoraharry/axzora-server "$HOME/axzora-server" || true
    else git clone https://github.com/axzoraharry/axzora-server "$HOME/axzora-server" </dev/null || true; fi
  fi
  [ -f "$HOME/axzora-server/server.js" ] || warn "axzora-server missing: run 'pkg install gh && gh auth login', then rerun this installer."
fi

# ---- config ------------------------------------------------------------------
REG_JSON=$(printf '"%s",' "${REGISTRIES[@]}"); REG_JSON="[${REG_JSON%,}]"
(umask 077; cat > "$DIR/config.json" <<JSON
{
  "id": "$NODE_ID",
  "name": "$(printf '%s' "$NAME" | tr -d '"\\')",
  "role": "$ROLE",
  "port": $PORT,
  "llamaUrl": "http://127.0.0.1:$LLAMA_PORT",
  "model": "$MODEL_NAME",
  "registries": $REG_JSON
}
JSON
)

# ---- start / supervise scripts ---------------------------------------------------
cat > "$DIR/start.sh" <<SH
#!/usr/bin/env bash
# Starts (or keeps alive) everything this node runs. Safe to run repeatedly.
DIR="$DIR"
command -v termux-wake-lock >/dev/null && termux-wake-lock
if pgrep -f "\$DIR/supervise.sh" >/dev/null; then echo "axzora-node already running"; exit 0; fi
nohup bash "\$DIR/supervise.sh" >> "\$DIR/logs/supervise.log" 2>&1 &
echo "axzora-node started"
SH
cat > "$DIR/supervise.sh" <<SH
#!/usr/bin/env bash
# Restarts any part of the node that dies. Checked every 20 s.
DIR="$DIR"
while true; do
  pgrep -f "node \$DIR/agent.js" >/dev/null || nohup node "\$DIR/agent.js" >> "\$DIR/logs/agent.log" 2>&1 &
  if [ "$ROLE" = ai ] && [ -n "$LLAMA_BIN" ] && [ -s "$MODEL_FILE" ]; then
    pgrep -f "llama-server.*--port $LLAMA_PORT" >/dev/null || nohup "$LLAMA_BIN" -m "$MODEL_FILE" -c 2048 \\
      -t \$(( \$(nproc) > 4 ? 4 : \$(nproc) )) --host 127.0.0.1 --port $LLAMA_PORT >> "\$DIR/logs/llama.log" 2>&1 &
  fi
  if [ "$ROLE" = server ] && [ -f "\$HOME/axzora-server/server.js" ]; then
    pgrep -f "node server.js" >/dev/null || (cd "\$HOME/axzora-server" && PORT=8800 AXZORA_DATA_DIR="\$HOME/axzora-server-data" \\
      nohup node server.js >> "\$DIR/logs/axzora-server.log" 2>&1 &)
  fi
  for f in "\$DIR"/logs/*.log; do [ -f "\$f" ] && [ \$(wc -c < "\$f") -gt 5000000 ] && tail -c 1000000 "\$f" > "\$f.tmp" && mv "\$f.tmp" "\$f"; done
  sleep 20
done
SH
cat > "$DIR/stop.sh" <<SH
#!/usr/bin/env bash
pkill -f "$DIR/supervise.sh"; pkill -f "node $DIR/agent.js"; pkill -f "llama-server.*--port $LLAMA_PORT"
echo "axzora-node stopped"
SH
chmod +x "$DIR"/*.sh
mkdir -p "$HOME/.termux/boot"
cat > "$HOME/.termux/boot/axzora-node.sh" <<SH
#!/data/data/com.termux/files/usr/bin/sh
termux-wake-lock
bash "$DIR/start.sh"
SH
chmod +x "$HOME/.termux/boot/axzora-node.sh"
BIN="${PREFIX:-$HOME/.local}/bin"; mkdir -p "$BIN"
cat > "$BIN/axzora-node" <<SH
#!/usr/bin/env bash
case "\${1:-status}" in
  start) bash "$DIR/start.sh";; stop) bash "$DIR/stop.sh";;
  restart) bash "$DIR/stop.sh"; sleep 1; bash "$DIR/start.sh";;
  logs) tail -n 40 "$DIR"/logs/*.log;;
  status|*) curl -s "http://127.0.0.1:$PORT/health"; echo;;
esac
SH
chmod +x "$BIN/axzora-node"

if [ "$NO_START" = 0 ]; then
  say "Starting"
  bash "$DIR/stop.sh" >/dev/null 2>&1 || true
  bash "$DIR/start.sh"
  for i in $(seq 1 15); do curl -fs "http://127.0.0.1:$PORT/health" >/dev/null 2>&1 && break; sleep 1; done
  curl -s "http://127.0.0.1:$PORT/health" || warn "agent did not answer yet; check: axzora-node logs"
  echo
fi

cat <<TXT

$(printf '\033[1;32m')Done: "$NAME" is a Mr Happy $ROLE node (id $NODE_ID).$(printf '\033[0m')
Commands: axzora-node status | logs | restart | stop

Keep it always on (do these once on this device):
 1. Tailscale: install the Tailscale app from Play Store and sign in to the SAME
    account/tailnet as your main phone. The node then reports its 100.x address,
    which works from anywhere. (Without it, only the same Wi-Fi works.)
 2. Battery: Settings > Apps > Termux > Battery > Unrestricted / "Don't optimise".
    Do the same for Tailscale. Keep the Termux notification (wake lock) on.
 3. Auto-start after reboot: install "Termux:Boot" (F-Droid, same source as your
    Termux) and open it once. The boot script is ~/.termux/boot/axzora-node.sh.
 4. Keep it on a charger; if the phone allows, limit charging to ~80%.
 5. Optional: install "Termux:API" (F-Droid) so battery and temperature show up.
TXT
if [ "$ROLE" = ai ]; then echo " AI: the first answer is slow while the model loads (~10-60 s)."; fi
}
main "$@" </dev/null
