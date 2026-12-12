#!/usr/bin/env bash
# setup.sh: installs Pip's local AI stack and checks that it runs.
#
# What it does (everything is free; after this, Pip works offline):
#   1. installs Ollama and whisper.cpp with Homebrew
#   2. starts Ollama as a background service (localhost only)
#   3. pulls the vision models: qwen3-vl:4b-instruct and qwen3-vl:2b-instruct
#   4. downloads the whisper models and checks their SHA-256
#   5. runs smoke tests and prints a PASS / WARN / FAIL table
#
# Usage: ./setup.sh [--whisper-only] [--skip-2b] [--with-small] [--check] [--help]
set -euo pipefail

MODELS_DIR="$HOME/Library/Application Support/Pip/models"
OLLAMA_URL="http://127.0.0.1:11434"
LLM_MAIN="qwen3-vl:4b-instruct"
LLM_SMALL="qwen3-vl:2b-instruct"

# name|url|bytes|sha256 (sizes and hashes read from Hugging Face on 2026-12-12)
WHISPER_MAIN="ggml-large-v3-turbo-q5_0.bin|https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-large-v3-turbo-q5_0.bin|574041195|394221709cd5ad1f40c46e6031ca61bce88931e6e088c188294c6d5a55ffa7e2"
WHISPER_SMALL="ggml-small-q5_1.bin|https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-small-q5_1.bin|190085487|ae85e4a935d7a567bd102fe55afc16bb595bdb618e11b2fc7591bc08120411bb"
WHISPER_VAD="ggml-silero-v6.2.0.bin|https://huggingface.co/ggml-org/whisper-vad/resolve/main/ggml-silero-v6.2.0.bin|885098|2aa269b785eeb53a82983a20501ddf7c1d9c48e33ab63a41391ac6c9f7fb6987"

WHISPER_ONLY=0
SKIP_2B=0
WITH_SMALL=0
CHECK_ONLY=0

usage() {
  cat <<'EOF'
Usage: ./setup.sh [options]

  (no options)    install everything, download all models, run the smoke tests
  --whisper-only  only download the whisper model files (no Homebrew needed)
  --skip-2b       don't pull the smaller qwen3-vl:2b-instruct model (saves 1.9 GB)
  --with-small    also download ggml-small-q5_1.bin (190 MB, faster, less accurate)
  --check         install nothing; only run the smoke tests
  --help          show this help
EOF
}

for arg in "$@"; do
  case "$arg" in
    --whisper-only) WHISPER_ONLY=1 ;;
    --skip-2b)      SKIP_2B=1 ;;
    --with-small)   WITH_SMALL=1 ;;
    --check)        CHECK_ONLY=1 ;;
    --help|-h)      usage; exit 0 ;;
    *) echo "Unknown option: $arg" >&2; usage >&2; exit 64 ;;
  esac
done

RESULTS=()
record() { RESULTS+=("$1|$2|$3"); }   # STATUS|test|detail
step() { printf '\n==> %s\n' "$*"; }

TMP="$(mktemp -d "${TMPDIR:-/tmp}/pip-setup.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT

print_summary() {
  local fails=0 line status name detail
  printf '\n%-6s %-36s %s\n' "RESULT" "CHECK" "DETAIL"
  printf '%-6s %-36s %s\n' "------" "------------------------------------" "------"
  for line in "${RESULTS[@]}"; do
    IFS='|' read -r status name detail <<<"$line"
    printf '%-6s %-36s %s\n' "$status" "$name" "$detail"
    if [[ "$status" == "FAIL" ]]; then fails=$((fails + 1)); fi
  done
  echo
  if (( fails > 0 )); then
    echo "$fails check(s) failed."
    return 1
  fi
  echo "No failures."
}

# ---------------------------------------------------------------- preflight
preflight() {
  step "Checking this Mac"
  if [[ "$(uname -m)" != "arm64" ]]; then
    echo "Pip needs an Apple silicon Mac (arm64). Found: $(uname -m)" >&2
    exit 1
  fi
  local major
  major="$(sw_vers -productVersion | cut -d. -f1)"
  if (( major < 14 )); then
    echo "Pip needs macOS 14 or later. Found: $(sw_vers -productVersion)" >&2
    exit 1
  fi
  local free_gb
  free_gb="$(df -g "$HOME" | awk 'NR==2 {print $4}')"
  echo "macOS $(sw_vers -productVersion), arm64, ${free_gb} GB free"
  if (( free_gb < 8 )); then
    echo "Warning: the models need about 6 GB. Only ${free_gb} GB is free." >&2
  fi
}

# ---------------------------------------------------------------- homebrew
BREW=""
find_brew() {
  if command -v brew >/dev/null 2>&1; then
    BREW="$(command -v brew)"
  elif [[ -x /opt/homebrew/bin/brew ]]; then
    BREW=/opt/homebrew/bin/brew
  else
    cat >&2 <<'EOF'

Homebrew isn't installed. Install it yourself (it asks for your password), using
the official command from https://brew.sh :

  /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"

Then run ./setup.sh again.
EOF
    exit 2
  fi
  eval "$("$BREW" shellenv)"
  echo "Homebrew: $BREW ($("$BREW" --version | head -1))"
}

