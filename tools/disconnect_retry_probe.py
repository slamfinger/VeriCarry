#!/usr/bin/env python3
"""Disconnect -> retry prefix-preservation probe (build 94 apparatus, llama.cpp).

Open Problem #7 asks whether a client disconnect followed by a retry keeps the
prefilled physical prefix, or falls back to a cold prefill.  This probe drives
the same digest-transition chain as tools/gguf_carrier_probe.py and cuts the
connection at two moments:

  D3a  vcmm-dc1: send the tool-leg continuation with stream:true, close the TCP
       socket 0.25 s after the request bytes (expected during prefill).
  D3b  vcmm-dc2: same request, close the socket right after the first SSE
       `data:` chunk (prefill committed, generation started).

  D4a/D4b: ~1 s later, resend the exact same non-streaming request.
       PASS requires HTTP 200, usage.cached_tokens > 0 and < prompt_tokens,
       [RENDER_SHAPE] action=append with lcp==prev, and a real message back.

  N1  vcmm-dc3n: brand-new session, same messages array, one shot.  No ledger
       means no digest substitution, so cached_tokens must be 0 (the D4 cached
       reading can then only come from the prefix that was actually prefilled).

Writes request/response JSON, summary.json, console text into --out.
Exit 0 only if every criterion holds.
"""
import argparse, hashlib, json, os, re, socket, subprocess, sys, time, urllib.request, urllib.error, uuid

TOOLS = [{"type": "function", "function": {
    "name": "echo", "description": "Echo the given text back.",
    "parameters": {"type": "object", "properties": {"text": {"type": "string"}}, "required": ["text"]}}}]

RENDER_RE = re.compile(r"\[RENDER_SHAPE\] session=(\S+) prev=(\d+) cur=(\d+) lcp=(\d+) .*?action=(\w+)")
DIGEST_SPAN_RE = re.compile(r"\[DIGEST_SPAN\] session=(\S+) .*?folded=(\d+)")


