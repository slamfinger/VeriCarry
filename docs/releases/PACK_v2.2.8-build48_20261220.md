# VeriCarry v2.2.8 (build 48) 打包记录

**性质**：本轮打包与本机实机验证的读数，不是推断。每条写明已证/未证。

## 产物

| 项 | 值 |
| --- | --- |
| DMG | `VeriCarry-v2.2.8-48-3b535b99.dmg` |
| 大小 | 23,736,389 bytes |
| DMG SHA-256 | `e9b97b7f3447dd89a4e2e0ae48a8ea7a896027f9d0119574f923faac78de306d` |
| 版本 | CFBundleShortVersionString 2.2.8 / CFBundleVersion 48 |
| DMG 内可执行文件 SHA-256 | `3b535b99bb66b2910e9e904a083a6059e34682732da6ee1396d8c02d6e84640d`（擦除路径并 adhoc 重签后计算，与文件名一致） |
| 签名 | adhoc（flags=0x2，TeamIdentifier 未设置），未公证 |

## 源码身份

- 分支 `main`，打包提交 `cd84d41b`（`chore(release): bump build to 48`），其父 `d8b75f12`
  （`docs: refresh code-map snapshot, acceptance evidence and release manifest`）；
  打包时 `origin/main` 为 `d8b75f12`，本地领先 1 个提交（随后随发布提交推送）。
- 版本 bump：`CURRENT_PROJECT_VERSION` 47 → 48（`MARKETING_VERSION` 仍 2.2.8）。
- 构建：`tools/make_release_dmg.sh`（自建 Release，`ENABLE_CODE_COVERAGE=NO CLANG_COVERAGE_MAPPING=NO`，
  derivedData `build/release`）。

## 这一版是什么（build 47 之后 4 个提交）

- **NativeMLX 完成规则抽出**（`38d1fea5`）：`finalizeCompletedGeneration` 的 fail-closed stop-reason
  表、诊断路由标签与每轮完成 trace 行搬到 `NativeMLXCompletion.swift` 的纯值函数；行为、日志格式
  与字段顺序不变；新增 `NativeMLXCompletionRulesTests` 固定映射与最小/完整 trace 行。
- **Digest 前缀门失败原因测试**（`3c534104`）：新增两个 HTTP 测试关闭 `ledger_gap`
  （最高轮之下缺 turn index）与 `l3_source_budget`（压缩检查点的 carrier brief 无法构建），
  以及三个保留 brief 的拒绝输入纯测试；删掉 `source-parse` 门里不可达的死三元表达式，
  失败关闭判定不变。
- **文档快照与验收证据**（`d8b75f12`）：`docs/code-map` 重算到 main @ `3c534104`
  （309 文件 / 110,790 行；Engine 16 / 6,837，Wire 16,847）；验收证据记录完成规则抽出、
  Digest 门原因审计与全绿 CI run `50521278535` 及其下载的 build 47 win/linux 产物；
  release manifest 重导出（730 输入）。
- **版本 bump**（`cd84d41b`）：`CURRENT_PROJECT_VERSION` 47 → 48。

构建 42–47 的累积改动见各自打包记录；
[`PACK_v2.2.8-build47_20261220.md`](PACK_v2.2.8-build47_20261220.md)、
[`PACK_v2.2.8-build46_20261219.md`](PACK_v2.2.8-build46_20261219.md) 等。

## 已验证（本机）

- **打包核对**：`hdiutil verify` → VALID；挂载后 `codesign --verify --deep --strict` 通过
  （`flags=0x2(adhoc)`、`TeamIdentifier=not set`）；包内 `CFBundleVersion` 读回 48；
  `VeriCarry.app` 24 个文件、无 sqlite / jsonl / log；`redact_binary_paths.py` 对本地主目录前缀
  与本机用户名各 3,168 处等长擦除（`size 74,982,208 -> 74,982,208`），
  `leftover forbidden literals: none`，随后 adhoc 重签。
- **装机**：`tools/install_dmg.sh VeriCarry-v2.2.8-48-3b535b99.dmg` 把 build 48 换入
  `/Applications/VeriCarry.app`（SHA-256 前 8 位校验 `3b535b99`），旧包留在
  `/Applications/VeriCarry.app.bak-20261220-133113`；新进程 PID 11844 监听 `*:8000`；
  落位后二进制 SHA-256 为
  `3b535b99bb66b2910e9e904a083a6059e34682732da6ee1396d8c02d6e84640d`，与卷内一致。
- **安装版真实请求**（对 `127.0.0.1:8000`）：
  - `GET /v1/models` → 200（26 项，含 `local`、`auto`、`decision-model` 与云端模型 id）。
  - `POST /v1/vericarry/search`（`{"query":"VeriCarry","limit":2}`）→ 200、`status=settled`、
    `index=fts5-trigram`、`candidates_examined=326`、`reused=false`、items 2。
  - `GET /v1/vericarry/is/status` → 200、`object_count=82865`、`index_entries=105886`、
    `turns_without_digest=0`、`db_writable=true`、`preflight.ok=true`。
  - `POST /v1/vericarry/es/consume`（新问题探针）→ 200、`status=miss`、`candidate_found=false`。
  - `POST /v1/responses`（`model=deepseek-v4.1-flash-1214`，`stream=false`）→ 200、
    `status=completed`、`error=null`、usage input 732 / output 15；未知模型探针
    `model=no-such-model-xyz-999` → **404**
    `Unknown model "no-such-model-xyz-999": not a local model, and no configured cloud provider lists it`。
- **trace 读数**（`~/.vericarry/logs/native_mlx_trace.log`）：build 48 安装后的 `[READY]` 行在
  `13:31:14.832`；从该行到探针结束共 183 行，标签计数含 `CLOUD_ROUTE` 25、`PROTOCOL` 18、
  `DIGEST_PREFIX` 12、`CONTRACT` 8、`PREFIX_SHAPE` 8、`INGRESS_IR` 7、`ADMIT` 7、`LC` 7、
  `IS_PHASE` 6、`IS` 6、`PERF` 6、`ROUND_ADOPT` 6、`PROMPT_SHAPE` 6、`DIGEST_BOUNDARY` 6、
  `DIGEST_COMPACTION` 6；`reuseMiss` **0**、`ERROR` **0**；窗口内 `[REJECT]` 1 条，
  为本轮刻意发起的未知模型 404 探针，不是回归。
- **构建与测试**：`xcodebuild build-for-testing`（`-derivedDataPath build/test`，关覆盖率插桩）PASS；
  `tools/run_isolated_tests.sh`（`--allow-running-instance`，因安装版实例仍在运行）
  **989 tests / 19 skipped / 0 failures**；测试执行成功且无失败，
  `passed=false` 仅因并发安装版写真实根目录导致 noninterference 检查不通过
  （`test_execute_succeeded=true`、`no_failures=true`）。

## 未证 / 边界

- 发布后的跨平台便携资产（Windows / Linux）由发布事件触发的 Open Source CI
  `Attach portable packages to the release` 行构建并附到同一 Release；本机只验证 macOS DMG，
  未在真实 Windows / Linux 机器上安装。
- 未做全新机器零配置首启与第三方环境；ad-hoc 签名、未公证，首次打开仍需在
  「系统设置 → 隐私与安全性」放行。
- 本地模型本次未重跑完整的冷/暖多轮实机对照；build 48 的本地 MLX 代码路径相对 build 47
  只有完成规则抽出的纯逻辑搬家（行为不变），build 47 的实机读数见其打包记录。