install_tools() {
  step "Installing Ollama and whisper.cpp"
  local f
  for f in ollama whisper.cpp; do
    if "$BREW" list --formula "$f" >/dev/null 2>&1; then
      echo "$f is already installed ($("$BREW" list --versions "$f"))"
    else
      "$BREW" install "$f"
    fi
  done
}

ollama_up() { curl -fsS --max-time 2 "$OLLAMA_URL/" 2>/dev/null | grep -q "Ollama is running"; }

start_ollama() {
  step "Starting Ollama"
  if ollama_up; then
    echo "Ollama is already running."
    return
  fi
  "$BREW" services start ollama
  local i
  for i in $(seq 1 30); do
    if ollama_up; then echo "Ollama is running."; return; fi
    sleep 1
  done
  echo "Ollama didn't start within 30 s. Try: brew services restart ollama" >&2
  exit 1
}

pull_models() {
  step "Pulling vision models (this is the big download)"
  ollama pull "$LLM_MAIN"
  if (( SKIP_2B == 0 )); then
    ollama pull "$LLM_SMALL"
  fi
}

# ---------------------------------------------------------------- whisper files
file_size() { stat -f %z "$1"; }
file_sha() { shasum -a 256 "$1" | awk '{print $1}'; }

download_file() {
  local spec="$1" name url bytes sha dest part
  IFS='|' read -r name url bytes sha <<<"$spec"
  dest="$MODELS_DIR/$name"
  part="$dest.part"

  if [[ -f "$dest" && "$(file_size "$dest")" == "$bytes" && "$(file_sha "$dest")" == "$sha" ]]; then
    echo "$name is already downloaded and verified."
    record PASS "download $name" "already present, SHA-256 OK"
    return
  fi

  echo "Downloading $name ($(( bytes / 1000000 )) MB)"
  if [[ ! -f "$part" || "$(file_size "$part")" -lt "$bytes" ]]; then
    if ! curl -L --fail --retry 3 -C - -o "$part" "$url"; then
      record FAIL "download $name" "curl failed (network?); run again to resume"
      return
    fi
  fi

  if [[ "$(file_size "$part")" != "$bytes" ]]; then
    record FAIL "download $name" "size $(file_size "$part"), expected $bytes"
    rm -f "$part"
    return
  fi
  if [[ "$(file_sha "$part")" != "$sha" ]]; then
    record FAIL "download $name" "SHA-256 mismatch; file deleted"
    rm -f "$part"
    return
  fi
  mv "$part" "$dest"
  record PASS "download $name" "SHA-256 OK"
}

download_whisper() {
  step "Downloading whisper models to $MODELS_DIR"
  mkdir -p "$MODELS_DIR"
  download_file "$WHISPER_MAIN"
  download_file "$WHISPER_VAD"
  if (( WITH_SMALL == 1 )); then
    download_file "$WHISPER_SMALL"
  fi
}

# ---------------------------------------------------------------- smoke tests
# Runs whisper-cli on a 16 kHz WAV. Prints "<lang>|<text>".
whisper_run() {
  local wav="$1" model="$MODELS_DIR/ggml-large-v3-turbo-q5_0.bin" lang text
  whisper-cli -m "$model" -f "$wav" -l auto -nt >"$TMP/out.txt" 2>"$TMP/err.txt" || true
  lang="$(grep -o 'auto-detected language: [a-z]*' "$TMP/err.txt" | head -1 | awk '{print $3}' || true)"
  text="$(tr '\n' ' ' <"$TMP/out.txt" | sed 's/^ *//; s/ *$//')"
  echo "${lang:-?}|$text"
}

say_to_wav() {   # voice, text, output.wav
  say -v "$1" "$2" -o "$TMP/say.aiff"
  afconvert -f WAVE -d LEI16@16000 -c 1 "$TMP/say.aiff" "$3"
}

