# VeriCarry v2.2.8 (build 58) 打包记录

**性质**：本轮打包与本机实机验证的读数，不是推断。每条写明已证/未证。

**状态**：`main` 上的本机候选构建记录。**打包时点** `main` 已把第八轮修复 `27d8777f` 推到远端
（push run `51701836448` 已排上队、尚未回结果），本记录与 bump 提交 `7ce4dfcd` 尚未推送。
**打包之后** `main` 已推到 `e6ef3f7c`（`27d8777f` + bump `7ce4dfcd` + 本记录），push run
[`51702097589`](https://github.com/slamfinger/VeriCarry/actions/runs/51702097589)（head `e6ef3f7c`）
attempt 1 `completed/success`（12 个实跑 job 全 success，release 附件按设计 skipped）；
`27d8777f` 自己的 run `51701836448` 被这次 push 取代而 `cancelled`。**仍未打 tag、未发 Release**；
`RELEASE.md` 仍记录已发布的 build 56。当前状态一律以 git 历史与远端为准。

## 产物

| 项 | 值 |
| --- | --- |
| DMG | `VeriCarry-v2.2.8-58-bc1b7302.dmg` |
| 大小 | 23,698,395 bytes |
| DMG SHA-256 | `7bf67f586aea39d3b83183cd35f32186008fbca5ea95e43fff8b394e4a7ba9a8` |
| 版本 | CFBundleShortVersionString 2.2.8 / CFBundleVersion 58 |
| DMG 内可执行文件 SHA-256 | `bc1b7302451aeb2ed593001c6f31f6caa5f6eb5ae894bf9c183d0ca28667dcdc`（擦除路径并 adhoc 重签后计算，与文件名一致） |
| 签名 | adhoc（flags=0x2，TeamIdentifier 未设置），未公证 |
| 包内文件 | 24 个，不含 sqlite / jsonl / log |

## 源码身份

- 分支 `main`，基点 `27d8777f`（`fix(ir): refuse duplicate custom calls, read empty text outputs,
  stop trapping on wide numbers`，第八轮复审采纳项）。
- 打包提交 `7ce4dfcd`（`chore(release): bump build to 58`）：`CURRENT_PROJECT_VERSION` 57 → 58
  （`MARKETING_VERSION` 仍 2.2.8）。
- 相对 build 57（`f0680048`）的源码改动只有 `27d8777f`（`IRAdapters.swift` + `IRTests.swift`）：
  - `outputText`：`Int(number)` 在 `1e100` 这类合法 JSON 数字上会 trap（`JSONValue.number` 是 `Double`），
    改为 `Int(exactly:)` —— 装得下就输出整数形式（`3.0 → "3"`），否则 `String(number)`（`1e100 → "1e+100"`）。
  - `outputText`：去掉 `!text.isEmpty` 守卫，空文本面 `{"type":"input_text","text":""}` 读作 `""`，
    不再落到 `.object` 分支读成该 part 自己的 JSON。
  - `ResponsesIRAdapter`：重复的 `custom_tool_call` id 改为 throw（与 `function_call`、两种 output 一致；
    旧码 `return nil` 静默丢弃），`adaptItem` 返回类型收紧为 `IRMessage`。
  - 测试 +3：`testResponsesAdapterReadsNumericToolOutputWithoutTrapping`、
    `testResponsesAdapterReadsEmptyTextOutputSurface`、`testResponsesAdapterRejectsDuplicateCustomCall`。
  - 规则版本仍为 v4（`MechanicalDigest.version = 4`）：trace 的 `rule=` 仍读作 `v4`。
- **本轮复审**：第八轮由 gpt-6-luna（`model_reasoning_effort=high`，`codex exec`）执行，审的是
  `IRCanonical` / `IRNorm` / `TurnLifecycle` / `IRAdapters` 与其两个测试文件；9 条候选采纳 3、驳回 6，
  逐条核对见 `work/review8_reply.md`。

## 这一版是什么（相对 build 57）

- **宽数字不再打死进程**：Responses / Anthropic 的 `tool_result` 文本面里若出现超出 `Int` 范围的 JSON 数字
  （如 `1e100`），旧码在 `String(Int(number))` 处运行时 trap；现在原样给出 `1e+100`。
- **空文本面读作空串**：`{"type":"input_text","text":""}` 之类不再被读成自己的 JSON。
- **重复 freeform 调用被拒绝**：同一 `input` 数组里重复的 `custom_tool_call` id 现在与 `function_call`
  一样报 `duplicate custom_tool_call for <id>`，不再静默少一个元素。
- 默认配置下折叠/替换/摘要行为与 build 57 一致，改动只在 IR 归一化的边界上。

## 已验证（本机）

- **打包核对**：`hdiutil verify` → VALID；`codesign -dv` 读回 `flags=0x2(adhoc)`、`Signature=adhoc`、
  `TeamIdentifier=not set`；装后 `Info.plist` 为 `2.2.8` / `58`；`redact_binary_paths.py` 对家目录前缀与
  用户名各 3,210 处等长擦除（`size 75,032,528 -> 75,032,528`），`leftover forbidden literals: none`，
  随后 adhoc 重签；包内 `VeriCarry.app` 共 24 个文件，sqlite / jsonl / log 0 个。
- **装机**：`tools/install_dmg.sh VeriCarry-v2.2.8-58-bc1b7302.dmg` 把 build 58 换入
  `/Applications/VeriCarry.app`（卷内 `v2.2.8 (58) bc1b7302`，与文件名 hash 核对一致），
  旧包 build 57 留在 `/Applications/VeriCarry.app.bak-20261225-092855`；新进程 PID 34226（09:28:55 起）；
  落位后二进制 SHA-256 为 `bc1b7302…67dcdc`，与卷内一致；`[READY]` 在 `09:28:56.334`；
  启动预算行 `[DIGEST_BUDGET] head=900 tail=240 total=1200 line=160 builtin=900/240/1200/160 clamped=0`。
- **安装版真实请求**（对 `127.0.0.1:8000`）：
  - `GET /v1/models` → 200，26 个模型。
  - `GET /v1/vericarry/env` → 200。
  - `GET /v1/vericarry/is/status` → 200，`schema_match=true`、`declared_schema_version=69`、
    `corrupt_objects=0`、`dangling_references=0`、`object_count=84046`、`index_entries=107562`、
    `turn_digests=11193`、`settlement_summaries=2902`、`unaddressed_chat_messages=0`、`preflight.ok=true`。
  - `POST /v1/vericarry/search`（`digest 折叠`，limit 2）→ 200，`status=settled`，2 条（kind=note）。
- **构建与测试**：
  - `xcodebuild build-for-testing`（Debug，`build/test`，`ENABLE_CODE_COVERAGE=NO
    CLANG_COVERAGE_MAPPING=NO`）→ `TEST BUILD SUCCEEDED`；`xcodebuild build`（Release，`build/release`，
    同两个开关）→ `BUILD SUCCEEDED`。
  - 隔离实跑（`tools/run_isolated_tests.sh --cache-write-not-required --expected-cases 46`，
    仅在测试期间用 `pkill` 停掉在跑的安装版实例，跑完已被自动拉回）：
    `IRTests` 29/29（原 26 + 新 3）、`IRNormalizationTests` 7/7、`ChatInformationRulesTests` 10/10，
    合计 **46/46**，`TEST EXECUTE SUCCEEDED`，审计 `passed: true`、noninterference 0 写。
  - 打包：`tools/make_release_dmg.sh`（无参数，自建 Release 到 `build/release`）。

## 未证 / 边界

- **打包时点未推送 `7ce4dfcd`、未发布**：无 tag、无 GitHub Release、无跨平台便携资产；
  `RELEASE.md` 与发布说明仍停在 build 56 的已发布身份。
- **CI**：push run [`51702097589`](https://github.com/slamfinger/VeriCarry/actions/runs/51702097589)
  （head `e6ef3f7c`）attempt 1 `completed/success`：12 个实跑 job 全 success（含
  `macOS P0/P1 HTTP and MCP tests` 与 `LOCALB core package tests`），`Attach portable packages to
  the release` 按设计 skipped；本轮没有出现 runner 未获配导致的 `cancelled`。
- **本轮改动的实机对照未做**：三条改动都在 IR 归一化的边界上（宽数字、空文本面、重复 custom 调用），
  没有针对它们造一条真实的 Responses / Anthropic 会话来读 trace；证据是本机单测与 CI 车道。
- 未做全新机器零配置首启与第三方环境；ad-hoc 签名、未公证。
- 「未识别即原文」仍是失败策略，不是通用语义充分性判定（Open Problems 第 15 条仍开）。
