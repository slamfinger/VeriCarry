# VeriCarry v2.2.8 (build 70) 打包记录

**性质**：本轮打包与本机实机验证的读数，不是推断。每条写明已证/未证。

**状态**：`main` 上的本机候选构建记录。**打包时点** `main` 在 `b423ddbb`
（`chore(release): bump build to 70`），其前 `84fbcb54`。打包时点未打 tag，本轮
**不发版**（未打 tag、未建 GitHub Release）；当前发布状态一律以 git 历史、远端与
`RELEASE.md` 为准。

## 产物

| 项 | 值 |
| --- | --- |
| DMG | `VeriCarry-v2.2.8-70-8049734f.dmg` |
| 大小 | 23,613,652 bytes |
| DMG SHA-256 | `eb00394eda6a7e8db0c9ad89a97d717dbe9a68540694c0a1a3569d5691221d52` |
| 版本 | CFBundleShortVersionString 2.2.8 / CFBundleVersion 70 |
| DMG 内可执行文件 SHA-256 | `8049734f6bab93f575208d27f4ff6ff58dcf5402e5b3f02831ba2caef336d315`（擦除路径并 adhoc 重签后，与文件名 8 位一致） |
| 签名 | adhoc（flags=0x10002 adhoc,runtime；TeamIdentifier 未设置），未公证 |
| 包内文件 | 24 个，不含 sqlite / jsonl / log |

## 源码身份

- 分支 `main`，基点 `1d120d42`（build 69 之后的最后一次功能提交）。相对 build 69 的改动：

  | commit | 内容 |
  | --- | --- |
  | `f41d0c00` | 撤除 `/v1/responses` 上 VeriCarry 自造的 7 个续接/消费扩展字段（`previous_es_state_id`、`continuation_settle`、`result_contract`、`settlement_consumption`、`recompute_policy`、`idempotency_key`、`consumer_es_state_id`）与三条头前拒绝终端（422 `INPUT_ADMISSION_REFUSED`、501 `SETTLEMENT_UNSUPPORTED_ON_STREAM`、501 `SETTLEMENT_CONSUMPTION_UNSUPPORTED_ON_STREAM`）；删 `HTTPServerResponsesCont.swift`、`ResponsesContPayloads.swift`、`Protocol/Continuation/`（仅留 `BranchLifecycle.swift`）；`InformationTurnProducer.swift` 移到 `Protocol/Wire/`；删 Backend 四个续接 handler、`RuntimeAuthorityStatus`、bootstrap 的 `execution_continuation` 能力块、`ContinuationRequestBinding`、`ProducerIdentity.recoverForCont/consumeSettle`；`usesLocalSnapshotFeatures` 只剩 `fork_from_branch`；11 个钉住该面的测试套件删除/裁剪。字段现在按未知字段 trace 后忽略 |
  | `26d4cc96` | 重导 `release/release-inputs-v2.2.x.json`（775 inputs / 7 exclusions / 782 candidates） |
  | `84fbcb54` | 修 Release audit：`docs/knowledge/ruling-landings.tsv` 的 R-16 行从已删文件改锚 `docs/AGENT-ACCESS.md` §3.6 注 |
  | `b423ddbb` | `chore(release): bump build to 70`（`CURRENT_PROJECT_VERSION` 69 → 70，`MARKETING_VERSION` 仍 2.2.8） |

- **这一版改的是什么**：owner 2026-12-27 裁定 —— 提示按 agent 原样透传，VeriCarry 在
  `/v1/responses` 上自造的续接/消费字段没有调用方，也没有理由保留其拒绝终端。字段与终端
  必须一起撤：只删终端会变成静默降级。保留：IS 路由（`/v1/vericarry/es/settle`、
  `/v1/vericarry/es/consume`）、IS 自动答案复用、RuntimeContract 里的结算消费/复用契约
  领域码、branch fork/delete、前缀内存池、`ExecutionStateGraph`；`root_ids` 仍是 IS 根集
  字段，不再被 C-scope 借用（此前 `/v1/responses` 只带 `root_ids` 会被判成 C-scope 而 422）。

## 已验证（本机）

