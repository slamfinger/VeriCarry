# VeriCarry v2.2.8 (build 54) 打包记录

**性质**：本轮打包与本机实机验证的读数，不是推断。每条写明已证/未证。

**状态**：分支 `fix/digest-review-round3` 的本机候选构建记录。**打包时点**未推送、未合并、未发布
（无 tag、无 GitHub Release、无跨平台便携资产、无 CI 记录）；推送与合并在本记录之后进行，
当前状态一律以 git 历史与远端为准。

## 产物

| 项 | 值 |
| --- | --- |
| DMG | `VeriCarry-v2.2.8-54-31b94a21.dmg` |
| 大小 | 23,696,321 bytes |
| DMG SHA-256 | `40545bdb3a16278e3cdbb5902631a76454c8f6f886d1bacbd831b711c2372c6a` |
| 版本 | CFBundleShortVersionString 2.2.8 / CFBundleVersion 54 |
| DMG 内可执行文件 SHA-256 | `31b94a213716081faa858736e2ef45857712280e7132f1997099e4cf08b4ae80`（擦除路径并 adhoc 重签后计算，与文件名一致） |
| 签名 | adhoc（flags=0x2，TeamIdentifier 未设置），未公证 |
| 包内文件 | 24 个，不含 sqlite / jsonl / log |

## 源码身份

- 分支 `fix/digest-review-round3`，基点 `main @ 243bbb53`（build 53 之后）。
- 打包提交 `59212bbc`（`chore(release): bump build to 54`），其前：
  - `e70a8cd7`（`fix(digest): close the 2026-12-22 third-round review findings`）——
    gpt-6-luna 第三轮审核 3 条候选的修复：
    1. `toolDigest` 的行网格改从调用方原文切（首部空行是 L1，尾部换行只终止最后一行、不新增
       一行），header 的 `lines=` / `bytes=` 报原文；首部空行不再把引用坐标整体挪一行；
    2. `lineNumber` 要求纯 ASCII 数字、位数 ≤ 7、正数；`+1` 与超长补零（`0000000000000001`）
       在 `searchHit` / `strictFileLine` / `fileLine` / `splitLineNumber` 四处一律拒绝；
    3. `commandDigest` 尾部改走 `tokenBoundarySuffix`：从下一个空白起算，flag 不再被切半；
       head 的「单 token 超预算按字符切」保留为注释里的 shortcut；header 的「尾 N」写回退后的实际字数。
    4. 测试 +3：首部空行坐标、`+1`/补零行号、命令尾 token 边界。
- 版本 bump：`CURRENT_PROJECT_VERSION` 53 → 54（`MARKETING_VERSION` 仍 2.2.8）。
- 构建：`tools/make_release_dmg.sh`（自建 Release，`ENABLE_CODE_COVERAGE=NO CLANG_COVERAGE_MAPPING=NO`，
  derivedData `build/release`）。

## 这一版是什么（相对 build 53）

- **引用坐标对齐原文行**：首部空行/空白被 trim 掉后曾让所有 `L` 坐标少一行；现在行网格就是
  调用方原文，`"\n" + 14 行 [INFO]` 给出 `lines=15` 与 `[过程 L2-15]`。
- **行号只认数字**：`+1`、16 位补零串不再被 `Int()` 宽容成 1。
- **命令摘要的尾从 token 边界起**：不再从 flag 中间切开；单 token 超预算仍按字符切（shortcut）。
- **规则版本仍是 v4**（`MechanicalDigest.version = 4`）：trace 的 `rule=` 仍读作 `v4`。
- **可预期的现场影响**：真实工具腿判定与 build 53 一致（976 条回放 0 翻转）；坐标数值只在
  「输入以空白开头」时不同。

## 已验证（本机）

- **打包核对**：`hdiutil verify` → VALID；挂载后 `codesign` 读回 `flags=0x2(adhoc)`、
  `TeamIdentifier=not set`；包内 `CFBundleShortVersionString=2.2.8`、`CFBundleVersion=54`；
  `redact_binary_paths.py` 对本机家目录前缀与用户名各 3,210 处等长擦除
  （`size 75,030,240 -> 75,030,240`），`leftover forbidden literals: none`，随后 adhoc 重签；
  包内 `VeriCarry.app` 共 24 个文件，无 sqlite / jsonl / log。
- **装机**：`tools/install_dmg.sh VeriCarry-v2.2.8-54-31b94a21.dmg` 把 build 54 换入
  `/Applications/VeriCarry.app`（卷内二进制 `31b94a21` 与文件名一致），旧包 build 53 留在
  `/Applications/VeriCarry.app.bak-20261222-193710`；新进程 PID 9980，监听 `*:8000`；
  落位后二进制 SHA-256 为
  `31b94a213716081faa858736e2ef45857712280e7132f1997099e4cf08b4ae80`，与卷内一致；
  `[READY]` 在 `19:37:11.393`。
