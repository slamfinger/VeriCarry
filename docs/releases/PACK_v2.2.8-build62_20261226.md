# VeriCarry v2.2.8 (build 62) 打包记录

**性质**：本轮打包与本机实机验证的读数，不是推断。每条写明已证/未证。

**状态**：本轮**发布件**。基点 `main` @ `a1ece29b`（第十二轮复审的 4 个提交），
打包提交 `8f5c6ca9`（`chore(release): bump build to 62`）。tag `v2.2.8-62`，
`RELEASE.md` / `docs/releases/RELEASE_NOTES_v2.2.8.md` 同步更新。

## 产物

| 项 | 值 |
| --- | --- |
| DMG | `VeriCarry-v2.2.8-62-94e25cb5.dmg` |
| 大小 | 23,709,794 bytes |
| DMG SHA-256 | `47164f59a2dfc7628ffbd2da67d93a6bf4d4b1f8780fd1e813ad4bdbd7efec52` |
| 版本 | CFBundleShortVersionString 2.2.8 / CFBundleVersion 62 |
| DMG 内可执行文件 SHA-256 | `94e25cb54810faf532d3a7aca751347576468b4f82d315434e3467cab1eae1ea`（擦除路径并 adhoc 重签后计算，与文件名一致） |
| 签名 | adhoc（flags=0x2，TeamIdentifier 未设置），未公证 |
| 包内文件 | 24 个，不含 sqlite / jsonl / log |

## 源码身份

- 分支 `main`，基点 `a1ece29b`。相对 build 61（`bfe2fd4c`）的改动只有第十二轮复审的 4 个提交：

  | commit | 内容 |
  | --- | --- |
  | `6c0df6b4` | `settlementDependencies(settlementID:)` 的前缀查询把 `prefix.utf8.count` 绑给 SQLite `substr`（按字符计），多字节结算 id（如 `结算-1`）多取字符而读回空列表；改为 `substr(dependency_id, 1, length(?1)) = ?1` |
  | `aa32ee99` | `upstreamDependencyClosure` 的递归 CTE 末句、`transitiveDependents` 的闭包查询、`settlementDependencies` 的 boundStmt 去重查询都补 `ORDER BY`，数组顺序不再交给查询计划 |
  | `ae624720` | `recordNativeSettleWithIDAndAdv` 对 `declaredDependencies` 与 `settlementDependencies` 条数封顶 `ESISDatabase.maximumSettlementDependencies = 256`，超限整体拒绝、不截断 |
  | `a1ece29b` | `SettlementConsumptionTests` 14 → 17 条：非 ASCII 依赖前缀、闭包与失效有序、256 受理 / 257 拒绝且零行写入 |

  三条修复都是行为约束（读回正确的依赖行、顺序确定、条数有界），不改变任何 wire 形态；
  构建 61 包含的全部改动（HTTP 头上限、`reason_code` null、响应头排序、IR 归一化、
  `RequestBudget` / `RuntimeTuning` 等）仍在包内。
- **本轮复审**：第十二轮由 gpt-6-luna（`model_reasoning_effort=high`，`codex exec`）执行，
  审的是前十一轮都没给过的 ES/IS 结算写入与消费（`ESISDatabaseSettleWrite` / `SettleConsume` /
  `DemandSettle` / `SettleSummary` 与 `SettlementIdempotencyTests`、`SettlementConsumptionTests`）。
  5 条意见里采纳 2 条（排序、字符前缀）、部分采纳 1 条（依赖条数上界 256，逐字段字节上限驳回）、
  驳回 1 条（「身份命中时丢失操作键」是误报：`settlementReuse` 在 `ESISDatabaseSourceIdentity.swift`
  的同一事务内已 `insertOperationKeyRow`，且 `SettlementIdempotencyTests.swift:309` 已钉住）、
  测试缺口采纳 3 条；逐条核对见 `work/review12_reply.md`。

## 这一版是什么（相对 build 61 发布件）

- **依赖读回按字符比对**：`settlementDependencies` 的前缀是 `settlement:<id> -> `，旧码把
  `prefix.utf8.count` 当 `substr` 的长度 —— SQLite 对 TEXT 按字符计数，多字节结算 id 的
  字节数大于字符数，`substr` 多取几个字符后永不等于前缀，依赖列表读回 `[]`。现在长度与比较
  同一单位（`length(?1)`）。既有 UUID 结算 id 是 ASCII，结果不变。
