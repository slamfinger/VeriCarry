#!/usr/bin/env python3
"""Three-layer probe for a running VeriCarry (build 93 apparatus).

Runs the corrected chain on a live instance (default http://127.0.0.1:8000):

  S1  new session, one user question            -> real local generation
  S2  + question with tools/tool_choice          -> digest transition (miss)
  S3  + assistant tool_call + tool result        -> prefix reuse (cacheHitTokens > 0)
  --kill-restart: SIGKILL the app, relaunch, load the local model
  S4  resend S1 verbatim                         -> answer_reuse, model_calls == 0
  S5  negative control (new session, new nonce)  -> real generation, no answer_reuse
  S6  + question with tools/tool_choice          -> digest transition (miss)
  S7  + tool result                              -> prefix reuse again

Reads the native MLX trace (~/.vericarry/logs/native_mlx_trace.log) for the
`[MLX] session=<key>/main ... reuse= cacheHitTokens= mode= promptTokens=` lines.

Usage:
  python3 tools/three_layer_probe.py --session vc3l-h1 [--kill-restart]
      [--base-url http://127.0.0.1:8000] [--app /Applications/VeriCarry.app]
      [--trace ~/.vericarry/logs/native_mlx_trace.log]
      [--model ornith-ai/Ornith-1.5-35B-A3B-MLX-4bit] [--out DIR]

Exit 0 only if every criterion holds.
"""
import argparse, json, os, re, subprocess, sys, time, urllib.request, urllib.error, uuid

TOOLS = [{"type": "function", "function": {
    "name": "echo", "description": "Echo the given text back.",
    "parameters": {"type": "object", "properties": {"text": {"type": "string"}}, "required": ["text"]}}}]

MLX_RE = re.compile(r"\[MLX\] session=(\S+)/main .*?reuse=(true|false) ttft=\S+.*?"
                    r"cacheHitTokens=(\d+) cacheEff=(\S+) mode=(\w+) promptTokens=(\d+)")


def post(url, body, timeout=180):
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


def mlx_lines(trace, key):
    out = []
    try:
        with open(trace, "r", errors="ignore") as f:
            for line in f:
                m = MLX_RE.search(line)
                if m and m.group(1) == key:
                    out.append(dict(reuse=m.group(2) == "true", hit=int(m.group(3)),
                                    eff=m.group(4), mode=m.group(5), prompt=int(m.group(6)),
                                    ts=line[1:20]))
    except FileNotFoundError:
        pass
    return out


