# VeriCarry v2.2.8 (build 49) 打包记录

**性质**：本轮打包与本机实机验证的读数，不是推断。每条写明已证/未证。

## 产物

| 项 | 值 |
| --- | --- |
| DMG | `VeriCarry-v2.2.8-49-a59e3770.dmg` |
| 大小 | 23,679,971 bytes |
| DMG SHA-256 | `63cda556e39df5acf3a3ba6aff14c549a3370b0e18a946a47fe30aa60452013d` |
| 版本 | CFBundleShortVersionString 2.2.8 / CFBundleVersion 49 |
| DMG 内可执行文件 SHA-256 | `a59e37707bcb154901fc5ce65bf04da9a4321bfa1b774444041090bb70152f14`（擦除路径并 adhoc 重签后计算，与文件名一致） |
| 签名 | adhoc（flags=0x2，TeamIdentifier 未设置），未公证 |

## 源码身份

- 分支 `main`，打包提交 `6ea2e29c`（`chore(release): bump build to 49`），其父 `45fb887e`
  （`docs(code-map): refresh snapshot to b7c0ce28`）；打包时 `origin/main` 为 `6ea2e29c`。
- 版本 bump：`CURRENT_PROJECT_VERSION` 48 → 49（`MARKETING_VERSION` 仍 2.2.8）。
- 构建：`tools/make_release_dmg.sh`（自建 Release，`ENABLE_CODE_COVERAGE=NO CLANG_COVERAGE_MAPPING=NO`，
  derivedData `build/release`）。
