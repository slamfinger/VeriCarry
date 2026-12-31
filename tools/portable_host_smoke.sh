#!/usr/bin/env bash
# Run the portable host binary on this machine and read its model list.
#
# The lanes build `VeriCarryHTTPServer` as a library and test it in-process. This
# checks the product shape: the executable links on this OS, binds the loopback
# socket backend and answers `/v1/models` from the wire layer. No upstream is
# contacted (`/v1/models` reads the declared table), so the run needs no network,
# no model file and no key.
set -euo pipefail

cd "$(dirname "$0")/.."

binary=${1:-}
if [ -z "$binary" ]; then
  binary=.build/debug/vericarry-server
  [ -f "$binary" ] || binary=$binary.exe
fi
if [ ! -x "$binary" ]; then
  echo "SMOKE|binary|FAIL missing or not executable: $binary" >&2
  exit 1
fi

port=$(( (RANDOM % 20000) + 20000 ))
log=$(mktemp)
# A host with no `VERICARRY_HOME` reads the operator's own `~/.vericarry/config.json`.
# On a machine that has one, that file declares a model and both phases below
# would start it — the run would then test the operator's setup instead of what
# this script declares, and on a developer box it fails on a model the lane
# never mentioned. The home is made once and used by both phases.
home=$(mktemp -d 2>/dev/null || mktemp -d -t vericarry-home)
export VERICARRY_HOME="$home"
pid=
cleanup() {
  if [ -n "$pid" ]; then
    # `kill` reaches MSYS native children too (it maps to TerminateProcess), and
    # unlike `taskkill //PID` it takes the pid this shell was given. No `wait`:
    # reaping a native child through the Windows API left the Windows run
    # waiting for an exit the shell never saw, and the step hit its 5m timeout
    # after the smoke had already printed PASS.
    kill -9 "$pid" 2>/dev/null || true
  fi
  rm -f "$log" 2>/dev/null || true
  rm -rf "$home" 2>/dev/null || true
}
trap cleanup EXIT

# The first declared upstream is advertised as `local`; the second keeps its own
# name. Both point at the discard port, so a routing bug that reaches upstream
# fails the run instead of hanging on a real endpoint.
VERICARRY_HTTP_PORT=$port \
VERICARRY_UPSTREAMS="[{\"base_url\":\"http://127.0.0.1:9/v1\",\"model\":\"smoke-first\",\"api_key\":\"k\"},{\"base_url\":\"http://127.0.0.1:9/v1\",\"model\":\"smoke-second\",\"api_key\":\"k\"}]" \
  "$binary" >"$log" 2>&1 &
pid=$!
# Keep the kill out of the log as a job-control message; the pid stays valid.
disown "$pid" 2>/dev/null || true

body=
deadline=$((SECONDS + 30))
while [ "$SECONDS" -lt "$deadline" ]; do
  if body=$(curl -sS -m 5 "http://127.0.0.1:$port/v1/models" 2>/dev/null) \
     && [ -n "$body" ]; then
    break
  fi
  if ! kill -0 "$pid" 2>/dev/null; then
    echo "SMOKE|start|FAIL host exited before answering" >&2
    sed -n '1,20p' "$log" >&2
    exit 1
  fi
  body=
  sleep 1
done

echo "SMOKE|binary|$binary"
echo "SMOKE|os|$(uname -s)"

if [ -z "$body" ]; then
  echo "SMOKE|models|FAIL no answer within 30s" >&2
  sed -n '1,20p' "$log" >&2
  exit 1
fi
case $body in
  *'"id":"local"'*) echo "SMOKE|models|local" ;;
  *) echo "SMOKE|models|FAIL local alias missing: $body" >&2; exit 1 ;;
esac
case $body in
  *'"id":"smoke-second"'*) echo "SMOKE|models|smoke-second" ;;
  *) echo "SMOKE|models|FAIL declared second model missing: $body" >&2; exit 1 ;;
esac

# Phase 2 — no engine, no upstream. A fresh Windows/Linux install has neither,
# and the information space needs no model: the host must serve IS anyway. The
# alternative was a host that refused to start until a weight file was declared,
# which left a new machine with no IS at all.
kill -9 "$pid" 2>/dev/null || true
pid=
rm -f "$log" 2>/dev/null || true

log=$(mktemp)
port=$(( (RANDOM % 20000) + 20000 ))
VERICARRY_HOME=$home VERICARRY_HTTP_PORT=$port "$binary" >"$log" 2>&1 &
pid=$!
disown "$pid" 2>/dev/null || true

body=
deadline=$((SECONDS + 30))
while [ "$SECONDS" -lt "$deadline" ]; do
  if body=$(curl -sS -m 5 "http://127.0.0.1:$port/v1/models" 2>/dev/null) \
     && [ -n "$body" ]; then
    break
  fi
  if ! kill -0 "$pid" 2>/dev/null; then
    echo "SMOKE|is-only|FAIL host exited before answering" >&2
    sed -n '1,20p' "$log" >&2
    exit 1
  fi
  body=
  sleep 1
