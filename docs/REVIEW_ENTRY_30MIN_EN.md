# A 30-Minute Entry Point for External Readers

**Status**: current entry (English), no longer marked a skeleton draft as of 2026-12-21; re-verified by running Tier 0 + Tier 1 on 2026-12-21 (readings in §2). Linked from README as the English entry (owner authorization 2026-11-14). Proactive external publication/sending still requires per-instance owner sign-off — this link is not that authorization.
**Purpose**: Serve **external scrutiny** — the public materials can be read, run, and challenged by anyone. This is **not** an invitation to a formal independent-review process; the project does not currently claim the conditions to convene one. This entry only lowers the cost of forming an outside judgment.
**Audience**: first priority vLLM / SGLang / llama.cpp ecosystems.
**Discipline**: no claim of product maturity, novelty, superiority, or general applicability. Every reading carries its scope; n=1 is labeled as such.

---

## 0. What this entry is for

An external review observed that 156 markdown files are an archive, not an entry point: there is no single path that says "read three things, run one minimal chain, form a judgment in 30 minutes." This document is that path. The other 156 files become an appendix, navigated via [docs/README.md](README.md).

**Promise to the outside reader**: within 30 minutes you can form your own judgment — is the question clear, are the boundaries honest, can it be reproduced, does it overlap with existing techniques. Four outcomes are all valid (no novelty / complementary / reproduced / not adopted); negative conclusions are welcome. The judgment belongs to the reviewer, not the proposer.

---

## 1. Read three things (~20 minutes)

### ① Semantic definitions (~7 min) — judge "are the distinctions discriminative?"

- B0 glossary（ES-IS-research:docs/upstream/p2-20261106/B0_ESIS_GLOSSARY_20261105.md）: 15 terms with positive/negative definitions + three semantic boundaries (ES ≠ Snapshot ≠ Carrier; the Settlement / Settled Result / Settlement Record trichotomy; Carrier Independence split into a semantic-layer principle and an implementation-layer claim). ACCEPTED, frozen.
- B1 minimal formalization（ES-IS-research:docs/upstream/p2-20261106/B1_ESIS_MINIMAL_FORMALIZATION_20261105.md）: skeleton `ES_n ──Settlement──▶ IS ──Admission──▶ ES_{n+1}`; R1–R6; **the two predicates Settled(ρ) and Recoverable(ρ,ctx,t) are separated**. A relational skeleton, not a proven complete formal system; OQ-1/3/8 explicitly OPEN.
- Implementation-side terminology of record: TERMINOLOGY_V0.1（ES-IS-research:docs/research/es-is-core/TERMINOLOGY_V0.1_20261109.md）.

**Ask yourself after reading**: are `Settled ≠ Recoverable`, `Refuse ≠ re-execution`, and dependency-closure invalidation touching only the closure — relabelings, or distinctions with discriminative power?

### ② Evidence boundaries (~7 min) — judge "are the boundaries honest?"

- Research map（ES-IS-research:docs/research/es-is-core/ESIS_RESEARCH_MAP_V0.1_20261108.md）: each thesis → code anchor → test → reading → gap (G1–G6). Four propositions P1–P4.
- [Open problems](knowledge/open-problems/README.md): each item carries a "boundary" subsection stating what is *not* proven.
- Experiment index（ES-IS-research:docs/research/experiments/README.md） reading principles: a passing experiment supports only its stated scope; different file/directory names ≠ independent evidence; historical experiments do not automatically represent current capability.

**Ask yourself**: does the author actively narrow the scope of their own conclusions? Are n=1, latency contamination, and single-path coverage labeled honestly?

### ③ How to reproduce a minimal chain (~6 min read) — judge "can it be reproduced?"