- CI：`Open Source CI` run [50606556235](https://github.com/slamfinger/VeriCarry/actions/runs/50606556235)
  （head `6ea2e29c`）**success**，耗时 41m10s。

## 这一版是什么（build 48 之后 47 个提交）

- **ESISDatabase 迁移拆分**（`4ea850cb`）：v1–v69 schema 迁移按版本段搬到
  `ESISDatabaseMigrationsV1ThroughV23.swift`（369）/`V24ThroughV46`（706）/
  `V47ThroughV69`（850）；逐版本事务边界不变，`ESISDatabase.swift` 1,406 行。
- **InfoLoop 检索流程拆分**（`c0a65e5e`…`6c0322df`）：抽 `ResolutionContext`、`ResolutionCommit`
  与物理文件 / 索引来源 / 会话 / Turn Digest / Settlement 五个 scanner；`resolveOnce` 154 行，
  来源绑定/依赖边/结果仍单事务。
- **NativeMLX 职责拆分**（`ebd8dc99`…`ea197c9f`）：请求预算、完成收尾、Session Pool、
  生命周期、生成编排分别落到 `NativeMLXBudget/Lifecycle/SessionPool/Finalization/Generation`；
  `NativeMLX.swift` 642 行。
- **Responses Streaming 分阶段**（`d4bbda5e`）：prepare / execute / finish 三阶段，
  `HTTPServerResponsesStreaming.swift`（528）+ `HTTPServerResponsesStreamingPhases.swift`（554）。
- **EnvManager 拆分**（`e8fe4509`…`417e9b30`）：BinaryDownloader、EnvironmentProcessRunner、
  HuggingFaceBootstrapper、LlamaCppInstaller、ModelDownloadCommand 独立；`EnvManager.swift` 753 行。
- **测试套件整理**（`f9e0631e`、`fcf00040`、`5dafa908`、`7e5bc7c6`）：抽出 ESIS/信息循环公共夹具；
  `ESISDatabaseTests` 93 → 6 个行为套件、`InformationLoopTests` 74 → 5 个、`DigestPrefixSubstitutionTests`
  59 → 4 个（加公共夹具 `DigestPrefixSubstitutionTestSupport.swift`）；用例体逐字节不变。
- **llama.cpp 跟随上游最新**（`b7c0ce28`）：`LlamaCppInstaller` 不再要求 `pinnedRef`，新装
  `clone --depth 1` 上游默认分支 HEAD，已有检出 `fetch --depth 1 origin HEAD` + `reset --hard FETCH_HEAD`；
  解析到的 commit 写入日志与引擎身份账本。`EngineRecipe` 新增上游最新克隆/更新命令构造；
  默认清单不再写旧 pin `0878f7c3…`，旧默认 pin 自动迁移为 `pinnedRef = nil`；向导/设置文案同步。
- **代码图谱**（`28d418de`、`45fb887e` 等）：重算到 330 文件 / 111,195 行。

## 已验证（本机）

- **打包核对**：`hdiutil verify` → VALID；挂载后 `codesign --verify --deep --strict` 通过
  （`flags=0x2(adhoc)`、`TeamIdentifier=not set`）；包内 CFBundleVersion 读回 49；
  `redact_binary_paths.py` 对本地主目录前缀与本机用户名各 3,210 处等长擦除
  （`size 74,966,832 -> 74,966,832`），`leftover forbidden literals: none`，随后 adhoc 重签。
- **装机**：`tools/install_dmg.sh VeriCarry-v2.2.8-49-a59e3770.dmg` 把 build 49 换入
  `/Applications/VeriCarry.app`（SHA-256 前 8 位校验 `a59e3770`），旧包留在
  `/Applications/VeriCarry.app.bak-20261220-171842`；新进程 PID 74004，自动启动。
  落位后二进制 SHA-256 为
  `a59e37707bcb154901fc5ce65bf04da9a4321bfa1b774444041090bb70152f14`，与卷内一致。
- **安装版真实请求**（对 `127.0.0.1:8000`）：
  - `GET /v1/models` → 200，26 个模型。
  - `GET /v1/vericarry/env` → 200，`database.schema_version=69`、`available=true`，
    `engine_ledger.realpath=/Users/mr.simi/.vericarry/bin/llama-server`。
  - `GET /v1/vericarry/is/status` → 200，`schema_match=true`、`declared_schema_version=69`、
    `corrupt_objects=0`、`dangling_references=0`、`turn_digests=11044`、
    `settlement_summaries=2783`、`preflight.ok=true`。
  - `~/.vericarry/bin/llama-server --version` 可执行（既有安装：`0.7.0-dev build 1, commit 0878f7c`）。
- **默认引擎清单迁移**：启动后 `~/.vericarry/manifests/engine-recipes.json` 于 17:18:52 被改写，
  `llama.cpp` 条目已无 `pinnedRef`（旧内置默认 pin 已迁移为上游跟随）。
- **trace 读数**（`~/.vericarry/logs/native_mlx_trace.log`）：`[READY]` 在 `17:18:43.826`；
  从该行到 21:22:21 共 972 行，标签计数含 `PROTOCOL` 111、`DIGEST_PREFIX` 79、`PREFIX_SHAPE` 46、
  `CONTRACT` 41、`INGRESS_IR` 41、`ADMIT` 41、`LC` 41、`IS_PHASE` 38、`IS` 38、`PERF` 38、
  `PROMPT_SHAPE` 38、`DIGEST_BOUNDARY` 38、`DIGEST_COMPACTION` 38、`DIGEST_SPAN` 38、
  `ELEMENT_PREFIX` 38、`SHAPE` 38、`RENDER_SHAPE` 38、`ROUND_ADOPT` 35、`DETACH` 35；
  `ERROR` **0**、`REJECT` **0**。
  - 前缀追加：`RENDER_SHAPE action` = append 35 / first 1 / keep_turn 5 / diverged 3 /
    same_pair 36；diverged 均伴随新的 digest 就地折叠改写（`DIGEST_SPAN folded` 增长）。
  - Digest 替换：`gate=1` 39 次，`substituted=1` 39 次；`DIGEST_COMPACTION` 39 次。
  - 工具腿折叠：`ELEMENT_PREFIX` 38 次，`rule=v3` 39 次，`legs_replaced` 15（25 次）/ 16（14 次）。
- **构建与测试**：`xcodebuild build-for-testing`（`-derivedDataPath .build/ci-p0-p1`，关覆盖率）PASS；
  `swift build --build-tests` PASS；`swift test --filter EngineRecipeTests` **15 / 0**；
  隔离跑 `DigestPrefixSubstitutionTests` 四套件（tag `phase6-digest-split`）**59 tests / 0 skipped / 0 failures**
  （`passed=false` 仅因安装版实例并发写真实根目录 + `isolation_cache_used_by_app=false`，
  `test_execute_succeeded=true`、`no_failures=true`）。
- 此前阶段拆分提交的验证记录：ESIS 六套件 93/0、InfoLoop 五套件 74/0（见各自提交信息）。

## 未证 / 边界

- 发布后的跨平台便携资产（Windows / Linux）需由发布事件触发的 CI 重建并附到 Release；本机只验证
  macOS DMG，未在真实 Windows / Linux 机器上安装。
- 未做全新机器零配置首启与第三方环境；ad-hoc 签名、未公证，首次打开仍需在
  「系统设置 → 隐私与安全性」放行。
- 本次未在实机上触发 llama.cpp 的“升级”整轮重编译：默认清单已迁为上游跟随，但
  `~/.vericarry/bin/llama-server` 仍是旧的锁定构建（commit 0878f7c），需点击“升级”才会克隆并编译上游最新。
- 隔离验证 `passed=false` 的非干扰项未在“无并发安装版运行”条件下重取；完整隔离验收仍以 CI 为准。
