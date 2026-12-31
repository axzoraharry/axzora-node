#!/usr/bin/env bash
# axzora-node installer: turns an old Android phone/tablet (Termux) into a
# Mr Happy cluster node.
#
#   REF=<commit-or-tag>
#   curl -fsSL "https://raw.githubusercontent.com/axzoraharry/axzora-node/${REF}/install.sh" \
#     | bash -s -- --ref "$REF" --role ai --token-file ~/axzora-server/config/node_token
#
# Options:
#   --role ai|server|screen    ai: local LLM (llama.cpp + Qwen2.5 GGUF) for Mr Happy
#                              server: runs axzora-server on :8800 (OTA + backend)
#                              screen: just the agent (dashboard / spare device)
#   --ref REF                  git tag, branch, or commit SHA to fetch agent.js from (default: main)
#   --token-file F             read the cluster token from a file (preferred)
#   --token T                  cluster token (must match the server's NODE_TOKEN)
#   --name N                   display name (default: device model)
#   --registry URL             registry to report to (repeatable; default Render)
#   --allow-insecure-registry  allow non-loopback http:// --registry URLs
#   --allow-insecure-raw       allow http:// AXZORA_NODE_RAW download base URL
#   --model M                  AI model (role ai). auto|0.5b|1.5b = Qwen2.5 by RAM, or
#                              medgemma = Google MedGemma 2 E4B (health Q&A, 5.65 GB
#                              download, needs >= 10 GB RAM; on a >= 11000 MB RAM device
#                              Qwen 1.5B is kept beside it for everyday chat).
#                              medgemma-only = MedGemma without Qwen.
#                              Use of MedGemma is under the Health AI Developer
#                              Foundations Terms of Use (printed by the installer).
#   --force-model              skip the RAM check for medgemma (may crash the device)
#   --host H                   bind host for agent HTTP server (default 127.0.0.1;
#                              set to Tailscale/LAN IP or 0.0.0.0 to accept remote traffic)
#   --port P                   agent port, 1..65535 (default 8700)
#   --llama-port P             llama-server port, loopback only, 1..65535 (default 8780)
#   --no-pkg                   skip pkg installs (testing off Termux)
#   --no-start                 install only
set -euo pipefail