smoke_tests() {
  step "Smoke tests"

  # S1: Ollama answers on localhost
  if ollama_up; then
    record PASS "S1 Ollama running" "$OLLAMA_URL"
  else
    record FAIL "S1 Ollama running" "no answer on $OLLAMA_URL (brew services start ollama)"
  fi

  # S2: Ollama listens on loopback only
  local addrs bad
  addrs="$(lsof -nP -iTCP:11434 -sTCP:LISTEN 2>/dev/null | awk 'NR>1 {print $9}' | sort -u | tr '\n' ' ' || true)"
  bad="$(echo "$addrs" | tr ' ' '\n' | grep -vE '^(127\.0\.0\.1|\[::1\]):11434$' | grep -v '^$' || true)"
  if [[ -z "$addrs" ]]; then
    record FAIL "S2 Ollama loopback only" "no listening socket found"
  elif [[ -n "$bad" ]]; then
    record FAIL "S2 Ollama loopback only" "also listens on: $bad"
  else
    record PASS "S2 Ollama loopback only" "$addrs"
  fi

  # S3: the vision model reads an image
  local icon=/System/Applications/Calculator.app/Contents/Resources/AppIcon.icns
  if [[ -f "$icon" ]] && ollama_up; then
    sips -s format png -Z 512 "$icon" --out "$TMP/icon.png" >/dev/null
    printf '{"model":"%s","stream":false,"keep_alive":"5m","messages":[{"role":"user","content":"Which app'"'"'s icon is this? Answer with the app name only.","images":["%s"]}]}' \
      "$LLM_MAIN" "$(base64 -i "$TMP/icon.png" | tr -d '\n')" >"$TMP/req.json"
    if curl -fsS --max-time 300 "$OLLAMA_URL/api/chat" -d @"$TMP/req.json" -o "$TMP/resp.json"; then
      local answer secs
      answer="$(plutil -extract message.content raw -o - "$TMP/resp.json" 2>/dev/null | tr '\n' ' ' || true)"
      secs="$(plutil -extract total_duration raw -o - "$TMP/resp.json" 2>/dev/null | awk '{printf "%.1f", $1/1e9}' || true)"
      if echo "$answer" | grep -qi calculator; then
        record PASS "S3 vision ($LLM_MAIN)" "\"$answer\" in ${secs}s (includes model load)"
      else
        record WARN "S3 vision ($LLM_MAIN)" "answered \"$answer\" in ${secs}s"
      fi
    else
      record FAIL "S3 vision ($LLM_MAIN)" "request failed (is the model pulled?)"
    fi
  else
    record FAIL "S3 vision ($LLM_MAIN)" "Ollama not running or test icon missing"
  fi

  # S4-S6: whisper transcribes and detects the language
  local model="$MODELS_DIR/ggml-large-v3-turbo-q5_0.bin" jfk result lang text
  if ! command -v whisper-cli >/dev/null 2>&1 || [[ ! -f "$model" ]]; then
    record FAIL "S4-S6 whisper" "whisper-cli or $model missing"
  else
    jfk="$(find "$("$BREW" --prefix whisper.cpp)/share" -name jfk.wav 2>/dev/null | head -1 || true)"
    if [[ -n "$jfk" ]]; then
      result="$(whisper_run "$jfk")"; lang="${result%%|*}"; text="${result#*|}"
      if [[ "$lang" == "en" ]] && echo "$text" | grep -qi "ask not what your country"; then
        record PASS "S4 whisper sample (en)" "$text"
      else
        record FAIL "S4 whisper sample (en)" "lang=$lang text=$text"
      fi
    else
      record FAIL "S4 whisper sample (en)" "jfk.wav not found under the whisper.cpp share folder"
    fi

    if say_to_wav Damayanti "Selamat pagi, apa kabar hari ini?" "$TMP/id.wav"; then
      result="$(whisper_run "$TMP/id.wav")"; lang="${result%%|*}"; text="${result#*|}"
      case "$lang" in
        id) record PASS "S5 Indonesian detection" "id: $text" ;;
        ms) record WARN "S5 Indonesian detection" "detected Malay (ms); Pip corrects this (R4): $text" ;;
        *)  record FAIL "S5 Indonesian detection" "lang=$lang text=$text" ;;
      esac
    else
      record FAIL "S5 Indonesian detection" "could not make a test clip with the Damayanti voice"
    fi

    if say_to_wav Samantha "Good morning, how are you today?" "$TMP/en.wav"; then
      result="$(whisper_run "$TMP/en.wav")"; lang="${result%%|*}"; text="${result#*|}"
      if [[ "$lang" == "en" ]]; then
        record PASS "S6 English detection" "en: $text"
      else
        record FAIL "S6 English detection" "lang=$lang text=$text"
      fi
    else
      record FAIL "S6 English detection" "could not make a test clip with the Samantha voice"
    fi
  fi

  # S7: libwhisper and its header, for linking into Pip
  local prefix
  prefix="$("$BREW" --prefix)"
  if [[ -f "$prefix/include/whisper.h" && -e "$prefix/lib/libwhisper.dylib" ]]; then
    record PASS "S7 libwhisper for Pip" "$prefix/include/whisper.h, $prefix/lib/libwhisper.dylib"
  else
    record FAIL "S7 libwhisper for Pip" "whisper.h or libwhisper.dylib missing under $prefix"
  fi
}

# ---------------------------------------------------------------- main
preflight

if (( WHISPER_ONLY == 1 )); then
  download_whisper
  print_summary
  exit $?
fi

find_brew
if (( CHECK_ONLY == 0 )); then
  install_tools
  start_ollama
  pull_models
  download_whisper
fi
smoke_tests
print_summary
