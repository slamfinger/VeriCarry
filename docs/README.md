# Documentation map

This directory contains current contracts, evidence records, and historical research. A document's presence here does not make it current implementation guidance or an authorization to change code.

## Start here

- [Agent access contract](AGENT-ACCESS.md) — current OpenAI-compatible entry and `/v1/vericarry/*` IS contract; the MCP door is closed (historical MCP sections kept for reference) and current evidence limits are marked.
- [Code map](code-map/README.md) — module scale, dependency map, entrypoints, and per-file dictionary for the current source snapshot (`main @ 6d0961ed`).
- [Acceptance evidence](ACCEPTANCE_EVIDENCE.md) — dated index of local multi-agent client, local model, cross-platform release, and Digest evidence levels and their limits.
- [Acceptance bridge](acceptance/README.md) — 精简、可外部审查的产品证据桥（跨进程语义连续性、KV 增量复用、Digest 证据边界、外部复现指南）；每条读数绑定当时运行的产品版本与二进制，与 [ACCEPTANCE_EVIDENCE.md](ACCEPTANCE_EVIDENCE.md) 的日期索引互补。
- [IS external-turn contract](architecture/IS_EXTERNAL_TURN_CONTRACT_20261030.md) — retained data contract and historical client evidence; not a current cloud-provider path.
- [Historical runtime design](architecture/EXECUTION_RUNTIME_DESIGN_V16.md) — archived reference, not a current implementation plan.
- [Decisions](decisions/README.md) — accepted decisions, proposals, and superseded direction records, separated by status.
- [Open problems](knowledge/open-problems/README.md) — current product issues that still require evidence or closure.
- [Knowledge](knowledge/README.md) — principles, invariants, and open problems that guide the product.
- Historical audits（ES-IS-research:docs/research/records/audits/README.md）— dated review records of the product code, moved 2026-12-06; the research index keeps their original three-section structure.
- Experiments and research evidence（ES-IS-research:docs/research/experiments/README.md） — moved to `ES-IS-research` on 2026-12-06; this repository keeps no research copy.
- [Lessons](lessons/README.md) — incidents, regressions, and engineering lessons.
- [Evolution history](evolution/README.md) — architecture transitions.
- [Transcript collection integration](history/COLLECTION_INTEGRATION_20261105.md) — dated snapshot. The V5 architecture whitepaper moved to `ES-IS-research:docs/research/archive/2026-09/CORE_ARCHITECTURE_BASELINE_V5_20260912.md`.
- [Release history](releases/README.md) — historical release notes and freeze records. Current distribution status is in the repository-root [README](../README.md) and [RELEASE.md](../RELEASE.md).

## Evidence and archive rules

- `lessons/` preserves dated engineering post-mortems; research material, benchmarks, experiment evidence and dated audit records live in `ES-IS-research`. Read each record's scope and limitations; do not infer current product behavior from an old audit.
- The loose files directly under `docs/` are a mixed set: `AGENT-ACCESS.md` is current integration guidance; `README.md` is this navigation map; `ARCHIVE_AUDIT_PUBLIC_CURATION_20260927.md`, `AUDIT_BASELINE_20260928.md`, `RELEASE_v2.0.0-beta.md`, `V2.1_REFERENCE_APP_ARCHITECTURE.md`, and `HANDOVER-turn-digest-backfill.md` are historical audit, beta, reference, or handover snapshots. Do not treat the historical files as current product instructions.
- Historical records are not rewritten to match current code. Correct current-state navigation and known issues in the relevant indexes instead.
- When a claim depends on current behavior, verify it against the current source, tests, and the matching real-machine evidence. Package tests, app tests, installed builds, and real-model carrier tests are distinct evidence levels.