# Everything is inside main so `curl | bash` reads the whole script before any
# command runs (a child reading stdin would otherwise eat the rest of it).
main() {

usage() {
  cat <<'TXT'
axzora-node installer: turns an old Android phone/tablet (Termux) into a Mr Happy cluster node.

Options:
  --role ai|server|screen    ai, server, or screen (default: screen)
  --ref REF                  git tag, branch, or commit SHA to fetch agent.js from (default: main)
  --token-file F             read cluster token from file (preferred over --token)
  --token T                  cluster token (must match the server's NODE_TOKEN)
  --name N                   display name (default: device model)
  --registry URL             registry URL (repeatable; https:// or loopback http://)
  --allow-insecure-registry  allow non-loopback http:// registry URLs
  --allow-insecure-raw       allow http:// AXZORA_NODE_RAW download base URL
  --model M                  auto|0.5b|1.5b|medgemma|medgemma-only (default: auto)
  --force-model              skip the RAM check for medgemma (may crash the device)
  --host H                   bind host for agent HTTP server (default: 127.0.0.1)
  --port P                   agent port, 1..65535 (default: 8700)
  --llama-port P             llama-server port, 1..65535 (default: 8780)
  --no-pkg                   skip pkg installs (testing off Termux)
  --no-start                 install only
  -h, --help                 show this help
TXT
}

shquote() {
  local s="$1"
  printf "'%s'" "${s//\'/\'\\\'\'}"
}

validate_port() {
  local label="$1" val="$2"
  case "$val" in
    ''|*[!0-9]*) echo "$label must be an integer between 1 and 65535" >&2; exit 2;;
  esac
  if [ "$((10#$val))" -lt 1 ] || [ "$((10#$val))" -gt 65535 ]; then
    echo "$label must be an integer between 1 and 65535" >&2; exit 2
  fi
}

strip_trailing_slashes() {
  local u="$1"
  while [[ "$u" == */ ]]; do u="${u%/}"; done
  printf '%s' "$u"
}

validate_registry_url() {
  local u="$1"
  if [[ "$u" =~ [[:space:][:cntrl:]] ]]; then
    echo "--registry URL must not contain whitespace or control characters: $u" >&2; exit 2
  fi
  if [[ "$u" =~ ^https://[^/]+ ]]; then
    return 0
  fi
  if [[ "$u" =~ ^http://(127\.0\.0\.1|localhost|\[::1\])(:[0-9]+)?(/.*)?$ ]]; then
    return 0
  fi
  if [[ "$u" =~ ^http://[^/]+ ]]; then
    if [ "$ALLOW_INSECURE_REGISTRY" = 1 ]; then
      return 0
    fi
    echo "--registry rejects non-loopback http:// URL ($u); use https:// or pass --allow-insecure-registry" >&2
    exit 2
  fi
  echo "--registry must be a valid https:// (or loopback http://) URL: $u" >&2
  exit 2
}

validate_raw_url() {
  local u="$1"
  if [[ "$u" =~ [[:space:][:cntrl:]] ]]; then
    echo "AXZORA_NODE_RAW must not contain whitespace or control characters" >&2; exit 2
  fi
  if [[ "$u" =~ ^https://[^/]+ ]]; then
    return 0
  fi
  if [[ "$u" =~ ^http://[^/]+ ]]; then
    if [ "$ALLOW_INSECURE_RAW" = 1 ]; then
      return 0
    fi
    echo "AXZORA_NODE_RAW rejects http:// URL ($u); use https:// or opt in with AXZORA_NODE_ALLOW_INSECURE_RAW=1 / --allow-insecure-raw" >&2
    exit 2
  fi
  echo "AXZORA_NODE_RAW must be a valid https:// URL: $u" >&2
  exit 2
}

validate_ref() {
  local r="$1"
  if [[ ! "$r" =~ ^[A-Za-z0-9._/-]+$ ]] || [[ "$r" == *..* ]] || [[ "$r" == /* ]] || [[ "$r" == */ ]] || [[ "$r" == *//* ]]; then
    echo "--ref must be a valid git ref (tag, branch, or commit SHA): $r" >&2; exit 2
  fi
}

REF="" REF_SET=0
RAW_EXPLICIT=0
if [ -n "${AXZORA_NODE_RAW:-}" ]; then
  RAW_EXPLICIT=1
  RAW="$AXZORA_NODE_RAW"
else
  RAW="https://raw.githubusercontent.com/axzoraharry/axzora-node/main"
fi
ALLOW_INSECURE_RAW="${AXZORA_NODE_ALLOW_INSECURE_RAW:-0}"
ALLOW_INSECURE_REGISTRY=0
ROLE=screen TOKEN="" TOKEN_FILE="" NAME="" MODEL=auto HOST="127.0.0.1" PORT=8700 LLAMA_PORT=8780
NO_PKG=0 NO_START=0 FORCE_MODEL=0
REGISTRIES=()

while [ $# -gt 0 ]; do
  case "$1" in
    --role) [ $# -ge 2 ] || { echo "$1 requires a value" >&2; exit 2; }; ROLE="$2"; shift 2;;
    --ref) [ $# -ge 2 ] || { echo "$1 requires a value" >&2; exit 2; }; REF="$2"; REF_SET=1; shift 2;;
    --token) [ $# -ge 2 ] || { echo "$1 requires a value" >&2; exit 2; }; TOKEN="$2"; shift 2;;
    --token-file) [ $# -ge 2 ] || { echo "$1 requires a value" >&2; exit 2; }; TOKEN_FILE="$2"; shift 2;;
    --name) [ $# -ge 2 ] || { echo "$1 requires a value" >&2; exit 2; }; NAME="$2"; shift 2;;
    --registry) [ $# -ge 2 ] || { echo "$1 requires a value" >&2; exit 2; }; REGISTRIES+=("$2"); shift 2;;
    --allow-insecure-registry) ALLOW_INSECURE_REGISTRY=1; shift;;
    --allow-insecure-raw) ALLOW_INSECURE_RAW=1; shift;;
    --model) [ $# -ge 2 ] || { echo "$1 requires a value" >&2; exit 2; }; MODEL="$2"; shift 2;;
    --host) [ $# -ge 2 ] || { echo "$1 requires a value" >&2; exit 2; }; HOST="$2"; shift 2;;
    --port) [ $# -ge 2 ] || { echo "$1 requires a value" >&2; exit 2; }; PORT="$2"; shift 2;;
    --llama-port) [ $# -ge 2 ] || { echo "$1 requires a value" >&2; exit 2; }; LLAMA_PORT="$2"; shift 2;;
    --force-model) FORCE_MODEL=1; shift;;
    --no-pkg) NO_PKG=1; shift;;
    --no-start) NO_START=1; shift;;
    -h|--help) usage; exit 0;;
    *) echo "unknown option: $1" >&2; exit 2;;
  esac
done

case "$ROLE" in ai|server|screen) ;; *) echo "--role must be ai, server or screen" >&2; exit 2;; esac
validate_port "--port" "$PORT"
validate_port "--llama-port" "$LLAMA_PORT"
PORT=$((10#$PORT))
LLAMA_PORT=$((10#$LLAMA_PORT))
case "$HOST" in
  ''|*[!A-Za-z0-9._:-]*) echo "--host contains invalid characters: $HOST" >&2; exit 2;;
esac
if [ "$REF_SET" = 1 ]; then
  validate_ref "$REF"
  if [ "$RAW_EXPLICIT" = 0 ]; then
    RAW="https://raw.githubusercontent.com/axzoraharry/axzora-node/${REF}"
  fi
fi
RAW="$(strip_trailing_slashes "$RAW")"
validate_raw_url "$RAW"

CLEAN_REGISTRIES=()
if [ ${#REGISTRIES[@]} -gt 0 ]; then
  for reg in "${REGISTRIES[@]}"; do
    reg="$(strip_trailing_slashes "$reg")"
    validate_registry_url "$reg"
    CLEAN_REGISTRIES+=("$reg")
  done
else
  CLEAN_REGISTRIES=("https://axzora-server-k39z.onrender.com")
fi
REGISTRIES=("${CLEAN_REGISTRIES[@]}")
[ "$ROLE" = server ] && REGISTRIES+=("http://127.0.0.1:8800")

INSTALLER_VERSION=1.3
STAGE=start LAST_ERR="" NODE_ID="" WATCH_PID=""
say() { printf '\n\033[1;36m==> %s\033[0m\n' "$*"; }
# A warning is also the "last error" the Devices screen shows for this node.
warn() { printf '\033[1;33m[!] %s\033[0m\n' "$*"; LAST_ERR="$*"; report "$STAGE" -1 "" "$*"; }
DIR="${AXZORA_NODE_DIR:-$HOME/.axzora-node}"
mkdir -p "$DIR/models" "$DIR/logs" "$DIR/run"

# ---- live install status ------------------------------------------------------
# Every stage, the download percentage (every 5 %) and errors are posted to
# POST <registry>/nodes/status so the Devices screen (and Harry's assistant)
# can follow the install without screenshots. Strictly best-effort: short
# timeouts, every failure ignored, nothing is sent without a token, and the
# token goes in a 0600 header file, not on curl's command line.
jesc() { printf '%s' "$1" | tr -d '\000-\037' | cut -c1-280 | sed 's/\\/\\\\/g; s/"/\\"/g' | tr -d '\n'; }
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

sha256_file() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" | awk '{print $1}'
  else
    return 1
  fi
}

curl_health() {
  local url="$1" esc
  if [ -n "${TOKEN:-}" ]; then
    esc="${TOKEN//\\/\\\\}"
    esc="${esc//\"/\\\"}"
    printf 'header = "Authorization: Bearer %s"\n' "$esc" | curl -fsS -K - "$url"
  else
    curl -fsS "$url"
  fi
}

IS_TERMUX=0; [ -n "${PREFIX:-}" ] && [[ "$PREFIX" == *com.termux* ]] && IS_TERMUX=1

# ---- token -----------------------------------------------------------------
if [ -z "$TOKEN" ] && [ -n "$TOKEN_FILE" ]; then
  [ -r "$TOKEN_FILE" ] || { echo "--token-file is not readable: $TOKEN_FILE" >&2; exit 2; }
  TOKEN="$(head -n1 "$TOKEN_FILE")"
fi
if [ -z "$TOKEN" ]; then
  for f in "$DIR/token" "$HOME/axzora-server/config/node_token"; do
    [ -s "$f" ] && { TOKEN="$(head -n1 "$f")"; break; }
  done
fi
TOKEN="$(printf '%s' "$TOKEN" | tr -d '[:space:]')"
if [ -n "$TOKEN" ]; then
  (umask 077; printf '%s\n' "$TOKEN" > "$DIR/token"; printf 'Authorization: Bearer %s\n' "$TOKEN" > "$DIR/.auth")
  chmod 600 "$DIR/token" "$DIR/.auth"
else
  warn "No --token given: the agent runs in unconfigured mode (/v1/* closed) until you rerun with --token-file."
fi

if [ -z "$NAME" ]; then
  NAME="$(getprop ro.product.model 2>/dev/null || true)"; [ -n "$NAME" ] || NAME="$(hostname)"
fi
ID_FILE="$DIR/id"
[ -s "$ID_FILE" ] || { echo "node-$(od -An -N4 -tx1 /dev/urandom | tr -d ' \n')" > "$ID_FILE"; }
NODE_ID="$(tr -d '[:space:]' < "$ID_FILE")"

# Clean up watcher + temporary .auth file on exit, and report failures before deleting .auth.
cleanup_on_exit() {
  local rc=$?
  if [ -n "${WATCH_PID:-}" ]; then
    kill "$WATCH_PID" 2>/dev/null || true
    wait "$WATCH_PID" 2>/dev/null || true
    WATCH_PID=""
  fi
  if [ "$rc" != 0 ]; then
    report failed -1 "$STAGE" "${LAST_ERR:-installer stopped (exit $rc) during $STAGE}"
  fi
  rm -f "$DIR/.auth"
}
trap cleanup_on_exit EXIT
stage start -1 "installer $INSTALLER_VERSION, role $ROLE, model $MODEL"

# ---- packages --------------------------------------------------------------
if [ "$NO_PKG" = 0 ]; then
  if [ "$IS_TERMUX" = 1 ]; then
    stage packages
    say "Installing packages (nodejs, curl, git, termux-api, iproute2)"
    yes | pkg update -y >/dev/null 2>&1 || true
    pkg install -y nodejs-lts curl git termux-api iproute2 procps </dev/null >/dev/null 2>&1 \
      || pkg install -y nodejs curl git termux-api iproute2 procps
  fi
fi
command -v node >/dev/null 2>&1 || { echo "node is required" >&2; exit 1; }
command -v termux-wake-lock >/dev/null 2>&1 && termux-wake-lock || true

# ---- agent -----------------------------------------------------------------
stage agent
say "Installing the node agent"
SRC_DIR=""
if [ -n "${BASH_SOURCE[0]:-}" ] && [ -f "${BASH_SOURCE[0]}" ]; then
  SRC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd || true)"
fi
if [ -n "$SRC_DIR" ] && [ -f "$SRC_DIR/agent.js" ] && [ -f "$SRC_DIR/install.sh" ]; then
  cp "$SRC_DIR/agent.js" "$DIR/agent.js"
else
  curl -fsSL "$RAW/agent.js" -o "$DIR/agent.js.new"
  mv "$DIR/agent.js.new" "$DIR/agent.js"
fi


# ---- role: ai ----------------------------------------------------------------
# One llama-server per model (Qwen on LLAMA_PORT, MedGemma on LLAMA_PORT+1).
# Parallel arrays, one entry per backend.
BE_FILE=() BE_PORT=() BE_ALIAS=() BE_TAGS=() BE_CTX=() BE_FLAGS=()
LLAMA_BIN="" MODEL_NAME="" MODEL_FILE="" MED_VERIFIED=0
MEDGEMMA_REPO=ggml-org/medgemma-2-E4B-it-GGUF
MEDGEMMA_FILE=medgemma-2-E4B-it-Q4_K_M.gguf
MEDGEMMA_BYTES=5648984352
MEDGEMMA_SHA256=dd1faa93f7ad4c163101340870d38a33d16d1006701290d96fc515fe5341da6f
download() { # repo file [expected-bytes]
  local dest="$DIR/models/$2" url="https://huggingface.co/$1/resolve/main/$2" total="${3:-}" rc=0 have=0
  if [ ! -s "$dest" ] || [ -f "$dest.part" ]; then
    say "Downloading $2 (this is the big step; it resumes if interrupted)"
    STAGE=download
    if [ -z "$total" ]; then
      total=$(curl -sIL --connect-timeout 5 -m 15 "$url" 2>/dev/null | tr -d '\r' \
        | awk 'tolower($1)=="content-length:" {v=$2} END {print v}') || total=""
    fi
    [ -f "$dest.part" ] && have=$(wc -c < "$dest.part" | tr -d ' ')
    case "$total" in ''|*[!0-9]*|0) report download -1 "$2";; *) report download $(( have * 100 / total )) "$2";; esac
    watch_download "$dest.part" "$total" "$2" </dev/null & WATCH_PID=$!
    curl -fL -# -C - --retry 5 -o "$dest.part" "$url" || rc=$?
    kill "$WATCH_PID" 2>/dev/null || true; wait "$WATCH_PID" 2>/dev/null || true; WATCH_PID=""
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
  RAM_MB=${AXZORA_NODE_RAM_MB:-$(awk '/MemTotal/ {print int($2/1024)}' /proc/meminfo 2>/dev/null || echo 0)}
  case "$RAM_MB" in ''|*[!0-9]*) RAM_MB=0;; esac
  WANT_MED=0 WANT_QWEN=1
  case "$MODEL" in
    # 12 GB Android devices report ~11200-11600 MB usable in /proc/meminfo
    medgemma) WANT_MED=1; [ "$RAM_MB" -ge 11000 ] || WANT_QWEN=0;;
    medgemma-only) WANT_MED=1; WANT_QWEN=0;;
    auto|0.5b|1.5b) ;;
    *) echo "--model must be auto, 0.5b, 1.5b, medgemma or medgemma-only" >&2; exit 2;;
  esac

  if [ "$WANT_MED" = 1 ] && [ "$WANT_QWEN" = 1 ] && [ "$LLAMA_PORT" -ge 65535 ]; then
    echo "--llama-port must be <= 65534 when serving both Qwen and MedGemma" >&2; exit 2
  fi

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
    [ "$WANT_MED" = 1 ] && command -v llama-server >/dev/null 2>&1 && { pkg upgrade -y llama-cpp >/dev/null 2>&1 || true; }
  fi
  if ! command -v llama-server >/dev/null 2>&1; then
    if [ "$IS_TERMUX" = 1 ] && [ "$NO_PKG" = 0 ]; then
      pkg install -y llama-cpp >/dev/null 2>&1 || {
        warn "llama-cpp package unavailable; building from source (10-30 min)"
        pkg install -y cmake clang make git
        rm -rf "$DIR/llama.cpp"; git clone --depth 1 https://github.com/ggml-org/llama.cpp "$DIR/llama.cpp"
        cmake -S "$DIR/llama.cpp" -B "$DIR/llama.cpp/build" -DLLAMA_CURL=OFF -DGGML_OPENMP=OFF
        cmake --build "$DIR/llama.cpp/build" --target llama-server -j "$(nproc)"
        mkdir -p "$PREFIX/bin"; cp "$DIR/llama.cpp/build/bin/llama-server" "$PREFIX/bin/"
        rm -rf "$DIR/llama.cpp"
      }
    fi
  fi
  LLAMA_BIN="$(command -v llama-server || true)"
  [ -n "$LLAMA_BIN" ] || warn "llama-server not found; the agent will report aiReady=false"

  NEXT_PORT=$LLAMA_PORT
  if [ "$WANT_QWEN" = 1 ]; then
    MODEL_FILE="$DIR/models/$MODEL_NAME.gguf"
    download "$QREPO" "$MODEL_NAME.gguf" || true
    if [ -s "$MODEL_FILE" ]; then
      BE_FILE+=("$MODEL_FILE"); BE_PORT+=("$NEXT_PORT"); BE_ALIAS+=(""); BE_TAGS+=(""); BE_CTX+=(2048); BE_FLAGS+=("")
      NEXT_PORT=$((NEXT_PORT + 1))
    else
      warn "Qwen model $MODEL_NAME.gguf is missing or empty; skipping Qwen backend"
      MODEL_FILE=""
      MODEL_NAME=""
    fi
  fi
  if [ "$WANT_MED" = 1 ]; then
    MED_PATH="$DIR/models/$MEDGEMMA_FILE"
    MED_VERIFIED=0
    download "$MEDGEMMA_REPO" "$MEDGEMMA_FILE" "$MEDGEMMA_BYTES" || true
    if [ -s "$MED_PATH" ]; then
      GOT=$(wc -c < "$MED_PATH" | tr -d ' ')
      if [ "$GOT" != "$MEDGEMMA_BYTES" ]; then
        warn "$MEDGEMMA_FILE is $GOT bytes, expected $MEDGEMMA_BYTES; deleting it, rerun to download again"
        rm -f "$MED_PATH"
      else
        stage verify -1 "$MEDGEMMA_FILE"
        say "Checking the download (sha256)"
        GOT_SHA=""
        if ! GOT_SHA="$(sha256_file "$MED_PATH")"; then
          rm -f "$MED_PATH"
          LAST_ERR="sha256sum or shasum is required to verify $MEDGEMMA_FILE; refusing unverified model"
          echo "$LAST_ERR" >&2
          exit 4
        fi
        if [ "$GOT_SHA" != "$MEDGEMMA_SHA256" ]; then
          warn "checksum mismatch; deleting $MEDGEMMA_FILE, rerun to download again"; rm -f "$MED_PATH"
        else
          MED_VERIFIED=1
        fi
      fi
    fi
    if [ "$MED_VERIFIED" = 1 ]; then
      # --reasoning off: without it MedGemma "thinks" for hundreds of tokens
      # first, which is far too slow on a phone and can leave the answer empty.
      BE_FILE+=("$MED_PATH"); BE_PORT+=("$NEXT_PORT"); BE_ALIAS+=("medgemma-2-e4b-it-q4_k_m"); BE_TAGS+=("health")
      BE_CTX+=(4096); BE_FLAGS+=("--reasoning off")
      printf 'HAI-DEF is provided under and subject to the Health AI Developer Foundations Terms of Use found at https://developers.google.com/health-ai-developer-foundations/terms\n' > "$DIR/models/NOTICE-medgemma.txt"
    elif [ "${#BE_FILE[@]}" -gt 0 ]; then
      warn "MedGemma is not installed (download missing or failed verification); the node will serve Qwen only"
    else
      warn "MedGemma is not installed (download missing or failed verification)"
    fi
  fi
  [ "${#BE_FILE[@]}" -gt 0 ] || { [ "$NO_START" = 1 ] || warn "no AI model available; the agent will report aiReady=false"; }
fi

# ---- role: server ------------------------------------------------------------
if [ "$ROLE" = server ]; then
  if [ ! -f "$HOME/axzora-server/server.js" ]; then
    say "Fetching axzora-server (private repo: needs 'gh auth login' on this device)"
    if command -v gh >/dev/null 2>&1; then gh repo clone axzoraharry/axzora-server "$HOME/axzora-server" || true
    else git clone https://github.com/axzoraharry/axzora-server "$HOME/axzora-server" </dev/null || true; fi
  fi
  [ -f "$HOME/axzora-server/server.js" ] || warn "axzora-server missing: run 'pkg install gh && gh auth login', then rerun this installer."
fi

# ---- stop previous install BEFORE overwriting stop.sh / config ---------------
PREV_STOPPED=0
if [ "$NO_START" = 0 ] && [ -x "$DIR/stop.sh" ]; then
  say "Stopping previous axzora-node processes"
  bash "$DIR/stop.sh" >/dev/null 2>&1 || true
  PREV_STOPPED=1
fi

# ---- config ------------------------------------------------------------------
stage configure
[ -n "$MODEL_NAME" ] || { [ "${#BE_FILE[@]}" -gt 0 ] && MODEL_NAME="$(basename "${BE_FILE[0]}" .gguf)"; } || true

NODE_CFG_ARGS=(
  "$DIR/config.json"
  "$NODE_ID"
  "$NAME"
  "$ROLE"
  "$HOST"
  "$PORT"
  "$LLAMA_PORT"
  "$MODEL_NAME"
  "${#REGISTRIES[@]}"
  "${REGISTRIES[@]}"
  "${#BE_FILE[@]}"
)
for i in "${!BE_FILE[@]}"; do
  bn="$(basename "${BE_FILE[$i]}" .gguf | tr 'A-Z' 'a-z')"
  [ -n "${BE_ALIAS[$i]}" ] && bn="${BE_ALIAS[$i]}"
  NODE_CFG_ARGS+=("http://127.0.0.1:${BE_PORT[$i]}" "$bn" "${BE_TAGS[$i]}")
done

(umask 077; node -e '
  const fs = require("fs");
  const a = process.argv.slice(1);
  let idx = 0;
  const outFile = a[idx++];
  const id = a[idx++];
  const name = a[idx++];
  const role = a[idx++];
  const host = a[idx++];
  const port = Number(a[idx++]);
  const llamaPort = Number(a[idx++]);
  const model = a[idx++];
  const regCount = Number(a[idx++]);
  const registries = a.slice(idx, idx + regCount);
  idx += regCount;
  const beCount = Number(a[idx++]);
  const backends = [];
  for (let i = 0; i < beCount; i++) {
    const url = a[idx++];
    const m = a[idx++];
    const tag = a[idx++];
    backends.push({ url, model: m, tags: tag ? [tag] : [] });
  }
  const cfg = {
    id,
    name,
    role,
    host,
    port,
    llamaUrl: `http://127.0.0.1:${llamaPort}`,
    model,
    backends,
    registries,
  };
  fs.writeFileSync(outFile, JSON.stringify(cfg, null, 2) + "\n", { mode: 0o600 });
' "${NODE_CFG_ARGS[@]}")
chmod 600 "$DIR/config.json"

# ---- start / supervise / stop scripts ----------------------------------------
Q_DIR="$(shquote "$DIR")"
Q_HOME="$(shquote "$HOME")"
Q_ROLE="$(shquote "$ROLE")"
case "$HOST" in
  0.0.0.0) HEALTH_HOST="127.0.0.1";;
  ::) HEALTH_HOST="::1";;
  *) HEALTH_HOST="$HOST";;
esac
HEALTH_URL_HOST="$HEALTH_HOST"
case "$HEALTH_URL_HOST" in
  \[*\]) ;;
  *:*) HEALTH_URL_HOST="[$HEALTH_URL_HOST]";;
