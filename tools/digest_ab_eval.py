#!/usr/bin/env python3
"""Digest task-set A/B eval (build 94, llama.cpp / GGUF).

Pre-registered in docs/acceptance/DIGEST_TASK_AB_PREREG_20270102.md.

12 two-turn tasks in 4 families.  For every task:

  raw arm     fresh session per step (empty ledger -> keep_original): the
              full history [u1, a1, u2] goes to the model verbatim.
  digest arm  one session per task: after turn 1 settles, turn 2 folds the
              first turn into the IS turn digest ([DIGEST_SPAN] folded>0).

Both arms send the same messages array shape and the same sampling fields.
Scored by substring match on normalized text; failures are classified.
Writes per-call request/response JSON, summary.json, console text into --out.
Exit 0 only when the apparatus checks hold (digest substituted in the digest
arm, left original in the raw arm, no answer_reuse, every request HTTP 200).
"""
import argparse, json, os, re, sys, time, urllib.request, urllib.error, uuid

CHAT = "/v1/chat/completions"
RENDER_RE = re.compile(r"\[RENDER_SHAPE\] session=(\S+) prev=(\d+) cur=(\d+) lcp=(\d+) .*?action=(\w+)")
SPAN_RE = re.compile(r"\[DIGEST_SPAN\] session=(\S+) .*?folded=(\d+)")
GATE_RE = re.compile(r"\[DIGEST_PREFIX\] session=(\S+) gate=(\d+) .*?action=(\w+)")
CODE_RE = re.compile(r"[A-Z]{2,}[0-9]*[-–][A-Z0-9]+(?:[-–][A-Z0-9]+)*")

# ---- pre-registered task set -------------------------------------------------

FILLER = [
    "巡检备注一：本次巡检覆盖机房一层与二层全部机柜，记录填写后由值班员复核并归档，任何涂改须旁注原因。",
    "巡检备注二：现场温湿度读数在正常区间，门禁与消防通道检查通过，未发现漏水与异味，配电柜指示正常。",
    "巡检备注三：备件柜清点完成，耗材按月度计划补足，工具箱归还到位，钥匙交接记录已签字确认。",
    "巡检备注四：上次遗留的整改项已按期关闭，新发现的小项已登记在册，等待下一轮巡检跟踪复核。",
    "巡检备注五：机房照明与应急灯测试通过，监控录像连续无缺失，值班日志与交接班记录一致。",
    "巡检备注六：本次记录的归档编号由档案管理员另行分配，与本页所列设备编号无关，请勿混淆。",
]


def long_doc(tid, a, b, c):
    lines = [
        "设备巡检记录（Q4 归档）：本记录含设备明细、责任分工与巡检备注，请阅读全部内容后回答文末问题。",
        f"设备甲 编号 {a}，责任人 周岚，上次巡检 11 月 3 日，状态 正常。",
        f"设备乙 编号 {b}，责任人 沈舟，上次巡检 11 月 9 日，状态 待复核。",
        f"设备丙 编号 {c}，责任人 唐岑，上次巡检 11 月 14 日，状态 正常。",
    ] + FILLER[:4] + ["问题：设备甲的编号是什么？只输出编号。"]
    return "\n".join(lines)


def build_tasks():
    tasks = []
    for i, code in enumerate(["VCAB-A1X7", "VCAB-B2K9", "VCAB-C3M4"], 1):
        tasks.append({
            "id": f"A{i}", "family": "A_short_code",
            "u1": f"请原样输出这个编号：{code}。只输出编号。", "exp1": code,
            "u2": "上一轮你输出的编号是什么？只输出编号。", "exp2": code,
        })
    lists = [("BL01-AAA1", "BL01-BBB2", "BL01-CCC3"),
             ("BL02-DDD1", "BL02-EEE2", "BL02-FFF3"),
             ("BL03-GGG1", "BL03-HHH2", "BL03-III3")]
    for i, (c1, c2, c3) in enumerate(lists, 1):
        tasks.append({
            "id": f"B{i}", "family": "B_list3",
            "u1": f"请按顺序原样输出这三个编号，用中文逗号分隔：{c1}、{c2}、{c3}。只输出这三个编号。",
            "exp1": [c1, c2, c3],
            "u2": "上一轮三个编号里的第二个是什么？只输出它。", "exp2": c2,
        })
    docs = [("EQ01-ALFA", "EQ01-BETA", "EQ01-GAMA"),
            ("EQ02-ALFA2", "EQ02-BETA2", "EQ02-GAMA2"),
            ("EQ03-ALFA3", "EQ03-BETA3", "EQ03-GAMA3")]
    for i, (a, b, c) in enumerate(docs, 1):
        tasks.append({
            "id": f"C{i}", "family": "C_long_question_detail",
            "u1": long_doc(i, a, b, c), "exp1": a,
            "u2": "设备乙的编号是什么？只输出编号。", "exp2": b,
        })
    for i, tail in enumerate(["TAIL-D1-9F2K", "TAIL-D2-7Q3M", "TAIL-D3-4R8N"], 1):
        tasks.append({
            "id": f"D{i}", "family": "D_long_answer_tail",
            "u1": f"请写一段不少于 250 字的中文说明（主题不限），并在最后一行单独写：{tail}。",
            "exp1": tail,
            "u2": "上一轮最后一行写的编号是什么？只输出编号。", "exp2": tail,
        })
    return tasks