- **闭包与去重读出口径确定**：`upstreamDependencyClosure`、`transitiveDependents`（失效闭包
  的返回数组）与 `settlementDependencies` 的 boundStmt 都显式 `ORDER BY`。修前 SQLite 的
  `UNION` 去重临时表恰好按 id 吐行，所以旧码当下看不出乱序；这条是把「恰好有序」变成契约。
- **声明依赖有上界**：一条结算的 `dependencies` 数组来自 `vericarry_es_settle` 请求体，
  HTTP 边界 16 MiB 下可塞进 ~39 万条，每条还要一次对象查询 + 一条 ledger revision + 一条
  edge 行。现在超 256 条整体拒绝（不截断：丢一条声明来源就是悄悄削弱 provenance）。
- 构建 61 带来的产品改动（HTTP 头上限按定界符判、`reason_code` 缺省写 `null`、响应头按 key
  排序；以及 58 / 59 的 IR 归一化与预算/调参修复）也在本包内：见发布说明第二十二、二十三节。

## 已验证（本机）

- **打包核对**：`hdiutil verify` → VALID；`codesign -dv` 读回 `flags=0x2(adhoc)`、
  `Signature=adhoc`、`TeamIdentifier=not set`；装后 `Info.plist` 为 `2.2.8` / `62`；
  `redact_binary_paths.py` 对家目录前缀与用户名各 3,210 处等长擦除
  （`size 75,048,976 -> 75,048,976`），`leftover forbidden literals: none`，随后 adhoc 重签；
  包内 `VeriCarry.app` 共 24 个文件，sqlite / jsonl / log 0 个；卷内可执行 SHA-256
  `94e25cb5…1eae1ea` 与文件名 8 位一致。
- **装机**：`tools/install_dmg.sh VeriCarry-v2.2.8-62-94e25cb5.dmg` 把 build 62 换入
  `/Applications/VeriCarry.app`（卷内 `v2.2.8 (62) 94e25cb5`，与文件名 hash 核对一致），
  旧包 build 61 留在 `/Applications/VeriCarry.app.bak-20261226-023728`；新进程 PID 82340
  （02:37:28 起）；落位后二进制 SHA-256 为 `94e25cb5…1eae1ea`，与卷内一致；
  `[DIGEST_BUDGET] head=900 tail=240 total=1200 line=160 builtin=900/240/1200/160 clamped=0`
  （`02:37:29.741`）、`[READY] http://127.0.0.1:8000/v1 host=informationSpace`（`02:37:29.793`）。
- **安装版真实请求**（对 `127.0.0.1:8000`，02:37 之后）：
  - `GET /v1/models` → 200，26 个模型。
  - `GET /v1/vericarry/env` → 200（`managed_root` 指向本机 `~/.vericarry`；
    `database.schema_version` 69）。
  - `GET /v1/vericarry/is/status` → 200，`schema_match=true`、`declared_schema_version=69`、
    `corrupt_objects=0`、`dangling_references=0`、`object_count=84266`、`index_entries=107897`、
    `turn_digests=11227`、`settlement_summaries=2931`、`unaddressed_chat_messages=0`、
    `preflight.ok=true`（装机后实例自身仍在写入，这些计数随时间增长）。
  - `POST /v1/vericarry/search`（`head cap delimiter`，limit 2）→ 200，`status=settled`，2 条。
  - `GET /v1/vericarry/is/settlement?id=55116C04-1A72-442A-A1DA-8722FD2AD1D3` → 200，
    `dependencies` 读回 1 条（`settlement:55116C04-… -> settlement:is-retrieval:dab1a0a1…`，
    `information-demand`，`append_order=239036`）—— 走的就是本轮改过的那条前缀 SQL。
- **构建与测试**（本轮基点 `a1ece29b` 上已跑过，见 `work/review12_reply.md`）：
  - 隔离契约包（照 `ci.yml` 的 runtime-contract 配方：只拷 `VeriCarryRuntimeContract` +
    `CSQLite` + 测试，去掉 MLX / Experimental 依赖 —— 直接 `swift test --package-path
    Packages/VeriCarryRuntime` 会去编 mlx-swift 的 Metal 文件而本机缺 Metal 工具链）：
    全套 `swift test` → **784 条，0 失败**（原 781 + 新 3）；`SettlementConsumptionTests`
    17/17、`SettlementIdempotencyTests` 15/15。
  - 回退 3 个源文件到 `bfe2fd4c`、保留新测试重跑：**4 处失败**（非 ASCII 前缀 1 处、
    上界 3 处），排序用例按上文说明仍通过 —— 用例不是空过。
  - `tools/make_release_dmg.sh` 自建 Release（`build/release`，`ENABLE_CODE_COVERAGE=NO
    CLANG_COVERAGE_MAPPING=NO`）并打包成功；`swift build --package-path . --target
    VeriCarryHTTPServer` → Build complete。
  - CI：见下节。

