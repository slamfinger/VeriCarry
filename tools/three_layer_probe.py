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
import argparse, hashlib, json, os, re, subprocess, sys, time, urllib.request, urllib.error, uuid

TOOLS = [{"type": "function", "function": {
    "name": "echo", "description": "Echo the given text back.",
    "parameters": {"type": "object", "properties": {"text": {"type": "string"}}, "required": ["text"]}}}]

MLX_RE = re.compile(r"\[MLX\] session=(\S+)/main .*?reuse=(true|false) ttft=\S+.*?"
                    r"cacheHitTokens=(\d+) cacheEff=(\S+) mode=(\w+) promptTokens=(\d+)")
RENDER_RE = re.compile(r"\[RENDER_SHAPE\] session=(\S+) prev=(\d+) cur=(\d+) lcp=(\d+) .*?action=(\w+)")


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


def render_lines(trace, sid):
    out = []
    try:
        with open(trace, "r", errors="ignore") as f:
            for line in f:
                m = RENDER_RE.search(line)
                if m and m.group(1) == sid:
                    out.append(dict(prev=int(m.group(2)), cur=int(m.group(3)),
                                    lcp=int(m.group(4)), action=m.group(5)))
    except FileNotFoundError:
        pass
    return out


def pid_alive(pid):
    """True when the pid exists and is not a zombie."""
    if not pid:
        return False
    out = subprocess.run(["ps", "-o", "stat=", "-p", str(pid)],
                         capture_output=True, text=True).stdout.strip()
    return bool(out) and not out.startswith("Z")


