# VeriCarry v2.2.8 (build 47) 打包记录

**性质**：本轮打包与本机实机验证的读数，不是推断。每条写明已证/未证。

## 产物

| 项 | 值 |
| --- | --- |
| DMG | `VeriCarry-v2.2.8-47-4f58f9a3.dmg` |
| 大小 | 23,734,214 bytes |
| DMG SHA-256 | `cdd51130e370c33ae85101bbda0cbef70f17aa844c505ad77eba2a1f81455f9c` |
| 版本 | CFBundleShortVersionString 2.2.8 / CFBundleVersion 47 |
| DMG 内可执行文件 SHA-256 | `4f58f9a3aafa17a44f43bb2a06e831f964e2b74e8d64d784858e3d1ea508cba6`（擦除路径并 adhoc 重签后计算，与文件名一致） |
| 签名 | adhoc（flags=0x2，TeamIdentifier 未设置），未公证 |

## 源码身份

- 分支 `main`，打包提交 `660891cd`（`chore(release): bump build to 47`），其父 `d25d299e`
  （`fix(mlx): drop the model's leading ellipsis placeholder from streamed answers`）。
- 相对 `origin/main`（`0faa8062`）本地领先 23 个提交，**尚未推送**（本轮以 PR 推送）。
- 版本 bump：`CURRENT_PROJECT_VERSION` 46 → 47（`MARKETING_VERSION` 仍 2.2.8）。
- 构建：`tools/make_release_dmg.sh`（自建 Release，`ENABLE_CODE_COVERAGE=NO CLANG_COVERAGE_MAPPING=NO`，
  derivedData `build/release`）。

## 这一版是什么（build 46 之后 2 个提交）

build 46 实机 trace 里读到的两条本地 MLX 缺陷修复：

- **元素折叠形态入账，消除第二次冷 prefill**（`fdbbdddd`）：`finalizeCompletedGeneration`
  过去把生成的助手回复原文写进 `managed.history`，而下一轮请求渲染客户端回显时同一元素被
  `TurnDigestText.elementDigest` 折叠成摘要（实测 build 46：index 21 stored 335 字 vs
  incoming 272 字），连续性前缀门判 `reuseMiss prefix=false`，整段 18,628 token 重建冷 prefill。
  现在 `TurnDigestRendering.foldedElementText` 是唯一纯规则，渲染与引擎入账共用，同一回复
  两边落在同一串字节上。
- **丢弃模型自发的开头 `...` 占位符**（`d25d299e`）：无正文只发工具调用的回合，模型自己会
  输出 `...`（build 46 实测 `rawB=3`，落账与回显里都是 `...`）。`AnswerPlaceholderFilter`
  （`StreamTokenFilter.swift`）在流层丢弃独立的开头省略号行，`NativeMLX.consumeGenerationStream`
  经它过滤，客户端与对话账本都不再看到这个 stub；正文开头的普通文本首块直通，行内 `...` 保留。

其余 20 个提交是 build 46 已记录的评审驱动重构与文档刷新（见 build 46 打包记录）。

## 已验证（本机）

- 打包核对：`hdiutil verify` → VALID；挂载后 `codesign --verify --deep --strict` 通过
  （`flags=0x2(adhoc)`、`TeamIdentifier=not set`）；包内 `CFBundleVersion` 读回 47；
  `VeriCarry.app` 24 个文件、无 sqlite / jsonl / log；`redact_binary_paths.py` 对本地主目录前缀
  与本机用户名各 3,166 处等长擦除（`size 74,979,824 -> 74,979,824`），`leftover forbidden literals: none`，
  随后 adhoc 重签。
- 装机：`tools/install_dmg.sh` 把 build 47 换入 `/Applications/VeriCarry.app`
  （SHA-256 前 8 位校验 `4f58f9a3`），旧包留在 `/Applications/VeriCarry.app.bak-20261220-004646`；
  新进程 PID 67472 监听 `*:8000`；落位后二进制 SHA-256 为
  `4f58f9a3aafa17a44f43bb2a06e831f964e2b74e8d64d784858e3d1ea508cba6`，与卷内一致。
- **安装版真实请求**（对 `127.0.0.1:8000`）：
  - `GET /v1/models` → 200（26 项，含 `local`、`auto`、`decision-model` 与云端模型 id）。
  - `POST /v1/vericarry/search`（`{"query":"VeriCarry","limit":2}`）→ 200、`status=settled`、
    `index=fts5-trigram`、`candidates_examined=316`、`reused=false`、items 2。
  - `GET /v1/vericarry/is/status` → 200、`object_count=82807`、`index_entries=105795`、
    `turns_without_digest=0`、`db_writable=true`、`preflight.ok=true`。
  - `POST /v1/vericarry/es/consume`（新问题探针）→ 200、`status=miss`、`candidate_found=false`。
  - `POST /v1/responses`（`model=deepseek-v4.1-flash-1214`，`stream=false`）→ 200、`status=completed`、
    `error=null`、usage input 737 / output 51；未知模型探针 `model=no-such-model-xyz-999` → **404**
    `Unknown model "no-such-model-xyz-999": not a local model, and no configured cloud provider lists it`。
