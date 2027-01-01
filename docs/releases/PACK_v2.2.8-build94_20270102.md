# VeriCarry v2.2.8 (build 94) 打包记录

**性质**：本轮打包与本机实机验证的读数，不是推断。每条写明已证/未证。

**状态**：`main` 上的发布构建记录。**打包时点** `main` 在 `d1d3e656`
（`chore(release): bump build to 94`）。本次同窗发版：tag `v2.2.8-94`，GitHub Release
资产见 `RELEASE.md`。当前发布状态一律以 git 历史、远端与 `RELEASE.md` 为准。

## 产物

| 项 | 值 |
| --- | --- |
| DMG | `VeriCarry-v2.2.8-94-e0005f9a.dmg` |
| 大小 | 23,971,000 bytes |
| DMG SHA-256 | `161c8c82b0d04942b01e328a2aa29db047e2631be2cb71a4414b570deece4f51` |
| 版本 | CFBundleShortVersionString 2.2.8 / CFBundleVersion 94 |
| DMG 内可执行文件 SHA-256 | `e0005f9a32c5c21aca8d35f7606966696a222b3a8d66c007c52a7d53fdef0ac7`（擦除路径并 adhoc 重签后，与文件名 8 位一致） |
| 签名 | adhoc（flags=0x2(adhoc)；TeamIdentifier 未设置），未公证 |
| 包内文件 | 24 个，不含 sqlite / jsonl / log |

## 源码身份

- 分支 `main`，打包基点 `d1d3e656`（build 91 的 tag `v2.2.8-91` 之后 34 个提交）：
  2027-01-01 的静态代码审核经九轮修复—复核收口（`4a25c0a3` … `ac577355`），加上
  GGUF/llama.cpp 第二载体（`tool_choice` 透传与运行时治理）、三层统一实验的证据桥、
  IS 消费协议 v20（build 92）与 `ESISRefinement` 文件拆分（build 93）。

  | commit | 内容 |
  | --- | --- |
  | `403d798a` | IS 消费协议 v20：删除内置第 6 条外部咨询并重排编号（build 92） |
  | `96789768`、`8a17da65` | 产品证据桥与 review-entry 证据状态表；GGUF 证据哈希说明指向研究仓勘误 |
  | `5009e8ca` | `ESISRefinement.swift` 拆成职责文件（纯重构，行为不变） |
  | `3f3d7597` | `chore(release): bump build to 93` |
  | `3bc99f08` … `c990373e` | 三层统一实验（build 93）从 Attempt 1 到 Attempt 11（21/21 PASS）：`three_layer_probe.py` 脚本化、重启断言 fail-closed |
  | `5954d9b9` | build 93 打包记录去掉字面的本机绝对路径/用户名并刷新 manifest |
  | `ef6f5b0b`、`5a81bc19`、`4ce2d3ca` | GGUF/llama.cpp 载体链预注册与两轮 Attempt：Attempt 2 23/23 PASS（Attempt 1 FAIL 保留） |
  | `4a25c0a3` | 审核发现：配置前置条件（`tuning.maxConnections <= 0` 不再触发 `RequestLimits.production` trap）、采样参数浮点域 clamp、id 控制字符；附 `RequestInputHardeningTests` |
  | `c7778ec9` | `tool_choice` 透传给 llama.cpp，契约不被满足时 fail closed |
  | `c42a5164` | Oversized `maxTokens` 夹取、布尔采样参数不再误读、cancel/grant 测试去抖、打包记录本机路径擦除 |
  | `9c550916` | 一审遗留五条：编码失败 trace、`ISContextLedger` 锁外持久化、迁移后 store 缓存、下载参数加引号、工具查找 system-first |
  | `be385c2d` | `max_tokens` 在请求边界夹取、Anthropic frame 编码失败不再静默、只投递被点名的工具调用、缓存 store 重新校验 |
  | `d5aaeaf0` | Anthropic `encodeFailed` 有消费者；GGUF 侧 `deliversToolCall` 与 `policyDenied` 治理记录；缓存 store 监听 freelist |
  | `f88bd682` | GGUF 工具治理补齐（`generate` 开头 `pruneExpired()`、成功后 `observeToolResults` 只对 pending id 调 `resultObserved`）；frame 失败可注入；不再相信失败的缓存读 |
  | `2e0a828c` | GGUF `resultObserved` 一把锁内完成（新增 `ignoreIfNotAwaiting`）；`reportOrphans` 移到 `engine.stop()` 之后；frame 失败钩子只在 debug |
  | `9e829054` | 先 drain 被取消的生成再扫孤儿；把“静默”旗标改名说清楚它做什么 |
  | `f46fb0ff` | GGUF drain 加 5s 超时（`DrainGate` 首胜）；in-flight 以 UUID 为键带 `requestId`；store 探针加节流 |
  | `c5198f4f` | `cancelAll` 之后保持会话存活，只有完整 drain 后才扫孤儿 |
  | `ac577355` | 路径上没有文件时，不再相信缓存的 store 确认 |
  | `d1d3e656` | `chore(release): bump build to 94`（`CURRENT_PROJECT_VERSION` 93 → 94，`MARKETING_VERSION` 仍 2.2.8） |

