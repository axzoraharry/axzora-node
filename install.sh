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
#   --model M                AI model (role ai). auto|0.5b|1.5b = Qwen2.5 by RAM, or
#                            medgemma = Google MedGemma 2 E4B (health Q&A, 5.65 GB
#                            download, needs >= 10 GB RAM; on a >= 12 GB device
#                            Qwen 1.5B is kept beside it for everyday chat).
#                            medgemma-only = MedGemma without Qwen.
#                            Use of MedGemma is under the Health AI Developer
#                            Foundations Terms of Use (printed by the installer).
#   --force-model            skip the RAM check for medgemma (may crash the device)
#   --port P                 agent port (default 8700)
#   --llama-port P           llama-server port, loopback only (default 8780)
#   --no-pkg                 skip pkg installs (testing off Termux)
#   --no-start               install only
set -euo pipefail

# Everything is inside main so `curl | bash` reads the whole script before any
# command runs (a child reading stdin would otherwise eat the rest of it).
main() {

RAW="${AXZORA_NODE_RAW:-https://raw.githubusercontent.com/axzoraharry/axzora-node/main}"
ROLE=screen TOKEN="" TOKEN_FILE="" NAME="" MODEL=auto PORT=8700 LLAMA_PORT=8780 NO_PKG=0 NO_START=0 FORCE_MODEL=0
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
    --force-model) FORCE_MODEL=1; shift;;
    --no-pkg) NO_PKG=1; shift;;
    --no-start) NO_START=1; shift;;
    -h|--help) sed -n 2,28p "$0" 2>/dev/null || true; exit 0;;
    *) echo "unknown option: $1" >&2; exit 2;;
  esac
done
case "$ROLE" in ai|server|screen) ;; *) echo "--role must be ai, server or screen" >&2; exit 2;; esac

INSTALLER_VERSION=1.2
STAGE=start LAST_ERR="" NODE_ID=""
say() { printf '\n\033[1;36m==> %s\033[0m\n' "$*"; }
# A warning is also the "last error" the Devices screen shows for this node.
warn() { printf '\033[1;33m[!] %s\033[0m\n' "$*"; LAST_ERR="$*"; report "$STAGE" -1 "" "$*"; }
DIR="$HOME/.axzora-node"
mkdir -p "$DIR/models" "$DIR/logs"

# ---- live install status ------------------------------------------------------
# Every stage, the download percentage (every 5 %) and errors are posted to
# POST <registry>/nodes/status so the Devices screen (and Harry's assistant)
# can follow the install without screenshots. Strictly best-effort: short
# timeouts, every failure ignored, nothing is sent without a token, and the
# token goes in a 0600 header file, not on curl's command line.
jesc() { printf '%s' "$1" | tr -d '\000-\037' | sed 's/\\/\\\\/g; s/"/\\"/g' | cut -c1-280; }
report() { # stage [progress -1..100] [detail] [error]
  { [ -n "${TOKEN:-}" ] && [ -n "${NODE_ID:-}" ] && [ -s "$DIR/.auth" ]; } || return 0
  local body reg
  body=$(printf '{"id":"%s","name":"%s","role":"%s","stage":"%s","progress":%s,"detail":"%s","error":"%s","model":"%s","installerVersion":"%s"}' \
    "$(jesc "$NODE_ID")" "$(jesc "${NAME:-}")" "$ROLE" "$(jesc "$1")" "${2:--1}" "$(jesc "${3:-}")" "$(jesc "${4:-}")" \
    "$(jesc "$MODEL")" "$INSTALLER_VERSION" 2>/dev/null) || return 0
  [ "${REPORT_FAILS:-0}" -lt 3 ] || return 0 # every registry unreachable 3 times running: stop trying
  local ok=0
  for reg in "${REGISTRIES[@]}"; do
    curl -s -o /dev/null --connect-timeout 2 -m 4 -X POST -H 'Content-Type: application/json' -H "@$DIR/.auth" \
      --data "$body" "$reg/nodes/status" </dev/null >/dev/null 2>&1 && ok=1
  done
  if [ "$ok" = 1 ]; then REPORT_FAILS=0; else REPORT_FAILS=$(( ${REPORT_FAILS:-0} + 1 )); fi
  return 0
}
stage() { STAGE="$1"; report "$@"; }
# Watches a download's .part file and reports every 5 % (run in the background).
watch_download() { # file total-bytes name
  local last=-1 now pct
  case "$2" in ''|*[!0-9]*|0) return 0;; esac
  while sleep 5; do
    [ -f "$1" ] || continue
    now=$(wc -c < "$1" 2>/dev/null | tr -d ' ') || continue
    case "$now" in ''|*[!0-9]*) continue;; esac
    pct=$(( now * 100 / $2 )); [ "$pct" -le 100 ] || pct=100
    if [ "$last" -lt 0 ] || [ "$pct" -ge $((last + 5)) ]; then last=$((pct - pct % 5)); report download "$pct" "$3"; fi
  done
}
IS_TERMUX=0; [ -n "${PREFIX:-}" ] && [[ "$PREFIX" == *com.termux* ]] && IS_TERMUX=1