esac
HEALTH_URL="http://${HEALTH_URL_HOST}:${PORT}/health"
Q_HEALTH_HOST="$(shquote "$HEALTH_HOST")"
Q_HEALTH_URL_HOST="$(shquote "$HEALTH_URL_HOST")"

SUP_LLAMA=""
LLAMA_PORTS_LIST="$LLAMA_PORT"
if [ "$ROLE" = ai ] && [ -n "$LLAMA_BIN" ]; then
  Q_LLAMA_BIN="$(shquote "$LLAMA_BIN")"
  LLAMA_PORTS_LIST=""
  for i in "${!BE_FILE[@]}"; do
    q_file="$(shquote "${BE_FILE[$i]}")"
    be_p="${BE_PORT[$i]}"
    be_c="${BE_CTX[$i]}"
    extra_flags=""
    [ -n "${BE_FLAGS[$i]}" ] && extra_flags=" ${BE_FLAGS[$i]}"
    [ -n "${BE_ALIAS[$i]}" ] && extra_flags="$extra_flags --alias $(shquote "${BE_ALIAS[$i]}")"
    LLAMA_PORTS_LIST="$LLAMA_PORTS_LIST $be_p"
    SUP_LLAMA="$SUP_LLAMA  if [ -s $q_file ] && ! pid_alive \"\$DIR/run/llama-$be_p.pid\"; then
    nohup $Q_LLAMA_BIN -m $q_file -c $be_c -np 1 \\
      -t \$(( \$(nproc) > 4 ? 4 : \$(nproc) ))$extra_flags --host 127.0.0.1 --port $be_p \\
      >> \"\$DIR/logs/llama-$be_p.log\" 2>&1 &
    echo \$! > \"\$DIR/run/llama-$be_p.pid\"
  fi
