# VeriCarry v2.2.8 (build 57) 打包记录

**性质**：本轮打包与本机实机验证的读数，不是推断。每条写明已证/未证。

**状态**：`main` 上的本机候选构建记录。**打包时点** `main` 已推送到 `d65ee5c3`
（第六、七轮复审修复），本记录与 bump 提交 `f0680048` 尚未推送；无 tag、无 GitHub Release、
无跨平台便携资产。**打包之后** `main` 已推到 `ef75e357`（bump、本记录、`RELEASE.md` 仍写已发布的
build 56），push run [`51641118706`](https://github.com/slamfinger/VeriCarry/actions/runs/51641118706)
attempt 4 `completed/success`（12 个实跑 job 全 success，release 附件按设计 skipped）。**仍未打 tag、
未发 Release**。当前状态一律以 git 历史与远端为准。

## 产物

| 项 | 值 |
| --- | --- |
| DMG | `VeriCarry-v2.2.8-57-57bab5de.dmg` |
| 大小 | 23,697,095 bytes |
| DMG SHA-256 | `aaa88776023362a5c67695e62e6a18c1be5f4c9a808eb2340ddb1645a2913b97` |
| 版本 | CFBundleShortVersionString 2.2.8 / CFBundleVersion 57 |
| DMG 内可执行文件 SHA-256 | `57bab5de3c485331e7eed8ccb68423982aa1aaf4505a2619c04c139cdedb43fe`（擦除路径并 adhoc 重签后计算，与文件名一致） |
| 签名 | adhoc（flags=0x2，TeamIdentifier 未设置），未公证 |
| 包内文件 | 24 个，不含 sqlite / jsonl / log |

## 源码身份

- 分支 `main`，基点 `d65ee5c3`（`ci: run DigestPrefixCompactionPureTests in the P0/P1 gate`）。
- 打包提交 `f0680048`（`chore(release): bump build to 57`）：`CURRENT_PROJECT_VERSION` 56 → 57
  （`MARKETING_VERSION` 仍 2.2.8）。
- 相对 build 56（`fbaf9f0c`）的源码改动：
  - `2b26d0ee`（第六轮复审采纳 3）：`[SHAPE] inject=…B` 的比较与差值改用 `utf8.count`
    （原按 Character 计数却写 `B`；`HTTPServerDigestRendering.swift:397–402`）。
  - `c41aded4`（第六轮复审测试缺口）：`MechanicalDigest.best()` 的判据提为
    `MechanicalDigest.preferred(_:over:)`（`<= totalBudget` 且严格短于原文，语义不变）；
    新增 `testBudgetBoundaryIsInclusive`；`testOverBudgetShapeDigestKeepsSource` 增 markdown 分支。
  - `1cee3066`（第七轮复审采纳 1/2/3）：
    - 分组 brief 守 `budgetChars` 硬顶：行头（`tN: ` / `tN–tM: `）与换行先计入预算，
      `share = (budgetChars - boundedAnchor.count - overhead) / items.count`，
      `share >= 1` 才走分组形式，否则退回不分组写法（`DigestPrefixCompaction.swift`）。
      旧码 `perItem = max(60, …)` 与总预算脱钩，组数多时会超出预算。
    - 同组合并要求轮次连续（`entry.turnIndex == last + 1`），不再把缺轮的同组合成 `t1–t3`。
    - 事实锚点按 `、` 整词装入（`anchorLine(_:budget:)`），不再在 token 中间截断（`155℃` → `15`）。
    - 测试 +4：`testCompactionBriefHoldsTheBudgetWithManyGroups`、
      `testCompactionBriefGroupRangeRequiresConsecutiveTurns`、
      `testCompactionBriefAnchorStopsAtATokenSeam`、
      `testCompactionCarrierBriefAlignsEachDigestWithItsOwnSource`。
  - `d65ee5c3`：把 `DigestPrefixCompactionPureTests` 加进 CI 的 P0/P1 gate（core_files 与两处
    `-only-testing`）；此前该文件从未被 CI 选中。
  - 规则版本仍为 v4（`MechanicalDigest.version = 4`）：trace 的 `rule=` 仍读作 `v4`。
- **本轮复审**：第六轮、第七轮都由 gpt-6-luna（`model_reasoning_effort=high`，`codex exec`）执行，
  结论与逐条处置见第六、七轮的核对记录（工作目录 `work/review6_reply.md`、`work/review7_reply.md`）。

## 这一版是什么（相对 build 56）

- **压缩 brief 的预算成为硬顶**：分组摘要此前按每项至少 60 字分配，组数一多就超出
  `budgetChars`；现在行头、换行、锚点先扣，剩下按项平分，装不下分组框架时退回不分组写法。
- **同组区间不再跨过缺轮**：只有轮次连续的摘要才并成 `t1–t3`。
- **事实锚点整词截断**：不再出现半截 token（旧码按前缀硬切）。
- **`[SHAPE] inject` 按字节报数**：与同行 `unit=bytes` 口径一致。
- 默认配置下折叠/替换行为与 build 56 一致，改动落在边界与读数上。

## 已验证（本机）

- **打包核对**：`hdiutil verify` → VALID；挂载后 `codesign` 读回 `flags=0x2(adhoc)`、
  `TeamIdentifier=not set`、`Signature=adhoc`；包内 `CFBundleShortVersionString=2.2.8`、
  `CFBundleVersion=57`；`redact_binary_paths.py` 对家目录前缀与用户名各 3,210 处等长擦除
  （`size 75,032,528 -> 75,032,528`），`leftover forbidden literals: none`，随后 adhoc 重签；
  包内 `VeriCarry.app` 共 24 个文件。
- **装机**：`tools/install_dmg.sh VeriCarry-v2.2.8-57-57bab5de.dmg` 把 build 57 换入
  `/Applications/VeriCarry.app`（卷内 `v2.2.8 (57) 57bab5de`），旧包 build 56 留在
  `/Applications/VeriCarry.app.bak-20261225-020755`；新进程 PID 2974（02:07:55 起）；
  落位后二进制 SHA-256 为 `57bab5de3c485331e7eed8ccb68423982aa1aaf4505a2619c04c139cdedb43fe`，
  与卷内一致；`[READY]` 在 `02:07:57.025`；启动预算行
  `[DIGEST_BUDGET] head=900 tail=240 total=1200 line=160 builtin=900/240/1200/160 clamped=0`。
- **安装版真实请求**（对 `127.0.0.1:8000`）：
  - `GET /v1/models` → 200，26 个模型。
  - `GET /v1/vericarry/env` → 200。
  - `GET /v1/vericarry/is/status` → 200，`schema_match=true`、`declared_schema_version=69`、
    `corrupt_objects=0`、`dangling_references=0`、`object_count=84002`、`index_entries=107497`、
    `turn_digests=11187`、`settlement_summaries=2896`、`unaddressed_chat_messages=0`、
    `preflight.ok=true`。
  - `POST /v1/vericarry/search`（`digest 折叠`，limit 2）→ 200，`status=settled`，2 条。
- **构建与测试**：
  - 第六轮：隔离包 `swift test` 778/778（含新测试 `testBudgetBoundaryIsInclusive`），
    `MechanicalDigestTests` 45/45；`xcodebuild build`（Release）BUILD SUCCEEDED。
  - 第七轮：`xcodebuild build-for-testing`（Debug，`build/test`）+ 隔离 xctestrun 实跑
    `DigestCompactionSubstitutionTests` 13/13、`DigestPrefixCompactionPureTests` 12/12，合计 25/25
    （`TEST EXECUTE SUCCEEDED`）。
  - 打包：`tools/make_release_dmg.sh` 自建 Release（`ENABLE_CODE_COVERAGE=NO
    CLANG_COVERAGE_MAPPING=NO`，derivedData `build/release`）。

## 未证 / 边界

- **打包时点未推送、未发布**：写本记录时 `main` 本地比 `origin/main` 多 bump 提交 `f0680048`；
  无 tag、无 GitHub Release、无跨平台便携资产。
- **本轮改动的实机对照未做**：build 57 的改动（compaction brief 预算、锚点截断、`[SHAPE] inject` 单位）
  没有像 build 56 的 `verify56-gate` 那样造一条带 digest 的实机会话去读 trace 行；证据是本机单测
  （25/25）与 CI 的 P0/P1 车道。`[SHAPE] inject` 只在注入非 ASCII 文本时才有可见差别。
- **CI**：push run [`51641118706`](https://github.com/slamfinger/VeriCarry/actions/runs/51641118706)
  （head `ef75e357`，attempt 4）`completed/success`：12 个实跑 job 全 success。attempt 1 里
  `macOS P0/P1 HTTP and MCP tests`、`macOS targeted tests (supported toolchain)`、
  `macOS answer-reuse regressions (isolated)`、`LOCALB core package tests`、
  `Transcript collection package (macos-26)` 五个 macOS job 因 `xcode-27` hosted runner 未获配，
  排队 15 分钟后 `cancelled`；attempt 2 只剩 `Transcript collection package (macos-26)` 再次
  `cancelled`，attempt 3 同一 job 再次 `cancelled`，attempt 4 获配后 success。
  `DigestPrefixCompactionPureTests` 首次进入 P0/P1 gate，随 `macOS P0/P1 HTTP and MCP tests` 通过。
  `d65ee5c3` 自身那条 push run（`51640438556`）被后续 push 取代而 `cancelled`。
  记录文档提交 `dfd98b0c` 的 push run
  [`51654075631`](https://github.com/slamfinger/VeriCarry/actions/runs/51654075631) 在 attempt 6
  `completed/success`（attempt 1 的 5 个 macOS job、attempt 2–4 的 `LOCALB` / `macOS answer-reuse
  regressions (isolated)` / `macOS P0/P1 HTTP and MCP tests`、attempt 5 的 `LOCALB` /
  `macOS P0/P1 HTTP and MCP tests` 都是 `xcode-27` hosted runner 未获配排队 15 分钟后 `cancelled`；
  attempt 6 全部实跑 job success）。
- 未做全新机器零配置首启与第三方环境；ad-hoc 签名、未公证。
- 「未识别即原文」仍是失败策略，不是通用语义充分性判定（Open Problems 第 15 条仍开）。