# ---- scoring -----------------------------------------------------------------

PUNCT = re.compile(r"[\s，,。.、:：;；\"'`*_()（）\[\]【】]")


def norm(s):
    return PUNCT.sub("", (s or "").upper())


def judge(answer, expected):
    a = norm(answer)
    exps = expected if isinstance(expected, list) else [expected]
    if not a:
        return "empty"
    if exps and exps[0] and all(norm(e) in a for e in exps):
        return "pass"
    if CODE_RE.search((answer or "").upper()):
        return "wrong_code"
    return "format"


# ---- http --------------------------------------------------------------------

def post(url, body, timeout=900):
    data = json.dumps(body, ensure_ascii=False).encode()
    req = urllib.request.Request(url, data=data, headers={"Content-Type": "application/json"})
    t0 = time.monotonic()
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            raw = r.read().decode()
            return r.status, json.loads(raw), time.monotonic() - t0
    except urllib.error.HTTPError as e:
        return e.code, {"_raw": e.read().decode()[:400]}, time.monotonic() - t0
    except Exception as e:  # noqa: BLE001
        return 0, {"_error": str(e)}, time.monotonic() - t0


def usage_of(resp):
    u = (resp or {}).get("usage") or {}
    d = u.get("prompt_tokens_details") or {}
    return {"prompt": u.get("prompt_tokens"), "cached": d.get("cached_tokens"),
            "comp": u.get("completion_tokens")}