- **源码与清单**（打包前，`/tmp/vc84` 干净工作树，HEAD `b423ddbb`）：
  `bash tools/open_source_audit.sh` → 0；`python3 tools/release_manifest.py check` →
  `PASS: release manifest complete -- 775 input(s), 7 exclusion record(s), 782 candidate(s) accounted`；
  `ruling_landings.py`（带研究账本交叉核对）→ `PASS`。
- **编译**：
  - `swift build`（根包全 target：VeriCarryHTTPServer / Headless / Tray / server）→ 成功。
  - `xcodebuild build-for-testing`（Debug，`build/test`，覆盖率关）→ `** TEST BUILD SUCCEEDED **`。
  - 隔离契约包（复制 RuntimeContract 源 + 测试，按 CI 口径）→ `778 tests / 0 failures`。
- **打包核对**：`tools/make_release_dmg.sh` 退出 0；`redact_binary_paths.py` 等长擦除
  `size 74,659,232 -> 74,659,232`，`leftover forbidden literals: none`，随后 adhoc 重签；
  `hdiutil verify` → `checksum of "…VeriCarry-v2.2.8-70-8049734f.dmg" is VALID`；
  `codesign -dv` 读回 `Signature=adhoc`、`flags=0x10002(adhoc,runtime)`、`TeamIdentifier=not set`；
  卷内 `Info.plist` 为 `2.2.8` / `70`；卷内可执行 SHA-256 以 `8049734f` 开头（见上表全量），与文件名 8 位一致；
  包内 `VeriCarry.app` 共 24 个文件，sqlite / jsonl / log 0 个；DMG 大小 23,613,652 bytes，
  SHA-256 `eb00394e…221d52`。
- **装机**：`tools/install_dmg.sh VeriCarry-v2.2.8-70-8049734f.dmg` 读回 `卷内: v2.2.8 (70) 8049734f`，
  输出 `已装 v2.2.8 (70) 8049734f 并已启动；旧包留在 /Applications/VeriCarry.app.bak-20261228-012738`。
  落位后：`CFBundleVersion` 70、可执行 SHA-256 前 16 位 `8049734f6bab93f5`、进程 PID 93557；
  家目录 trace 记 `ℹ️ [READY] http://127.0.0.1:8000/v1 host=informationSpace`（01:27:39.103）；
  `GET /v1/models` → 200，`GET /v1/vericarry/is/status` → 200。

### 真模型实证（装机件 build 70，本机 MLX 载体）

先经 `POST /v1/vericarry/models/load {"id":"ornith-ai/Ornith-1.5-35B-A3B-MLX-4bit"}` → 202，
trace 记 `[ENGINE] switch from=none to=ornith-ai/Ornith-1.5-35B-A3B-MLX-4bit engine=mlx
cold_prefill=required`（01:29:29）与 `NativeMLX ready: model=… port=8000`（01:29:42）；
`GET /v1/models` 的 `local` 条目 `state=loaded`、`backend=NativeMLX`、`architecture=qwen3_5_moe`、
`context_length=131072`、`capabilities.toolCalling=supported`、`capabilities.streaming=supported`。

1. **流式 `/v1/responses` 真生成**：`{"model":"local","stream":true,"input":"Reply with exactly the single word: PING-70"}`
   → 200，19.66 s（冷这次 prefill：`[MLX] prefill 2650/2650`、`ttft=18599ms`、`tps=47.6`），
   16 个 SSE 事件，`response.completed.status=completed`、`model=ornith-ai/Ornith-1.5-35B-A3B-MLX-4bit`、
   `usage={input_tokens:2650, output_tokens:5}`，文本 `PING-70`。同轮 trace 见
   `[IS] contextInject … bytes=4192`、`[DIGEST_PREFIX] … substituted=1 messages=2`、
   `[ELEMENT_PREFIX] elements=0 … legs=0`、`[SHAPE] … inject=1+4194B folded=0 legs=0`、
   答后 `[DIGEST_WARM] … wrote=1`（摘要落库）。