- **安装版真实请求**（对 `127.0.0.1:8000`）：
  - `GET /v1/models` → 200，26 个模型。
  - `GET /v1/vericarry/env` → 200。
  - `GET /v1/vericarry/is/status` → 200，`schema_match=true`、`declared_schema_version=69`、
    `corrupt_objects=0`、`dangling_references=0`、`object_count=83517`、`index_entries=106767`、
    `turn_digests=11123`、`settlement_summaries=2847`、`unaddressed_chat_messages=0`、`preflight.ok=true`。
  - `POST /v1/vericarry/search`（`digest 折叠`，limit 2）→ 200。
  - 未知模型探针 `POST /v1/responses`（`model=__vericarry_probe_nonexistent__`）→ 404（预期）。
- **形状门的实机对照**（直连 `/v1/responses`，session `verify54-gate`，
  `model=deepseek-v4.1-flash-1214`，一条请求里 3 条工具腿 + 1 条长 arguments）：
  - A：`"\n" + 14 行 "[INFO] step N done"`（271 B）→ 折成 66 B
    （`[leg v4 lines=15 bytes=271]` / `[过程 L2-15] [INFO] step 1 done ×14`，独立用同码算的字节数一致）；
  - B：`grep` 输出 20 行 `/repo/Sources/FileN.swift:+1: …`（2,081 B）→ **不折**（build 53 会把
    `+1` 当行号 1 并折成 1,100 B）；独立回放 build 53 码确认 53 折、54 不折；
  - C：`function_call` 的 `arguments`（`{"command":"rsync -a --exclude=dir1 … dest"}`，3,320 B）
    → 折成 1,164 B（`[leg 命令 3320 字，头 892 尾 227]`，尾以 `--exclude=dir…` 起、以 `dest` 止）。
  读数：`[ELEMENT_PREFIX] session=verify54-gat elements=3 replaced=2 legs=3 legs_replaced=1
  bytes_in=3591 bytes_out=1230 total_in=10762 total_out=10557 unit=bytes rule=v4`
  ——`bytes_in=3591=271+3320`、`bytes_out=1230=66+1164` 逐字节对上，B 的 2,081 B 未计入。
- **trace 读数**（`~/.vericarry/logs/native_mlx_trace.log`；本轮窗口跨过 8 MB 轮转，
  `native_mlx_trace.log.1` + `.log` 合并统计）：build 54 的 `[READY]` 在 `19:37:11.393`；
  从该行到 `19:38:2x` 共 297 行：`[ELEMENT_PREFIX]` 11/11 `rule=v4`；
  `[RENDER_SHAPE]` 9 `append` / 2 `first` / 0 `diverged`；`[PREFIX_SHAPE]` 11/11 `match=1`；
  `ERROR` 0；`REJECT` 2（1 = 探针首版 arguments 非 JSON 的 400，1 = 未知模型 404）。
  运行中的会话 `01a29997-4f5` 在装机后继续 append：`elements=79 replaced=46 legs=198
  legs_replaced=36 bytes_in=112462 bytes_out=53565 rule=v4`。
- **构建与测试**：`swift test`（`Packages/VeriCarryRuntime`）：`MechanicalDigestTests` 41/41
  （+3），`VeriCarryRuntimeContractTests` 774/774，0 失败；976 条真实工具腿回放 build 53 vs 54
  判定 0 翻转；`tools/make_release_dmg.sh` 的 Release 构建通过。

## 未证 / 边界

- **打包时点未推送、未合并、未发布**：本记录写于推送之前，当时分支只在本机，没有 tag、没有
  GitHub Release、没有跨平台便携资产、没有 CI 结果；推送与合入 `main` 在此之后（见 git 历史），
  本记录不追写其后状态。
- **app-hosted 测试未重跑**：只跑了 SwiftPM 包测试（774/774）与 Release 构建；app-hosted 套件未重跑。
- **探针的 400**：首版探针把非 JSON 文本放进 `arguments`，服务端按 `Invalid input` 拒绝（400），
  改成 JSON 字符串后 200；这是探针构造问题，不是本包行为。
- **探针 incomplete**：本轮 `max_output_tokens=256` 时 `status=incomplete`（文本为空）；
  上一轮同样现象，属探针参数，与形状门无关。
- **同模板相邻段落仍会折**（6c41255d 规则本体）；合并 run 只显示首段坐标 + `×N`（既有设计）。
- **head 的单 token 超预算仍按字符切**（注释里的 shortcut，未改）。
- 未做全新机器零配置首启与第三方环境；ad-hoc 签名、未公证。
- 「未识别即原文」仍是失败策略，不是通用语义充分性判定（Open Problems 第 15 条仍开）。
