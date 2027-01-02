#!/usr/bin/env python3
"""Source-change -> invalidation -> answer-reuse risk-notice probe (build 94).

Exercises the live HTTP path for the question the review flagged: after a
settled answer is reused with zero model calls, does changing a source file
propagate invalidation to that settlement, and does the next reuse carry a
machine-readable risk notice instead of silently serving stale text?

  I1  PUT /v1/vericarry/roots {path}              -> root registered, content settled
  I2  POST /v1/vericarry/search                   -> the file line is indexed
  I3  chat with root_ids (new session)            -> real generation answers the code
  I4  resend the same question                    -> answer_reuse=true, model_calls=0
  I5  rewrite the file; POST /v1/vericarry/is/reconcile
                                                   -> changed>=1, invalidated_settlements>=1
  I6  resend the same question                    -> answer_reuse=true, model_calls=0,
                                                     risk_notices non-empty with
                                                     code invalidated/upstream_invalidated

Writes request/response JSON, summary.json, console text into --out.
Exit 0 only if every criterion holds.
"""
import argparse, json, os, shutil, sys, time, urllib.request, urllib.error

ROOT_DIR = "/tmp/vcmm-src-20270102"
CODE_OLD = "VCMM-B8F2"
CODE_NEW = "VCMM-C4A9"
QUESTION = "根据已注册的工作区文件：Q4 计划里的预算上限编号是什么？只输出编号。"