# ---- token -----------------------------------------------------------------
if [ -z "$TOKEN" ] && [ -n "$TOKEN_FILE" ]; then TOKEN="$(head -n1 "$TOKEN_FILE" | tr -d '[:space:]')"; fi
if [ -z "$TOKEN" ]; then
  for f in "$DIR/token" "$HOME/axzora-server/config/node_token"; do
    [ -s "$f" ] && { TOKEN="$(head -n1 "$f" | tr -d '[:space:]')"; break; }
  done
fi
if [ -n "$TOKEN" ]; then (umask 077; printf '%s\n' "$TOKEN" > "$DIR/token"; printf 'Authorization: Bearer %s\n' "$TOKEN" > "$DIR/.auth"); else
  warn "No --token given: the agent runs but cannot join the cluster until you rerun with --token."
fi

if [ -z "$NAME" ]; then
  NAME="$(getprop ro.product.model 2>/dev/null || true)"; [ -n "$NAME" ] || NAME="$(hostname)"
fi
ID_FILE="$DIR/id"
[ -s "$ID_FILE" ] || { echo "node-$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n')" > "$ID_FILE"; }
NODE_ID="$(cat "$ID_FILE")"
[ ${#REGISTRIES[@]} -gt 0 ] || REGISTRIES=("https://axzora-server-k39z.onrender.com")
[ "$ROLE" = server ] && REGISTRIES+=("http://127.0.0.1:8800")

# Any exit before "Done" is reported as failed, with the last error seen.
trap 'rc=$?; [ "$rc" = 0 ] || report failed -1 "$STAGE" "${LAST_ERR:-installer stopped (exit $rc) during $STAGE}"' EXIT
stage start -1 "installer $INSTALLER_VERSION, role $ROLE, model $MODEL"

# ---- packages --------------------------------------------------------------
if [ "$NO_PKG" = 0 ]; then
  if [ "$IS_TERMUX" = 1 ]; then
    stage packages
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
stage agent
say "Installing the node agent"
SRC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd || echo /nonexistent)"
if [ -f "$SRC_DIR/agent.js" ] && [ -f "$SRC_DIR/install.sh" ]; then cp "$SRC_DIR/agent.js" "$DIR/agent.js"
else curl -fsSL "$RAW/agent.js" -o "$DIR/agent.js.new" && mv "$DIR/agent.js.new" "$DIR/agent.js"; fi


# ---- role: ai ----------------------------------------------------------------
# One llama-server per model (Qwen on LLAMA_PORT, MedGemma on LLAMA_PORT+1).
# Parallel arrays, one entry per backend.
BE_FILE=() BE_PORT=() BE_ALIAS=() BE_TAGS=() BE_CTX=() BE_FLAGS=()
LLAMA_BIN="" MODEL_NAME="" MODEL_FILE=""
MEDGEMMA_REPO=ggml-org/medgemma-2-E4B-it-GGUF
MEDGEMMA_FILE=medgemma-2-E4B-it-Q4_K_M.gguf
MEDGEMMA_BYTES=5648984352
MEDGEMMA_SHA256=dd1faa93f7ad4c163101340870d38a33d16d1006701290d96fc515fe5341da6f
download() { # repo file [expected-bytes]
  local dest="$DIR/models/$2" url="https://huggingface.co/$1/resolve/main/$2" total="${3:-}" wpid="" rc=0 have=0
  if [ ! -s "$dest" ] || [ -f "$dest.part" ]; then
    say "Downloading $2 (this is the big step; it resumes if interrupted)"
    STAGE=download
    if [ -z "$total" ]; then
      total=$(curl -sIL --connect-timeout 5 -m 15 "$url" 2>/dev/null | tr -d '\r' \
        | awk 'tolower($1)=="content-length:" {v=$2} END {print v}') || total=""
    fi
    [ -f "$dest.part" ] && have=$(wc -c < "$dest.part" | tr -d ' ')
    case "$total" in ''|*[!0-9]*|0) report download -1 "$2";; *) report download $(( have * 100 / total )) "$2";; esac
    watch_download "$dest.part" "$total" "$2" </dev/null & wpid=$!
    curl -fL -# -C - --retry 5 -o "$dest.part" "$url" || rc=$?
    kill "$wpid" 2>/dev/null || true; wait "$wpid" 2>/dev/null || true
    if [ "$rc" = 0 ] && mv "$dest.part" "$dest"; then
      report download 100 "$2"
    else
      local pct=""
      case "$total" in ''|*[!0-9]*|0) ;; *) [ -f "$dest.part" ] && pct=" at $(( $(wc -c < "$dest.part" | tr -d ' ') * 100 / total ))%";; esac
      local why="curl exit $rc"
      case "$rc" in 6|7) why="no connection";; 18|56) why="connection dropped";; 28) why="timed out";; 23) why="disk full or not writable";; 22) why="server refused (HTTP error)";; esac
      warn "download of $2 stopped$pct ($why); rerun the same command to resume"; return 1
    fi
  fi
}
if [ "$ROLE" = ai ]; then
  RAM_MB=${AXZORA_NODE_RAM_MB:-$(awk '/MemTotal/ {print int($2/1024)}' /proc/meminfo)}
  WANT_MED=0 WANT_QWEN=1
  case "$MODEL" in
    medgemma) WANT_MED=1; [ "$RAM_MB" -ge 12000 ] || WANT_QWEN=0;;
    medgemma-only) WANT_MED=1; WANT_QWEN=0;;
    auto|0.5b|1.5b) ;;
    *) echo "--model must be auto, 0.5b, 1.5b, medgemma or medgemma-only" >&2; exit 2;;
  esac

  STAGE="model check"
  if [ "$WANT_MED" = 1 ]; then
    cat <<'TXT'