## CI

- push run [`51830176323`](https://github.com/slamfinger/VeriCarry/actions/runs/51830176323)
  （head `a1ece29b`，push 事件）在 02:47 被后续 push 取代而 `cancelled`（6 个 job 已 success，
  含 `Release audit`、`Transcript collection package (ubuntu-24.04)`）。
- 发布提交 push run [`51831503486`](https://github.com/slamfinger/VeriCarry/actions/runs/51831503486)
  （head `350b7a14`）attempt 3 `completed/success`：12 个实跑 job 全 success，
  `Attach portable packages to the release` 按设计 skipped。attempt 1 的
  `macOS answer-reuse regressions (isolated)`（18:47:09Z 排上队、19:13:41Z 被 `cancelled`，约 26.5 分钟）与
  `VeriCarryRuntime contract tests (isolated source target)`（18:47:09Z → 19:17:10Z，约 30 分钟）
  是 `xcode-27` hosted runner 未获配；attempt 2（`gh run rerun --failed`）里
  `macOS answer-reuse regressions (isolated)` 03:47 起跑并 success，而
  `VeriCarryRuntime contract tests (isolated source target)` 又排队 15 分钟
  （19:36:55Z → 19:51:55Z）`cancelled`；attempt 3 该 job 20:15:20Z 获配起跑、20:17:28Z 收尾，
  无代码改动。
- release 事件 run [`51831578132`](https://github.com/slamfinger/VeriCarry/actions/runs/51831578132)
  （tag `v2.2.8-62` @ `350b7a14`）attempt 2 `completed/success`：13 个 job 全 success，其中
  `Attach portable packages to the release` 把 5 个便携包与 `VeriCarry-v2.2.8-62-SHA256SUMS.txt`
  附到 Release。attempt 1 的 4 个 macOS job（`macOS P0/P1 HTTP and MCP tests`、
  `macOS targeted tests (supported toolchain)`、`LOCALB core package tests`、
  `VeriCarryRuntime contract tests (isolated source target)`）在 18:47:20Z 排上队、
  19:14:59Z–19:20:00Z 被 `cancelled`（runner 未获配），`gh run rerun --failed` 后全绿。
- 附件（7 个，`gh release view v2.2.8-62`）：`VeriCarry-v2.2.8-62-94e25cb5.dmg` 23,709,794 bytes、
  `VeriCarry-v2.2.8-62-win-x64.zip` 54,511,689、`VeriCarry-v2.2.8-62-linux-x64.tar.gz` 59,028,393、
  `vericarry_2.2.8-62_x64-setup.exe` 54,367,481、`vericarry_2.2.8-62_amd64.deb` 41,239,464、
  `vericarry-2.2.8-62.x86_64.rpm` 38,812,044、`VeriCarry-v2.2.8-62-SHA256SUMS.txt` 491。
  `SHA256SUMS.txt` 收录 5 个便携包的 SHA-256（不含 DMG；DMG 身份见上表）：
  `win-x64.zip` `6bd3837cc49681765b325f06bcd5d900d7cf4ec10d8d48e33f7f48c8f6314a70`、
  `linux-x64.tar.gz` `0782396426acf0cfd63527041b572b884ad80ee04f7a57f7ed30ee625b47af15`、
  `x64-setup.exe` `483c4c39e53bb5320cd6bac7b1dbfb363c557f0d15e2c3edee4b229c6b514f3c`、
  `amd64.deb` `64eda6b80d24159f5d4d910d52a8996e0ff7fa7a6e55c462a84929a1ac5cb507`、
  `x86_64.rpm` `ddfb30660f12cf15b6985e6b932970ad44015b3952a29062356b30350b60631b`。

## 未证 / 边界

- ad-hoc 签名、未公证；全新机器零配置首启与第三方环境未复验。
- 非 ASCII 结算 id 的前缀读回只有隔离契约包单测（`testDependencyPrefixMatchesNonASCIISettlementIDsByCharacter`）；
  实机库里的结算 id 都是 UUID（ASCII），实机只验了 UUID 前缀这一条路径。
- 依赖条数上界只在契约包单测里验过（256 / 257）；实机没有发 257 条依赖的探针 —— 那会先在真实库里
  建状态行或推进结算，代价比结论大。
- 便携包（Windows / Linux）由 release 事件的 CI 车道构建并附到 Release，其身份见 Release
  页的 `VeriCarry-v2.2.8-62-SHA256SUMS.txt`；本记录不替它作证。
