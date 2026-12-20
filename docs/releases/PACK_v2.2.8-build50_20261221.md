# VeriCarry v2.2.8 (build 50) 打包记录

**性质**：本轮打包与本机实机验证的读数，不是推断。每条写明已证/未证。

## 产物

| 项 | 值 |
| --- | --- |
| DMG | `VeriCarry-v2.2.8-50-ae3ecc5e.dmg` |
| 大小 | 23,684,337 bytes |
| DMG SHA-256 | `58a3a89ccf937bda478f39569cbc82684ba4bd2c02415072fa3c300fe77a0933` |
| 版本 | CFBundleShortVersionString 2.2.8 / CFBundleVersion 50 |
| DMG 内可执行文件 SHA-256 | `ae3ecc5e862418b54de64f43c8b6fbfb5f974a56f326f40f62b39337f0d9ee9e`（擦除路径并 adhoc 重签后计算，与文件名一致） |
| 签名 | adhoc（flags=0x2，TeamIdentifier 未设置），未公证 |

## 源码身份

- 分支 `main`，打包提交 `2fa401ae`（`chore(release): bump build to 50`），其父 `f6a05ab5`
  （`docs(readme): state that physical prefix hit is architectural...`）；打包时 `origin/main` 为 `f6a05ab5`。
- 版本 bump：`CURRENT_PROJECT_VERSION` 49 → 50（`MARKETING_VERSION` 仍 2.2.8）。
- 构建：`tools/make_release_dmg.sh`（自建 Release，`ENABLE_CODE_COVERAGE=NO CLANG_COVERAGE_MAPPING=NO`，
  derivedData `build/release`）。

## 这一版是什么（build 48 之后 57 个提交）

- **有界重构（行为不变）**：ESISDatabase 迁移拆分；InfoLoop 检索流程拆分（ResolutionContext /
  ResolutionCommit / 五个来源 scanner）；NativeMLX 职责拆分（Budget/Lifecycle/SessionPool/
  Finalization/Generation）并继续抽出 prefill 准备 / 流入口 / 会话淘汰决策与回收阶段；
  Responses 流式拆成 prepare/execute/finish 再拆 execute 四阶段；EnvManager 拆出
  BinaryDownloader / EnvironmentProcessRunner / HuggingFaceBootstrapper / LlamaCppInstaller /
  ModelDownloadCommand，再拆 LlamaCppInstaller 为源码准备 / 编译 / 安装 / 验证阶段；
  测试套件按行为拆分（ESISDatabase 6 套、InformationLoop 5 套、DigestPrefixSubstitution 4 套）。
  本轮新增的 21 个阶段助手按引用审计收紧为 `private`。
- **llama.cpp 安装改为跟随上游最新**：`LlamaCppInstaller` 不再要求 `pinnedRef`；新装
  `clone --depth 1` 上游默认分支 HEAD，已有检出 `fetch --depth 1 origin HEAD` + `reset --hard FETCH_HEAD`；
  解析到的 commit 写入日志与引擎身份账本；旧默认 pin 自动迁移为 `pinnedRef = nil`。
- **新增 Rebuild Exact Revision**：`EngineRecipe.isExactRevision` /
  `exactRevisionCloneCommands` / `exactRevisionCheckoutCommands`、
  `EngineIdentityLedger.latestExactRevision`、`EnvManager.rebuildLlamaCppExactRevision`、
  `LlamaCppInstaller.setupEnvironment(force:exactRevision:)`；仅接受 40 位 commit SHA，
  无记录时 fail-closed（不静默退回 Latest）。
- **文档**：README 证据边界「增量重建」口径改为「在 digest 替换和增量重建下，物理前缀命中属于架构必然结果。」

## 已验证（本机）

- **打包核对**：`hdiutil verify` → VALID；挂载后 `codesign --verify --deep --strict` 通过
  （`flags=0x2(adhoc)`、`TeamIdentifier=not set`）；包内 CFBundleVersion 读回 50；
  `redact_binary_paths.py` 对本地主目录前缀与本机用户名各 3,210 处等长擦除
  （`size 75,011,120 -> 75,011,120`），`leftover forbidden literals: none`，随后 adhoc 重签；
  包内 `VeriCarry.app` 共 24 个文件，无 sqlite / jsonl / log。
- **装机**：`tools/install_dmg.sh VeriCarry-v2.2.8-50-ae3ecc5e.dmg` 把 build 50 换入
  `/Applications/VeriCarry.app`（SHA-256 前 8 位校验 `ae3ecc5e`），旧包留在
  `/Applications/VeriCarry.app.bak-20261221-000329`；新进程 PID 4788，自动启动。
  落位后二进制 SHA-256 为
  `ae3ecc5e862418b54de64f43c8b6fbfb5f974a56f326f40f62b39337f0d9ee9e`，与卷内一致。
- **安装版真实请求**（对 `127.0.0.1:8000`）：
  - `GET /v1/models` → 200，26 个模型。
  - `GET /v1/vericarry/env` → 200，`database.schema_version=69`、`available=true`。
  - `GET /v1/vericarry/is/status` → 200，`schema_match=true`、`declared_schema_version=69`、
    `corrupt_objects=0`、`dangling_references=0`、`turn_digests=11048`、
    `settlement_summaries=2787`、`unaddressed_chat_messages=0`、`preflight.ok=true`。
  - `POST /v1/vericarry/search` → 200，items 3。
  - `POST /v1/responses` 未知模型探针 → 404（预期）。
- **trace 读数**（`~/.vericarry/logs/native_mlx_trace.log`）：build 50 `[READY]` 在 `00:03:30.392`；
  从该行到 `00:04:14.015` 共 178 行，标签计数含 `CLOUD_ROUTE` 26、`PROTOCOL` 18、
  `DIGEST_PREFIX` 12、`PREFIX_SHAPE` 7、`CONTRACT` 7、`RENDER_SHAPE` 6、`ELEMENT_PREFIX` 6、
  `DIGEST_SPAN` 6、`DIGEST_COMPACTION` 6、`PROMPT_SHAPE` 6、`INGRESS_IR` 6、`IS` 6；
  `ERROR` **0**，`REJECT` **1**（即本轮未知模型探针的 404，`reason=Unknown model ...`）。
- **构建与测试**：`xcodebuild build-for-testing` PASS；
  `swift test --filter EngineRecipeTests` **16 / 0**（含新精确重建命令测试）；
  `release_manifest.py check` PASS；`ruling_landings.py` PASS。

## 未证 / 边界

- 发布后的跨平台便携资产（Windows / Linux）需由发布事件触发的 CI 重建并附到 Release；本机只验证
  macOS DMG，未在真实 Windows / Linux 机器上安装。
- 未做全新机器零配置首启与第三方环境；ad-hoc 签名、未公证，首次打开仍需在
  「系统设置 → 隐私与安全性」放行。
- 本次未在实机上触发 llama.cpp 的“升级”整轮重编译，也未实机跑一次精确重建（需网络克隆与编译）；
  `EngineRecipe` 命令构造与账本读取由单元测试固定。
- app-hosted 测试本轮未执行（安装版实例正在运行，测试宿主启动被接管，与前轮相同）。