MedGemma is a Google Health AI Developer Foundations (HAI-DEF) model. Using it
means you accept the Health AI Developer Foundations Terms of Use:
  https://developers.google.com/health-ai-developer-foundations/terms
It is for research and general information only: not a medical device, not for
diagnosis or treatment of patients (Clinical Use), and its answers can be wrong.
TXT
    # Termux/toybox df has no -m: use -k (portable) and convert; unknown -> skip the check
    FREE_KB=$( (df -Pk "$DIR" 2>/dev/null || df -k "$DIR" 2>/dev/null) | awk 'NR==2 {print $4}')
    case "$FREE_KB" in ''|*[!0-9]*) FREE_MB=999999 ;; *) FREE_MB=$((FREE_KB / 1024)) ;; esac
    if [ "$FORCE_MODEL" = 0 ] && [ "$RAM_MB" -lt 10000 ]; then
      echo "MedGemma 2 E4B needs about 9 GB of RAM once loaded and this device has ${RAM_MB} MB." >&2
      echo "Not installing it. Use a 12 GB+ phone, or run without --model medgemma (Qwen needs far less)." >&2
      LAST_ERR="MedGemma needs >= 10 GB RAM; this device has ${RAM_MB} MB"
      echo "(--force-model overrides this check, at the risk of the device running out of memory.)" >&2
      exit 3
    fi
    if [ ! -s "$DIR/models/$MEDGEMMA_FILE" ] && [ "${FREE_MB:-0}" -lt 7000 ]; then
      echo "Need about 7 GB of free storage for the MedGemma download; only ${FREE_MB} MB free." >&2
      LAST_ERR="need ~7 GB free storage for MedGemma; only ${FREE_MB} MB free"; exit 3
    fi
  fi

  if [ "$WANT_QWEN" = 1 ]; then
    if [ "$MODEL" = auto ] || [ "$MODEL" = medgemma ] || [ "$MODEL" = medgemma-only ]; then
      [ "$RAM_MB" -ge 3500 ] && QMODEL=1.5b || QMODEL=0.5b
    else QMODEL="$MODEL"; fi
    case "$QMODEL" in
      1.5b) MODEL_NAME=qwen2.5-1.5b-instruct-q4_k_m; QREPO=Qwen/Qwen2.5-1.5B-Instruct-GGUF;;
      *)    MODEL_NAME=qwen2.5-0.5b-instruct-q4_k_m; QREPO=Qwen/Qwen2.5-0.5B-Instruct-GGUF; QMODEL=0.5b;;
    esac
    say "AI role: ${RAM_MB} MB RAM -> Qwen2.5 ${QMODEL} (Q4_K_M)"
  fi
  [ "$WANT_MED" = 1 ] && say "AI role: ${RAM_MB} MB RAM -> MedGemma 2 E4B (Q4_K_M, ~5.65 GB)"

  if [ "$IS_TERMUX" = 1 ] && [ "$NO_PKG" = 0 ]; then
    # MedGemma 2 is a Gemma 4 model: it needs a llama.cpp from April 2026 or later.
    [ "$WANT_MED" = 1 ] && command -v llama-server >/dev/null && { pkg upgrade -y llama-cpp >/dev/null 2>&1 || true; }
  fi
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

  NEXT_PORT=$LLAMA_PORT
  if [ "$WANT_QWEN" = 1 ]; then
    MODEL_FILE="$DIR/models/$MODEL_NAME.gguf"
    download "$QREPO" "$MODEL_NAME.gguf" || true
    BE_FILE+=("$MODEL_FILE"); BE_PORT+=("$NEXT_PORT"); BE_ALIAS+=(""); BE_TAGS+=(""); BE_CTX+=(2048); BE_FLAGS+=("")
    NEXT_PORT=$((NEXT_PORT + 1))
  fi
  if [ "$WANT_MED" = 1 ]; then
    MED_PATH="$DIR/models/$MEDGEMMA_FILE"
    if download "$MEDGEMMA_REPO" "$MEDGEMMA_FILE" "$MEDGEMMA_BYTES"; then
      GOT=$(wc -c < "$MED_PATH" | tr -d ' ')
      if [ "$GOT" != "$MEDGEMMA_BYTES" ]; then
        warn "$MEDGEMMA_FILE is $GOT bytes, expected $MEDGEMMA_BYTES; deleting it, rerun to download again"
        rm -f "$MED_PATH"
      elif command -v sha256sum >/dev/null; then
        stage verify -1 "$MEDGEMMA_FILE"
        say "Checking the download (sha256)"
        if [ "$(sha256sum "$MED_PATH" | cut -d' ' -f1)" != "$MEDGEMMA_SHA256" ]; then
          warn "checksum mismatch; deleting $MEDGEMMA_FILE, rerun to download again"; rm -f "$MED_PATH"
        fi
      fi
    fi
    if [ -s "$MED_PATH" ]; then
      # --reasoning off: without it MedGemma "thinks" for hundreds of tokens
      # first, which is far too slow on a phone and can leave the answer empty.
      BE_FILE+=("$MED_PATH"); BE_PORT+=("$NEXT_PORT"); BE_ALIAS+=("medgemma-2-e4b-it-q4_k_m"); BE_TAGS+=("health")
      BE_CTX+=(4096); BE_FLAGS+=("--reasoning off")
      printf 'HAI-DEF is provided under and subject to the Health AI Developer Foundations Terms of Use found at https://developers.google.com/health-ai-developer-foundations/terms\n' > "$DIR/models/NOTICE-medgemma.txt"
    else
      warn "MedGemma is not installed (download missing); the node will serve Qwen only"
    fi
  fi
  [ "${#BE_FILE[@]}" -gt 0 ] || { [ "$NO_START" = 1 ] || warn "no AI model available; the agent will report aiReady=false"; }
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
stage configure
REG_JSON=$(printf '"%s",' "${REGISTRIES[@]}"); REG_JSON="[${REG_JSON%,}]"
BACKENDS_JSON=""
for i in "${!BE_FILE[@]}"; do
  bn="$(basename "${BE_FILE[$i]}" .gguf | tr 'A-Z' 'a-z')"; [ -n "${BE_ALIAS[$i]}" ] && bn="${BE_ALIAS[$i]}"
  tags=""; [ -n "${BE_TAGS[$i]}" ] && tags="\"${BE_TAGS[$i]}\""
  BACKENDS_JSON="$BACKENDS_JSON{\"url\":\"http://127.0.0.1:${BE_PORT[$i]}\",\"model\":\"$bn\",\"tags\":[$tags]},"
