# VeriCarry v2.2.8 (build 63) 打包记录

**性质**：本轮打包与本机实机验证的读数，不是推断。每条写明已证/未证。

**状态**：`main` 上的本机候选构建记录。**打包时点** `main` 已在 `81373a4a`（第十三轮复审的
3 个提交，已推送；push run [`51929884105`](https://github.com/slamfinger/VeriCarry/actions/runs/51929884105)
由那次推送触发，写就时仍在跑），本记录与 bump 提交 `672baaae` 尚未推送。**未打 tag、未发
Release**；`RELEASE.md` 仍记录已发布的 build 62。当前状态一律以 git 历史与远端为准。

## 产物

| 项 | 值 |
| --- | --- |
| DMG | `VeriCarry-v2.2.8-63-d8fe08b9.dmg` |
| 大小 | 23,711,677 bytes |
| DMG SHA-256 | `02911cf7d77661912cb39e91036903f306d9f2234f8cbaf5b99e7f1ee5b4360f` |
| 版本 | CFBundleShortVersionString 2.2.8 / CFBundleVersion 63 |
| DMG 内可执行文件 SHA-256 | `d8fe08b91edc12855a7dc0566668a4a6336e4fd34dea494e70fd7cc9ecf4a93e`（擦除路径并 adhoc 重签后计算，与文件名一致） |
| 签名 | adhoc（flags=0x2，TeamIdentifier 未设置），未公证 |
| 包内文件 | 24 个，不含 sqlite / jsonl / log |

## 源码身份

- 分支 `main`，基点 `81373a4a`。相对 build 62（`350b7a14`，发布件）的改动只有第十三轮复审的
  3 个提交：

  | commit | 内容 |
  | --- | --- |
  | `3beb3d0d` | `reindexExternalFile` 把「读旧 digest → `indexExternalFile` → `previous != contentDigest`」包进一个 `transactionResult`（`BEGIN IMMEDIATE`）：旧码两次 autocommit 之间可插入别的连接提交，返回的 changed 与真正被替换掉的那一行不是同一状态 |
  | `106b39dc` | `transitiveDependents` 加 `ESISDatabase.maximumDependencyClosure = 4096`（`transitiveDependents(seeds:limit:)`），超限 `throw`、调用方的 `transactionResult` 整笔回滚 —— 拒绝不截断 |
  | `81373a4a` | `SettlementDependencyChainTests` 2 → 3 条：`testClosureAboveTheBoundIsRefusedWithoutPartialInvalidation`（5 结点链：`limit: 5` 受理 / `limit: 4` 拒绝 / 同事务拒绝后 5 行 validity 仍 `valid`） |

  两条修复都是行为约束（读改写原子、闭包有界），不改变任何 wire 形态；构建 62 发布件包含的
  全部改动（结算依赖前缀按字符比对、闭包与去重读出口径 `ORDER BY`、声明依赖条数封顶 256；
  以及 61 的 HTTP 头上限 / `reason_code` null / 响应头排序、58–59 的 IR 归一化与预算调参）仍在包内。
- 打包提交 `672baaae`（`chore(release): bump build to 63`）：`CURRENT_PROJECT_VERSION` 62 → 63
  （`MARKETING_VERSION` 仍 2.2.8）。
- **本轮复审**：第十三轮由 gpt-6-luna（`model_reasoning_effort=high`，`codex exec`，tokens used
  43,760）执行，审的是前十二轮都没给过的「ES/IS 依赖图存取与来源失效传播」：
  `ESISDatabaseDependencies.swift`（1143 行）与 `ESISRootDependencyTests`（825）、
  `SettlementDependencyChainTests`（131）、`ESISSourceInvalidationArmsTests`（180）、
  `ESISSourceInvalidationRouteArmsTests`（235）、`SettlementReplayInvalidationTests`（190）。
  5 条意见里采纳 2 条（reindex 事务、闭包上限 4096）、新增 1 条用例，驳回 3 条：
  「检索结算静默失效」在活路径走 bridged settlement 的 `settlement_validity_events` 账本
  （本机库 9,367/9,369 行有 `bridged_settlement_id`，`legacy-v1` 243 行已全部 `invalidated`、
  无生产调用方）、事件字段逐项上限与历史分页与第十二轮同口径驳回；逐条核对见
  `work/review13_reply.md`。

## 这一版是什么（相对 build 62 发布件）

- **索引变更判定与写入同一事务**：`reindexExternalFile` 的返回值是「这次替换掉的那一行变没变」，
  入口文档把「只在实际变更时失效」压在这个返回值上；旧码把读旧 digest 放在写事务外，两个连接
  交错时，一边可能把别人刚写的 digest 覆盖回去却报 `unchanged`。现在读、写、比较都在
  `BEGIN IMMEDIATE` 内。全仓只有测试调用它（都在最外层），没有被包进别人的事务。
- **依赖闭包有上界**：`invalidateSourceFile` / `invalidateSettlement` 会对闭包每个成员写一条有效性
  事件 + 一条 bridged retrieval 更新，闭包就是这笔事务的工作量单位。现在超过 4096 个结算整体
  拒绝（`dependency closure exceeds 4096 settlements`），**不截断** —— 截断会把剩下的当成 valid。
  4096 的依据是本机真实库只读读数（2026-12-26）：`dependency_edges` 28,987 行、
  `settlements` 13,545 行，全图反向闭包最大 **1376**（>1024 的 64 个，>2048 的 0 个），留 ~3 倍余量。
- 已知边界（本轮不改）：`provenanceMismatchSet()` 的读侧闭包无上限（本机库现场 **2831** 个结算，
  4096 会贴太近，而拒绝会打断 `resolve`）。

## 已验证（本机）

- **打包核对**：`hdiutil verify` → VALID；`codesign -dv` 读回 `flags=0x2(adhoc)`、
  `Signature=adhoc`、`TeamIdentifier=not set`；卷内 `Info.plist` 为 `2.2.8` / `63`；
  `redact_binary_paths.py` 对家目录前缀与用户名各 3,210 处等长擦除
  （`size 75,049,408 -> 75,049,408`），`leftover forbidden literals: none`，随后 adhoc 重签；
  包内 `VeriCarry.app` 共 24 个文件，sqlite / jsonl / log 0 个；卷内可执行 SHA-256
  `d8fe08b9…9ecf4a93e` 与文件名 8 位一致。
- **装机**：`tools/install_dmg.sh VeriCarry-v2.2.8-63-d8fe08b9.dmg` 把 build 63 换入
  `/Applications/VeriCarry.app`（卷内 `v2.2.8 (63) d8fe08b9`，与文件名 hash 核对一致），
  旧包 build 62 留在 `/Applications/VeriCarry.app.bak-20261226-174654`；新进程 PID 10787
  （17:46:54 起）；落位后二进制 SHA-256 为 `d8fe08b9…9ecf4a93e`，与卷内一致；
  `[DIGEST_BUDGET] head=900 tail=240 total=1200 line=160 builtin=900/240/1200/160 clamped=0`
  （`17:46:55.748`）、`[READY] http://127.0.0.1:8000/v1 host=informationSpace`（`17:46:55.801`）。
- **安装版真实请求**（对 `127.0.0.1:8000`，17:47 前后）：
  - `GET /v1/models` → 200，26 个模型。
  - `GET /v1/vericarry/env` → 200（`database.schema_version` 69、
    `database.path` 指向本机 `~/.vericarry/vericarry.sqlite3`）。
  - `GET /v1/vericarry/is/status` → 200，`schema_match=true`、`declared_schema_version=69`、
    `corrupt_objects=0`、`dangling_references=0`、`object_count=84342`、`index_entries=108015`、
    `turn_digests=11237`、`settlement_summaries=2938`、`unaddressed_chat_messages=0`、
    `preflight.ok=true`（装机后实例自身仍在写入，这些计数随时间增长）。
  - `POST /v1/vericarry/search`（`digest 折叠`，limit 2）→ 200，`status=settled`，2 条（kind=note）。
  - `GET /v1/vericarry/is/settlement?id=10689ED2-E796-49C6-B05D-A924920E216F` → 200，
    `validity=valid`、`dependencies` 读回 1 条
    （`settlement:10689ED2-… -> settlement:is-retrieval:76fd0c70…`）、`risk_notices` 0 条。
- **构建与测试**（本轮基点 `81373a4a` 上已跑过，见 `work/review13_reply.md`）：
  - 隔离契约包（照 `ci.yml` 的 runtime-contract 配方：只拷 `VeriCarryRuntimeContract` +
    `CSQLite` + 测试，去掉 MLX / Experimental 依赖 —— 直接 `swift test --package-path
    Packages/VeriCarryRuntime` 会去编 mlx-swift 的 Metal 文件而本机缺 Metal 工具链）：
    全套 `swift test` → **785 条，0 失败**（原 784 + 新 1）；`SettlementDependencyChainTests` 3/3。
  - 回退 `ESISDatabaseDependencies.swift` 到 `bf824aaf`：新用例编译不过（旧码没有 `limit` 形参，
    即没有任何拒绝入口）；把上限检查那 3 行摘掉、保留形参重跑 → 新用例 **7 处失败**
    （4 处 validity 断言 + throws 断言）。
  - 根 Package portable 面：`swift build --package-path . --target VeriCarryHTTPServer`
    → `Build complete!`。
  - CI：push run [`51929884105`](https://github.com/slamfinger/VeriCarry/actions/runs/51929884105)
    （head `81373a4a`）由第十三轮修复的推送触发；本记录写就时（17:49）它还在跑（3 个 job 已
    success，其余排队/在跑），随后被本轮 bump + docs 的推送取代而 `cancelled` —— 最终读数见
    后续 `docs(ci)` 提交（历史规律：macOS job 等 `xcode-27` hosted runner 未获配时排队 15 分钟后
    被 `cancelled`，`gh run rerun --failed` 重跑至获配转绿，无代码改动）。

## 未证 / 边界

- **未打 tag、未发 Release**：无跨平台便携资产；`RELEASE.md` 仍停在 build 62。
- 两条修复都没有实机对照点：`reindexExternalFile` 要两连接确定性交错才能复现（全仓只有测试
  调用），闭包上限要 4097 个结算的链（本机库最大 1376）；证据是本机隔离包单测与 CI 车道。
- `provenanceMismatchSet()` 的读侧闭包仍无上限（现场 2831 个结算），见上。
- 未做全新机器零配置首启与第三方环境；ad-hoc 签名、未公证。
