# VeriCarry v2.2.8 (build 46) 打包记录

**性质**：本轮打包与本机实机验证的读数，不是推断。每条写明已证/未证。

## 产物

| 项 | 值 |
| --- | --- |
| DMG | `VeriCarry-v2.2.8-46-4b67f5f6.dmg` |
| 大小 | 23,685,452 bytes |
| DMG SHA-256 | `bce97071b8f480c9be80473651148dbc9e57ffec167b610a3314f288dfb3dff1` |
| 版本 | CFBundleShortVersionString 2.2.8 / CFBundleVersion 46 |
| DMG 内可执行文件 SHA-256 | `4b67f5f6d74fba2a0b26004d6b12c5180dba53332cbd51538a69294f31049cd4`（擦除路径并 adhoc 重签后计算，与文件名一致） |
| 签名 | adhoc（flags=0x2，TeamIdentifier 未设置），未公证 |

## 源码身份

- 分支 `main`，打包提交 `f5408324`（`chore(release): bump build to 46`），其父 `c74e20ae`
  （`docs(code-map): refresh snapshot to main @ db176d0b`）。
- 相对 `origin/main`（`0faa8062`）本地领先 18 个提交，**尚未推送**。
- 版本 bump：`CURRENT_PROJECT_VERSION` 45 → 46（`MARKETING_VERSION` 仍 2.2.8）。
- 构建：`tools/make_release_dmg.sh`（自建 Release，`ENABLE_CODE_COVERAGE=NO CLANG_COVERAGE_MAPPING=NO`，
  derivedData `build/release`）。

## 这一版是什么（build 45 之后 17 个提交）

全部是外部评审清单驱动、声明行为不变的重构，加文档刷新：

- **NativeMLX 生成主流程分阶段**：`admitGenerationRequest` / `acquireGenerationSession` /
  `consumeGenerationStream` / `finalizeCancelledGeneration` / `finalizeCompletedGeneration`
  （`76ab46c9`、`46d8875f`，主函数 1,046 → 334 行）。
- **HTTPServerChatInfo.prepareInfoTurn 阶段化**：resolution / adoption / render（`4175ef6e`）。
- **InfoLoop 检索文本匹配**拆出 `InfoLoopTextMatcher`（`16379406`）。
- **TurnDigestScheduler 话题语义队列**拆出 `TurnDigestTopicQueue`（`763092d1`）。
- **ExecutionStateGraph SwiftUI 视图**搬到 `ExecutionStateGraphView.swift`（`4ba88b15`）。
- **LOCALB 配对**按类型拆成 Types / Codec / Proof / Coordinator，并先固定字节夹具测试
  （`b7729c6d`、`e1c45ecd`）。
- **Service.swift** 拆出 `BackendConfig+Llama.swift`（llama.cpp 参数构建）与
  `Service+ModelCatalog.swift`（模型目录）（`acbb1ee0`）。
- **Settings.swift** 按领域拆成 `Settings+Rooms` / `+InformationSpace` / `+CloudAPI` /
  `+ModelCatalog` 四个扩展文件（`db176d0b`）。
- **测试修复**：Windows 并发文件替换用例改用平台替换助手（`0faa8062`）。
- **文档快照**：`docs/code-map` 重算到 `db176d0b`（308 文件 / 110,541 行；`e507c26b`、`c74e20ae`）。

## 已验证（本机）

- 打包核对：`hdiutil verify` → VALID；挂载后 `codesign --verify --deep --strict` 通过
  （`flags=0x2(adhoc)`、`TeamIdentifier=not set`）；包内 `CFBundleVersion` 读回 46；
  `VeriCarry.app` 24 个文件、无 sqlite / jsonl / log；`redact_binary_paths.py` 对本地主目录前缀
  与本机用户名各 3,166 处等长擦除（`size 74,958,000 -> 74,958,000`），`leftover forbidden literals: none`，
  随后 adhoc 重签。
- 装机：`tools/install_dmg.sh` 把 build 46 换入 `/Applications/VeriCarry.app`
  （SHA-256 前 8 位校验 `4b67f5f6`），旧包留在
  `/Applications/VeriCarry.app.bak-20261219-235032`；新进程 PID 59981 监听 `*:8000`；
  落位后二进制 SHA-256 为 `4b67f5f6d74fba2a0b26004d6b12c5180dba53332cbd51538a69294f31049cd4`，与卷内一致。
- **安装版真实请求**（对 `127.0.0.1:8000`）：
  - `GET /v1/models` → 200（`local`、`auto` 与云端模型 id 列表，如 `deepseek-v4.1-flash-1214`）。
  - `POST /v1/vericarry/search`（`{"query":"VeriCarry","limit":3}`）→ 200、`status=settled`、
    `index=fts5-trigram`、`candidates_examined=294`、`reused=false`、brief 可读（6,559 字）。
  - `GET /v1/vericarry/is/object?id=object:6bf0e021…` → 200、`verified=true`、`payload_size=2301`、
    `created_order=81383`。
  - `POST /v1/vericarry/es/consume`（新问题探针）→ 200、`status=miss`、`candidate_found=false`。
  - `GET /v1/vericarry/is/status` → 200、`objects=82626`、`index_entries=105562`、`schema_version=69`、
    `preflight` 四项全 ok；`GET /v1/vericarry/env` → 200。
  - `POST /v1/responses`（`model=deepseek-v4.1-flash-1214`，`stream=false`）→ 200、`status=completed`、
    `error=null`、`usage` input 732 / output 85；未知模型探针 `model=no-such-model-xyz-999` → **404**
    `Unknown model "no-such-model-xyz-999": not a local model, and no configured cloud provider lists it`。
- **trace 读数**（`~/.vericarry/logs/native_mlx_trace.log`）：build 46 的 `[READY]` 行在
  `23:50:33.971`；其后 251 行，标签读数含 `CLOUD_ROUTE` 26、`PROTOCOL` 20、`DIGEST_PREFIX` 20、
  `PREFIX_SHAPE` 16、`CONTRACT` 12、`INGRESS_IR` 11、`ADMIT` 11、`ELEMENT_PREFIX` 9、`SHAPE` 9、
  `ROUND_ADOPT` 7、`DIGEST_COMPACTION` 7、`DIGEST_SPAN` 7、`RENDER_SHAPE` 7、`SETTLE_SKIP` 7；
  其中 `DIGEST_PREFIX substituted=1`、`ELEMENT_PREFIX elements=130 replaced=141 legs=129 legs_replaced=11`、
  `RENDER_SHAPE action=append lcp=346` 各一条（会话 `01a284fb-06a`）；唯一 `[REJECT]` 就是上面刻意发起的
  `no-such-model-xyz-999` 404 探针，无 `ERROR` 行。

## 未证 / 边界

- 未推送这 18 个提交，未上传 GitHub Release，也未重新打包 Windows / Linux 便携资产。
- 未做全新机器零配置首启与第三方环境；未公证，首次打开仍需在「系统设置 → 隐私与安全性」放行。
- 未跑完整 `xcodebuild test` 套件（源码侧验证记录见 [验收证据索引](../ACCEPTANCE_EVIDENCE.md)：
  `xcodebuild build` PASS、`swift build` PASS；`ServiceHostFallbackTests` 整类 1/2 失败为既有基线）。
- 本轮 `POST /v1/responses` 走云端 API 路由（`deepseek-v4.1-flash-1214`），未触发本机 MLX 模型。