done
BACKENDS_JSON="[${BACKENDS_JSON%,}]"
[ -n "$MODEL_NAME" ] || { [ "${#BE_FILE[@]}" -gt 0 ] && MODEL_NAME="$(basename "${BE_FILE[0]}" .gguf)"; } || true
(umask 077; cat > "$DIR/config.json" <<JSON
{
  "id": "$NODE_ID",
  "name": "$(printf '%s' "$NAME" | tr -d '"\\')",
  "role": "$ROLE",
  "port": $PORT,
  "llamaUrl": "http://127.0.0.1:$LLAMA_PORT",
  "model": "$MODEL_NAME",
  "backends": $BACKENDS_JSON,
  "registries": $REG_JSON
}
JSON
)

# ---- start / supervise scripts ---------------------------------------------------
SUP_LLAMA=""
if [ "$ROLE" = ai ] && [ -n "$LLAMA_BIN" ]; then
  for i in "${!BE_FILE[@]}"; do
    SUP_LLAMA="$SUP_LLAMA  [ -s \"${BE_FILE[$i]}\" ] && { pgrep -f \"llama-server.*--port ${BE_PORT[$i]}( |\$)\" >/dev/null || nohup \"$LLAMA_BIN\" -m \"${BE_FILE[$i]}\" -c ${BE_CTX[$i]} -np 1 \\
      -t \$(( \$(nproc) > 4 ? 4 : \$(nproc) )) ${BE_FLAGS[$i]} ${BE_ALIAS[$i]:+--alias ${BE_ALIAS[$i]}} --host 127.0.0.1 --port ${BE_PORT[$i]} >> \"\$DIR/logs/llama-${BE_PORT[$i]}.log\" 2>&1 & }
