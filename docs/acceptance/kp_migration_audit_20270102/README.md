# KP schema 步迁移审计（M1–M15）— 2027-01-02

**结论**：知识包（KP）的 schema 步——重建 `note_sources` 让 `source_kind` 接受 `'package'`，再加 `kp_*` 表——在**真实个人库的副本**上按 `KNOWLEDGE_IMPORT_CONTRACT` §7 的 M1–M15 逐项执行，脚本记 **15 PASS / 0 FAIL / 0 UNEXECUTED**。三项（M5 触发器、M7 外键引用方、M15 引用方联表）在真实库上是空集或只有视图，见「逐项读数」与「边界」。这是 KP Phase C（Publisher / Importer / 数据库接入）的前置门槛。

**依据**

- 研究仓 `ES-IS-research` main `17f0c4a`（v0.3.2）：`docs/research/knowledge-package/KNOWLEDGE_IMPORT_CONTRACT.md` §5（schema 变更）、§7（迁移审计清单 M1–M15）；`P0_IMPLEMENTATION_PLAN.md` T30。
- 产品仓 `VeriCarry` main `e6cb29dc`。

## 版本号命名差（审计按真实 ledger 记）

设计文档把这步叫「v75 变更」，写于产品 schema 头还是 v74 的时候。产品随后已发出 `vericarry-is-source-guardrails-v75`（v74→v75 = `information_demands` 索引收缩 + `session_turn_highwater`），所以 KP 步在真实账本里是 **v76**（checksum `vericarry-is-knowledge-package-v76`）。同理，M9 判据里写的 `PRAGMA user_version` 在产品里对应 `schema_migrations` 账本（`MAX(version)` 即版本头）；脚本核对的是这个账本，并逐条比对追加的行。

## 装置

- `tools/kp_migration_audit.py`。源库只用 `mode=ro` 只读连接打开，`VACUUM INTO` 出快照；此后所有重建、插入、回滚都只在 `--work` 下的副本上进行。快照与副本（含个人数据）不入库，只提交报告。
- M11 用当前 main（`e6cb29dc`）`swift build -c release` 构建的 `vericarry-server`（sha256 记在每份报告的 `server_sha256`）。
- M9 用真实 **v73** 样本库：2026-12-30 产品生成的 generation 库（sha256 `145bc133…`，账本 1..73 行，`refine_nodes=742`）。

## 三次执行（同一脚本、同一 server、同一 v73 样本）

| 报告 | 源库（只读快照） | 源版本 | `note_sources` 行 | 结果 |
|---|---|---|---|---|
| **report.json**（主证据） | `~/.vericarry/generations/20261231-225001/backup-vericarry-preB.sqlite3`（sha256 `e47012bb33c42737…`） | v74 | 7251 | 15 PASS / 0 FAIL / 0 UNEXECUTED |
| report-v75-backup.json | `~/.vericarry/generations/20270101-032355/backup-vericarry.sqlite3`（sha256 `33cf0a398fd5c0cb…`） | v75 | 7094 | 15 / 0 / 0 |
| report-live-v75.json | `~/.vericarry/vericarry.sqlite3` 只读快照（sha256 `c54dc1b8b596db2e…`，as-of） | v75 | 7245 | 15 / 0 / 0 |

主证据是 v74 备份：脚本先把产品的 `schemaV75SourceGuard` 文本原样跑一遍把副本带到 v75，再跑 KP 步到 v76，所以走的是 **v74 → v75 → v76** 整条路径。`report-live-v75.json` 的源 sha256 会随后续写入变化（运行中的库），只作 as-of 复核。`console.txt` 是主证据那次执行的完整 stdout。

## 逐项读数（主证据 report.json）