"
  done
  LLAMA_PORTS_LIST="${LLAMA_PORTS_LIST# }"
fi
[ -n "$LLAMA_PORTS_LIST" ] || LLAMA_PORTS_LIST="$LLAMA_PORT"

cat > "$DIR/start.sh" <<SH
#!/usr/bin/env bash
# Starts (or keeps alive) everything this node runs. Safe to run repeatedly.
set -euo pipefail
DIR=$Q_DIR
mkdir -p "\$DIR/logs" "\$DIR/run"
command -v termux-wake-lock >/dev/null 2>&1 && termux-wake-lock || true
if [ -s "\$DIR/run/supervise.pid" ]; then
  spid="\$(cat "\$DIR/run/supervise.pid" 2>/dev/null || true)"
  case "\$spid" in
    ''|*[!0-9]*) ;;
    *) if kill -0 "\$spid" 2>/dev/null; then echo "axzora-node already running"; exit 0; fi;;
  esac
fi
nohup bash "\$DIR/supervise.sh" >> "\$DIR/logs/supervise.log" 2>&1 &
echo \$! > "\$DIR/run/supervise.pid"
echo "axzora-node started"
SH

cat > "$DIR/supervise.sh" <<SH
#!/usr/bin/env bash
# Restarts any part of the node that dies. Checked every 20 s.
DIR=$Q_DIR
HOME_DIR=$Q_HOME
ROLE=$Q_ROLE
mkdir -p "\$DIR/logs" "\$DIR/run"
echo \$\$ > "\$DIR/run/supervise.pid"