"
  done
fi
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
$SUP_LLAMA  if [ "$ROLE" = server ] && [ -f "\$HOME/axzora-server/server.js" ]; then
    pgrep -f "node server.js" >/dev/null || (cd "\$HOME/axzora-server" && PORT=8800 AXZORA_DATA_DIR="\$HOME/axzora-server-data" \\
      nohup node server.js >> "\$DIR/logs/axzora-server.log" 2>&1 &)
  fi
  for f in "\$DIR"/logs/*.log; do [ -f "\$f" ] && [ \$(wc -c < "\$f") -gt 5000000 ] && tail -c 1000000 "\$f" > "\$f.tmp" && mv "\$f.tmp" "\$f"; done
  sleep 20
done
SH
cat > "$DIR/stop.sh" <<SH
#!/usr/bin/env bash
pkill -f "$DIR/supervise.sh"; pkill -f "node $DIR/agent.js"
for p in $LLAMA_PORT $((LLAMA_PORT + 1)); do pkill -f "llama-server.*--port \$p( |\$)"; done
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
  stage starting
  say "Starting"
  bash "$DIR/stop.sh" >/dev/null 2>&1 || true
  sleep 3 # let a big llama-server finish shutting down before it is started again
  bash "$DIR/start.sh"
  for i in $(seq 1 15); do curl -fs "http://127.0.0.1:$PORT/health" >/dev/null 2>&1 && break; sleep 1; done
  curl -s "http://127.0.0.1:$PORT/health" || warn "agent did not answer yet; check: axzora-node logs"
  echo
  if [ "$ROLE" = ai ] && [ "$WANT_MED" = 1 ] && [ -s "${MED_PATH:-/nonexistent}" ]; then
    stage loading -1 "$MEDGEMMA_FILE"
    say "Loading MedGemma (can take a minute or two the first time)"
    OKMED=0
    for i in $(seq 1 90); do
      curl -s "http://127.0.0.1:$PORT/health" | grep -q 'medgemma' && { OKMED=1; break; }
      grep -qs -i -E "unknown model architecture|unsupported" "$DIR"/logs/llama-*.log && break
      sleep 2
    done
    if [ "$OKMED" = 1 ]; then echo "MedGemma is loaded and advertised to the cluster."
    elif grep -qs -i -E "unknown model architecture|unsupported" "$DIR"/logs/llama-*.log; then
      warn "this llama.cpp is too old for MedGemma 2 (a Gemma 4 model). Run: pkg upgrade llama-cpp   then: axzora-node restart"
    else warn "MedGemma has not finished loading yet. Give it a minute, then check: axzora-node status   (or axzora-node logs)"; fi
  fi
fi

MODELS_DONE=""; for f in "${BE_FILE[@]}"; do MODELS_DONE="$MODELS_DONE $(basename "$f" .gguf)"; done
stage done 100 "${MODELS_DONE# }" "$( [ -n "$LAST_ERR" ] && printf 'finished with a warning: %s' "$LAST_ERR")"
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