- P2 four-stage experiment plan（ES-IS-research:docs/upstream/p2-20261106/P2_EXPERIMENT_PLAN_20261105.md）: real-model settlement → release old KV → IS recovery → new ES continuation. Plan G1 CONDITIONAL PASS; **a sound plan ≠ a passing experiment**; the public reproducible main-chain Run has not yet been executed (hard precondition: key experiments must not lag the research description).
- Executed supporting evidence (n=1): ESIS gap-closure four arms（ES-IS-research:docs/research/experiments/esis-gap-closure-20261110/README.md） (carrier independence: SIGKILL → cold start → zero-call consumption); C2 Session Readiness matrix results（ES-IS-research:docs/research/experiments/C2_SESSION_READINESS_MATRIX_RESULTS_20261113.md） (H1 supported in weak form; C/F recorded N/A-this-build).

**Ask yourself**: are the acceptance conditions of this chain checkable? Which readings already exist, and which are still missing?

---

## 2. Run a minimal chain (hands-on; three tiers, prerequisites verified)

The minimal chain is not one device but three tiers, with rising prerequisites and rising proving power. **The public text must present them by tier; a pass at a low tier must not be passed off as a conclusion at a higher tier.**

### Tier 0 · Probe self-check (zero build / zero model — actually run and verified)

```bash
python3 ../ES-IS-research/docs/research/experiments/esis-gap-closure-20261110/rig/compose_probe/compose_probe.py --self-check
```

- **Prerequisites**: python3 standard library only (argparse/json/os/shutil/sqlite3/subprocess/sys/tempfile). No third-party dependency, no model, no App build, no running instance. Self-contained in a temp directory.
- **Verified reading (2026-11-14, run on a clean path in this repo; re-run on 2026-12-21 with the same result)**: `EXIT=0`, final line `SELFCHECK PASS`; all four configurations (epsilon+delta / beta+gamma / epsilon+alpha / blind) classify red/green as expected.
- **What it proves**: the probe's own reading and classification logic can go red and green — including a falsification arm: `blind` (still returns a value after the control file changes) → positive control does not fire → `E2: void`; the probe refuses to count a run that cannot observe withdrawal as a pass.
- **What it does NOT prove (key boundary)**: the self-check uses a **stub CLI**; it validates the **probe**, not VeriCarry's real system behavior. It must not be used to claim "ES/IS compositionality has been verified on the real system." This is the only zero-prerequisite reproducible artifact in the 30-minute entry; its role is to let an outside reader confirm with their own hands that this set of criteria self-falsifies — not a product demo.

### Tier 1 · Formal compositionality run (requires building the contract CLI; still no model)

```bash
python3 .../compose_probe/compose_probe.py --cli <path-to-contract-cli-binary> [--work DIR]
```

- **Prerequisites**: a Swift toolchain (macOS Xcode CLT) to build the contract CLI — sources in `rig/baseline/contract_cli{,_v2}.swift` and `rig/compose_probe/product_rig/` (Swift package `turn-cli`). **Still loads no model and needs no full App.**
- **What it proves**: compositionality readings of E1 (one demand, two authorities → one judgment? epsilon/beta) and E2 (does cross-space withdrawal travel by edge or by recompute? delta/gamma/alpha) against the real contract CLI.
- **Status (run on 2026-12-21)**: the device exists and the self-check is green. Pointing `product_rig`'s `Package.swift` at the local `VeriCarry/Packages/VeriCarryRuntime` builds it — the research and product repos are now separate, so the original relative path no longer resolves — after two driver-side call updates to the current main API (`recordNativeSettlementWithIdentity` has been merged into `recordNativeSettlement(settled, stateID:)`; `ISAdmission.Refusal` now has 4 cases: `noSettlement` / `unknownSettlement` / `producerBinding` / `emptyValue`). The pre-registered Probe / classify semantics in `compose_probe.py` were not changed. `compose_probe_product.py --cli turn-cli` classifies as `E1=epsilon / EDGES=2 / POS=BLIND / E2=void`, not the 2026-11-10 reading (`POS=fired / E2=gamma`). Each cause was measured directly: settlements are now bound at **source-item** granularity (`settlement_bindings.name = source-item:<id>`), which the file-level `affectedClosure(rootID:relativePath:)` explicitly excludes, so a `scan` (`settleWorkRootContents`) after the file changes reports `invalidatedSettlements=0` (it was 2 on 2026-11-10); a following `resolve` refreshes the item observation and only then invalidates the settlement, and admission returns **risk notices** (`invalidated` + `upstream_invalidated`) per R-42 instead of refusing (`admitted=true`). The instrument's positive control requires the control arm to refuse, hence BLIND / void — a direct consequence of the contract change under R-42, not a product regression; re-measuring E2 under the current contract needs a new instrument and is not promised here.

