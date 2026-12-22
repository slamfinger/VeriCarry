# VeriCarry v2.2.8 (build 52) 打包记录

**性质**：本轮打包与本机实机验证的读数，不是推断。每条写明已证/未证。

**状态**：分支 `fix/digest-review-findings` 的本机候选，**未推送、未发布**（无 tag、无 GitHub Release、
无跨平台便携资产、无 CI 记录）。

## 产物

| 项 | 值 |
| --- | --- |
| DMG | `VeriCarry-v2.2.8-52-32a8e063.dmg` |
| 大小 | 23,695,504 bytes |
| DMG SHA-256 | `6bc343731a2916779908c6deaecacc15fb023329cd17b89aa667fde9452c5114` |
| 版本 | CFBundleShortVersionString 2.2.8 / CFBundleVersion 52 |
| DMG 内可执行文件 SHA-256 | `32a8e0638f8fc09a7487b5df4c9ac8c4c847b8d69c59f92521fbd8937a16db75`（擦除路径并 adhoc 重签后计算，与文件名一致） |
| 签名 | adhoc（flags=0x2，TeamIdentifier 未设置），未公证 |
| 包内文件 | 24 个，不含 sqlite / jsonl / log |

## 源码身份

- 分支 `fix/digest-review-findings`，基点 `main @ 63fa9fb7`（`v2.2.8-51` 之后）。
- 打包提交 `ba645d02`（`chore(release): bump build to 52`），其前：
  - `6c41255d`（`fix(digest): vote log shape by line share instead of absolute counts`）——
    `logShaped` 拆门：三条绝对计数门（`run ≥ 6`、方括号行 `≥ 5`、`∃ 一条 path:line`）换成
    一条按行计票的占比门：非空行里 ≥ 一半带机器输出形态证据（相邻同模板重复行、
    `bracketPrefix`、`strictFileLine`）才折。非相邻重复不算证据；文档结构行
    （`- ` / `* ` / `|` / `#` / `> `）不拿重复票。
  - `50866680`（`fix(digest): close the 2026-12-22 review findings in MechanicalDigest`）——
    12-22 审核采纳项（logShaped 方括号只认带正文的标签、markdown 预算与标题计数、
    code 行号区间取真实 min-max、`fileLine`/`strictFileLine` 行首解析、toolDigest 不切行不超长、
    未折回落调用方原始字节、tool 元素走原始文本）。
- 版本 bump：`CURRENT_PROJECT_VERSION` 51 → 52（`MARKETING_VERSION` 仍 2.2.8）。
- 构建：`tools/make_release_dmg.sh`（自建 Release，`ENABLE_CODE_COVERAGE=NO CLANG_COVERAGE_MAPPING=NO`，
  derivedData `build/release`）。

## 这一版是什么（相对 build 51）

- **形状门由计数改成占比**：一条 `path:line` 不再能把 60 行散文判成日志；长文档里一小段
  6 连重复也不再足够；判断与行数规模脱钩。
- **文档结构行不拿重复票**：Markdown 列表 / 表格 / 标题 / 引用行不因为模板相同被当日志折。
- **规则版本仍是 v4**（`MechanicalDigest.version = 4`）：改的是形状门，不是失败策略；
  trace 的 `rule=` 仍读作 `v4`。
- **可预期的现场影响**：同一会话首次渲染的 digest 字节会变一次（前缀 diverged 一次），
  之后纯函数稳定；本会话实测：安装后 36 次 `append`、0 次 `diverged`。

## 已验证（本机）

- **打包核对**：`hdiutil verify` → VALID；挂载后 `codesign` 读回 `flags=0x2(adhoc)`、
  `TeamIdentifier=not set`；包内 `CFBundleShortVersionString=2.2.8`、`CFBundleVersion=52`；
  `redact_binary_paths.py` 对本机家目录前缀与用户名各 3,210 处等长擦除
  （`size 75,028,304 -> 75,028,304`），`leftover forbidden literals: none`，随后 adhoc 重签；
  包内 `VeriCarry.app` 共 24 个文件。
- **装机**：`tools/install_dmg.sh VeriCarry-v2.2.8-52-32a8e063.dmg` 把 build 52 换入
  `/Applications/VeriCarry.app`（SHA-256 前 8 位校验 `32a8e063`），旧包留在
  `/Applications/VeriCarry.app.bak-20261222-102644`；新进程 PID 83987，监听 `*:8000`；
  落位后二进制 SHA-256 为
  `32a8e0638f8fc09a7487b5df4c9ac8c4c847b8d69c59f92521fbd8937a16db75`，与卷内一致；
  `[READY]` 在 `10:26:45.217`。