def post(url, body, timeout=600):
    data = json.dumps(body, ensure_ascii=False).encode()
    req = urllib.request.Request(url, data=data, headers={"Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            return r.status, json.loads(r.read().decode())
    except urllib.error.HTTPError as e:
        return e.code, json.loads(e.read().decode() or "{}")


def get(url, timeout=5):
    try:
        with urllib.request.urlopen(url, timeout=timeout) as r:
            return r.status, json.loads(r.read().decode())
    except Exception:
        return 0, None


def read_trace(trace):
    try:
        with open(trace, "r", errors="ignore") as f:
            return f.readlines()
    except FileNotFoundError:
        return []


def lines_for(trace, sid, regex):
    out = []
    for line in read_trace(trace):
        m = regex.search(line)
        if m and m.group(1) == sid:
            out.append(line.strip()[:220])
    return out


def render_lines(trace, sid):
    out = []
    for line in read_trace(trace):
        m = RENDER_RE.search(line)
        if m and m.group(1) == sid:
            out.append(dict(prev=int(m.group(2)), cur=int(m.group(3)),
                            lcp=int(m.group(4)), action=m.group(5)))
    return out


def digest_spans(trace, sid):
    out = []
    for line in read_trace(trace):
        m = DIGEST_SPAN_RE.search(line)
        if m and m.group(1) == sid:
            out.append(int(m.group(2)))
    return out


def llama_count(trace):
    return sum(1 for line in read_trace(trace) if "[llama.cpp]" in line)


def usage_of(resp):
    u = (resp or {}).get("usage") or {}
    d = u.get("prompt_tokens_details") or {}
    return dict(prompt=u.get("prompt_tokens"), cached=d.get("cached_tokens"),
                comp=u.get("completion_tokens"))


def proc_exe_sha(pid):
    path = subprocess.run(["ps", "-o", "comm=", "-p", str(pid)],
                          capture_output=True, text=True).stdout.strip()
    try:
        h = hashlib.sha256()
        with open(path, "rb") as f:
            for chunk in iter(lambda: f.read(1 << 20), b""):
                h.update(chunk)
        return path, h.hexdigest()
    except OSError:
        return path, ""


def llama_server_procs():
    out = subprocess.run(["pgrep", "-f", "llama-server"], capture_output=True, text=True).stdout.split()
    rows = []
    for pid in out:
        cmd = subprocess.run(["ps", "-o", "command=", "-p", pid],
                             capture_output=True, text=True).stdout.strip()
        if cmd and "llama-server" in cmd and "pgrep" not in cmd:
            rows.append((pid, cmd))
    return rows


def raw_abort(host, port, path, body, mode, delay=0.25, timeout=300):
    """Send a POST and close the socket abruptly. mode: immediate | sse."""
    data = json.dumps(body, ensure_ascii=False).encode()
    head = ("POST %s HTTP/1.1\r\nHost: %s:%d\r\nContent-Type: application/json\r\n"
            "Content-Length: %d\r\nConnection: close\r\n\r\n" % (path, host, port, len(data))).encode()
    s = socket.create_connection((host, port), timeout=10)
    try:
        s.sendall(head + data)
        if mode == "immediate":
            time.sleep(delay)
            return {"mode": mode, "got": "none (closed before reading)"}
        # wait for the first SSE `data:` chunk
        buf = b""
        s.settimeout(timeout)
        deadline = time.time() + timeout
        while time.time() < deadline:
            chunk = s.recv(4096)
            if not chunk:
                break
            buf += chunk
            if b"data:" in buf:
                return {"mode": mode, "got": buf[:80].decode("utf-8", "replace")}
        return {"mode": mode, "got": "stream closed without data: " + buf[:80].decode("utf-8", "replace")}
    finally:
        try:
            s.close()
        except OSError:
            pass


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--base-url", default="http://127.0.0.1:8000")
    ap.add_argument("--trace", default=os.path.expanduser("~/.vericarry/logs/native_mlx_trace.log"))
    ap.add_argument("--model", default="LiquidAI/LFM2.5-24B-A2B-GGUF")
    ap.add_argument("--out", default="")
    a = ap.parse_args()

    base = a.base_url.rstrip("/")
    chat = base + "/v1/chat/completions"
    host, port = "127.0.0.1", 8000
    try:
        from urllib.parse import urlparse
        u = urlparse(base)
        host, port = u.hostname or host, u.port or port
    except Exception:
        pass
    out = a.out or "."
    os.makedirs(out, exist_ok=True)
    results = []

    def check(label, ok, detail):
        results.append((label, bool(ok), detail))
        print(("PASS  " if ok else "FAIL  ") + label + " :: " + detail, flush=True)

    def save(name, req, resp):
        json.dump(req, open(os.path.join(out, name + "_req.json"), "w"), ensure_ascii=False)
        json.dump(resp, open(os.path.join(out, name + "_resp.json"), "w"), ensure_ascii=False)

    def sampled(d):
        d["temperature"] = 0.0
        d["disable_thinking"] = True
        return d

    def assistant_message(msg):
        m = {"role": "assistant", "content": msg.get("content", "")}
        tcs = msg.get("tool_calls") or []
        if tcs:
            m["tool_calls"] = [{"id": tc["id"], "type": "function",
                                "function": {"name": tc["function"]["name"],
                                             "arguments": tc["function"]["arguments"]}}
                               for tc in tcs]
        return m

    # ---- D0 identity ----
    code, models = get(base + "/v1/models")
    local = next((m for m in (models or {}).get("data", []) if m.get("id") == "local"), {})
    pids = subprocess.run(["pgrep", "-x", "VeriCarry"], capture_output=True, text=True).stdout.split()
    exe_sha = proc_exe_sha(pids[0])[1] if len(pids) == 1 else ""
    servers = llama_server_procs()
    identity = {"vericarry_pids": pids, "exe_sha256": exe_sha,
                "llama_servers": servers, "serves": local.get("serves"),
                "engine": local.get("engine"), "state": local.get("state")}
    json.dump(identity, open(os.path.join(out, "identity.json"), "w"), ensure_ascii=False, indent=1)
    check("D0 /v1/models local loaded, engine=llama, serves the GGUF model",
          code == 200 and local.get("state") == "loaded" and local.get("engine") == "llama"
          and local.get("serves") == a.model,
          f"http={code} state={local.get('state')} engine={local.get('engine')} serves={local.get('serves')}")
    check("D0 one VeriCarry pid and one llama-server with --cache-prompt",
          len(pids) == 1 and len(servers) == 1 and "--cache-prompt" in servers[0][1],
          f"pids={pids} servers={[(p, c[:80]) for p, c in servers]}")
    if len(pids) != 1 or len(servers) != 1:
        json.dump({"checks": [{"label": l, "ok": o, "detail": d} for l, o, d in results]},
                  open(os.path.join(out, "summary.json"), "w"), ensure_ascii=False, indent=1)
        sys.exit(1)

    def prepare_chain(sid, tag):
        """D1 real generation + D2 digest transition + tool leg. Returns (m3, ok)."""
        nonce1 = "VCD-" + uuid.uuid4().hex[:4].upper()
        nonce2 = "VCD-" + uuid.uuid4().hex[:4].upper()
        q1 = f"请原样输出这个编号：{nonce1}"
        q2 = f"请调用 echo 工具，参数 text 取 {nonce2}。只调用工具，不要输出文字。"
        r1req = sampled({"model": "local", "session_id": sid, "stream": False,
                         "messages": [{"role": "user", "content": q1}]})
        n0 = llama_count(a.trace)
        code, r1 = post(chat, r1req); save(tag + "_1", r1req, r1)
        a1 = (r1.get("choices", [{}])[0].get("message", {}) or {}).get("content", "")
        u1 = usage_of(r1)
        check(f"{tag}-D1 real generation ({sid})",
              code == 200 and nonce1 in a1 and "answer_reuse" not in json.dumps(r1.get("vericarry", {}))
              and (u1["prompt"] or 0) > 0 and (u1["comp"] or 0) > 0 and llama_count(a.trace) > n0,
              f"http={code} usage={u1} answer={a1[:40]!r}")

        m2 = [{"role": "user", "content": q1}, {"role": "assistant", "content": a1},
              {"role": "user", "content": q2}]
        r2req = sampled({"model": "local", "session_id": sid, "stream": False, "tools": TOOLS,
                         "tool_choice": {"type": "function", "function": {"name": "echo"}},
                         "messages": m2})
        code, r2 = post(chat, r2req); save(tag + "_2", r2req, r2)
        msg2 = (r2.get("choices", [{}])[0].get("message", {}) or {})
        tc = (msg2.get("tool_calls") or [None])[0]
        u2 = usage_of(r2)
        spans2 = digest_spans(a.trace, sid)
        check(f"{tag}-D2 digest transition (cached=0, folded>0, tool_call)",
              code == 200 and tc is not None and u2["cached"] == 0 and (u2["prompt"] or 0) > 0
              and any(f > 0 for f in spans2),
              f"http={code} tool_call={tc and tc.get('id')} usage={u2} folded={spans2}")
        if not tc:
            return None, False
        try:
            echoed = json.loads(tc["function"]["arguments"]).get("text", "")
        except Exception:
            echoed = ""
        m3 = m2 + [assistant_message(msg2),
                   {"role": "tool", "tool_call_id": tc["id"], "content": echoed}]
        return m3, True

    def retry_check(sid, m3, tag, phase):
        req = sampled({"model": "local", "session_id": sid, "stream": False,
                       "tools": TOOLS, "messages": m3})
        t0 = time.time()
        code, r = post(chat, req)
        dt = time.time() - t0
        save(tag + "_retry", req, r)
        u = usage_of(r)
        msg = (r.get("choices", [{}])[0].get("message", {}) or {})
        shape = (render_lines(a.trace, sid) or [None])[-1]
        ok = (code == 200 and (u["cached"] or 0) > 0 and (u["prompt"] or 0) > 0
              and (u["cached"] or 0) < (u["prompt"] or 0)
              and shape is not None and shape["action"] == "append" and shape["lcp"] == shape["prev"]
              and (bool(msg.get("tool_calls")) or bool((msg.get("content") or "").strip())))
        check(f"{tag}-D4{phase} retry after disconnect keeps prefix ({sid})", ok,
              f"http={code} dt={dt:.1f}s usage={u} render={shape} "
              f"tool_call={bool(msg.get('tool_calls'))} content_len={len(msg.get('content') or '')}")
        return ok

    # ---- dc1: abort during prefill (0.25 s after sending) ----
    sid1 = "vcmm-dc1"
    m3_1, ok1 = prepare_chain(sid1, "dc1")
    if ok1:
        before = llama_count(a.trace)
        ab = raw_abort(host, port, "/v1/chat/completions",
                       sampled({"model": "local", "session_id": sid1, "stream": True,
                                "tools": TOOLS, "messages": m3_1}), mode="immediate", delay=0.25)
        json.dump(ab, open(os.path.join(out, "dc1_abort.json"), "w"), ensure_ascii=False)
        time.sleep(1.0)
        alive = subprocess.run(["pgrep", "-x", "VeriCarry"], capture_output=True, text=True).stdout.split()
        check("dc1-D3a immediate TCP close (0.25 s) leaves VeriCarry alive", len(alive) == 1,
              f"abort={ab} alive={alive} llama_events_before_retry={llama_count(a.trace) - before}")
        retry_check(sid1, m3_1, "dc1", "a")

    # ---- dc2: abort after first SSE data chunk ----
    sid2 = "vcmm-dc2"
    m3_2, ok2 = prepare_chain(sid2, "dc2")
    if ok2:
        ab = raw_abort(host, port, "/v1/chat/completions",
                       sampled({"model": "local", "session_id": sid2, "stream": True,
                                "tools": TOOLS, "messages": m3_2}), mode="sse", timeout=300)
        json.dump(ab, open(os.path.join(out, "dc2_abort.json"), "w"), ensure_ascii=False)
        time.sleep(1.0)
        alive = subprocess.run(["pgrep", "-x", "VeriCarry"], capture_output=True, text=True).stdout.split()
        check("dc2-D3b close after first SSE data chunk leaves VeriCarry alive", len(alive) == 1,
              f"abort={ab} alive={alive}")
        retry_check(sid2, m3_2, "dc2", "b")

    # ---- N1 negative control: fresh session, raw (no ledger), cached must be 0 ----
    if ok1:
        sidn = "vcmm-dc3n"
        req = sampled({"model": "local", "session_id": sidn, "stream": False,
                       "tools": TOOLS, "messages": m3_1})
        code, rn = post(chat, req); save("dc3n", req, rn)
        un = usage_of(rn)
        shapen = (render_lines(a.trace, sidn) or [None])[-1]
        check("N1 fresh session same array: cached_tokens == 0 (no ledger -> no digest, no prefix)",
              code == 200 and un["cached"] == 0 and (un["prompt"] or 0) > 0,
              f"http={code} usage={un} render={shapen}")

    summary = {
        "time": time.strftime("%Y-%m-%d %H:%M:%S"),
        "identity": identity,
        "checks": [{"label": l, "ok": o, "detail": d} for l, o, d in results],
        "passed": sum(1 for _, o, _ in results if o),
        "total": len(results),
    }
    json.dump(summary, open(os.path.join(out, "summary.json"), "w"), ensure_ascii=False, indent=1)
    print(f"\n{summary['passed']} of {summary['total']} checks passed", flush=True)
    sys.exit(0 if summary["passed"] == summary["total"] else 1)


if __name__ == "__main__":
    main()