### Tier 2 · Full carrier-independence chain / C2 matrix (heavy prerequisites; not a 30-minute clean checkout)

- Carrier arm `rig/baseline/carrier_driver.py`: SIGKILL the process → cold start → explicit consumption; expected `consumed / model_calls=0 / new objects / value equality`.
- C2 driver `experiments/C2_SESSION_READINESS_MATRIX_RESULTS_20261113_evidence/c2_driver_20261113.py`: `POST 127.0.0.1:8000/v1/chat/completions` + `X-VeriCarry-Agent` + reads `~/.vericarry/logs/native_mlx_trace.log`.
- **Prerequisites (all required)**: a built product App + user-supplied local model weights + a running instance + isolated `VERICARRY_HOME`/`VERICARRY_CACHE_ROOT`/port/experiment DB. The carrier arm's latency readings are contaminated by a parallel production instance (`contaminated=true`); structural assertions are unaffected.
- **Conclusion**: this tier is **not** a clean-checkout 30-minute demo. Packaging the full chain into a zero-build reproducible artifact is **open work** under the P2 hard precondition, and is not promised by this entry.

**What is being validated, and the current evidence status** (so "the P2 full main-chain Run is not publicly reproducible" is not read as "the stage-1 experiment was never run"):

| Validation object | Current evidence status |
|---|---|
| ES/IS cross-process semantic continuity (SIGKILL → cold start → zero-call consumption) | real MLX experiment (2026-11-10, n=1, baseline `29217b0`) |
| New-ES continuation after KV invalidation | real-machine GGUF four-arm experiment (2026-11-10 `346beda`; re-run 19/19 on 2026-11-16 `014b6f9`). **That continuation used the `previous_es_state_id` contract removed on 2026-12-27, so it holds only for those baselines** |
| Physical incremental prefix reuse after in-process Digest | real MLX runtime readings (build 47 `cacheHitTokens=11488`; build 49 trace) |
| Universal support for two carriers × two semantic consumption paths | not proven |
| All three layers joined into one publicly reproducible chain (the P2 four-stage main-chain Run) | a replayable build-93 chain exists (`tools/three_layer_probe.py`; Attempts 5/6 closed, preregistered repeat-leg Attempt 10 passed 14/14); it needs a built App + user-supplied weights + a running instance — **still not a zero-build 30-minute demo**, and no third-party independent replay yet |
| Same three-layer criteria hold on the second carrier (llama.cpp / GGUF) | build-93 GGUF carrier chain exists (`tools/gguf_carrier_probe.py`; Attempt 2 passed 23/23, Attempt 1 FAIL kept; see [acceptance/GGUF_CARRIER_RESULTS_20270101.md](acceptance/GGUF_CARRIER_RESULTS_20270101.md)) |
| Real-model chain on the build-94 installed artifact (digest transition → three continuation legs reuse → SIGKILL cold restart → zero-call reuse → same shape again after restart) | 2027-01-02 X1/X1b readings exist (n=1 per step, 21/23 and 21/22 criteria PASS, FAILs kept; see [acceptance/MINIMAX_SUPPLEMENT_RESULTS_20270102.md](acceptance/MINIMAX_SUPPLEMENT_RESULTS_20270102.md)) |
| Disconnect → retry keeps the physical prefix (Open Problem #7) | 2027-01-02 X2 readings exist (two disconnect timings, n=1 each, 11/11 PASS; build 94 installed artifact) |
| Source file change → invalidation propagation → automatic answer reuse carries risk notices | 2027-01-02 X3 readings exist (5/7 PASS: reuse carries `invalidated` / `upstream_invalidated` notices and the answer is unchanged; two reporting-scope FAILs kept) |
| Token / latency / accuracy A/B on a general task set (raw vs digest) | Small 2027-01-02 readings exist (12 tasks × 2 arms, apparatus 26/26 pass; step-2 raw 6/12, digest 5/12; failures dominated by completion-capped empty replies; the pre-registered direction was not observed; prompt −0.8%; see [acceptance/DIGEST_TASK_AB_RESULTS_20270102.md](acceptance/DIGEST_TASK_AB_RESULTS_20270102.md)) |

The first two rows are **real-model run-level evidence for stage 1** (raw records in `ES-IS-research`, currently private; summary and boundaries in [docs/acceptance/](acceptance/README.md)). They are neither the Tier-2 "zero-build 30-minute full-chain demo" nor the P2 main-chain Run.

**Honest scope (must appear in the public text)**:
- Tier 0 actually run and verified (stub, falsification arm effective; identical on 2026-11-14 and 2026-12-21); Tier 1 was run on 2026-12-21 and reads `POS=BLIND / E2=void` under the current contract (item-level bindings + R-42 risk notices), not the 2026-11-10 `POS=fired / E2=gamma`; Tier 2 has heavy prerequisites and is not a 30-minute demo. **A zero-build full-chain 30-minute demo does not currently exist.**
- Supporting readings are all n=1 (single machine / single build / single model / single day); latency readings are contaminated by memory pressure and make no steady-state performance claim.
- Evidence databases `*.sqlite3` and build artifacts are **not committed**; they are located by ledger + hash. The same-hash binary copy is unique; rebuilding from source does not guarantee the same hash.
- Across engines only values pass; KV representations are not portable. A single-side reading is not extrapolated into a unified conformance.
- Tiers 1/2 require Apple Silicon macOS + Xcode + user-supplied model weights (not distributed by this repo); Tier 0 requires only python3.

---

## 3. Form a judgment (~5 minutes)

Against route doc §5, four related-work comparisons（ES-IS-research:docs/upstream/p2-20261106/DEEPSEEK_ES_IS_SEMANTIC_ROUTE_20261105.md） (hypothesis status; until the per-system six-question audit is done, do not assert that an existing system "lacks" a capability):

| System compared | What it does | What ES/IS claims is different |
|---|---|---|
| vLLM prefix caching / LMCache / CacheGen / CacheBlend | reuse computed results | does not define an authority for "settlement and validity"; ES/IS uses a settlement ledger to decide when reuse is trustworthy and when re-execution is required |
| checkpoint / durable execution | save state / resume execution | (pending per-system six-question audit; no preset conclusion) |

**Judgment checklist**: Is the question clear and specific enough? Are the boundaries honest? Can the minimal chain be reproduced? Overlap or complementarity with existing techniques? Which application scenario fails? — A negative conclusion is as valid as a successful reproduction.

---

## 4. Appendix and navigation

The other 156 documents are a research archive, not required reading. To go deeper, enter via the Start here and evidence/archival rules in [docs/README.md](README.md). Authority order: frozen contracts and authoritative implementation > B0/B1 frozen artifacts > configuration records > plans > route documents; revise lower layers without altering upper ones.

---

## 5. Pending owner sign-off / completion

1. ~~Clean-checkout runnability of minimal-chain candidates~~ **Verified (2026-11-14)**: Tier 0 `compose_probe.py --self-check` ran zero-build/zero-model to `SELFCHECK PASS` (stub, falsification arm effective); **re-verified 2026-12-21**: Tier 0 re-run identical; Tier 1 built after two API-rename adaptations and ran, reading `E1=epsilon / EDGES=2 / POS=BLIND / E2=void` (contract changed under R-42, see §2 Tier 1); Tier 2 heavy prerequisites, not a 30-minute demo. A zero-build full-chain demo does not exist; packaging it is open P2 work.
2. This English final-review draft — **external publication requires owner sign-off**.
3. ~~Link this entry from the README "Research & engineering docs" section~~ **Done (2026-11-14, owner authorized)**; proactive external sending remains separately gated.
4. Until the related-work six-question audit (P3) is complete, the §3 comparison table stays labeled hypothesis and is not upgraded to an assertion.