- **安装版真实请求**（对 `127.0.0.1:8000`）：
  - `GET /v1/models` → 200，26 个模型。
  - `GET /v1/vericarry/env` → 200。
  - `GET /v1/vericarry/is/status` → 200，`schema_match=true`、`declared_schema_version=69`、
    `corrupt_objects=0`、`dangling_references=0`、`object_count=83287`、`index_entries=106454`、
    `turn_digests=11086`、`settlement_summaries=2816`、`unaddressed_chat_messages=0`、`preflight.ok=true`。
  - `POST /v1/vericarry/search`（`digest 折叠`，limit 2）→ 200、`status=settled`、items 2、brief 6559 字。
  - 未知模型探针 `POST /v1/responses`（`model=__vericarry_probe_nonexistent__`）→ 404（预期）。
- **形状门的实机对照**（直连 `/v1/responses`，session `verify52-gat`，`model=deepseek-v4.1-flash-1214`）：
  一条请求里放三条工具腿（`function_call_output`，调用名 `Bash`）：
  ① 61 行散文夹一条 `/repo/Sources/Foo.swift:41: error: quoted in prose`（4,181 B）；
  ② 30 行同模板 bullet 列表 `- v2.1.N release notes: see docs for details`（1,370 B）；
  ③ 40 行构建日志 `[N/40] Compiling VeriCarryRuntimeContract FileN.swift`（2,221 B）。
  实测 trace：`[ELEMENT_PREFIX] session=verify52-gat elements=3 replaced=1 legs=3 legs_replaced=0
  bytes_in=2221 bytes_out=59 total_in=15824 total_out=13662 unit=bytes rule=v4`
  ——只有③被折（2,221 → 59 B），①②保持原文；`bytes_in=2221` 与③的字节数逐字节对上。
  同一 session 第二轮：`elements=3 replaced=1 bytes_in=2221 bytes_out=59` 不变，
  `[RENDER_SHAPE] prev=8 cur=9 lcp=8 action=append`，`[PREFIX_SHAPE] match=1`，200 `status=completed`。
  对照旧门：①的 ∃ `path:line`、②的 30 连重复、③的 40 个方括号行都会折（`replaced=3`）。
- **本会话工具腿的全体对照**（用 Codex rollout jsonl 里本会话 303 条 `function_call_output`
  回放旧门与新门）：两面都折 73、两面都留 206、**旧折新不折 24**（`fileline` 16、`brackets` 5、`run` 3）、
  **旧不折新折 0**——新门只会更保守，不会多折。
- **trace 读数**（`~/.vericarry/logs/native_mlx_trace.log`）：build 52 的 `[READY]` 在第 48833 行
  （`10:26:45.217`）；从该行到 `10:30` 共 958 行：39 条 `[ELEMENT_PREFIX]` 全部 `rule=v4`，
  `[RENDER_SHAPE]` 36 次 `action=append`、3 次 `first`、0 次 `diverged`，
  `[PREFIX_SHAPE]` 40/40 `match=1`，`ERROR` 0，`REJECT` 1（本轮未知模型探针）。
  运行中的会话 `01a29997-4f5` 在装机后继续 append：`elements=69 replaced=24 legs=108
  legs_replaced=6 bytes_in=91697 bytes_out=17336 rule=v4`（折叠数比 build 51 同期少，
  与上面「旧折新不折 24」的量级一致）。
- **构建与测试**：`swift test`（`Packages/VeriCarryRuntime`）：`MechanicalDigestTests` 33/33
  （+3：`testSingleCoordinateDoesNotFoldProse`、`testBulletListDocumentIsNotLogShaped`、
  `testDenseRepeatedShapeStillFolds`），`VeriCarryRuntimeContractTests` 766/766，0 失败。

## 未证 / 边界

- **未推送、未发布**：分支只在本机；没有 tag、没有 GitHub Release、没有跨平台便携资产、没有 CI 结果。
- **app-hosted 测试未重跑**：本轮只跑了 SwiftPM 包测试（766/766），`xcodebuild build-for-testing`
  与 app-hosted 套件未在本轮重跑；CI 未跑。
- **探针 session 的首轮**用了 `max_output_tokens=16`，得到 200 但 `status=incomplete`
  （trace `[CHAT_TURN_TERMINAL] state=failed committed=0`、`[DIGEST_NOREPLY]`），属探针参数所致，
  第二轮同输入 64 tokens 正常 `status=completed`。
- 未做全新机器零配置首启与第三方环境；ad-hoc 签名、未公证。
- 「未识别即原文」仍是失败策略，不是通用语义充分性判定（Open Problems 第 15 条仍开）；
  形状门的占比阈值（过半）是形态常量，未外置到 `config.json`。
