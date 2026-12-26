# VeriCarry v2.2.8 (build 64) 打包记录

**性质**：本轮打包与本机实机验证的读数，不是推断。每条写明已证/未证。

**状态**：`main` 上的本机候选构建记录。**打包时点** `main` 已在 `aac91eab`（第十四轮复审的
4 个提交 + Release audit 分类提交，已推送；push run
[`51934789265`](https://github.com/slamfinger/VeriCarry/actions/runs/51934789265) attempt 2
`completed/success`，13 个 job 全 success），本记录与 bump 提交 `5879a38a` 尚未推送。
**未打 tag、未发 Release**；`RELEASE.md` 仍记录已发布的 build 62。当前状态一律以 git 历史与
远端为准。

## 产物

| 项 | 值 |
| --- | --- |
| DMG | `VeriCarry-v2.2.8-64-d0f05446.dmg` |
| 大小 | 23,720,816 bytes |
| DMG SHA-256 | `f97ef062a9da0420099ce35d3361ca57e1385508f4a0982a555d3010c8cd9422` |
| 版本 | CFBundleShortVersionString 2.2.8 / CFBundleVersion 64 |
| DMG 内可执行文件 SHA-256 | `d0f05446075e17a45e77595a964a219e8aa83de682c88abe309132588acaf221`（擦除路径并 adhoc 重签后计算，与文件名一致） |
| 签名 | adhoc（flags=0x2，TeamIdentifier 未设置），未公证 |
| 包内文件 | 24 个，不含 sqlite / jsonl / log |

## 源码身份

- 分支 `main`，基点 `aac91eab`。相对 build 63（`35058521`）的改动只有第十四轮复审的
  4 个提交加 1 个发布清单分类提交：

  | commit | 内容 |
  | --- | --- |
  | `dbfd5813` | 需求链只在自己请求的 scope 里改：`supersedeResolvedDemandsTx` 在没有 `requestIdentity` 时不再替代（`request_identity IS ?` NULL 配 NULL 会让两个无身份调用互替）；`reinstateSupersededDemand` 先按 `demandBelongsToScope`（client → continuity → session 优先级 + `request_identity`）核对行所属 scope，不匹配 `false` 且零写入，顺序改为「校验→恢复→`reinstated==1` 才替代链头」 |
  | `7f040277` | `insertInfoAdvRows` 比对 `demand.stateID`（新增 `InformationDemandError.demandStateMismatch`，需求行 state 非 NULL 且不同即拒）；检索重放守卫补 `rootIDs`（集合比对）与 `includeChat`（读 `retrieval_settlements.include_chat`）；`insertVerifiedBindingTx` 对「声明了 item 但字段不全/为空」抛错而不是静默降级成文件级绑定 |
  | `05833705` | `insertVerifiedSourceScopeTx` 的旧 item 查询补 `ORDER BY source_item_id`，缺席 item 的 tombstone / 修订顺序可复算 |
  | `803c0829` | 新文件 `InformationDemandChainBoundaryTests`（7 条）：无身份不互替、跨 request/continuity scope 的恢复被拒且无副作用、跨 state 推进被拒、重放换根/换 chat 范围冲突（精确重放仍零写入）、部分 item 元数据被拒（4 个组合 + 两条合法路径）、缺席 item 按 `source_item_id` 顺序退役 |
  | `aac91eab` | 把新测试文件登记进 `release/release-inputs-v2.2.x.json`（`release_manifest.py derive`；Release audit 第一次因「新文件不在两份文档里」失败） |

  4 条修复都是行为约束（scope / state / 重放范围 / 有界顺序），不改变任何 wire 形态；
  build 63 发布件包含的全部改动仍是包内的基底。
- 打包提交 `5879a38a`（`chore(release): bump build to 64`）：`CURRENT_PROJECT_VERSION` 63 → 64
  （`MARKETING_VERSION` 仍 2.2.8）。
- **本轮复审**：第十四轮由 gpt-6-luna（`model_reasoning_effort=high`，`codex exec`，tokens used
  42,398）执行，审的是前十三轮都没给过的「IS 信息结算写入（检索结算 / 复用 / 引用边 / 需求替代）」：
  `ESISDatabaseAnswerReuse.swift`（1140 行）+ `InformationReuseTests`（866）、
  `ESISAnswerReuseTests`（97）。6 条意见全部采纳（3 严重 + 3 应修），测试缺口 5 条用 7 条新用例
  钉住，2 条设计/口径驳回（逐字段/逐元素上限与第十二轮同口径；`informationRetrievalPayload`
  的 payload 漂移是 R-42 定案）。逐条核对见 `work/review14_reply.md`。

## 这一版是什么（相对 build 63）

- **需求链只在自己请求的 scope 里动**：重放/恢复都以「同一 client → 否则 continuity → 否则
  session」加 `request_identity` 为界；没有请求身份就不做替代；恢复不匹配时零写入。
- **state 绑定与重放范围写死**：需求行若写了 state，只允许该 state 的结算推进它（wire 路径的
  需求行 `state_id` 恒 NULL，这条是结构性守卫）；同一 demand id 的精确重放必须 root 集合与
  `includeChat` 都一样，换范围即冲突。
- **item 级来源声明不再被悄悄降级**：声明了 item 身份/关键词/内容/locator 就必须四件齐全非空，
  否则整笔检索拒绝。
- **缺席 item 的退役顺序确定**：按 `source_item_id` 排序（改前实测随查询计划返回
  `si-b|si-a`）。
- 已知边界（本轮不改）：`provenanceMismatchSet()` 读侧闭包无上限（第十三轮记录）；
  公开写入入口没有逐字段/逐元素上限（第十二轮记录）。

## 已验证（本机）

- **打包核对**：`hdiutil verify` → VALID；`codesign -dv` 读回 `flags=0x2(adhoc)`、
  `Signature=adhoc`、`TeamIdentifier=not set`；卷内 `Info.plist` 为 `2.2.8` / `64`；
  `redact_binary_paths.py` 对家目录前缀与用户名各 3,210 处等长擦除
  （`size 75,065,904 -> 75,065,904`），`leftover forbidden literals: none`，随后 adhoc 重签；
  包内 `VeriCarry.app` 共 24 个文件，sqlite / jsonl / log 0 个；卷内可执行 SHA-256
  `d0f05446…acaf221` 与文件名 8 位一致。
- **装机**：`tools/install_dmg.sh VeriCarry-v2.2.8-64-d0f05446.dmg` 把 build 64 换入
  `/Applications/VeriCarry.app`（卷内 `v2.2.8 (64) d0f05446`，与文件名 hash 核对一致），
  旧包 build 63 留在 `/Applications/VeriCarry.app.bak-20261226-192330`；新进程 PID 21205
  （19:23:30 起）；落位后二进制 SHA-256 为 `d0f05446…acaf221`，与卷内一致；
  `[DIGEST_BUDGET] head=900 tail=240 total=1200 line=160 builtin=900/240/1200/160 clamped=0`
  （`19:23:31.917`）、`[READY] http://127.0.0.1:8000/v1 host=informationSpace`（`19:23:31.968`）。
- **安装版真实请求**（对 `127.0.0.1:8000`，19:23–19:24）：
  - `GET /v1/models` → 200，26 个模型。
  - `GET /v1/vericarry/env` → 200（`database.schema_version` 69、
    `database.path` 指向本机 `~/.vericarry/vericarry.sqlite3`）。
  - `GET /v1/vericarry/is/status` → 200，`schema_match=true`、`declared_schema_version=69`、
    `corrupt_objects=0`、`dangling_references=0`、`object_count=84420`、`index_entries=108149`、
    `turn_digests=11246`、`settlement_summaries=2944`、`unaddressed_chat_messages=0`、
    `preflight.ok=true`（装机后实例自身仍在写入，这些计数随时间增长）。
  - `POST /v1/vericarry/search`（`digest 折叠`，limit 2）→ 200，`status=settled`，2 条（kind=note）。
  - `GET /v1/vericarry/is/settlement?id=10689ED2-E796-49C6-B05D-A924920E216F` → 200，
    `validity=valid`、`dependencies` 读回 1 条、`risk_notices` 0 条。
- **构建与测试**（基点 `aac91eab` 上已跑过，见 `work/review14_reply.md`）：
  - 隔离契约包（照 `ci.yml` 的 runtime-contract 配方：只拷 `VeriCarryRuntimeContract` +
    `CSQLite` + 测试，去掉 MLX / Experimental 依赖 —— 直接 `swift test` 整包会去编 mlx-swift 的
    Metal 文件而本机缺 Metal 工具链）：全套 `swift test` → **792 条，0 失败**（原 785 + 新 7）；
    `--filter InformationDemandChainBoundaryTests` → 7/7。
  - 回退 `ESISDatabaseAnswerReuse.swift` 到 `35058521`（保留新枚举 case 让测试能编）→ 新用例
    **7 条全失败、23 处断言失败**（含缺席 item 顺序实测 `si-b|si-a`）。
  - 根 Package portable 面：`swift build --package-path . --target VeriCarryHTTPServer`
    → `Build complete!`。
  - CI：push run [`51934789265`](https://github.com/slamfinger/VeriCarry/actions/runs/51934789265)
    （head `aac91eab`，attempt 2）`completed/success`，13 个 job 全 success
    （`Attach portable packages to the release` 按设计 skipped）；attempt 1 有 3 个 macOS job
    （macOS P0/P1 HTTP and MCP、LOCALB core package tests、Transcript collection (macos-26)）
    因 `xcode-27` hosted runner 未获配被 `cancelled`，`gh run rerun --failed` 重跑至获配转绿，
    无代码改动。此前 run `51934249884`（head `803c0829`）在 `Release audit` 抓到新测试文件未
    进发布清单，已由 `aac91eab` 修掉；run `51930563623`（head `35058521`）被后续推送取代。

## 未证 / 边界

- **未打 tag、未发 Release**：无跨平台便携资产；`RELEASE.md` 仍停在 build 62。
- 第十四轮 6 条修复里 5 条在直接调 API 的面上（活路径 `InfoLoop` 自己的 scope 构造与 `limit`
  约束），第 3 条是结构性守卫（生产需求行 `state_id` 恒 NULL）：都没有实机对照点，证据是隔离
  包单测与回退对照。
- 未做全新机器零配置首启与第三方环境；ad-hoc 签名、未公证。
