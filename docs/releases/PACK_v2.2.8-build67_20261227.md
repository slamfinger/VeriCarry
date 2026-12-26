# VeriCarry v2.2.8 (build 67) 打包记录

**性质**：本轮打包与本机实机验证的读数，不是推断。每条写明已证/未证。

**状态**：`main` 上的本机候选构建记录。**打包时点** `main` 已在 `e46dce55`
（一次性建库 v69 重构 `890861d7` + bump 67；已推送，push run
[`51981063931`](https://github.com/slamfinger/VeriCarry/actions/runs/51981063931)）。
当前发布状态一律以 git 历史、远端与 `RELEASE.md` 为准。

## 产物

| 项 | 值 |
| --- | --- |
| DMG | `VeriCarry-v2.2.8-67-214dd0f8.dmg` |
| 大小 | 23,692,927 bytes |
| DMG SHA-256 | `53db7e112214e5deeee62f0755886b7df589e74bbf1ec4f81d3f351b6f7183a8` |
| 版本 | CFBundleShortVersionString 2.2.8 / CFBundleVersion 67 |
| DMG 内可执行文件 SHA-256 | `214dd0f84c5ded0140315375635b80e0269ebe5d2a3795b33b68e72ecb5855d2`（擦除路径并 adhoc 重签后计算，与文件名一致） |
| 签名 | adhoc（flags=0x2，TeamIdentifier 未设置），未公证 |
| 包内文件 | 24 个，不含 sqlite / jsonl / log |

## 源码身份

- 分支 `main`，基点 `6d8866c1`（build 66 的发布收口）。相对 build 66 的行为改动只有一件：

  | commit | 内容 |
  | --- | --- |
  | `890861d7` | 一次性建库 v69：删除 1–69 迁移阶梯三文件（约 1,925 行），新增 `ESISDatabaseCurrentSchema.swift`（843 行，阶梯终态逐字捕获 + 单事务建库 + `foreign_key_check` 收口）；`runMigrations` 改为 v0→一次性建库、0<v<69→`migrationMismatch` 拒收、v69→幂等维护、v>69→先判 ahead 只读兼容再跳过 freelist/VACUUM；黄金指纹/拒收/失败回滚原子性测试钉入 `SchemaBaselineEquivalenceTests`；随阶梯退役删除逐版本升级测试；发布清单与 code map 重算 |
  | `e46dce55` | `chore(release): bump build to 67`（`CURRENT_PROJECT_VERSION` 66 → 67，`MARKETING_VERSION` 仍 2.2.8） |

- **这一版修的是什么**：owner 裁定（2026-12-27）只有本机一个数据库（已在 schema 69）、
  无外部 pre-69 库需要升级，历史 1–69 gate 阶梯整体退役。新库一次性建成；旧于 69 的库
  被明确拒绝（政策性 `migrationMismatch`，不是 SQL 故障、不会静默重建）；旧二进制遇到
  新库不再先 VACUUM 再警告——ahead 判断移到维护之前，回滚路径真正只读。
- **等价性证据（删阶梯之前做的三方对比）**：用 git worktree 实跑 HEAD `6d8866c1` 的旧阶梯
  建库，与新代码一次性建库各出规范化 `sqlite_master` dump：**逐字节一致**（54 产品表 +
  4 FTS5 影子表 / 53 索引 / 39 触发器 / 3 视图 / 69 行迁移账；全量 SHA256
  `a3f2281313f539179e55a2d89d0b893a893c139f6371ad856182405f8405bad4`）。产品对象指纹
  （排除引擎生成的 4 个 FTS5 影子表，跨 SQLite 版本稳定）
  `5c1382e23c935242d60352a49d9c273bc5fa461637d86617c38d6455835b1ef2` 已钉入测试。
  本机真库 dump 与阶梯终态的差异全部可解释：`simigo-*` 旧账名前缀（`schemaVersion()`
  只读 MAX(version)）；`slot_board/slot_exclusive/brief_drafts/rulings` 为 SimiGo 遗留
  产品表，VeriCarry 代码零引用；`space_turns/space_room_aliases/space_assignment_retry/
  is_render_snapshots/turn_digest_sources/spaces.axis` 为运行时 `CREATE IF NOT EXISTS`/
  `ALTER` 懒建，`chat_turn_ledger.source_time` 为回填工具可选列——均不属于阶梯终态，
  新库按需懒建，无捕获遗漏。
- **咨询**：gpt-6-luna（codex exec，rounds turn 158，request_id
  `oneshot-v69-consult-20261227`）。采纳：ahead 先判、影子表排除、`migrationMismatch`、
  `foreign_key_check`、失败回滚原子性测试；驳回：「有路径 `try?` 吞掉迁移错误」
  （全部 5 个调用点均 `try` 直传：Bootstrap.swift:105、MultiFormatCollection.swift:291、
  TurnDigestScheduler.swift:1305、Settings+InformationSpace.swift:234、
  ExternalTurnSink.swift:88）；存疑未做：AUTOINCREMENT ID 不复用行为测试、pre-69 拒收的
  HTTP 稳定错误码（owner 已裁定无此类库，拒收路径有测试兜底）。

## 已验证（本机）

- **测试（改动树上）**：根包全量 `swift test` **947 条 0 失败**（10 个 xctest bundle：
  Tray 51、SocketTransport 4、RuntimeContract 778、ProcessSupport 14、PlatformSockets 3、
  ModelIdentity 4、InferenceHost 7、Headless 6、HTTPServer 72（1 skip）、ExternalBrain 8）。
  隔离契约 796 → 778：逐版本升级测试随阶梯退役，新增 SchemaBaselineEquivalenceTests 4 条
  （黄金指纹、幂等、pre-69 拒收、失败回滚原子性）。
- **发布门**：`release_manifest.py check` PASS（791 inputs / 7 exclusions / 798 candidates，
  derive 重算）；`ruling_landings.py` PASS（25 entries / 16 distinct rulings）。
- **打包核对**：`hdiutil verify` → VALID；`codesign -dv` 读回 `flags=0x2(adhoc)`、
  `Signature=adhoc`、`TeamIdentifier=not set`；卷内 `Info.plist` 为 `2.2.8` / `67`；
  `redact_binary_paths.py` 对家目录前缀与用户名各 3,208 处等长擦除
  （`size 75,001,472 -> 75,001,472`），`leftover forbidden literals: none`，随后 adhoc 重签；
  包内 `VeriCarry.app` 共 24 个文件，sqlite / jsonl / log 0 个；卷内可执行 SHA-256
  `214dd0f8…5855d2` 与文件名 8 位一致。
- **装机**：`tools/install_dmg.sh VeriCarry-v2.2.8-67-214dd0f8.dmg` 把 build 67 换入
  `/Applications/VeriCarry.app`（卷内 `v2.2.8 (67) 214dd0f8`），旧包 build 66 留在
  `/Applications/VeriCarry.app.bak-20261227-011705`；新进程 PID 75703；落位后二进制
  SHA-256 前 8 位 `214dd0f8`，与卷内一致。
- **安装版真实请求**（对 `127.0.0.1:8000`，01:17–01:1x）：
  - `GET /v1/models` → 200。
  - `GET /v1/vericarry/env` → 200（`database.schema_version` 69、`database.path` 指向
    本机 `~/.vericarry/vericarry.sqlite3`）。
  - `GET /v1/vericarry/is/status` → 200，`schema_version=69`、`preflight.ok=true`、
    `corrupt_objects=0`、`dangling_references=0`、`object_count=84730`、
    `index_entries=108631`、`unaddressed_chat_messages=0`（装机后实例自身仍在写入，
    计数随时间增长）。
  - **本轮改动的实机关键读数**：已在 69 的真库被一次性建库二进制**幂等打开**——
    不触发建库、不触发拒收、schema 仍 69、preflight 全绿。真库未动。
- **CI**：push run `51981063931`（head `e46dce55`）写就时在跑；发布收口 run 的读数补记于下。

## 未证 / 边界

- **一次性建库路径没有在装机件上对全新空库实跑**：新库建库等价性由 947 条测试与三方
  dump 对比证明（含装机件同源代码）；装机件实机只验了「已在 69 的真库幂等打开」。
- **pre-69 拒收没有实机流量读数**：owner 裁定无此类库；拒收行为由单测覆盖
  （`testPreBaselineStoreIsRefusedNotUpgraded`），未在装机件上构造旧库实发请求。
- 黄金指纹的产品对象部分跨 SQLite 版本稳定（影子表已排除），但 CI 各平台车道的实跑
  读数要等本 run 收口才算数。
- 未做全新机器零配置首启与第三方环境；ad-hoc 签名、未公证。
