# VeriCarry v2.2.8 (build 51) 打包记录

**性质**：本轮打包与本机实机验证的读数，不是推断。每条写明已证/未证。

**发布**：已作为 Release `v2.2.8-51`（tag `v2.2.8-51`，target `main`，published 2026-12-21T01:31:36Z）
发布：DMG 由本机上传，6 个便携资产由 release 事件触发的 `Open Source CI`（run `50708062294`）的
`Attach portable packages to the release` 附上。

## 产物

| 项 | 值 |
| --- | --- |
| DMG | `VeriCarry-v2.2.8-51-8c09db59.dmg` |
| 大小 | 23,693,570 bytes |
| DMG SHA-256 | `70b67a4fc53d508336bb5b3914397fa55e033711d9ac80ea0f3247e057772666` |
| 版本 | CFBundleShortVersionString 2.2.8 / CFBundleVersion 51 |
| DMG 内可执行文件 SHA-256 | `8c09db59e2eac8720a31fa890362d534013224b396103cd1955145644f7a5fd4`（擦除路径并 adhoc 重签后计算，与文件名一致） |
| 签名 | adhoc（flags=0x2，TeamIdentifier 未设置），未公证 |

## 源码身份

- 分支 `main`，打包提交 `5c40edde`（`chore(release): bump build to 51`），其父 `2c9ea92e`
  （`docs(code-map): refresh snapshot to ab1cb253`）；产品改动是 `ab1cb253`
  （`fix(digest): keep unrecognised tool legs verbatim (rule v4)`）。
- 打包之后另有一个只动测试的提交 `378bf003`（`test(digest): fold a log-shaped tool leg in the
  first-sight fixture`），不进入 App 目标，二进制不变。
- 版本 bump：`CURRENT_PROJECT_VERSION` 50 → 51（`MARKETING_VERSION` 仍 2.2.8）。
- 构建：`tools/make_release_dmg.sh`（自建 Release，`ENABLE_CODE_COVERAGE=NO CLANG_COVERAGE_MAPPING=NO`，
  derivedData `build/release`）。

## 这一版是什么（build 50 之后 4 个提交）

- **未识别＝完整回退原文（规则版本 v3 → v4）**：`MechanicalDigest` 删除 `headTailDigest`；
  无提取器匹配的形态、提取为空的形态（命名检索零坐标、代码无结构行、文档标题不足 4 个）、
  行数不足以分段（`minLines`）一律原样返回源字节。`commandDigest` 的命令行头/尾切分不是兜底，保留。
  `MechanicalDigest.version` 3 → 4，trace 的 `rule=` 随之显示 `v4`。
- **为什么是产品侧收紧而非改裁定**：研究仓 R-43（2026-12-12）写的是「head/tail 降级为兜底并在表头写
  `[leg 未识别 …]`」，旧实现是**遵守** R-43；「不能可靠处理就保留原文」是更严的失败策略，
  v4 是产品侧按该口径收紧，研究仓裁定未改，差异记在
  [渲染是纯函数](../knowledge/invariants/INVARIANT_RENDER_IS_A_PURE_FUNCTION.md)「当前性」。
- **文档**：不变量第 4 条与当前性复核；`ADR_TOKEN_PREFIX_REUSE` §0 更正行；`ACCEPTANCE_EVIDENCE` §5；
  `Open Problems` 第 15 条；`docs/code-map` 快照刷新到 `ab1cb253`（330 文件 / 111,741 行）。
- **测试**：`MechanicalDigestTests` 23 条（含 `testProseIsKeptVerbatim`、`testEmptyExtractionKeepsSourceVerbatim`）；
  `ElementDigestSubstitutionTests.testElementFoldsTheRoundItArrives` 的夹具换成 42 行构建日志
  （旧的两行长读数按 v4 原样返回，已不再折叠）。

## 已验证（本机）

- **打包核对**：`hdiutil verify` → VALID；挂载后 `codesign` 读回 `flags=0x2(adhoc)`、
  `TeamIdentifier=not set`；包内 CFBundleVersion 读回 51；
  `redact_binary_paths.py` 对本地主目录前缀与本机用户名各 3,210 处等长擦除
  （`size 75,029,360 -> 75,029,360`），`leftover forbidden literals: none`，随后 adhoc 重签；
  包内 `VeriCarry.app` 共 24 个文件。