- **修复 1（元素折叠入账 → 前缀复用）实机读数**（本地 MLX `ornith-ai/Ornith-1.5-35B-A3B-MLX-4bit`）：
  - 直连 `/v1/responses` 两轮（session `verify47-fold2`）：第 2 轮
    `[ELEMENT_PREFIX] elements=1 replaced=1 bytes_in=2940 bytes_out=1354`，随后
    `[MLX] session=verify47/fold2/main ... reuse=true ... cacheHitTokens=2990 cacheEff=0.48
    mode=prefix promptTokens=3286`——无 `reuseMiss`。
  - Codex CLI 实跑本地模型（session `01a28f38-54c`，MLX key `986e88/main`）：第 1 轮冷
    `promptTokens=11447`，工具回合后 `[ELEMENT_PREFIX] elements=1 replaced=1`，第 2 轮
    `reuse=true ... cacheHitTokens=11488 cacheEff=0.98 mode=prefix promptTokens=199`。
  - build 47 `[READY]`（00:46:48.313）之后的 trace 窗口内 `reuseMiss` 计数为 **0**
    （build 46 在 23:56:37 有一条 `reuseMiss prefix=false` → 18,628 token 冷 prefill）。
- **修复 2（`...` 占位符过滤）**：单元测试 `AnswerPlaceholderFilterTests` +5 覆盖独立 stub、
  前导段落剥离、正文直通、行内省略号保留与分块边界。实机侧：build 47 多轮本地采样里模型本轮
  没有再次吐出 `...`（工具调用轮 `rawB=0`，或只有 1–2 字节纯空白前导且 `emitB=0`、客户端正文为空），
  因此「丢弃 `...`」本身在本轮**未取得实机对照读数**（见「未证 / 边界」）。
- **构建与测试**：`xcodebuild build-for-testing`（`-derivedDataPath build/test`，关覆盖率插桩）PASS；
  `tools/run_isolated_tests.sh` 整包 app-hosted（`ALLOW_RUNNING=1`，因安装版实例仍在运行）
  **982 tests / 19 skipped / 1 failure**：失败是 `GGUFManagedEntryHTTPTests.testTruncatedGGUFTurnIsRecordedButNotSettled`
  （`HTTPServer never accepted on 127.0.0.1:52057`，nw_socket_connect `Address already in use`——客户端临时端口冲突，
  与并发实例和本轮流量同时间窗）；单独重跑 `GGUFManagedEntryHTTPTests` **8 tests / 0 failures**。
  根因在测试夹具的 `probeOnce`：`NWConnection` 每次重试都绑定同一个本地源端口 56550，撞上进程里
  已有套接字后即 `EADDRINUSE`；已改为原生 `connect()` 探测（内核自选临时端口），该套件复跑 8/8 通过。
  完整套件判定为 `passed=false`（并发实例窗口内无法归因真实根写入，且该套件未用 cache 目录）。
- **trace 读数**（`~/.vericarry/logs/native_mlx_trace.log`）：build 47 的 `[READY]` 行在
  `00:46:48.313`；从该行到 `00:59:02.663` 共 2,649 行，标签计数含 `PROTOCOL` 218、`DIGEST_PREFIX` 215、
  `MLX` 183、`LC` 162、`PREFIX_SHAPE` 128、`INGRESS_IR` 104、`ELEMENT_PREFIX` 103（其中 44 条 `replaced>0`）；
  `[MLX] session=` 行 183 条里的模型回合 `reuse=true` 10 / `reuse=false` 19；`reuseMiss` 0、`ERROR` 0；
  窗口内 `[REJECT]` 3 条，均为本轮刻意发起的探针（冷启动未装载时 `model:"local"` 的 503、
  本地模型装载中的 503、未知模型 404 探针），不是回归。

## 未证 / 边界

- 未上传 GitHub Release，未重新打包 Windows / Linux 便携资产；本轮只推 PR，未合入。
- `...` 占位符过滤只拿到单元测试证据与「代码已在安装包内」；本轮实机未复现模型输出 `...`，
  未做剥离前后的现场对照。
- 冷启动（本地模型尚未装载）时 `model:"local"` 返回 503「请求点名的模型本宿主不认」，
  等本地模型装载后 `local` 可正常路由（已实测 200、`model` 回读为 `ornith-ai/Ornith-1.5-35B-A3B-MLX-4bit`）；
  这是本轮观察到的既有行为，未修。
- 未做全新机器零配置首启与第三方环境；未公证，首次打开仍需在「系统设置 → 隐私与安全性」放行。
- 本轮 `POST /v1/responses` 的云端 200 走云端 API 路由（`deepseek-v4.1-flash-1214`），
  本地 MLX 走 `ornith-ai/Ornith-1.5-35B-A3B-MLX-4bit`，两条都在上面的读数里分开写。
