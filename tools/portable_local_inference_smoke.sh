#!/usr/bin/env bash
# Serve one completion from a real local engine on this machine.
#
# The other lanes prove the wire layer answers and the engine installs. This is
# the third piece: llama.cpp is started as the host's child, the GGUF is loaded,
# and a chat completion comes back through `/v1/chat/completions`. Everything
# here is the shipped binary — no stub engine, no in-process fake.
#
#   tools/portable_local_inference_smoke.sh <llama-server> <model.gguf>
set -euo pipefail

cd "$(dirname "$0")/.."

engine=${1:-}
model=${2:-}
[ -n "$engine" ] && [ -n "$model" ] || {
  echo "usage: $0 <llama-server> <model.gguf>" >&2
  exit 2
}
[ -f "$engine" ] || { echo "SMOKE|engine|FAIL missing: $engine" >&2; exit 1; }
[ -f "$model" ] || { echo "SMOKE|model|FAIL missing: $model" >&2; exit 1; }

binary=.build/debug/vericarry-server
[ -f "$binary" ] || binary=$binary.exe
[ -f "$binary" ] || { echo "SMOKE|binary|FAIL missing: $binary" >&2; exit 1; }

port=$(( (RANDOM % 20000) + 20000 ))
home=$(mktemp -d)
log=$home/host.log
pid=
cleanup() {
  if [ -n "$pid" ]; then
    # `kill` reaches MSYS native children too; no `wait` (see the host smoke).
    kill -9 "$pid" 2>/dev/null || true
  fi
  rm -rf "$home" 2>/dev/null || true
}
trap cleanup EXIT

# A fresh VERICARRY_HOME: an empty IS cannot answer from a settled result, so a
# 200 here means the engine produced the text.
# The built-in IS consumption protocol rides the instruction slot of every turn
# (ISConsumptionProtocol.base, ~1200 tokens), so the tiny 1024 window no longer
# fits the protocol plus the question; 4096 matches PortableHostRequestTests.
VERICARRY_HOME=$home \
VERICARRY_HTTP_PORT=$port \
VERICARRY_ENGINE_BIN=$engine \
VERICARRY_ENGINE_GGUF=$model \
VERICARRY_ENGINE_CTX=4096 \
VERICARRY_ENGINE_NGL=0 \
  "$binary" >"$log" 2>&1 &
pid=$!
disown "$pid" 2>/dev/null || true

echo "SMOKE|engine|$engine"
echo "SMOKE|model|$(basename "$model")|$(wc -c < "$model") bytes"

# The engine is a child process: it must load the weights before the listener
# answers. `/v1/models` first, so a start failure is not mistaken for slow decode.
deadline=$((SECONDS + 180))
until curl -sS -m 5 "http://127.0.0.1:$port/v1/models" >/dev/null 2>&1; do
  if ! kill -0 "$pid" 2>/dev/null; then
    echo "SMOKE|start|FAIL host exited while the engine was loading" >&2
    sed -n '1,40p' "$log" >&2
    exit 1
  fi
  [ "$SECONDS" -lt "$deadline" ] || {
    echo "SMOKE|start|FAIL no listener within 180s" >&2
    sed -n '1,40p' "$log" >&2
    exit 1
  }
  sleep 2
done

body=$(curl -sS -m 120 -H 'Content-Type: application/json' \
  -d '{"model":"local","messages":[{"role":"user","content":"Reply with one word."}],"stream":false,"max_tokens":16}' \
  "http://127.0.0.1:$port/v1/chat/completions") || {
  echo "SMOKE|completion|FAIL request failed" >&2
  sed -n '1,40p' "$log" >&2
  exit 1
}

case $body in
  *'"choices"'*) ;;
  *)
    echo "SMOKE|completion|FAIL no choices: $body" >&2
    sed -n '1,40p' "$log" >&2
    exit 1
    ;;
esac
if printf '%s' "$body" | grep -Eq '"content":"[^"]+'; then
  echo "SMOKE|completion|$(printf '%s' "$body" | sed -n 's/.*"content":"\([^"]\{1,40\}\).*/\1/p')"
else
  echo "SMOKE|completion|FAIL empty content: $body" >&2
  exit 1
fi
echo "SMOKE|verdict|PASS"