- **装机**：`tools/install_dmg.sh VeriCarry-v2.2.8-51-8c09db59.dmg` 把 build 51 换入
  `/Applications/VeriCarry.app`（SHA-256 前 8 位校验 `8c09db59`），旧包留在
  `/Applications/VeriCarry.app.bak-20261221-032454`；新进程 PID 25695（启动时间 03:24:54）。
  落位后二进制 SHA-256 为
  `8c09db59e2eac8720a31fa890362d534013224b396103cd1955145644f7a5fd4`，与卷内一致。
- **安装版真实请求**（对 `127.0.0.1:8000`）：
  - `GET /v1/models` → 200，26 个模型。
  - `GET /v1/vericarry/env` → 200，`database.schema_version=69`、`database.available=true`。
  - `GET /v1/vericarry/is/status` → 200，`schema_match=true`、`declared_schema_version=69`、
    `corrupt_objects=0`、`dangling_references=0`、`turn_digests=11056`、
    `settlement_summaries=2790`、`unaddressed_chat_messages=0`、`preflight.ok=true`、
    `db_writable=ok`、`brief_readable=ok`。
  - `POST /v1/vericarry/search` → 200，items 3。
  - `POST /v1/responses` 未知模型探针 → 404（预期）。
- **trace 读数**（`~/.vericarry/logs/native_mlx_trace.log`）：build 51 `[READY]` 在 `03:24:55.820`（行 34599）；
  从该行到 `05:27:08.698` 共 178 行，6 次 `/v1/responses` 实请求（`session=01a284fb-06a`）：
  - `[ELEMENT_PREFIX]` **6/6 条 `rule=v4`**，`legs_replaced` 读数 4 → 4 → 4 → 4 → 4 → 5，
    例：`elements=89 replaced=94 legs=89 legs_replaced=5 bytes_in=206693 bytes_out=176212 total_in=253333 total_out=229604 unit=bytes rule=v4`。
  - `[RENDER_SHAPE]` 5 次 `action=append`（`lcp` 逐轮 +2）；`[PREFIX_SHAPE]` `match=1`；
    `[DIGEST_SPAN]` `span=in_place folded=2 kept=303 prefix_sha=f039213a2148b13f out_sha=5eccc56185b9644a`。
  - `[REJECT]` **1**（本轮未知模型探针的 404，`reason=Unknown model "__vericarry_probe_nonexistent__"...`）；
    `[DIGEST_PREFIX]` `substituted=1 messages=…` 6 次。
  - 标签计数：`CLOUD_ROUTE` 26、`PROTOCOL` 18、`DIGEST_PREFIX` 12、`PREFIX_SHAPE` 7、`CONTRACT` 7、
    `SHAPE` 6、`RENDER_SHAPE` 6、`ELEMENT_PREFIX` 6、`DIGEST_SPAN` 6、`DIGEST_COMPACTION` 6、
    `PROMPT_SHAPE` 6、`INGRESS_IR` 6、`IS` 6。
  - 启动后有一行 `❌ [time] 启动补时间失败 … database is locked`（03:25:08，装机重启瞬间），
    之后 6 次请求无 ERROR；该行属启动补时间，与本版改动无关，未再复现。
- **构建与测试**：`swift test`（`Packages/VeriCarryRuntime` 全套）0 failures，`MechanicalDigestTests` 23/23；
  `xcodebuild build-for-testing` PASS；`ruling_landings.py` PASS；`release_manifest.py check` PASS。
- **CI**：run `50682795960`（head `2546621f`）全部实跑 job success（12 success + `Attach portable packages`
  按设计 skipped）；其中 `macOS P0/P1 HTTP and MCP tests` 跑过修正后的
  `ElementDigestSubstitutionTests`。此前 run `50669158585` 在该套件失败，根因是旧夹具在 v4 下不再折叠。

## 未证 / 边界

- 发布后的跨平台便携资产（Windows / Linux）需由发布事件触发的 CI 重建并附到 Release；本机只验证
  macOS DMG，未在真实 Windows / Linux 机器上安装。
- 未做全新机器零配置首启与第三方环境；ad-hoc 签名、未公证，首次打开仍需在
  「系统设置 → 隐私与安全性」放行。
- 安装版实例在跑，app-hosted 测试由 CI 的 `macOS P0/P1 HTTP and MCP tests` 验证
  （5c40edde 那轮在该套件抓到 `testElementFoldsTheRoundItArrives` 的旧夹具，已在 378bf003 修正）。
- 「未识别即原文」是失败策略，不是通用语义充分性判定（Open Problems 第 15 条仍开）。
