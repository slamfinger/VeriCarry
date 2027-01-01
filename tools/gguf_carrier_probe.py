#!/usr/bin/env python3
"""GGUF-carrier probe for a running VeriCarry (build 93 apparatus, llama.cpp).

Mirror of tools/three_layer_probe.py for the second carrier: the engine is
llama.cpp (llama-server child process) serving a GGUF model instead of MLX.

The MLX apparatus reads the engine-reported reuse from `[MLX]` trace lines.
The llama.cpp carrier does not emit those; its reuse reading is the
OpenAI-shaped usage the host returns on every response:

    usage.prompt_tokens_details.cached_tokens

(llama-server's `timings.cache_n`, surfaced by the host).  Trace lines
`[RENDER_SHAPE]`, `[DIGEST_SPAN]`/`[DIGEST_PREFIX]` and the child's
`[llama.cpp]` output are the corroboration.

Chain (same shape as the MLX three-layer chain, pre-registered):

  G0  /v1/models: local.state=loaded, engine=llama, serves=<gguf model>;
      one llama-server child running with --cache-prompt
  G1  new session, one user question            -> real generation, cached=0
  G2  + question with tools/tool_choice          -> digest transition (first
                                                    inconsistency: cached=0)
  G3  + assistant tool_call + tool result        -> prefix reuse (cached>0)
  --kill-restart: SIGKILL the app, relaunch, load the local model (fail-closed
      restart assertions: kill rc, old pid gone, listener closed, new pid !=
      old pid, same exe sha256, cold state before models/load)
  G4  resend G1 verbatim                         -> answer_reuse, model_calls==0
  G5  negative control (new session, new nonce)  -> real generation, no reuse
  G6  + question with tools/tool_choice          -> digest transition (cached=0)
  G7  + tool result                              -> prefix reuse again

Usage:
  python3 tools/gguf_carrier_probe.py --session vcgguf-a1 [--kill-restart]
      [--repeat-legs 2] [--base-url http://127.0.0.1:8000]
      [--app /Applications/VeriCarry.app]
      [--trace ~/.vericarry/logs/native_mlx_trace.log]
      [--model LiquidAI/LFM2.5-24B-A2B-GGUF] [--out DIR]

Exit 0 only if every criterion holds.
"""
import argparse, hashlib, json, os, re, subprocess, sys, time, urllib.request, urllib.error, uuid

TOOLS = [{"type": "function", "function": {
    "name": "echo", "description": "Echo the given text back.",
    "parameters": {"type": "object", "properties": {"text": {"type": "string"}}, "required": ["text"]}}}]

RENDER_RE = re.compile(r"\[RENDER_SHAPE\] session=(\S+) prev=(\d+) cur=(\d+) lcp=(\d+) .*?action=(\w+)")
DIGEST_SPAN_RE = re.compile(r"\[DIGEST_SPAN\] session=(\S+) .*?folded=(\d+)")
DIGEST_SUB_RE = re.compile(r"\[DIGEST_PREFIX\] session=(\S+) substituted=(\d+)")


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


def render_lines(trace, sid):
    out = []
    for line in read_trace(trace):
        m = RENDER_RE.search(line)
        if m and m.group(1) == sid:
            out.append(dict(prev=int(m.group(2)), cur=int(m.group(3)),
                            lcp=int(m.group(4)), action=m.group(5)))
    return out


def digest_span(trace, sid):
    out = []
    for line in read_trace(trace):
        m = DIGEST_SPAN_RE.search(line)
        if m and m.group(1) == sid:
            out.append(dict(folded=int(m.group(2)), ts=line[1:20], line=line.strip()[:180]))
    return out


def digest_sub(trace, sid):
    out = []
    for line in read_trace(trace):
        m = DIGEST_SUB_RE.search(line)
        if m and m.group(1) == sid:
            out.append(int(m.group(2)))
    return out


def llama_count(trace):
    """Number of captured llama-server (child stdout/stderr) lines in the trace."""
    return sum(1 for line in read_trace(trace) if "[llama.cpp]" in line)


