# KP schema 步迁移审计（M1–M15）— 2027-01-02

**结论**：知识包（KP）的 schema 步——重建 `note_sources` 让 `source_kind` 接受 `'package'`，再加 `kp_*` 表——在**真实个人库的副本**上 **15/15 PASS**（0 FAIL / 0 UNEXECUTED）。这是 KP Phase C（Publisher / Importer / 数据库接入）的前置门槛。

**依据**

- 研究仓 `ES-IS-research` main `17f0c4a`（v0.3.2）：`docs/research/knowledge-package/KNOWLEDGE_IMPORT_CONTRACT.md` §5（schema 变更）、§7（迁移审计清单 M1–M15）；`P0_IMPLEMENTATION_PLAN.md` T30。
- 产品仓 `VeriCarry` main `e6cb29dc`。

## 版本号命名差（审计按真实 ledger 记）

设计文档把这步叫「v75 变更」，写于产品 schema 头还是 v74 的时候。产品随后已发出 `vericarry-is-source-guardrails-v75`（v74→v75 = `information_demands` 索引收缩 + `session_turn_highwater`），所以 KP 步在真实账本里是 **v76**（checksum `vericarry-is-knowledge-package-v76`）。同理，M9 判据里写的 `PRAGMA user_version` 在产品里对应 `schema_migrations` 账本（`MAX(version)` 即版本头）；脚本核对的是这个账本，并逐条比对追加的行。

## 装置

- `tools/kp_migration_audit.py`（sha256 `dd2871e0cb4be41c72a8f155a938610412469614b918b09fbd1e90c150598867`）。
  源库只用 `mode=ro` 只读连接打开，`VACUUM INTO` 出快照；此后所有重建、插入、回滚都只在 `--work` 下的副本上进行。快照与副本（含个人数据）不入库，只提交报告。
- M11 用当前 main（`e6cb29dc`）`swift build -c release` 构建的 `vericarry-server`（sha256 `1c868068420036bcdc30c0b9ae0bce750f755311b3b9c31e02a666eeb69ee27e`）。
- M9 用真实 **v73** 样本库：2026-12-30 产品生成的 generation 库（sha256 `145bc13312289d395b2ded5b5217ecaf0d0616f7cff470f6f9ce61459944c233`），`refine_nodes=742`，账本 1..73 行。

## 三次执行（同一脚本、同一 server、同一 v73 样本）

| 报告 | 源库（只读快照） | 源版本 | `note_sources` 行 | 结果 |
|---|---|---|---|---|
| **report.json**（主证据） | `~/.vericarry/generations/20261231-225001/backup-vericarry-preB.sqlite3`（sha256 `e47012bb33c42737be596e8fb3bfff378e827f7da6d5a8515d77857a3f65c6d2`） | v74 | 7251 | 15/15 PASS |
| report-v75-backup.json | `~/.vericarry/generations/20270101-032355/backup-vericarry.sqlite3`（sha256 `33cf0a398fd5c0cb…`） | v75 | 7094 | 15/15 PASS |
| report-live-v75.json | `~/.vericarry/vericarry.sqlite3` 只读快照（sha256 `c189d27d…`，as-of） | v75 | 7245 | 15/15 PASS |

主证据是 v74 备份：脚本先把产品的 `schemaV75SourceGuard` 文本原样跑一遍把副本带到 v75，再跑 KP 步到 v76，所以走的是 **v74 → v75 → v76** 整条路径。`report-live-v75.json` 的源 sha256 会随后续写入变化（运行中的库），只作 as-of 复核；`console.txt` 是主证据那次执行的完整 stdout。

## 逐项读数（主证据 report.json）