## 已验证（本机）

- **打包**：`tools/make_release_dmg.sh`（自建 Release，`ENABLE_CODE_COVERAGE=NO`，
  `CLANG_COVERAGE_MAPPING=NO`）退出 0；`redact_binary_paths.py` 等长擦除
  `size 75,639,056 -> 75,639,056`（`/Users/` 与 `mr.simi` 各 3,222 处），
  `leftover forbidden literals: none`，随后 adhoc 重签；`hdiutil verify` → `checksum of
  "…VeriCarry-v2.2.8-94-e0005f9a.dmg" is VALID`；二进制里没有 `___profc_`（脚本先查再包）；
  卷内 version/build `2.2.8` / `94`；卷内可执行 SHA-256 `e0005f9a…def0ac7`（与文件名 8 位一致）；
  包内 `VeriCarry.app` 24 个文件，sqlite / jsonl / log 0 个；`codesign -dv` → `Signature=adhoc`、
  `TeamIdentifier=not set`。
- **装机**：本轮**未**重装 `/Applications`——现存装机件仍是 build 93（PID 1161 运行中，
  `GET /health` → 200 `{"model":"local","status":"ok"}`）。build 94 只做了卷内验证，
  没有装机件读数。
- **CI**：见下节。

## CI

- CI 的 macOS 车道跑在 GitHub 托管 **`xcode-27`** runner 上（`.github/workflows/ci.yml` 里 5 个
  job 的 `runs-on: xcode-27`：`Transcript collection package (macos-26)`、`LOCALB core package tests`、
  `macOS P0/P1 HTTP and MCP tests`、`macOS targeted tests (supported toolchain)`、
  `macOS answer-reuse regressions (isolated)`）。
- 已知特性：`xcode-27` 车位紧张时，job 排队满 15 分钟会被 GitHub 标成 `cancelled`
  （不是测试失败，也不需要改代码）；`gh run rerun --failed` 重跑至获配即可。
  2027-01-01 的 push run `53164894698`（head `ac577355`）就是 attempt 1–3 均因该原因
  `cancelled`，attempt 4 获配后 12 success + 1 skipped 全绿。
- 本构建 push run `53180994609`（head `d1d3e656`）attempt 3 completed success（12 success + 1 skipped）：
  attempt 1 有 3 条 macOS job 因 `xcode-27` 未获配 `cancelled`（LOCALB core package tests、
  VeriCarryRuntime contract tests、macOS targeted tests），attempt 2 剩 contract tests 再 `cancelled`，
  attempt 3 获配后全绿；release 事件 run 见 RELEASE_NOTES 第三十二节。

## 未证 / 边界

- 未在装机件 94 上发真模型请求；本轮改动由 CI 与隔离测试覆盖。
- Windows / Linux 便携资产由 `release: published` 车道（`portable-release-assets`）上产，
  本记录不含它们的读数。
- 本轮未在本机重跑 `xcodebuild` 隔离测试套件与 `swift test`，测试读数以 push CI 为准。
- ad-hoc 签名、未公证；首次打开需在「系统设置 → 隐私与安全性」放行。
