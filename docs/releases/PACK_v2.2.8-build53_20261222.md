# VeriCarry v2.2.8 (build 53) 打包记录

**性质**：本轮打包与本机实机验证的读数，不是推断。每条写明已证/未证。

**状态**：分支 `fix/digest-review-round2` 的本机候选，**未推送、未发布**（无 tag、无 GitHub Release、
无跨平台便携资产、无 CI 记录）。

## 产物

| 项 | 值 |
| --- | --- |
| DMG | `VeriCarry-v2.2.8-53-e3cde068.dmg` |
| 大小 | 23,695,784 bytes |
| DMG SHA-256 | `75195b5bff55ab8a18b4d0697f23d5436d6bf55606241cbea96a7769e45718d9` |
| 版本 | CFBundleShortVersionString 2.2.8 / CFBundleVersion 53 |
| DMG 内可执行文件 SHA-256 | `e3cde068892a4fc2f6a08c564b40764d3445325d53f2564ee9d6315a87dbdacc`（擦除路径并 adhoc 重签后计算，与文件名一致） |
| 签名 | adhoc（flags=0x2，TeamIdentifier 未设置），未公证 |
| 包内文件 | 24 个，不含 sqlite / jsonl / log |

## 源码身份

- 分支 `fix/digest-review-round2`，基点 `main @ 8ac307b6`（build 52 合并后）。
- 打包提交 `2c8e5939`（`chore(release): bump build to 53`），其前：
  - `35477900`（`fix(digest): close the 2026-12-22 second-round review findings`）——
    gpt-6-luna 第二轮审核 6 条候选里采纳的修复：
    1. `logShaped` 按源行切 run，空行断 run（与渲染分 run 一致），投票只跳空行；
    2. `bracketPrefix` 要求方括号内是 ASCII 机器记号（含字母或数字），`]` 后不能是 `(`
       （Markdown 链接）；`[背景]` 这类散文标签不再计票；
    3. `Budgets` 在 `init` 里按地板钳制（`head≥200` / `tail≥60` / `total≥400` / `line≥40`），
       字段 `private(set)`；`StatusBarCoordinator` 改为读钳制后结果判定 `clamped`；
       `Int.min` 不再溢出、负 cap 不再陷阱；
    4. `strippingDrive()` 把 `C:\` / `C:/` 当路径的一部分，`strictFileLine` / `searchHit` /
       `fileLine` 接受 Windows 路径；
    5. `lineNumber()` 统一行号上限 `1...9_999_999`（四处解析都走它）；
    6. 测试 +5：空行断 run、方括号散文标签、预算地板、Windows 路径、超大行号。
- 版本 bump：`CURRENT_PROJECT_VERSION` 52 → 53（`MARKETING_VERSION` 仍 2.2.8）。
- 构建：`tools/make_release_dmg.sh`（自建 Release，`ENABLE_CODE_COVERAGE=NO CLANG_COVERAGE_MAPPING=NO`，
  derivedData `build/release`）。

## 这一版是什么（相对 build 52）

- **两种被误折的文档不再折**：方括号标签（`[背景] …` 这类 ASCII 以外的散文标签）不再算机器证据；
  空行隔开的同模板行不再算相邻重复。12-22 二审的独立复现里这两类都会折（`logShaped=true`，
  前者折成 `×14`，后者折成 `[过程 L1] step 1 completed ×12`），本包后都保持原文。
- **Windows 路径的日志与搜索现在能识别**：`C:\repo\Foo.swift:41: error…` 进 `strictFileLine`，
  `C:\…:41: body` 进 `searchHit`。
- **预算是自校验的**：`Budgets` 地板 200/60/400/40 在类型里；`config.json` 写得再小也不会把摘要
  裁空或让整数溢出。
- **规则版本仍是 v4**（`MechanicalDigest.version = 4`）：改的是形状门与解析，不是失败策略；
  trace 的 `rule=` 仍读作 `v4`。
- **可预期的现场影响**：同一会话首次渲染的 digest 字节会变一次（前缀 diverged 一次），之后纯函数稳定。

## 已验证（本机）

- **打包核对**：`hdiutil verify` → VALID；挂载后 `codesign` 读回 `flags=0x2(adhoc)`、
  `TeamIdentifier=not set`；包内 `CFBundleShortVersionString=2.2.8`、`CFBundleVersion=53`；
  `redact_binary_paths.py` 对本机家目录前缀与用户名各 3,210 处等长擦除
  （`size 75,029,904 -> 75,029,904`），`leftover forbidden literals: none`，随后 adhoc 重签；
  包内 `VeriCarry.app` 共 24 个文件，无 sqlite / jsonl / log。
- **装机**：`tools/install_dmg.sh VeriCarry-v2.2.8-53-e3cde068.dmg` 把 build 53 换入
  `/Applications/VeriCarry.app`（卷内二进制 `e3cde068` 与文件名一致），旧包 build 52 留在
  `/Applications/VeriCarry.app.bak-20261222-174238`；新进程 PID 3747，监听 `*:8000`；
  落位后二进制 SHA-256 为
  `e3cde068892a4fc2f6a08c564b40764d3445325d53f2564ee9d6315a87dbdacc`，与卷内一致；
  `[READY]` 在 `17:42:39.599`。
- **安装版真实请求**（对 `127.0.0.1:8000`）：
  - `GET /v1/models` → 200，26 个模型。
  - `GET /v1/vericarry/env` → 200。
  - `GET /v1/vericarry/is/status` → 200，`schema_match=true`、`declared_schema_version=69`、
    `corrupt_objects=0`、`dangling_references=0`、`object_count=83477`、`index_entries=106706`、
    `turn_digests=11112`、`settlement_summaries=2842`、`unaddressed_chat_messages=0`、`preflight.ok=true`。
  - `POST /v1/vericarry/search`（`digest 折叠`，limit 2）→ 200。
  - 未知模型探针 `POST /v1/responses`（`model=__vericarry_probe_nonexistent__`）→ 404（预期）。
- **形状门的实机对照**（直连 `/v1/responses`，session `verify53b-gate`，
  `model=deepseek-v4.1-flash-1214`，一条请求里 5 条 `function_call_output` 工具腿）：
  ① 14 行中文方括号标签散文（1,111 B）——build 52 会折；② 12 行 `step N completed` 行间空行
  （217 B）——build 52 会折；③ 14 行 Windows 路径日志（1,038 B）——53 才有；④ 24 行
  `[N/24] Compiling …`（1,325 B）；⑤ `grep` 20 处 Windows 路径命中（2,641 B）——53 才有。
  读数：`[ELEMENT_PREFIX] session=verify53b-ga elements=5 replaced=3 legs=5 legs_replaced=0
  bytes_in=5004 bytes_out=1696 total_in=14740 total_out=11432 unit=bytes rule=v4`
  ——`bytes_in=5004 = 1038+1325+2641` 逐字节对上，①②保持原文，③④⑤被折。
  另一 session `verify53c-gate`（3 腿 ①②④）：`elements=3 replaced=1 bytes_in=1325 bytes_out=59
  rule=v4`，只有④被折。
- **trace 读数**（`~/.vericarry/logs/native_mlx_trace.log`）：build 53 的 `[READY]` 在
  `17:42:39.599`；从该行到 `17:45` 共 553 行：`[ELEMENT_PREFIX]` 22/22 `rule=v4`；
  `[RENDER_SHAPE]` 16 `append` / 4 `first` / 2 `diverged`（两次都是探针 session 的第二轮：
  IS 账本接管后客户端历史折入 IS 索引、注入块字节不同，非本次改动，见下「未证 / 边界」）；
  `[PREFIX_SHAPE]` 24/24 `match=1`；`ERROR` 0；`REJECT` 1（未知模型探针）。
  运行中的会话 `01a29997-4f5` 在装机后继续 append：`elements=85 replaced=26 legs=124
  legs_replaced=14 bytes_in=73438 bytes_out=25732 rule=v4`。
- **构建与测试**：`swift test`（`Packages/VeriCarryRuntime`）：`MechanicalDigestTests` 38/38
  （+5），`VeriCarryRuntimeContractTests` 771/771，0 失败；
  `xcodebuild -scheme VeriCarry -configuration Debug build` BUILD SUCCEEDED；
  `tools/make_release_dmg.sh` 的 Release 构建通过。

## 未证 / 边界

- **未推送、未发布**：分支只在本机；没有 tag、没有 GitHub Release、没有跨平台便携资产、没有 CI 结果。
- **app-hosted 测试未重跑**：只跑了 SwiftPM 包测试（771/771）与 app Debug 构建；
  `xcodebuild build-for-testing` 与 app-hosted 套件未在本轮重跑；CI 未跑。
- **探针的两轮对照**：探针 session 的首轮在 `max_output_tokens=64/512` 下两次出现 200 但
  `status=incomplete`（文本被截断，trace `[CHAT_TURN_TERMINAL] state=failed committed=0`）；
  同 session 下一轮 512 正常 `status=completed`。属探针参数所致，与形状门无关。
- **探针 session 第二轮的 `diverged`**：`[DIGEST_PREFIX] gate=1 anchored=1` 后客户端历史被折入
  IS 索引（`[DIGEST_SPAN] … folded=10 kept=13`），注入块字节随轮次变化，`lcp=2`；
  这是 IS 账本路径的既有行为，不是本包改动的形状门。运行中的真实会话 `01a29997-4f5`
  同期 12 `append` / 0 `diverged`。
- **方括号标签改成 ASCII 记号后的另一面**：`[错误]`、`[提示]` 这类中文方括号日志行不再拿
  方括号票，只能靠相邻重复或 `path:line` 进日志门；本轮未在真实中文日志上取样。
- **同模板相邻段落仍会折**：只差数字的相邻段落命中的是「相邻同模板重复」票（6c41255d 的规则本体），
  本轮没有动它。
- **合并 run 只显示首段坐标 + `×N`** 的渲染格式未改（既有设计）。
- 未做全新机器零配置首启与第三方环境；ad-hoc 签名、未公证。
- 「未识别即原文」仍是失败策略，不是通用语义充分性判定（Open Problems 第 15 条仍开）；
  形状门的占比阈值（过半）是形态常量，未外置到 `config.json`。