2. **带被撤 7 字段的同一请求**：把 `previous_es_state_id`/`continuation_settle`/`result_contract`/
   `settlement_consumption`/`recompute_policy`/`idempotency_key`/`consumer_es_state_id` 全带上
   → **200**（0.78 s，**非** 422/501），文本同为 `PING-70`，`usage` 全 0。trace 记
   `[PROTOCOL] responses_extra_fields ignored=["consumer_es_state_id", "continuation_settle",
   "idempotency_key", "previous_es_state_id", "recompute_policy", "result_contract",
   "settlement_consumption"]`，随后 `[IS_REUSE] settlement=0C64B0B9-8BE demand=593d052603bf
   state=chat-4de5f22 model_calls=0` —— **零模型调用命中结果复用**（上一轮完成的答案已被结算，
   同题重问直接复用）。即：字段撤除后是「trace 后忽略」，结果复用照常工作。
3. **响应带 tools + 强制 `tool_choice=ping`（非流式）**：200 completed，
   `output=[{type:"function_call", name:"ping", arguments:"{\"value\":70}"}]` —— 工具调用正常。
4. **多轮 + 历史工具腿**（`function_call` + `function_call_output` + 新问句）：200 completed，
   文本 `FOLD-70`；trace `[MLX] sessionAdopt … transfer history=3 incoming=5 delta=2`、
   `reuse=true cacheTokens=3286 cacheHitTokens=3286 cacheEff=0.63 mode=prefix` —— 前缀复用正常。
5. **`/v1/chat/completions` 真生成**：非流式 → 200 `CHAT-70`（3.05 s）；流式 → 200，6 个 chunk，
   文本 `CSTREAM-70`。
6. **`root_ids` 不再误伤**：`/v1/responses` 带 `"root_ids":["owner:r1"]`，非流式 → 200 `ROOT-70`；
   流式 → 200 completed、13 事件、`ROOTS-70`（撤除前该形状会被判成 C-scope：流式 422、
   非流式进 managed 分支）。
7. **IS 路由仍可用**：`POST /v1/vericarry/search {"query":"IS 消费协议","limit":2}` → 200
   `status=settled`，返回 `note:contract:B2AA6225-…` 等条目。
8. **同机真实会话（另一窗正在跑的 agent 会话，build 70 上）**：trace 显示流水线全在运转 ——
   `[DIGEST_PREFIX] … gate=1 anchored=15 covered=15 ledger=17`、
   `[ELEMENT_PREFIX] … elements=182 replaced=23 legs=264 legs_replaced=9 bytes_in=53146 bytes_out=19427 total_in=293016 total_out=265552`、
   `[SHAPE] … folded=23 legs=264`、`[RENDER_SHAPE] … prev=582 cur=584 lcp=582 … action=append`
   （前缀追加）、`[CLOUD_OUTBOUND] wire=responses changed=102/484`、`[SETTLE_SKIP] wire=responses
   reason=tool_leg`。即 digest 替换、工具腿折叠、前缀追加、出站都在真实流量里跑。
- **CI**：push run [`52143695949`](https://github.com/slamfinger/VeriCarry/actions/runs/52143695949)
  （head `b423ddbb`）completed **success**：12 success + 1 skipped
  （`Attach portable packages to the release`）。本轮 macOS 车道一次获配 `xcode-27` runner，
  `macOS P0/P1 HTTP and MCP tests`、`macOS targeted tests`、`macOS answer-reuse regressions (isolated)`、
  `VeriCarryRuntime contract tests (isolated source target)` 全 success；此前同一树
  （head `84fbcb54`，run `52133272108`）的 attempt 1–3 里这五件 macOS 车道因 `xcode-27`
  hosted runner 未获配被 cancelled（不是失败）。

## 未证 / 边界

- **未发版**：未打 tag、未上传 GitHub Release、未产 win/linux 便携资产；本记录只覆盖本机 DMG。
- 真模型实证只用本机 MLX 载体（Ornith-1.5-35B-A3B-MLX-4bit）；GGUF/llama.cpp 与云端上游
  在本轮装机件上未发真模型请求（其路由/代码路径无改动，CI 与单测覆盖）。
- 流式 Responses 的「续接行追加」因果探针用例（原 `ResponsesContinuationRealModelE2ETests`）
  已随续接面删除，本轮不再有该探针；改用第 4 条多轮工具腿前缀复用读数替代。
- 未做全新机器零配置首启；ad-hoc 签名、未公证。
- 装机/引擎切换会重建 listener（约 2 s 窗口），期间的连接由客户端重试；本轮装机时正在跑的
  另一会话各断过一条流（trace 记 `peerClosed` + 客户端重发成功）。