def session_key(sid):
    return sid.rsplit("-", 1)[-1]


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--session", required=True)
    ap.add_argument("--base-url", default="http://127.0.0.1:8000")
    ap.add_argument("--app", default="/Applications/VeriCarry.app")
    ap.add_argument("--trace", default=os.path.expanduser("~/.vericarry/logs/native_mlx_trace.log"))
    ap.add_argument("--model", default="ornith-ai/Ornith-1.5-35B-A3B-MLX-4bit")
    ap.add_argument("--kill-restart", action="store_true")
    ap.add_argument("--out", default="")
    a = ap.parse_args()

    base = a.base_url.rstrip("/")
    chat = base + "/v1/chat/completions"
    sid = a.session
    sidn = a.session + "n"
    key, keyn = session_key(sid), session_key(sidn)
    out = a.out or "."
    os.makedirs(out, exist_ok=True)
    results = []

    def save(name, req, resp):
        json.dump(req, open(os.path.join(out, name + "_req.json"), "w"), ensure_ascii=False)
        json.dump(resp, open(os.path.join(out, name + "_resp.json"), "w"), ensure_ascii=False)

    def last(keyname):
        ls = mlx_lines(a.trace, keyname)
        return ls[-1] if ls else None

    def check(label, ok, detail):
        results.append((label, bool(ok), detail))
        print(("PASS  " if ok else "FAIL  ") + label + " :: " + detail)

    code, models = get(base + "/v1/models")
    local = None
    if models:
        for m in models.get("data", []):
            if m.get("id") == "local":
                local = m
    check("S0 /v1/models 200 and local loaded", code == 200 and local is not None and local.get("state") == "loaded",
          f"http={code} state={local.get('state') if local else None}")

    nonce1 = "VC93-" + uuid.uuid4().hex[:4].upper()
    nonce2 = "VC93-" + uuid.uuid4().hex[:4].upper()
    nonce3 = "VC93-" + uuid.uuid4().hex[:4].upper()
    q1 = f"请只回复下面这个编号本身，不要解释、不要加标点或任何多余文字：{nonce1}"
    q2 = f"请调用 echo 工具，参数 text 取 {nonce2}。只调用工具，不要输出文字。"
    q3 = f"请调用 echo 工具，参数 text 取 {nonce3}。只调用工具，不要输出文字。"

    # S1: cold start, real generation
    r1req = {"model": "local", "session_id": sid, "stream": False,
             "messages": [{"role": "user", "content": q1}]}
    code, r1 = post(chat, r1req); save("s1", r1req, r1)
    a1 = r1.get("choices", [{}])[0].get("message", {}).get("content", "")
    l1 = last(key)
    check("S1 real generation (no answer_reuse, answer has nonce)",
          code == 200 and nonce1 in (a1 or "") and "answer_reuse" not in json.dumps(r1.get("vericarry", {})),
          f"http={code} answer={a1!r} line={l1}")

    # S2: digest transition (turn 1 -> [Earlier turn t1 digest]) + forced tool call
    m2 = [{"role": "user", "content": q1}, {"role": "assistant", "content": a1}, {"role": "user", "content": q2}]
    r2req = {"model": "local", "session_id": sid, "stream": False, "tools": TOOLS,
             "tool_choice": {"type": "function", "function": {"name": "echo"}}, "messages": m2}
    code, r2 = post(chat, r2req); save("s2", r2req, r2)
    l2 = last(key)
    tc = (r2.get("choices", [{}])[0].get("message", {}).get("tool_calls") or [None])[0]
    check("S2 digest transition = first inconsistency (reuse=false)",
          code == 200 and tc is not None and l2 is not None and l2["reuse"] is False,
          f"http={code} tool_call={tc and tc.get('id')} line={l2}")
    if not tc:
        print(json.dumps(r2, ensure_ascii=False)[:500]); sys.exit(1)

    assistant = {"role": "assistant", "content": "", "tool_calls": [{
        "id": tc["id"], "type": "function",
        "function": {"name": tc["function"]["name"], "arguments": tc["function"]["arguments"]}}]}
    m3 = m2 + [assistant, {"role": "tool", "tool_call_id": tc["id"], "content": nonce2}]

    # S3: tool-leg continuation -> prefix reuse
    r3req = {"model": "local", "session_id": sid, "stream": False, "tools": TOOLS, "messages": m3}
    code, r3 = post(chat, r3req); save("s3", r3req, r3)
    l3 = last(key)
    used3 = r3.get("usage", {}).get("prompt_tokens_details", {}).get("cached_tokens", 0)
    check("S3 tool-leg continuation reuses prefix (reuse=true, cacheHitTokens>0)",
          code == 200 and l3 is not None and l3["reuse"] and l3["hit"] > 0 and used3 > 0,
          f"http={code} line={l3} usage.cached_tokens={used3}")

    if a.kill_restart:
        pid = subprocess.run(["pgrep", "-x", "VeriCarry"], capture_output=True, text=True).stdout.split()
        if pid:
            subprocess.run(["kill", "-9", pid[0]])
        time.sleep(1.0)
        subprocess.run(["open", "-na", a.app])
        ok = False
        for _ in range(60):
            c, _ = get(base + "/v1/models")
            if c == 200:
                ok = True; break
            time.sleep(1)
        check("S3b app restarted and listener back", ok, f"http={c}")
        post(base + "/v1/vericarry/models/load", {"id": a.model}, timeout=30)
        st = ""
        for _ in range(90):
            _, d = get(base + "/v1/models")
            for m in (d or {}).get("data", []):
                if m.get("id") == "local":
                    st = m.get("state", "")
            if st == "loaded":
                break
            time.sleep(2)
        check("S3c local model loaded after restart", st == "loaded", f"state={st}")

        # S4: resend S1 verbatim -> zero model calls
        n_before = len(mlx_lines(a.trace, key))
        code, r4 = post(chat, r1req); save("s4", r1req, r4)
        vc = r4.get("vericarry", {})
        a4 = r4.get("choices", [{}])[0].get("message", {}).get("content", "")
        n_after = len(mlx_lines(a.trace, key))
        check("S4 after SIGKILL: answer_reuse=true, model_calls=0, same answer, no [MLX] line",
              code == 200 and vc.get("answer_reuse") is True and vc.get("model_calls", 1) == 0
              and a4 == a1 and n_after == n_before,
              f"answer_reuse={vc.get('answer_reuse')} model_calls={vc.get('model_calls')} "
              f"settlement={vc.get('settlement_id')} same_answer={a4 == a1} mlx_lines {n_before}->{n_after}")

        # S5: negative control
        qn = f"请只回复下面这个编号本身，不要解释、不要加标点或任何多余文字：{nonce3}"
        r5req = {"model": "local", "session_id": sidn, "stream": False,
                 "messages": [{"role": "user", "content": qn}]}
        code, r5 = post(chat, r5req); save("s5", r5req, r5)
        a5 = r5.get("choices", [{}])[0].get("message", {}).get("content", "")
        l5 = last(keyn)
        check("S5 negative control: no answer_reuse, real generation",
              code == 200 and "answer_reuse" not in json.dumps(r5.get("vericarry", {}))
              and nonce3 in (a5 or "") and l5 is not None and l5["reuse"] is False,
              f"http={code} answer={a5!r} line={l5}")

        # S6: digest transition in the new session
        q6 = f"请调用 echo 工具，参数 text 取 {nonce2}。只调用工具，不要输出文字。"
        m6 = [{"role": "user", "content": qn}, {"role": "assistant", "content": a5}, {"role": "user", "content": q6}]
        r6req = {"model": "local", "session_id": sidn, "stream": False, "tools": TOOLS,
                 "tool_choice": {"type": "function", "function": {"name": "echo"}}, "messages": m6}
        code, r6 = post(chat, r6req); save("s6", r6req, r6)
        tc6 = (r6.get("choices", [{}])[0].get("message", {}).get("tool_calls") or [None])[0]
        l6 = last(keyn)
        check("S6 post-restart digest transition (reuse=false)",
              code == 200 and tc6 is not None and l6 is not None and l6["reuse"] is False,
              f"http={code} tool_call={tc6 and tc6.get('id')} line={l6}")
        if tc6:
            asst6 = {"role": "assistant", "content": "", "tool_calls": [{
                "id": tc6["id"], "type": "function",
                "function": {"name": tc6["function"]["name"], "arguments": tc6["function"]["arguments"]}}]}
            m7 = m6 + [asst6, {"role": "tool", "tool_call_id": tc6["id"], "content": nonce2}]
            r7req = {"model": "local", "session_id": sidn, "stream": False, "tools": TOOLS, "messages": m7}
            code, r7 = post(chat, r7req); save("s7", r7req, r7)
            l7 = last(keyn)
            used7 = r7.get("usage", {}).get("prompt_tokens_details", {}).get("cached_tokens", 0)
            check("S7 post-restart tool-leg continuation reuses prefix",
                  code == 200 and l7 is not None and l7["reuse"] and l7["hit"] > 0 and used7 > 0,
                  f"http={code} line={l7} usage.cached_tokens={used7}")

    failed = [r for r in results if not r[1]]
    print("\n%d checks, %d failed" % (len(results), len(failed)))
    summary = {"session": sid, "time": time.strftime("%Y-%m-%d %H:%M:%S"),
               "checks": [{"label": l, "ok": ok, "detail": d} for l, ok, d in results]}
    json.dump(summary, open(os.path.join(out, "summary.json"), "w"), ensure_ascii=False, indent=1)
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