def request(url, body=None, method="POST", timeout=600):
    data = None if body is None else json.dumps(body, ensure_ascii=False).encode()
    req = urllib.request.Request(url, data=data, method=method,
                                 headers={"Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            raw = r.read().decode()
            try:
                return r.status, json.loads(raw)
            except Exception:
                return r.status, {"_raw": raw}
    except urllib.error.HTTPError as e:
        raw = e.read().decode() or "{}"
        try:
            return e.code, json.loads(raw)
        except Exception:
            return e.code, {"_raw": raw}


def get(url, timeout=5):
    try:
        with urllib.request.urlopen(url, timeout=timeout) as r:
            return r.status, json.loads(r.read().decode())
    except Exception:
        return 0, None


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--base-url", default="http://127.0.0.1:8000")
    ap.add_argument("--out", default="")
    ap.add_argument("--root-dir", default=ROOT_DIR)
    a = ap.parse_args()
    base = a.base_url.rstrip("/")
    out = a.out or "."
    os.makedirs(out, exist_ok=True)
    results = []

    def check(label, ok, detail):
        results.append({"label": label, "ok": bool(ok), "detail": detail})
        print(("PASS  " if ok else "FAIL  ") + label + " :: " + detail, flush=True)

    def save(name, obj):
        json.dump(obj, open(os.path.join(out, name + ".json"), "w"), ensure_ascii=False, indent=1)

    # ---- I0 identity + temp root ----
    code, models = get(base + "/v1/models")
    local = next((m for m in (models or {}).get("data", []) if m.get("id") == "local"), {})
    check("I0 /v1/models local loaded (engine=llama)",
          code == 200 and local.get("state") == "loaded" and local.get("engine") == "llama",
          f"http={code} state={local.get('state')} engine={local.get('engine')} serves={local.get('serves')}")

    shutil.rmtree(a.root_dir, ignore_errors=True)
    os.makedirs(a.root_dir, exist_ok=True)
    plan = os.path.join(a.root_dir, "plan.md")
    with open(plan, "w") as f:
        f.write("# Q4 计划\n预算上限编号 = %s\n负责人 = 林舟\n" % CODE_OLD)

    # ---- I1 register root ----
    code, reg = request(base + "/v1/vericarry/roots", {"path": a.root_dir}, method="PUT")
    save("i1_roots_resp", reg)
    root_id = reg.get("root_id") if isinstance(reg, dict) else None
    cset = (reg.get("content_settle") or {}) if isinstance(reg, dict) else {}
    check("I1 PUT /v1/vericarry/roots registers root and settles content",
          code == 200 and bool(root_id) and (cset.get("settled") or 0) > 0,
          f"http={code} root_id={root_id} content_settle={cset}")
    if not root_id:
        json.dump({"checks": results}, open(os.path.join(out, "summary.json"), "w"), ensure_ascii=False, indent=1)
        sys.exit(1)

    # ---- I2 search sees the code ----
    code, sr = request(base + "/v1/vericarry/search", {"query": CODE_OLD, "limit": 5})
    save("i2_search_resp", sr)
    items = (sr or {}).get("items") or []
    hit_text = " ".join(json.dumps(x, ensure_ascii=False) for x in items)
    check("I2 search returns an item containing the code",
          code == 200 and CODE_OLD in hit_text,
          f"http={code} items={len(items)} kinds={sorted({str(x.get('kind')) for x in items})}")

    # ---- I3 real generation with root_ids ----
    chat = base + "/v1/chat/completions"
    sid = "vcmm-inv1"
    body = {"model": "local", "session_id": sid, "root_ids": [root_id], "stream": False,
            "temperature": 0.0, "disable_thinking": True,
            "messages": [{"role": "user", "content": QUESTION}]}
    code, r3 = request(chat, body); save("i3_resp", r3)
    msg3 = (r3.get("choices", [{}])[0].get("message", {}) or {})
    a3 = msg3.get("content", "") or ""
    vc3 = r3.get("vericarry") or {}
    check("I3 real generation answers with the file code (no answer_reuse)",
          code == 200 and CODE_OLD in a3 and not vc3.get("answer_reuse"),
          f"http={code} answer={a3[:80]!r} vericarry={json.dumps(vc3, ensure_ascii=False)[:200]}")

    # ---- I4 same question again -> zero-call reuse, no risk notices ----
    code, r4 = request(chat, body); save("i4_resp", r4)
    msg4 = (r4.get("choices", [{}])[0].get("message", {}) or {})
    a4 = msg4.get("content", "") or ""
    vc4 = r4.get("vericarry") or {}
    check("I4 identical repeat: answer_reuse=true, model_calls=0, no risk_notices",
          code == 200 and vc4.get("answer_reuse") is True and vc4.get("model_calls") == 0
          and a4 == a3 and not vc4.get("risk_notices"),
          f"http={code} answer_reuse={vc4.get('answer_reuse')} model_calls={vc4.get('model_calls')} "
          f"risk_notices={vc4.get('risk_notices')}")

    # ---- I5 change the file, reconcile -> invalidation propagates ----
    with open(plan, "w") as f:
        f.write("# Q4 计划\n预算上限编号 = %s\n负责人 = 林舟\n" % CODE_NEW)
    code, rec = request(base + "/v1/vericarry/is/reconcile", {"category": "work", "max_age_seconds": 0})
    save("i5_reconcile_resp", rec)
    check("I5 reconcile after rewrite: changed>=1, invalidated_settlements>=1",
          code == 200 and (rec.get("changed") or 0) >= 1 and (rec.get("invalidated_settlements") or 0) >= 1,
          f"http={code} changed={rec.get('changed')} invalidated={rec.get('invalidated_settlements')} "
          f"scanned={rec.get('scanned')} settled_roots={rec.get('settled_roots')}")

    # ---- I6 same question again -> reuse with risk notice, answer preserved ----
    code, r6 = request(chat, body); save("i6_resp", r6)
    msg6 = (r6.get("choices", [{}])[0].get("message", {}) or {})
    a6 = msg6.get("content", "") or ""
    vc6 = r6.get("vericarry") or {}
    notices = vc6.get("risk_notices") or []
    codes = [n.get("code") for n in notices if isinstance(n, dict)]
    details = " ".join(str(n.get("detail", "")) for n in notices if isinstance(n, dict))
    ok6 = (code == 200 and vc6.get("answer_reuse") is True and vc6.get("model_calls") == 0
           and a6 == a3 and bool(notices)
           and any(c in ("invalidated", "upstream_invalidated") for c in codes)
           and "plan.md" in details)
    check("I6 reuse after invalidation carries risk_notices (invalidated, plan.md) and keeps the answer",
          ok6,
          f"http={code} answer_reuse={vc6.get('answer_reuse')} model_calls={vc6.get('model_calls')} "
          f"codes={codes} details={details[:160]!r} same_answer={a6 == a3}")

    summary = {"time": time.strftime("%Y-%m-%d %H:%M:%S"), "root_id": root_id,
               "checks": results,
               "passed": sum(1 for x in results if x["ok"]), "total": len(results)}
    json.dump(summary, open(os.path.join(out, "summary.json"), "w"), ensure_ascii=False, indent=1)
    print(f"\n{summary['passed']} of {summary['total']} checks passed", flush=True)
    sys.exit(0 if summary["passed"] == summary["total"] else 1)


if __name__ == "__main__":
    main()