| # | 判据 | 读数 |
|---|---|---|
| M1 | 迁移前只读快照，记 sha256 与行数 | v74 源 sha256 `e47012bb…`；快照 sha256 `c3b5e58d…`；`note_sources=7251`，70 张表 |
| M2 | `note_sources` 逐条保留 | 7251 → 7251；全表排序哈希 `c42eb7b7eb7a00c5..` 前后一致；列集合一致 |
| M3 | 约束恢复 | CHECK 含 `'package'`；插 `'package'` 成功；未知 kind 拒绝；主键重复拒绝 |
| M4 | 索引恢复 + 查询计划 | 索引 `idx_note_sources_ref` + PK autoindex 前后一致；`note_id`、`(source_kind, source_ref)` 两条 `EXPLAIN QUERY PLAN` 前后逐字相同（只证明规范要求的这两条查询） |
| M5 | 触发器 | 真实库 `note_sources` 上 0 个触发器，迁移后 0 个（契约：无则记录为空）；其它提及 `note_sources` 的触发器亦 0→0。**没有正向触发测试可做** |
| M6 | 外键 + 完整性 | `foreign_key_check` 0 行；`integrity_check` = ok |
| M7 | 外键引用方 | 其它表对 `note_sources` 的引用 0→0（真实库没有引用方表）；`foreign_key_check` 干净 |
| M8 | 可重入 / 回滚 / 进程中止可恢复 | 重跑为 no-op。显式回滚：跑完重建段 / 跑完整步后 ROLLBACK 均回到 v75、无 `note_sources_v75%`/`kp_%` 残留、行哈希不变，再跑能完成。**进程中止**：子进程开事务、执行语句后 `os._exit(9)`（未提交），重开库事务被回滚（头仍 v75、无残留、哈希不变），再跑能完成。两种模式各做一次 |
| M9 | 旧库升级路径 | 真实 v73 样本（sha256 `145bc133…`，账本 1..73）：追加 `[74, 75, 76]`，头 v76；`integrity=ok`；`fk 0→0`；`note_sources` CHECK 含 `'package'`；`kp_*` 表 20；`refine_*` 5 表 + 9 对象（含视图）行摘要与 sql 前后一致（`refine_nodes 742→742`，v74 对非空 legacy `refine_*` 不改动） |
| M10 | ES 结算视图不变 | `settlements` 34→34（哈希 `7a17eb47…` 一致）；`settlement_validity_events` 34→34（`40484c0a…`）；`settlement_current_validity` `d1e85b98…` 一致 |
| M11 | 消费协议 v20 | 迁移前(v75) vs 迁移后(v76) 副本：search / is/object / es/consume / chats/rounds / es/settle 全部 200/200 且归一化响应一致；同一 v75 副本跑两次的对照见「边界」 |
| M12 | IS 写入路径（选定烟测） | `note_revisions` 1185 / `project_notes` 1191 / `note_edges` 1416 行哈希一致；`note_current` `499c49c6…` 一致；事务内一条写入烟测（`project_notes`+`note_revisions`+`note_sources('package')`+`note_edges`→`note_current` 可见）通过并回滚 |
| M13 | 只改该改的 | 变动对象 22 个 = `note_sources` + 21 个 `kp_*`（20 表 + 视图 `kp_package_status`）；意外变动 0（`sql IS NULL` 的 autoindex 不在此比较内，见 M4） |
| M14 | 回滚预案（快照副本） | 从快照复制到还原路径：`integrity=ok`、`fk=0`、`note_sources=7251`、**70 张表逐表行数全等**、`note_sources` 摘要一致、头 v74。这是快照文件副本的可读性验证，**不是产品的一键还原流程**（KP 尚无该流程） |
| M15 | 引用指向检查 | `sqlite_master` 里引用 `note_sources` 的对象（索引 `idx_note_sources_ref`、视图 `note_inbox`）仍在且 sql 逐字一致；`note_inbox` 全表哈希一致；**引用方表 0 张**（规范里「与引用方联表计数」没有表可联），改为对唯一引用方对象 `note_inbox` 做联表计数：按 sha256 伪随机抽 10 个 `note_id`，前后行数 0→0 相等；这 10 个 `note_id` 在 `note_sources` 的计数亦相等 |

## 边界（本审计没有证明的部分）

- **只覆盖 schema 步本身**：KP 运行时（I1–I10、Publisher / Importer）尚未实现，不在本审计内。
- **M5 / M7 / M15 在真实库里是空集**：`note_sources` 上没有任何触发器、也没有其它表引用它。这两项只证明了「前后一致为空」，没有非空触发/引用的正向证据；M15 的联表计数只对唯一引用它的视图 `note_inbox` 成立。
- **M8 的「中止」是进程中止，不是断电**：子进程在事务未提交时 `os._exit(9)`，依赖 SQLite 回滚日志恢复；没有模拟 OS 崩溃或存储损坏。
- **M9 的升级是脚本镜像的 SQL**：v74 / v75 的 SQL 文本逐字取自产品 Swift 源码，但由审计脚本执行，**没有走产品真正的迁移入口**（产品当前的迁移器对非空旧库会走 `applyKnowledgeStructureSchemaV74` 等 Swift 函数；这里只证明 SQL 路径与 ledger 追加）。只有一份 v73 样本，不能代表所有 v73 数据形态；也没有更旧（≤v72）样本。
- **M11 的掩码与措辞**：同一 v75 副本跑两次，原始响应的差异键是 `search: demand_id, result_sha256, retrieval_settlement_id` 与 `es/settle: demand_id, settlement_id`（UUID 形式，被 UUID 掩码吃掉）；归一化后两次一致，迁移前后也一致。因此证据是「同一固定请求：HTTP 状态相同；对上述易变标识及 UUID/时间戳归一化后，其余 JSON 响应字段一致」，**不是**字面上的逐字节相同；`result_sha256` 被整字段掩掉，没有独立验证它。
- **M11 的二进制比库旧**：迁移后的副本是 v76，而当前构建的二进制只声明到 v75；服务按「旧二进制遇到更新的文件」路径继续服务（stderr 会打 `migration head 76 is ahead of declared 75; serving the older shape`）。这同时说明 KP 步是加法式的，不会让现有版本拒绝该库；等 Phase C 实现 v76 步后，真实二进制才会自己声明 76。
- **没有碰真实个人库**：源库以 `mode=ro` 打开，只 `VACUUM INTO` 出快照；快照与 `--work` 副本留在本机 `work/`（未入库）。

## 修订记录

- 2027-01-02 初版；同日经外部复核（gpt-6-luna）后：M15 改为按 sha256 伪随机抽 10 个 `note_id` 并补 `note_inbox` 联表计数、记录引用方表为空集；M8 增加真实进程中止（`os._exit`）后的回滚与续跑；M9 补齐 `refine_*` 全表摘要与对象对比；M10/M14 补哈希与逐表行数；M11 增加同库双跑对照并收窄措辞；README 收窄 M8/M11/M12/M14 的表述。三次执行全部重跑。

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