def read_trace(path):
    try:
        with open(path, "r", errors="ignore") as f:
            return f.readlines()
    except FileNotFoundError:
        return []


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--base-url", default="http://127.0.0.1:8000")
    ap.add_argument("--trace", default=os.path.expanduser("~/.vericarry/logs/native_mlx_trace.log"))
    ap.add_argument("--out", default="docs/acceptance/minimax_20270102/ab")
    a = ap.parse_args()
    base = a.base_url.rstrip("/")
    out = a.out
    os.makedirs(out, exist_ok=True)
    trace_offset = len(read_trace(a.trace))
    tasks = build_tasks()
    calls = []

    def call(task, arm, step, session, messages, expected):
        body = {"model": "local", "session_id": session, "stream": False,
                "temperature": 0.0, "disable_thinking": True, "messages": messages}
        code, resp, wall = post(base + CHAT, body)
        msg = ((resp.get("choices") or [{}])[0].get("message") or {})
        content = msg.get("content") or ""
        vc = resp.get("vericarry") or {}
        rec = {"task": task["id"], "family": task["family"], "arm": arm, "step": step,
               "session": session, "http": code, "wall_s": round(wall, 2),
               "usage": usage_of(resp), "content": content,
               "reasoning_len": len(msg.get("reasoning_content") or ""),
               "answer_reuse": vc.get("answer_reuse"), "model_calls": vc.get("model_calls"),
               "expected": expected, "class": judge(content, expected)}
        calls.append(rec)
        name = f"{task['id']}_{arm}_{step}"
        json.dump({"session_id": session, **body}, open(
            os.path.join(out, name + "_req.json"), "w"), ensure_ascii=False)
        json.dump({"id": resp.get("id"), "model": resp.get("model"),
                   "finish_reason": (resp.get("choices") or [{}])[0].get("finish_reason"),
                   "content": content, "reasoning_len": rec["reasoning_len"],
                   "usage": resp.get("usage"), "vericarry": vc}, open(
            os.path.join(out, name + "_resp.json"), "w"), ensure_ascii=False)
        return content

    for t in tasks:
        # ---- raw arm: fresh session per step, same message arrays as digest ----
        raw_a1 = call(t, "raw", 1, f"vcab-r-{t['id']}-1",
                      [{"role": "user", "content": t["u1"]}], t["exp1"])
        raw_msgs = [{"role": "user", "content": t["u1"]},
                    {"role": "assistant", "content": raw_a1},
                    {"role": "user", "content": t["u2"]}]
        call(t, "raw", 2, f"vcab-r-{t['id']}-2", raw_msgs, t["exp2"])
        # ---- digest arm: one session across the two turns ----
        sess = f"vcab-d-{t['id']}"
        dig_a1 = call(t, "digest", 1, sess,
                      [{"role": "user", "content": t["u1"]}], t["exp1"])
        dig_msgs = [{"role": "user", "content": t["u1"]},
                    {"role": "assistant", "content": dig_a1},
                    {"role": "user", "content": t["u2"]}]
        call(t, "digest", 2, sess, dig_msgs, t["exp2"])
        r2 = [c for c in calls if c["task"] == t["id"] and c["arm"] == "raw" and c["step"] == 2][0]
        d2 = [c for c in calls if c["task"] == t["id"] and c["arm"] == "digest" and c["step"] == 2][0]
        print(f"{t['id']} {t['family']}: raw2={r2['class']} digest2={d2['class']} "
              f"raw_prompt={r2['usage'].get('prompt')} digest_prompt={d2['usage'].get('prompt')}",
              flush=True)

    # ---- trace readings for this run ----
    lines = read_trace(a.trace)[trace_offset:]
    spans, gates, renders = {}, {}, {}
    for line in lines:
        m = SPAN_RE.search(line)
        if m:
            spans.setdefault(m.group(1), []).append(int(m.group(2)))
        m = GATE_RE.search(line)
        if m:
            gates.setdefault(m.group(1), []).append((int(m.group(2)), m.group(3)))
        m = RENDER_RE.search(line)
        if m:
            renders.setdefault(m.group(1), []).append(
                (int(m.group(2)), int(m.group(3)), int(m.group(4)), m.group(5)))

    apparatus = []
    for t in tasks:
        ds = f"vcab-d-{t['id']}"
        rs = f"vcab-r-{t['id']}-2"
        d_span = spans.get(ds, [])
        apparatus.append({"check": f"{t['id']} digest arm step2 substituted (folded>0)",
                          "ok": any(x > 0 for x in d_span), "detail": f"folded={d_span}"})
        r_gate = gates.get(rs, [])
        apparatus.append({"check": f"{t['id']} raw arm step2 kept original",
                          "ok": any(g == 0 and act == "keep_original" for g, act in r_gate)
                                and not spans.get(rs),
                          "detail": f"gate={r_gate} spans={spans.get(rs, [])}"})
    reuse = [c for c in calls if c.get("answer_reuse") is True]
    apparatus.append({"check": "no answer_reuse in any call", "ok": not reuse,
                      "detail": f"reuse_calls={len(reuse)}"})
    httpbad = [c for c in calls if c.get("http") != 200]
    apparatus.append({"check": "every call HTTP 200", "ok": not httpbad,
                      "detail": f"non200={len(httpbad)}"})
    apparatus_ok = all(x["ok"] for x in apparatus)

    def agg(arm, family=None, step=2):
        return [c for c in calls if c["arm"] == arm and c["step"] == step
                and (family is None or c["family"] == family)]

    def mean(v):
        v = [x for x in v if x is not None]
        return round(sum(v) / len(v), 1) if v else None

    def median(v):
        v = sorted(x for x in v if x is not None)
        if not v:
            return None
        n = len(v)
        return round(v[n // 2] if n % 2 else (v[n // 2 - 1] + v[n // 2]) / 2, 2)

    def summarize(xs):
        return {"n": len(xs),
                "pass": sum(1 for c in xs if c["class"] == "pass"),
                "classes": {k: sum(1 for c in xs if c["class"] == k)
                            for k in sorted({c["class"] for c in xs})},
                "prompt_mean": mean([c["usage"].get("prompt") for c in xs]),
                "prompt_median": median([c["usage"].get("prompt") for c in xs]),
                "comp_mean": mean([c["usage"].get("comp") for c in xs]),
                "cached_mean": mean([c["usage"].get("cached") for c in xs]),
                "wall_median_s": median([c["wall_s"] for c in xs])}

    families = sorted({t["family"] for t in tasks})
    summary = {
        "time": time.strftime("%Y-%m-%d %H:%M:%S"),
        "tasks": len(tasks), "calls": len(calls),
        "apparatus_ok": apparatus_ok, "apparatus": apparatus,
        "by_arm_step2": {arm: summarize(agg(arm)) for arm in ("raw", "digest")},
        "by_family_step2": {f: {arm: summarize(agg(arm, f)) for arm in ("raw", "digest")}
                            for f in families},
        "by_arm_step1": {arm: summarize(agg(arm, step=1)) for arm in ("raw", "digest")},
        "calls": [dict({k: v for k, v in c.items() if k != "content"},
                       content_head=c["content"][:120]) for c in calls],
    }
    json.dump(summary, open(os.path.join(out, "summary.json"), "w"), ensure_ascii=False, indent=1)

    print("\n=== step-2 (history-bearing turn) ===")
    for arm in ("raw", "digest"):
        s = summary["by_arm_step2"][arm]
        print(f"{arm}: pass {s['pass']}/{s['n']} prompt_mean={s['prompt_mean']} "
              f"median={s['prompt_median']} comp_mean={s['comp_mean']} "
              f"cached_mean={s['cached_mean']} wall_med={s['wall_median_s']} classes={s['classes']}")
    print("\n=== by family (step2 pass) ===")
    for f in families:
        r = summary["by_family_step2"][f]["raw"]
        d = summary["by_family_step2"][f]["digest"]
        print(f"{f}: raw {r['pass']}/{r['n']} prompt={r['prompt_mean']} | "
              f"digest {d['pass']}/{d['n']} prompt={d['prompt_mean']}")
    print(f"\napparatus_ok={apparatus_ok}")
    print(f"{sum(1 for x in apparatus if not x['ok'])} apparatus check(s) failed")
    sys.exit(0 if apparatus_ok else 1)


if __name__ == "__main__":
    main()