done
if [ -z "$body" ]; then
  echo "SMOKE|is-only|FAIL no answer within 30s" >&2
  sed -n '1,20p' "$log" >&2
  exit 1
fi
case $body in
  *'"id":"local"'*) echo "SMOKE|is-only|local" ;;
  *) echo "SMOKE|is-only|FAIL local alias missing: $body" >&2; exit 1 ;;
esac

# `settled` is the retrieval settlement this route writes even with no index:
# the read path works, and the answer says so instead of pretending to a hit.
# The first search on a cold store does real file work, and on the Windows
# runner that outran a five-second client timeout (run 49486916308: the search
# before it was answered in 0.2 s, this one never came back). A deadline with a
# retry still fails a broken route — a broken route answers with the wrong
# shape immediately — while not failing on a busy one.
search=
last=
deadline=$((SECONDS + 30))
while [ "$SECONDS" -lt "$deadline" ]; do
  if ! kill -0 "$pid" 2>/dev/null; then
    echo "SMOKE|is-only|FAIL host exited before the search answered" >&2
    tail -20 "$log" >&2
    exit 1
  fi
  search=$(curl -sS -m 10 "http://127.0.0.1:$port/v1/vericarry/search?query=smoke" 2>/dev/null || true)
  case $search in
    *'"status":"settled"'*) break ;;
  esac
  # Keep the last answer for the failure line: an error body says why the
  # route refused, while a bare timeout leaves it empty.
  last=$search
  search=
  sleep 1
done
case $search in
  *'"status":"settled"'*) echo "SMOKE|is-only|search" ;;
  *)
    echo "SMOKE|is-only|FAIL search did not settle: ${last:-<no response>}" >&2
    tail -20 "$log" >&2
    exit 1
    ;;
esac

# An empty index is not evidence that the stack works: the round has to go in,
# be indexed and come back out. A turn write needs no model — that is the whole
# claim of this host — so the write, the hit and the settlement are all reachable
# here. The marker is per-run so a stale database cannot answer for this one.
marker="smoke-$port-$SECONDS"
round=
deadline=$((SECONDS + 30))
while [ "$SECONDS" -lt "$deadline" ]; do
  round=$(curl -sS -m 15 -X POST \
    "http://127.0.0.1:$port/v1/vericarry/chats/rounds" \
    -H 'content-type: application/json' \
    -d "{\"request_id\":\"${marker}\",\"user\":\"冒烟 ${marker}：远端宿主能否写入轮次\",\"assistant\":\"可以：轮次写入不需要模型调用，它只写库。\"}" \
    2>/dev/null || true)
  case $round in
    *'"turn_state":"committed"'*) break ;;
  esac
  round=
  sleep 1
done
case $round in
  *'"turn_state":"committed"'*) echo "SMOKE|is-only|round" ;;
  *) echo "SMOKE|is-only|FAIL round not committed: $round" >&2; exit 1 ;;
esac

found=
deadline=$((SECONDS + 20))
while [ "$SECONDS" -lt "$deadline" ]; do
  found=$(curl -sS -m 10 \
    "http://127.0.0.1:$port/v1/vericarry/search?query=$marker" 2>/dev/null || true)
  case $found in
    *'"kind":"turn"'*) break ;;
  esac
  found=
  sleep 1
done
case $found in
  *'"kind":"turn"'*) echo "SMOKE|is-only|turn-hit" ;;
  *) echo "SMOKE|is-only|FAIL written turn is not retrievable: $found" >&2; exit 1 ;;
esac

# The other half of the IS contract: a settlement writes and reads back. It is
# not consumed here — consumption needs a declared reuse contract, which is a
# product decision this smoke has no business inventing.
settle=
deadline=$((SECONDS + 30))
while [ "$SECONDS" -lt "$deadline" ]; do
  settle=$(curl -sS -m 15 -X POST \
    "http://127.0.0.1:$port/v1/vericarry/es/settle" \
    -H 'content-type: application/json' \
    -d "{\"request_id\":\"${marker}-settle\",\"query\":\"${marker} 结算\",\"output\":\"${marker} 的结算答案\",\"dependencies\":[]}" \
    2>/dev/null || true)
  case $settle in
    *'"validity":"valid"'*) break ;;
  esac
  settle=
  sleep 1
done
case $settle in
  *'"validity":"valid"'*) echo "SMOKE|is-only|settle" ;;
  *) echo "SMOKE|is-only|FAIL settlement did not settle: $settle" >&2; exit 1 ;;
esac

echo "SMOKE|verdict|PASS"