def proc_exe_sha(pid):
    """Executable path and sha256 of a live pid (empty sha if unreadable)."""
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
    ap.add_argument("--repeat-legs", type=int, default=0,
                    help="extra tool-leg continuations after S3 and after S7; the tool "
                         "result carries the next echo instruction (default 0)")
    ap.add_argument("--force-tool-choice", action="store_true",
                    help="force tool_choice=echo on continuation requests (may return 422 "
                         "tool_choice_not_satisfied if the model does not emit the call)")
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

    def last_render(sidname):
        ls = render_lines(a.trace, sidname)
        return ls[-1] if ls else None

    def guide_text(echoed, next_nonce):
        if not next_nonce:
            return echoed
        return (echoed + "\n请立即再次调用 echo 工具，参数 text 取 " + next_nonce +
                "。只调用工具，不要输出任何文字。")

    def next_tool_step(prefix_msgs, resp, name, sidname, keyname, next_nonce=None):
        """Append the model's tool call + tool result and issue one more tool leg."""
        msg = resp.get("choices", [{}])[0].get("message", {})
        tc = (msg.get("tool_calls") or [None])[0]
        if not tc:
            return None, None, None, None
        assistant = assistant_message(msg)
        try:
            tool_result = json.loads(tc["function"]["arguments"]).get("text", "")
        except Exception:
            tool_result = ""
        msgs = prefix_msgs + [assistant, {"role": "tool", "tool_call_id": tc["id"],
                                         "content": guide_text(tool_result, next_nonce)}]
        req = {"model": "local", "session_id": sidname, "stream": False, "tools": TOOLS, "messages": msgs}
        if a.force_tool_choice:
            req["tool_choice"] = {"type": "function", "function": {"name": "echo"}}
        n_before = len(mlx_lines(a.trace, keyname))
        code, r = post(chat, req)
        save(name, req, r)
        new = mlx_lines(a.trace, keyname)[n_before:]
        line = new[-1] if new else None
        used = r.get("usage", {}).get("prompt_tokens_details", {}).get("cached_tokens", 0)
        return code, r, msgs, (line, used, n_before, len(new))

    def assistant_message(msg):
        """Preserve the exact assistant content and tool_call when appending history."""
        out = {"role": "assistant", "content": msg.get("content", "")}
        tcs = msg.get("tool_calls") or []
        if tcs:
            out["tool_calls"] = [{"id": tc["id"], "type": "function",
                                  "function": {"name": tc["function"]["name"],
                                               "arguments": tc["function"]["arguments"]}}
                                 for tc in tcs]
        return out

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
    extra_a = ["VC93-" + uuid.uuid4().hex[:4].upper() for _ in range(a.repeat_legs)]
    extra_b = ["VC93-" + uuid.uuid4().hex[:4].upper() for _ in range(a.repeat_legs)]
    q1 = f"请只回复下面这个编号本身，不要解释、不要加标点或任何多余文字：{nonce1}"
    q2 = f"请调用 echo 工具，参数 text 取 {nonce2}。只调用工具，不要输出文字。"
    q3 = f"请调用 echo 工具，参数 text 取 {nonce3}。只调用工具，不要输出文字。"

    # S1: cold start, real generation
    r1req = {"model": "local", "session_id": sid, "stream": False,
             "messages": [{"role": "user", "content": q1}]}
    n1_before = len(mlx_lines(a.trace, key))
    code, r1 = post(chat, r1req); save("s1", r1req, r1)
    a1 = r1.get("choices", [{}])[0].get("message", {}).get("content", "")
    new1 = mlx_lines(a.trace, key)[n1_before:]
    l1 = new1[-1] if new1 else None
    check("S1 real generation (no answer_reuse, answer has nonce)",
          code == 200 and len(new1) == 1 and nonce1 in (a1 or "")
          and "answer_reuse" not in json.dumps(r1.get("vericarry", {})),
          f"http={code} answer={a1!r} line={l1}")

    # S2: digest transition (turn 1 -> [Earlier turn t1 digest]) + forced tool call
    m2 = [{"role": "user", "content": q1}, {"role": "assistant", "content": a1}, {"role": "user", "content": q2}]
    r2req = {"model": "local", "session_id": sid, "stream": False, "tools": TOOLS,
             "tool_choice": {"type": "function", "function": {"name": "echo"}}, "messages": m2}
    n2_before = len(mlx_lines(a.trace, key))
    code, r2 = post(chat, r2req); save("s2", r2req, r2)
    new2 = mlx_lines(a.trace, key)[n2_before:]
    l2 = new2[-1] if new2 else None
    tc = (r2.get("choices", [{}])[0].get("message", {}).get("tool_calls") or [None])[0]
    check("S2 digest transition = first inconsistency (reuse=false)",
          code == 200 and len(new2) == 1 and tc is not None and l2 is not None and l2["reuse"] is False,
          f"http={code} tool_call={tc and tc.get('id')} line={l2}")
    if not tc:
        print(json.dumps(r2, ensure_ascii=False)[:500]); sys.exit(1)

    assistant = assistant_message(r2.get("choices", [{}])[0].get("message", {}))
    m3 = m2 + [assistant, {"role": "tool", "tool_call_id": tc["id"],
                           "content": guide_text(nonce2, extra_a[0] if extra_a else None)}]

    # S3: tool-leg continuation -> prefix reuse
    r3req = {"model": "local", "session_id": sid, "stream": False, "tools": TOOLS, "messages": m3}
    if a.force_tool_choice:
        r3req["tool_choice"] = {"type": "function", "function": {"name": "echo"}}
    n3_before = len(mlx_lines(a.trace, key))
    code, r3 = post(chat, r3req); save("s3", r3req, r3)
    new3 = mlx_lines(a.trace, key)[n3_before:]
    l3 = new3[-1] if new3 else None
    used3 = r3.get("usage", {}).get("prompt_tokens_details", {}).get("cached_tokens", 0)
    rshape3 = last_render(sid)
    check("S3 tool-leg continuation reuses prefix (reuse=true, cacheHitTokens>0)",
          code == 200 and len(new3) == 1 and l3 is not None and l3["reuse"] and l3["hit"] > 0 and used3 > 0
          and rshape3 is not None and rshape3["action"] == "append",
          f"http={code} line={l3} usage.cached_tokens={used3} render={rshape3}")

    # Optional strengthening: more than one consistent continuation after the digest transition.
    cur_msgs, cur_resp = m3, r3
    for i in range(a.repeat_legs):
        step = f"s3_{i + 2}"
        next_nonce = extra_a[i + 1] if i + 1 < len(extra_a) else None
        code, r, msgs, obs = next_tool_step(cur_msgs, cur_resp, step, sid, key, next_nonce)
        line, used, n_before, n_new = obs if obs else (None, 0, 0, 0)
        rshape = last_render(sid)
        check(f"S3.{i + 2} repeated tool-leg continuation reuses prefix",
              code == 200 and line is not None and n_new == 1 and line["reuse"]
              and line["hit"] > 0 and line["mode"] == "prefix" and used > 0
              and rshape is not None and rshape["action"] == "append",
              f"http={code} line={line} usage.cached_tokens={used} render={rshape}")
        if not msgs:
            break
        cur_msgs, cur_resp = msgs, r

    if a.kill_restart:
        def vc_pids():
            return subprocess.run(["pgrep", "-x", "VeriCarry"], capture_output=True, text=True).stdout.split()

        pre = vc_pids()
        check("S3a exactly one VeriCarry pid before SIGKILL", len(pre) == 1, f"pids={pre}")
        pid_before = pre[0] if len(pre) == 1 else ""
        exe_before, sha_before = proc_exe_sha(pid_before) if pid_before else ("", "")
        t_kill = time.time()
        kill = (subprocess.run(["kill", "-9", pid_before], capture_output=True, text=True)
                if pid_before else None)
        check("S3a kill -9 accepted (rc=0)",
              kill is not None and kill.returncode == 0,
              f"pid={pid_before} rc={kill.returncode if kill else None} "
              f"err={(kill.stderr.strip() if kill else '')!r}")
        gone = False
        for _ in range(50):
            if not pid_alive(pid_before):
                gone = True
                break
            time.sleep(0.2)
        check("S3a old pid gone after SIGKILL", gone,
              f"old_pid={pid_before} alive={pid_alive(pid_before) if pid_before else None}")
        closed = False
        for _ in range(50):
            c, _ = get(base + "/v1/models", timeout=1)
            if c != 200:
                closed = True
                break
            time.sleep(0.2)
        check("S3a listener closed after SIGKILL (GET /v1/models not 200)", closed, f"http={c}")

        subprocess.run(["open", "-na", a.app])
        ok = False
        while time.time() - t_kill < 60:
            c, _ = get(base + "/v1/models")
            if c == 200:
                ok = True
                break
            time.sleep(1)
        t_back = time.time()
        check("S3b app restarted and listener back", ok, f"http={c} after_s={t_back - t_kill:.1f}")
        after = vc_pids()
        pid_after = after[0] if len(after) == 1 else ""
        check("S3b new process: exactly one pid and pid != old pid",
              len(after) == 1 and pid_after != pid_before, f"before={pid_before} after={after}")
        exe_after, sha_after = proc_exe_sha(pid_after) if pid_after else ("", "")
        check("S3b restarted process runs the same executable (sha256 equal)",
              bool(sha_before) and sha_after == sha_before,
              f"before={sha_before[:16]} after={sha_after[:16]} exe={exe_after}")
        _, m0 = get(base + "/v1/models")
        st0 = ""
        for m in (m0 or {}).get("data", []):
            if m.get("id") == "local":
                st0 = m.get("state", "")
        check("S3b fresh process starts cold: local.state != loaded before models/load",
              st0 != "loaded", f"state={st0!r}")
        restart_info = {"pid_before": pid_before, "pid_after": pid_after,
                        "kill_rc": kill.returncode if kill else None,
                        "seconds_kill_to_listener": round(t_back - t_kill, 1),
                        "exe_sha_before": sha_before, "exe_sha_after": sha_after,
                        "state_before_load": st0}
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
        n5_before = len(mlx_lines(a.trace, keyn))
        code, r5 = post(chat, r5req); save("s5", r5req, r5)
        a5 = r5.get("choices", [{}])[0].get("message", {}).get("content", "")
        new5 = mlx_lines(a.trace, keyn)[n5_before:]
        l5 = new5[-1] if new5 else None
        check("S5 negative control: no answer_reuse, real generation",
              code == 200 and len(new5) == 1 and "answer_reuse" not in json.dumps(r5.get("vericarry", {}))
              and nonce3 in (a5 or "") and l5 is not None and l5["reuse"] is False,
              f"http={code} answer={a5!r} line={l5}")

        # S6: digest transition in the new session
        q6 = f"请调用 echo 工具，参数 text 取 {nonce2}。只调用工具，不要输出文字。"
        m6 = [{"role": "user", "content": qn}, {"role": "assistant", "content": a5}, {"role": "user", "content": q6}]
        r6req = {"model": "local", "session_id": sidn, "stream": False, "tools": TOOLS,
                 "tool_choice": {"type": "function", "function": {"name": "echo"}}, "messages": m6}
        n6_before = len(mlx_lines(a.trace, keyn))
        code, r6 = post(chat, r6req); save("s6", r6req, r6)
        tc6 = (r6.get("choices", [{}])[0].get("message", {}).get("tool_calls") or [None])[0]
        new6 = mlx_lines(a.trace, keyn)[n6_before:]
        l6 = new6[-1] if new6 else None
        check("S6 post-restart digest transition (reuse=false)",
              code == 200 and len(new6) == 1 and tc6 is not None and l6 is not None and l6["reuse"] is False,
              f"http={code} tool_call={tc6 and tc6.get('id')} line={l6}")
        if tc6:
            asst6 = assistant_message(r6.get("choices", [{}])[0].get("message", {}))
            m7 = m6 + [asst6, {"role": "tool", "tool_call_id": tc6["id"],
                               "content": guide_text(nonce2, extra_b[0] if extra_b else None)}]
            r7req = {"model": "local", "session_id": sidn, "stream": False, "tools": TOOLS, "messages": m7}
            if a.force_tool_choice:
                r7req["tool_choice"] = {"type": "function", "function": {"name": "echo"}}
            n7_before = len(mlx_lines(a.trace, keyn))
            code, r7 = post(chat, r7req); save("s7", r7req, r7)
            new7 = mlx_lines(a.trace, keyn)[n7_before:]
            l7 = new7[-1] if new7 else None
            used7 = r7.get("usage", {}).get("prompt_tokens_details", {}).get("cached_tokens", 0)
            rshape7 = last_render(sidn)
            check("S7 post-restart tool-leg continuation reuses prefix",
                  code == 200 and len(new7) == 1 and l7 is not None and l7["reuse"] and l7["hit"] > 0 and used7 > 0
                  and rshape7 is not None and rshape7["action"] == "append",
                  f"http={code} line={l7} usage.cached_tokens={used7} render={rshape7}")

            cur_msgs, cur_resp = m7, r7
            for i in range(a.repeat_legs):
                step = f"s7_{i + 2}"
                next_nonce = extra_b[i + 1] if i + 1 < len(extra_b) else None
                code, r, msgs, obs = next_tool_step(cur_msgs, cur_resp, step, sidn, keyn, next_nonce)
                line, used, n_before, n_new = obs if obs else (None, 0, 0, 0)
                rshape = last_render(sidn)
                check(f"S7.{i + 2} repeated tool-leg continuation reuses prefix",
                      code == 200 and line is not None and n_new == 1 and line["reuse"]
                      and line["hit"] > 0 and line["mode"] == "prefix" and used > 0
                      and rshape is not None and rshape["action"] == "append",
                      f"http={code} line={line} usage.cached_tokens={used} render={rshape}")
                if not msgs:
                    break
                cur_msgs, cur_resp = msgs, r

    failed = [r for r in results if not r[1]]
    print("\n%d checks, %d failed" % (len(results), len(failed)))
    summary = {"session": sid, "time": time.strftime("%Y-%m-%d %H:%M:%S"),
               "restart": locals().get("restart_info"),
               "checks": [{"label": l, "ok": ok, "detail": d} for l, ok, d in results]}
    json.dump(summary, open(os.path.join(out, "summary.json"), "w"), ensure_ascii=False, indent=1)
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