def usage_of(resp):
    u = (resp or {}).get("usage") or {}
    d = u.get("prompt_tokens_details") or {}
    return dict(prompt=u.get("prompt_tokens"), cached=d.get("cached_tokens"), comp=u.get("completion_tokens"))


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


def llama_server_procs():
    """[(pid, command line)] of running llama-server processes."""
    out = subprocess.run(["pgrep", "-f", "llama-server"], capture_output=True, text=True).stdout.split()
    rows = []
    for pid in out:
        cmd = subprocess.run(["ps", "-o", "command=", "-p", pid],
                             capture_output=True, text=True).stdout.strip()
        if cmd and "llama-server" in cmd and "pgrep" not in cmd:
            rows.append((pid, cmd))
    return rows


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--session", required=True)
    ap.add_argument("--base-url", default="http://127.0.0.1:8000")
    ap.add_argument("--app", default="/Applications/VeriCarry.app")
    ap.add_argument("--trace", default=os.path.expanduser("~/.vericarry/logs/native_mlx_trace.log"))
    ap.add_argument("--model", default="LiquidAI/LFM2.5-24B-A2B-GGUF")
    ap.add_argument("--kill-restart", action="store_true")
    ap.add_argument("--repeat-legs", type=int, default=0,
                    help="extra tool-leg continuations after G3 and after G7; the tool "
                         "result carries the next echo instruction (default 0)")
    ap.add_argument("--temperature", type=float, default=None,
                    help="request-level sampling temperature; when omitted the model "
                         "config's own sampling is used (same as the MLX apparatus)")
    ap.add_argument("--disable-thinking", action="store_true",
                    help="send request-level disable_thinking=true (host maps it to "
                         "chat_template_kwargs.enable_thinking=false for llama.cpp)")
    ap.add_argument("--out", default="")
    a = ap.parse_args()

    base = a.base_url.rstrip("/")
    chat = base + "/v1/chat/completions"
    sid = a.session
    sidn = a.session + "n"
    out = a.out or "."
    os.makedirs(out, exist_ok=True)
    results = []

    def sampled(d):
        if a.temperature is not None:
            d["temperature"] = a.temperature
        if a.disable_thinking:
            d["disable_thinking"] = True
        return d

    def save(name, req, resp):
        json.dump(req, open(os.path.join(out, name + "_req.json"), "w"), ensure_ascii=False)
        json.dump(resp, open(os.path.join(out, name + "_resp.json"), "w"), ensure_ascii=False)

    def last_render(sidname):
        ls = render_lines(a.trace, sidname)
        return ls[-1] if ls else None

    def guide_text(echoed, next_nonce):
        if not next_nonce:
            return echoed
        return (echoed + "\n请立即再次调用 echo 工具，参数 text 取 " + next_nonce +
                "。只调用工具，不要输出任何文字。")

    def assistant_message(msg):
        """Preserve the exact assistant content and tool_call when appending history."""
        m = {"role": "assistant", "content": msg.get("content", "")}
        tcs = msg.get("tool_calls") or []
        if tcs:
            m["tool_calls"] = [{"id": tc["id"], "type": "function",
                                "function": {"name": tc["function"]["name"],
                                             "arguments": tc["function"]["arguments"]}}
                               for tc in tcs]
        return m

    def check(label, ok, detail):
        results.append((label, bool(ok), detail))
        print(("PASS  " if ok else "FAIL  ") + label + " :: " + detail)

    def llm_activity(before):
        return llama_count(a.trace) - before

    # ---- G0: identity (model + carrier + engine process) ----
    code, models = get(base + "/v1/models")
    local = None
    for m in (models or {}).get("data", []):
        if m.get("id") == "local":
            local = m
    state0 = (local or {}).get("state")
    engine0 = (local or {}).get("engine")
    serves0 = (local or {}).get("serves")
    check("G0 /v1/models 200, local loaded, engine=llama, serves=GGUF model",
          code == 200 and state0 == "loaded" and engine0 == "llama" and serves0 == a.model,
          f"http={code} state={state0} engine={engine0} serves={serves0}")

    pids = subprocess.run(["pgrep", "-x", "VeriCarry"], capture_output=True, text=True).stdout.split()
    exe_sha = ""
    if len(pids) == 1:
        _, exe_sha = proc_exe_sha(pids[0])
    servers = llama_server_procs()
    srv_cmd = servers[0][1] if len(servers) == 1 else ""
    check("G0 one llama-server child with --cache-prompt serving the GGUF",
          len(servers) == 1 and "--cache-prompt" in srv_cmd and a.model.split("/")[-1].split("-")[0] in srv_cmd
          and "gguf" in srv_cmd.lower(),
          f"servers={[(p, c[:120]) for p, c in servers]}")
    srv_pid_before = servers[0][0] if len(servers) == 1 else ""
    identity = {"exe_sha256": exe_sha, "vericarry_pid": pids[0] if len(pids) == 1 else None,
                "llama_server_pid": srv_pid_before,
                "llama_server_cmd": srv_cmd[:600], "serves": serves0, "engine": engine0}
    json.dump(identity, open(os.path.join(out, "identity.json"), "w"), ensure_ascii=False, indent=1)

    nonce1 = "VCG-" + uuid.uuid4().hex[:4].upper()
    nonce2 = "VCG-" + uuid.uuid4().hex[:4].upper()
    nonce3 = "VCG-" + uuid.uuid4().hex[:4].upper()
    extra_a = ["VCG-" + uuid.uuid4().hex[:4].upper() for _ in range(a.repeat_legs)]
    extra_b = ["VCG-" + uuid.uuid4().hex[:4].upper() for _ in range(a.repeat_legs)]
    q1 = f"请原样输出这个编号：{nonce1}"
    q2 = f"请调用 echo 工具，参数 text 取 {nonce2}。只调用工具，不要输出文字。"
    q3 = f"请调用 echo 工具，参数 text 取 {nonce3}。只调用工具，不要输出文字。"

    # ---- G1: cold start, real generation ----
    r1req = {"model": "local", "session_id": sid, "stream": False,
             "messages": [{"role": "user", "content": q1}]}
    llama_before = llama_count(a.trace)
    r1req = sampled(r1req)
    code, r1 = post(chat, r1req); save("g1", r1req, r1)
    msg1 = r1.get("choices", [{}])[0].get("message", {})
    a1 = msg1.get("content", "")
    u1 = usage_of(r1)
    rshape1 = last_render(sid)
    check("G1 real generation (no answer_reuse, prompt>0, completion>0, llama.cpp activity)",
          code == 200 and "answer_reuse" not in json.dumps(r1.get("vericarry", {}))
          and u1["prompt"] and u1["prompt"] > 0
          and (u1["comp"] or 0) > 0 and llm_activity(llama_before) > 0,
          f"http={code} usage={u1} answer={a1[:40]!r} llama_activity={llm_activity(llama_before)} "
          f"render={rshape1}")

    # ---- G2: digest transition (first inconsistency) ----
    m2 = [{"role": "user", "content": q1}, {"role": "assistant", "content": a1},
          {"role": "user", "content": q2}]
    r2req = {"model": "local", "session_id": sid, "stream": False, "tools": TOOLS,
             "tool_choice": {"type": "function", "function": {"name": "echo"}}, "messages": m2}
    r2req = sampled(r2req)
    code, r2 = post(chat, r2req); save("g2", r2req, r2)
    msg2 = r2.get("choices", [{}])[0].get("message", {})
    tc = (msg2.get("tool_calls") or [None])[0]
    u2 = usage_of(r2)
    spans2 = digest_span(a.trace, sid)
    check("G2 digest transition = first inconsistency (cached=0, digest span folded, tool_call)",
          code == 200 and tc is not None and u2["cached"] == 0 and u2["prompt"] and u2["prompt"] > 0
          and any(s["folded"] > 0 for s in spans2),
          f"http={code} tool_call={tc and tc.get('id')} usage={u2} "
          f"digest_spans={[s['folded'] for s in spans2]}")
    if not tc:
        print(json.dumps(r2, ensure_ascii=False)[:500]); sys.exit(1)

    # ---- G3: tool-leg continuation -> prefix reuse ----
    assistant = assistant_message(msg2)
    m3 = m2 + [assistant, {"role": "tool", "tool_call_id": tc["id"],
                           "content": guide_text(nonce2, extra_a[0] if extra_a else None)}]
    r3req = sampled({"model": "local", "session_id": sid, "stream": False, "tools": TOOLS, "messages": m3})
    code, r3 = post(chat, r3req); save("g3", r3req, r3)
    u3 = usage_of(r3)
    rshape3 = last_render(sid)
    check("G3 tool-leg continuation reuses prefix (cached_tokens>0, append)",
          code == 200 and (u3["cached"] or 0) > 0 and u3["prompt"] and u3["cached"] < u3["prompt"]
          and rshape3 is not None and rshape3["action"] == "append"
          and rshape3["lcp"] == rshape3["prev"],
          f"http={code} usage={u3} render={rshape3}")

    # optional strengthening: more than one consistent continuation after the digest transition
    cur_msgs, cur_resp = m3, r3
    for i in range(a.repeat_legs):
        step = f"g3_{i + 2}"
        next_nonce = extra_a[i + 1] if i + 1 < len(extra_a) else None
        msg = cur_resp.get("choices", [{}])[0].get("message", {})
        tcn = (msg.get("tool_calls") or [None])[0]
        if not tcn:
            check(f"G3.{i + 2} repeated tool-leg continuation reuses prefix",
                  False, "no tool_call in previous response; cannot build the next leg")
            break
        try:
            echoed = json.loads(tcn["function"]["arguments"]).get("text", "")
        except Exception:
            echoed = ""
        msgs = cur_msgs + [assistant_message(msg),
                           {"role": "tool", "tool_call_id": tcn["id"],
                            "content": guide_text(echoed, next_nonce)}]
        req = sampled({"model": "local", "session_id": sid, "stream": False, "tools": TOOLS, "messages": msgs})
        code, r = post(chat, req); save(step, req, r)
        u = usage_of(r)
        rshape = last_render(sid)
        check(f"G3.{i + 2} repeated tool-leg continuation reuses prefix",
              code == 200 and (u["cached"] or 0) > 0 and u["prompt"] and u["cached"] < u["prompt"]
              and rshape is not None and rshape["action"] == "append"
              and rshape["lcp"] == rshape["prev"],
              f"http={code} usage={u} render={rshape}")
        cur_msgs, cur_resp = msgs, r

    # ---- kill / restart (fail-closed assertions) ----
    if a.kill_restart:
        def vc_pids():
            return subprocess.run(["pgrep", "-x", "VeriCarry"], capture_output=True, text=True).stdout.split()

        pre = vc_pids()
        check("G3a exactly one VeriCarry pid before SIGKILL", len(pre) == 1, f"pids={pre}")
        pid_before = pre[0] if len(pre) == 1 else ""
        exe_before, sha_before = proc_exe_sha(pid_before) if pid_before else ("", "")
        t_kill = time.time()
        kill = (subprocess.run(["kill", "-9", pid_before], capture_output=True, text=True)
                if pid_before else None)
        check("G3a kill -9 accepted (rc=0)",
              kill is not None and kill.returncode == 0,
              f"pid={pid_before} rc={kill.returncode if kill else None} "
              f"err={(kill.stderr.strip() if kill else '')!r}")
        gone = False
        for _ in range(50):
            if not pid_alive(pid_before):
                gone = True
                break
            time.sleep(0.2)
        check("G3a old pid gone after SIGKILL", gone,
              f"old_pid={pid_before} alive={pid_alive(pid_before) if pid_before else None}")
        closed = False
        for _ in range(50):
            c, _ = get(base + "/v1/models", timeout=1)
            if c != 200:
                closed = True
                break
            time.sleep(0.2)
        check("G3a listener closed after SIGKILL (GET /v1/models not 200)", closed, f"http={c}")

        subprocess.run(["open", "-na", a.app])
        ok = False
        while time.time() - t_kill < 60:
            c, _ = get(base + "/v1/models")
            if c == 200:
                ok = True
                break
            time.sleep(1)
        t_back = time.time()
        check("G3b app restarted and listener back", ok, f"http={c} after_s={t_back - t_kill:.1f}")
        after = vc_pids()
        pid_after = after[0] if len(after) == 1 else ""
        check("G3b new process: exactly one pid and pid != old pid",
              len(after) == 1 and pid_after != pid_before, f"before={pid_before} after={after}")
        exe_after, sha_after = proc_exe_sha(pid_after) if pid_after else ("", "")
        check("G3b restarted process runs the same executable (sha256 equal)",
              bool(sha_before) and sha_after == sha_before,
              f"before={sha_before[:16]} after={sha_after[:16]} exe={exe_after}")
        _, m0 = get(base + "/v1/models")
        st0 = ""
        for m in (m0 or {}).get("data", []):
            if m.get("id") == "local":
                st0 = m.get("state", "")
        check("G3b fresh process starts cold: local.state != loaded before models/load",
              st0 != "loaded", f"state={st0!r}")
        restart_info = {"pid_before": pid_before, "pid_after": pid_after,
                        "kill_rc": kill.returncode if kill else None,
                        "seconds_kill_to_listener": round(t_back - t_kill, 1),
                        "exe_sha_before": sha_before, "exe_sha_after": sha_after,
                        "state_before_load": st0}
        post(base + "/v1/vericarry/models/load", {"id": a.model}, timeout=30)
        st = ""
        for _ in range(120):
            _, d = get(base + "/v1/models")
            for m in (d or {}).get("data", []):
                if m.get("id") == "local":
                    st = m.get("state", "")
            if st == "loaded":
                break
            time.sleep(2)
        check("G3c local GGUF model loaded after restart", st == "loaded", f"state={st}")
        servers_after = llama_server_procs()
        srv_pid_after = servers_after[0][0] if len(servers_after) == 1 else ""
        check("G3c engine restarted: one llama-server, new pid != old llama-server pid",
              len(servers_after) == 1 and srv_pid_after != srv_pid_before,
              f"before={srv_pid_before} after={[p for p, _ in servers_after]}")
        restart_info["llama_server_pid_before"] = srv_pid_before
        restart_info["llama_server_pid_after"] = srv_pid_after
        time.sleep(1)

        # ---- G4: resend G1 verbatim -> zero model calls ----
        lb = llama_count(a.trace)
        code, r4 = post(chat, r1req); save("g4", r1req, r4)
        vc = r4.get("vericarry", {})
        a4 = r4.get("choices", [{}])[0].get("message", {}).get("content", "")
        la = llm_activity(lb)
        check("G4 after SIGKILL: answer_reuse=true, model_calls=0, same answer, no llama.cpp activity",
              code == 200 and vc.get("answer_reuse") is True and vc.get("model_calls", 1) == 0
              and a4 == a1 and la == 0 and r4.get("usage") is None,
              f"answer_reuse={vc.get('answer_reuse')} model_calls={vc.get('model_calls')} "
              f"settlement={vc.get('settlement_id')} same_answer={a4 == a1} "
              f"llama_activity={la} usage={(r4.get('usage'))!r}")

        # ---- G5: negative control ----
        qn = f"请原样输出这个编号：{nonce3}"
        r5req = {"model": "local", "session_id": sidn, "stream": False,
                 "messages": [{"role": "user", "content": qn}]}
        lb5 = llama_count(a.trace)
        r5req = sampled(r5req)
        code, r5 = post(chat, r5req); save("g5", r5req, r5)
        a5 = r5.get("choices", [{}])[0].get("message", {}).get("content", "")
        u5 = usage_of(r5)
        check("G5 negative control: no answer_reuse, real generation (cached=0, llama activity)",
              code == 200 and "answer_reuse" not in json.dumps(r5.get("vericarry", {}))
              and u5["prompt"] and u5["prompt"] > 0 and u5["cached"] == 0 and llm_activity(lb5) > 0,
              f"http={code} answer={a5[:40]!r} usage={u5} llama_activity={llm_activity(lb5)}")

        # ---- G6: digest transition in the negative session ----
        m6 = [{"role": "user", "content": qn}, {"role": "assistant", "content": a5},
              {"role": "user", "content": q2}]
        r6req = {"model": "local", "session_id": sidn, "stream": False, "tools": TOOLS,
                 "tool_choice": {"type": "function", "function": {"name": "echo"}}, "messages": m6}
        r6req = sampled(r6req)
        code, r6 = post(chat, r6req); save("g6", r6req, r6)
        msg6 = r6.get("choices", [{}])[0].get("message", {})
        tc6 = (msg6.get("tool_calls") or [None])[0]
        u6 = usage_of(r6)
        spans6 = digest_span(a.trace, sidn)
        check("G6 post-restart digest transition (cached=0, digest span folded, tool_call)",
              code == 200 and tc6 is not None and u6["cached"] == 0 and u6["prompt"] and u6["prompt"] > 0
              and any(s["folded"] > 0 for s in spans6),
              f"http={code} tool_call={tc6 and tc6.get('id')} usage={u6} "
              f"digest_spans={[s['folded'] for s in spans6]}")
        if tc6:
            asst6 = assistant_message(msg6)
            m7 = m6 + [asst6, {"role": "tool", "tool_call_id": tc6["id"],
                               "content": guide_text(nonce2, extra_b[0] if extra_b else None)}]
            r7req = sampled({"model": "local", "session_id": sidn, "stream": False, "tools": TOOLS, "messages": m7})
            code, r7 = post(chat, r7req); save("g7", r7req, r7)
            u7 = usage_of(r7)
            rshape7 = last_render(sidn)
            check("G7 post-restart tool-leg continuation reuses prefix (cached>0, append)",
                  code == 200 and (u7["cached"] or 0) > 0 and u7["prompt"] and u7["cached"] < u7["prompt"]
                  and rshape7 is not None and rshape7["action"] == "append"
                  and rshape7["lcp"] == rshape7["prev"],
                  f"http={code} usage={u7} render={rshape7}")

            cur_msgs, cur_resp = m7, r7
            for i in range(a.repeat_legs):
                step = f"g7_{i + 2}"
                next_nonce = extra_b[i + 1] if i + 1 < len(extra_b) else None
                msg = cur_resp.get("choices", [{}])[0].get("message", {})
                tcn = (msg.get("tool_calls") or [None])[0]
                if not tcn:
                    check(f"G7.{i + 2} repeated tool-leg continuation reuses prefix",
                          False, "no tool_call in previous response; cannot build the next leg")
                    break
                try:
                    echoed = json.loads(tcn["function"]["arguments"]).get("text", "")
                except Exception:
                    echoed = ""
                msgs = cur_msgs + [assistant_message(msg),
                                   {"role": "tool", "tool_call_id": tcn["id"],
                                    "content": guide_text(echoed, next_nonce)}]
                req = sampled({"model": "local", "session_id": sidn, "stream": False, "tools": TOOLS,
                       "messages": msgs})
                code, r = post(chat, req); save(step, req, r)
                u = usage_of(r)
                rshape = last_render(sidn)
                check(f"G7.{i + 2} repeated tool-leg continuation reuses prefix",
                      code == 200 and (u["cached"] or 0) > 0 and u["prompt"] and u["cached"] < u["prompt"]
                      and rshape is not None and rshape["action"] == "append"
                      and rshape["lcp"] == rshape["prev"],
                      f"http={code} usage={u} render={rshape}")
                cur_msgs, cur_resp = msgs, r

    failed = [r for r in results if not r[1]]
    print("\n%d checks, %d failed" % (len(results), len(failed)))
    summary = {"session": sid, "carrier": "llama.cpp/gguf", "model": a.model,
               "time": time.strftime("%Y-%m-%d %H:%M:%S"),
               "identity": identity,
               "restart": locals().get("restart_info"),
               "checks": [{"label": l, "ok": ok, "detail": d} for l, ok, d in results]}
    json.dump(summary, open(os.path.join(out, "summary.json"), "w"), ensure_ascii=False, indent=1)
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
