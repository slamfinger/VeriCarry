# VeriCarry v2.2.8 (build 60) 打包记录

**性质**：本轮打包与本机实机验证的读数，不是推断。每条写明已证/未证。

**状态**：`main` 上的本机候选构建记录。**打包时点** `main` 已在 `70567494`
（push run [`51760629256`](https://github.com/slamfinger/VeriCarry/actions/runs/51760629256)，
attempt 2 `completed/success`），本记录与 bump 提交 `39aa4323` 尚未推送。**未打 tag、未发
Release**；`RELEASE.md` 仍记录已发布的 build 56。当前状态一律以 git 历史与远端为准。

## 产物

| 项 | 值 |
| --- | --- |
| DMG | `VeriCarry-v2.2.8-60-f8ae70fe.dmg` |
| 大小 | 23,719,469 bytes |
| DMG SHA-256 | `b4560288fd75142965a23d7553b0718397a70d65bf7bfea7ec63a4136ca5055c` |
| 版本 | CFBundleShortVersionString 2.2.8 / CFBundleVersion 60 |
| DMG 内可执行文件 SHA-256 | `f8ae70fe47af3157cad6321d69ae785ca2e3435c0300c1c7202c3d7cff5f2aeb`（擦除路径并 adhoc 重签后计算，与文件名一致） |
| 签名 | adhoc（flags=0x2，TeamIdentifier 未设置），未公证 |
| 包内文件 | 24 个，不含 sqlite / jsonl / log |

## 源码身份

- 分支 `main`，基点 `70567494`（第十轮复审的两个测试提交，见下）。
- 打包提交 `39aa4323`（`chore(release): bump build to 60`）：`CURRENT_PROJECT_VERSION` 59 → 60
  （`MARKETING_VERSION` 仍 2.2.8）。
- **相对 build 59 没有产品代码改动**：`d75aeb28..70567494` 只有两个测试文件
  （`VeriCarryTests/ChatAnswerReuseHTTPTests.swift`、`Packages/VeriCarryRuntime/Tests/
  VeriCarryRuntimeContractTests/InformationReuseTests.swift`，`+201 / −5`）。所以 build 60 的
  运行时行为与 build 59 逐字节同源（只多了 build 号与这两份测试）。
  - `9088fe28`（`test(reuse)`）：`ChatAnswerReuseHTTPTests` 三处 `information_demands` 全表
    计数改为按会话计数（`demandRows(inSession:)`，同文件 `scalar` 注释记过的 CI 37-vs-38 形状）；
    新增 `testAnswerReuseOffSwitchGeneratesOnBothWires`（`VERICARRY_IS_ANSWER_REUSE=0` 的
    chat + responses 双线 wire 断言）、`testReusedAnswerKeepsLargeMultibyteTextIntact`
    （36 000 字符 / 108 000 UTF-8 字节整段原样回送）。
  - `70567494`（`test(reuse)`）：新增 `testReusedChatTurnCommitsAfterSourceInvalidation`、
    `testReusedChatTurnRejectsMissingSourceSettlementAtomically`（全仓首个 `sourceNotValid`
    用例，整事务回滚）、`testReusableAnswerRefusesEmptyAndWhitespaceContent`（`""` 与
    `" \n\t "` → `empty_content`）。
- **本轮复审**：第十轮由 gpt-6-luna（`model_reasoning_effort=high`，`codex exec`）执行，审的是
  前九轮都没给过的「答案复用」：`VeriCarry/Protocol/Wire/HTTPServerAnswerReuse.swift`（582 行）
  与两套复用 HTTP 测试（1154 + 649 行）。结论是**生产代码没有确认到正确性缺陷**，5 条意见里
  采纳 4 条（均为测试缺口，1 条部分采纳）、驳回 1 条设计口径（跨 producer identity 复用已在
  `InfoLoop.reusableAnswer` 与测试注释里写明是 provenance，不是复用条件，P2 §5.32）；
  逐条核对见 `work/review10_reply.md`。

## 这一版是什么（相对 build 59）

- 运行时：**无变化**（无产品代码改动）。
- 构建号：`CURRENT_PROJECT_VERSION` 59 → 60（`CFBundleVersion` 60）。
- 测试面：答案复用两条线各多 2～3 条锁定用例（复用开关关、空/空白答案、极大答案、
  来源失效/缺失下的提交语义），P0/P1 gate 的 `EXPECTED_CORE_CASES` 按文件正则自动 14 → 16。

## 已验证（本机）

- **打包核对**：`hdiutil verify` → VALID；`codesign -dv` 读回 `flags=0x2(adhoc)`、
  `Signature=adhoc`、`TeamIdentifier=not set`；装后 `Info.plist` 为 `2.2.8` / `60`；
  `redact_binary_paths.py` 对家目录前缀与用户名各 3,210 处等长擦除
  （`size 75,064,976 -> 75,064,976`），`leftover forbidden literals: none`，随后 adhoc 重签；
  包内 `VeriCarry.app` 共 24 个文件，sqlite / jsonl / log 0 个。
- **装机**：`tools/install_dmg.sh VeriCarry-v2.2.8-60-f8ae70fe.dmg` 把 build 60 换入
  `/Applications/VeriCarry.app`（卷内 `v2.2.8 (60) f8ae70fe`，与文件名 hash 核对一致），
  旧包 build 59 留在 `/Applications/VeriCarry.app.bak-20261225-191141`；新进程 PID 56316
  （19:11:41 起）；落位后二进制 SHA-256 为 `f8ae70fe…5f2aeb`，与卷内一致；
  `[READY]` 在 `19:11:42.444`；启动预算行
  `[DIGEST_BUDGET] head=900 tail=240 total=1200 line=160 builtin=900/240/1200/160 clamped=0`
  （`19:11:42.394`）。
- **安装版真实请求**（对 `127.0.0.1:8000`，19:12 前后）：
  - `GET /v1/models` → 200，26 个模型。
  - `GET /v1/vericarry/env` → 200（`managed_root` 指向本机 `~/.vericarry`、schema 69）。
  - `GET /v1/vericarry/is/status` → 200，`schema_match=true`、`declared_schema_version=69`、
    `corrupt_objects=0`、`dangling_references=0`、`object_count=84136`、
    `index_entries=107678`、`turn_digests=11208`、`settlement_summaries=2915`、
    `unaddressed_chat_messages=0`、`preflight.ok=true`（装机后实例自身仍在写入，这些计数随时间增长）。
  - `POST /v1/vericarry/search`（`digest 折叠`，limit 2）→ 200，`status=settled`，2 条（kind=note）。
- **构建与测试**：
  - `xcodebuild build-for-testing`（Debug，`build/test`，`ENABLE_CODE_COVERAGE=NO`）→
    `TEST BUILD SUCCEEDED`；`tools/make_release_dmg.sh` 自建 Release（`build/release`，
    `ENABLE_CODE_COVERAGE=NO CLANG_COVERAGE_MAPPING=NO`）并打包成功。
  - 运行时包（根 Package，`swift test --filter InformationReuseTests`）：**28/28**
    （原 25 + 新 3）。注：`swift test --package-path Packages/VeriCarryRuntime` 在本机因
    Metal 工具链缺失编不过（`Metal.xctoolchain/usr/bin/metal: No such file or directory`），
    改在根 Package 上跑同一份测试源码；CI 的 `VeriCarryRuntime contract tests` 车道则是
    子包全量 **781 tests / 0 failures**。
  - 隔离实跑（`tools/run_isolated_tests.sh --cache-write-not-required`）：
    - 定向 4 条（2 改 + 2 新）→ 4/4，`TEST EXECUTE SUCCEEDED`。该次因安装版实例被自动拉起，
      用 `ALLOW_RUNNING=1`：noninterference 只报 1 条活实例自己的
      `~/.vericarry/vericarry.sqlite3-shm`，不是测试宿主写的。
    - 整套回归 24/24（`ChatAnswerReuseHTTPTests` 16 + `ResponsesAnswerReuseHTTPTests` 8），
      `passed: true`，noninterference **0 写**。
  - CI：push run [`51760629256`](https://github.com/slamfinger/VeriCarry/actions/runs/51760629256)
    （head `70567494`）attempt 1 有 2 个 macOS job 因 `xcode-27` hosted runner 未获配被
    `cancelled`（`Transcript collection package (macos-26)`、`macOS answer-reuse regressions
    (isolated)`），`gh run rerun --failed` 后 attempt 2 `completed/success`，13 个 job 全
    success；`macOS P0/P1 HTTP and MCP tests` 里 `ChatAnswerReuseHTTPTests` 16 条全过，
    `VeriCarryRuntime contract tests` 781 条 0 失败。

## 未证 / 边界

- **未打 tag、未发 Release**：无跨平台便携资产；`RELEASE.md` 仍停在 build 56。
- **本轮没有产品代码改动**：没有可做「改前/改后」实机对照的对照点；证据是本机单测/隔离实跑
  与 CI 三条车道（P0/P1 gate、answer-reuse 车道、runtime contract）。
- 未做全新机器零配置首启与第三方环境；ad-hoc 签名、未公证。