| # | 判据 | 读数 |
|---|---|---|
| M1 | 迁移前只读快照，记 sha256 与行数 | v74 源 sha256 `e47012bb…`；快照 sha256 `c3b5e58d…`；`note_sources=7251`，70 张表 |
| M2 | `note_sources` 逐条保留 | 7251 → 7251；全表排序哈希 `c42eb7b7eb7a00c5..` 前后一致；列集合一致 |
| M3 | 约束恢复 | CHECK 含 `'package'`；插 `'package'` 成功；未知 kind 拒绝；主键重复拒绝 |
| M4 | 索引恢复 + 查询计划 | 索引 `idx_note_sources_ref` + PK autoindex 前后一致；`note_id`、`(source_kind, source_ref)` 两条 `EXPLAIN QUERY PLAN` 前后逐字相同 |
| M5 | 触发器 | 真实库 `note_sources` 上 0 个触发器，迁移后 0 个（契约：无则记录为空）；提及其它触发器的集合亦 0→0 |
| M6 | 外键 + 完整性 | `foreign_key_check` 0 行；`integrity_check` = ok |
| M7 | 外键引用方 | 其它表对 `note_sources` 的引用 0→0；`foreign_key_check` 干净 |
| M8 | 可重入 / 中断可恢复 | 重跑为 no-op；「建 `note_sources_v75` 后中断」「跑完整步后中断」两种回滚态都回到 v75、无 `note_sources_v75%`/`kp_%` 残留、行哈希不变，且再跑一次能续上完成 |
| M9 | 旧库升级路径 | 真实 v73 样本（sha256 `145bc133…`，账本 1..73）：追加 `[74, 75, 76]`，头 v76；`integrity=ok`；`fk 0→0`；`note_sources` CHECK 含 `'package'`；`kp_*` 表 20；`refine_nodes 742→742`（v74 对非空 legacy `refine_*` 不改动，符合产品规则） |
| M10 | ES 结算视图不变 | `settlements` 34→34；`settlement_validity_events` 34→34；`settlement_current_validity` 哈希一致 |
| M11 | 消费协议 v20 同请求同结果 | 迁移前(v75) vs 迁移后(v76) 副本：search / is/object / es/consume / chats/rounds / es/settle 全部 200/200 且响应一致 |
| M12 | IS 写入路径不变 | `note_revisions` 1185 / `project_notes` 1191 / `note_edges` 1416 行哈希一致；`note_current` 哈希一致；事务内写入烟测（`project_notes`+`note_revisions`+`note_sources('package')`+`note_edges`→`note_current` 可见）通过并回滚 |
| M13 | 只改该改的 | 变动对象 22 个 = `note_sources` + 21 个 `kp_*`（20 表 + 视图 `kp_package_status`）；意外变动 0 |
| M14 | 回滚预案 | 从快照还原后 `integrity=ok`、`fk=0`、`note_sources=7251`、头 v74 |
| M15 | 引用指向检查 | `sqlite_master` 里引用 `note_sources` 的对象（索引 `idx_note_sources_ref`、视图 `note_inbox`）仍在且 sql 逐字一致；`note_inbox` 全表哈希一致；抽 5 个 `note_id` 联表计数一致 |

## 边界（本审计没有证明的部分）

- **只覆盖 schema 步本身**：KP 运行时（I1–I10、Publisher / Importer）尚未实现，不在本审计内。这里证明的是「表结构变更对现有库是安全、可回滚、可重入的」。
- **M11 的掩码**：`demand_id` / `result_sha256` / `retrieval_settlement_id` 是每次检索都会变的身份字段（带新鲜时间戳的检索输入的 sha256），以及 UUID 与时间戳，比较前被掩码；同一 v75 副本跑两次本来就会在这几项上不同。其余响应字段逐字比较。
- **M11 的二进制比库旧**：迁移后的副本是 v76，而当前构建的二进制只声明到 v75；服务按「旧二进制遇到更新的文件」路径继续服务（stderr 会打 `migration head 76 is ahead of declared 75; serving the older shape`）。这同时说明 KP 步是加法式的，不会让现有版本拒绝该库；等 Phase C 实现 v76 步后，真实二进制才会自己声明 76。
- **M5 / M7 在真实库里是空集**：`note_sources` 上没有任何触发器、也没有其它表引用它，所以这两项只证明了「前后一致为空」，没有真实触发/引用的正向证据。
- **没有碰真实个人库**：源库以 `mode=ro` 打开，只 `VACUUM INTO` 出快照；快照与 `--work` 副本留在本机 `work/`（未入库）。

## 复现

```bash
cd VeriCarry
python3 tools/kp_migration_audit.py \
  --source ~/.vericarry/generations/20261231-225001/backup-vericarry-preB.sqlite3 \
  --work "$PWD/work/kp-migration-audit" \
  --report /tmp/kp-report.json \
  --server "$PWD/.build/release/vericarry-server" \
  --older-sample /path/to/real-v73-store.sqlite3
```

M9 样本不在仓内：给任意真实 v73 库即可（脚本要求头恰为 73）；没有时省略 `--older-sample`，M9 记 `UNEXECUTED`（不会记成 PASS）。