pid_alive() {
  [ -s "\$1" ] || return 1
  local p
  p="\$(cat "\$1" 2>/dev/null || true)"
  case "\$p" in ''|*[!0-9]*) return 1;; esac
  kill -0 "\$p" 2>/dev/null
}

while true; do
  if ! pid_alive "\$DIR/run/agent.pid"; then
    AXZORA_NODE_DIR="\$DIR" nohup node "\$DIR/agent.js" >> "\$DIR/logs/agent.log" 2>&1 &
    echo \$! > "\$DIR/run/agent.pid"
  fi
$SUP_LLAMA  if [ "\$ROLE" = server ] && [ -f "\$HOME_DIR/axzora-server/server.js" ] && ! pid_alive "\$DIR/run/axzora-server.pid"; then
    (cd "\$HOME_DIR/axzora-server" && PORT=8800 AXZORA_DATA_DIR="\$HOME_DIR/axzora-server-data" exec node server.js) >> "\$DIR/logs/axzora-server.log" 2>&1 &
    echo \$! > "\$DIR/run/axzora-server.pid"
  fi
  for f in "\$DIR"/logs/*.log; do
    [ -f "\$f" ] || continue
    sz=\$(wc -c < "\$f" 2>/dev/null | tr -d ' ') || continue
    case "\$sz" in ''|*[!0-9]*) continue;; esac
    if [ "\$sz" -gt 5000000 ]; then
      tail -c 1000000 "\$f" > "\$f.tmp" && cat "\$f.tmp" > "\$f" && rm -f "\$f.tmp"
    fi
  done
  sleep 20
done
SH

cat > "$DIR/stop.sh" <<SH
#!/usr/bin/env bash
DIR=$Q_DIR
stop_pidfile() {
  local pf="\$1" p
  [ -f "\$pf" ] || return 0
  p="\$(cat "\$pf" 2>/dev/null || true)"
  rm -f "\$pf"
  case "\$p" in ''|*[!0-9]*) return 0;; esac
  kill "\$p" 2>/dev/null || true
}
# Stop supervisor first so it cannot respawn children while stopping.
stop_pidfile "\$DIR/run/supervise.pid"
for pf in "\$DIR"/run/*.pid; do
  [ -f "\$pf" ] && stop_pidfile "\$pf"
done
# Scoped fallback for upgrades from older installs without pidfiles.
pkill -f "\$DIR/supervise.sh" 2>/dev/null || true
pkill -f "node \$DIR/agent.js" 2>/dev/null || true
for p in $LLAMA_PORTS_LIST; do
  pkill -f "llama-server.*--port \$p( |\\\$)" 2>/dev/null || true
done
echo "axzora-node stopped"
SH

chmod +x "$DIR"/*.sh

if [ "$IS_TERMUX" = 1 ]; then
  mkdir -p "$HOME/.termux/boot"
  cat > "$HOME/.termux/boot/axzora-node.sh" <<SH
#!/data/data/com.termux/files/usr/bin/sh
termux-wake-lock
bash $Q_DIR/start.sh
SH
  chmod +x "$HOME/.termux/boot/axzora-node.sh"
fi

BIN="${PREFIX:-$HOME/.local}/bin"; mkdir -p "$BIN"
cat > "$BIN/axzora-node" <<SH
#!/usr/bin/env bash
DIR=$Q_DIR
HEALTH_HOST=$Q_HEALTH_HOST
HEALTH_URL_HOST=$Q_HEALTH_URL_HOST
PORT=$PORT
SH
cat >> "$BIN/axzora-node" <<'SH'
case "$HEALTH_HOST" in
  \[*\]) HEALTH_URL_HOST="$HEALTH_HOST";;
  *:*) HEALTH_URL_HOST="[$HEALTH_HOST]";;
  *) HEALTH_URL_HOST="$HEALTH_HOST";;
esac
HEALTH_URL="http://${HEALTH_URL_HOST}:${PORT}/health"
case "${1:-status}" in
  start) bash "$DIR/start.sh";;
  stop) bash "$DIR/stop.sh";;
  restart) bash "$DIR/stop.sh"; sleep 1; bash "$DIR/start.sh";;
  logs) tail -n 40 "$DIR"/logs/*.log;;
  status|*)
    rc=0
    tok=""
    [ -s "$DIR/token" ] && tok="$(head -n1 "$DIR/token" | tr -d '[:space:]')"
    if [ -n "$tok" ]; then
      esc="${tok//\\/\\\\}"
      esc="${esc//\"/\\\"}"
      printf 'header = "Authorization: Bearer %s"\n' "$esc" | curl -sS -K - "$HEALTH_URL" || rc=$?
    else
      curl -sS "$HEALTH_URL" || rc=$?
    fi
    echo
    exit "$rc"
    ;;
esac
SH
chmod +x "$BIN/axzora-node"

if [ "$NO_START" = 0 ]; then
  stage starting
  say "Starting"
  if [ "$PREV_STOPPED" = 1 ]; then
    sleep 3 # let a big llama-server finish shutting down before it is started again
  fi
  bash "$DIR/start.sh"
  for i in $(seq 1 15); do
    curl_health "$HEALTH_URL" >/dev/null 2>&1 && break
    sleep 1
  done
  curl_health "$HEALTH_URL" || warn "agent did not answer yet; check: axzora-node logs"
  echo
  if [ "$ROLE" = ai ] && [ "$WANT_MED" = 1 ] && [ "$MED_VERIFIED" = 1 ] && [ -s "${MED_PATH:-/nonexistent}" ]; then
    stage loading -1 "$MEDGEMMA_FILE"
    say "Loading MedGemma (can take a minute or two the first time)"
    OKMED=0
    for i in $(seq 1 90); do
      if curl_health "$HEALTH_URL" 2>/dev/null | node -e '
        const fs = require("fs");
        try {
          const h = JSON.parse(fs.readFileSync(0, "utf8"));
          const ok = Array.isArray(h.backends) && h.backends.some((b) =>
            b && b.ready === true && (
              /medgemma/i.test(String(b.model || "")) ||
              (Array.isArray(b.tags) && b.tags.includes("health"))
            )
          );
          process.exit(ok ? 0 : 1);
        } catch { process.exit(1); }
      '; then
        OKMED=1
        break
      fi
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
    account/tailnet as your main phone. To accept remote cluster traffic, pass
    --host <your-tailscale-ip> (or --host 0.0.0.0) when installing, or set
    "host" in ~/.axzora-node/config.json.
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
