# Agent 接入说明（首版支持范围）

> **MCP 已于 2026-12-12 关闭（owner 裁定）**：`POST /mcp` 与 `GET /mcp` 现在固定返回
> `410 mcp_retired`，Codex、Qoder、ZCode 等 Agent 一律走 `/v1/vericarry/*` HTTP 路由 +
> 信息空间消费协议。本文中所有 MCP 段落保留为历史记录，不再是可用接入方式；
> 现行端点以 `contract@owner`（IS 消费协议）为准。
>
> **状态快照（2026-11-05）**：本文按当时主线源码树描述 Agent 接入合同。它不是任何
> 具体安装产物的说明，也不因发行物推进而改写历史结论；发行与下载状态只看根目录
> [README.md](../README.md)。
>
> 自动复用短路（`HTTPServerChat.reusableAnswer`）、MCP 生命周期工具与 GGUF 受管入口
> 已在 v2.2.3 及更早版本的安装包上验收；`/v1/models` 自举声明（#149，§2.1.1）与
> Chat `reasoning_content` 透出（#148，§2.8）是 v2.2.3 之后新增的能力，当时只在
> 隔离根内由测试跑通，安装版运行时取证留给后续发行。
>
> 2026-11-03 的源码变更：产品云端 provider 代理与外部轮次自动捕获路径已删除。信息空间宿主可在不加载模型时提供 `/mcp`；App 启动拉起宿主、模型服务接管 API 端口、停止后宿主回落这条生命周期在源码层成立，安装版读数按 build 分别记录，本文不复述也不外推。
> 本文描述 2026-11-05 主线源码树的接入合同，不表示所有客户端 / wire 已完成安装版 E2E。当时带自有云端 API 的 Agent 经 MCP 显式调用 VeriCarry，产品不代理其模型请求。
>
> **现行状态（2026-12-14）**：MCP 已关闭（见上文）；云端上游路由已恢复——产品可配置
> chat / responses / anthropic 三种 wire 的云端上游，受管请求进入 VeriCarry 的信息检索、
> 上下文与结算路径，云端 API 不获得本地 KV 或 ES 快照续接权限。本页 MCP 段落与
> “不代理云端请求”一句都属于 2026-11-05 快照，读现行行为请以根目录
> [README.md](../README.md) 与 [RELEASE.md](../RELEASE.md) 为准。

## 1. 什么算「接入」

接入指请求经过 VeriCarry 的受管入口，或执行生命周期经过 VeriCarry 的 MCP 接口：

| 路径 | 调用方式 | 身份与 ES/IS 归属 |
| --- | --- | --- |
| 1. 本机 Agent 使用本地模型 | 本机推理 Runtime 原生直连 ES/IS，不经过 HTTP/MCP | 固定 `owner` |
| 2. 本机 Agent 使用内置 API | VeriCarry Agent API；Qoder、Codex、ZCode 等本机客户端都走 `/v1/*` 受管入口（MCP 列自 2026-12-12 起为历史，见页首） | 固定 `owner`，本机 Agent 共用同一身份空间 |
| 3. LAN 外部 Client | 通过 VeriCarry API（`/v1/*` 与 `/v1/vericarry/*`），经服务端认证接入 | 注册凭证映射为稳定 `client_id`，不同 Client 的 ES/IS 隔离 |

统一的是身份和接入管理，不是执行通道。路径 1 保留 Runtime 原生执行；路径 2 的 loopback API/MCP 固定使用 `owner`；路径 3 由 HTTP ingress 解析统一 Bearer，API 与 MCP 共用同一个 `client_id`。身份不由模型供应商、`clientInfo`、provider、session ID 或 JSON-RPC `_meta` 决定。

**不构成接入**：Agent 完全绕过 VeriCarry Runtime、API 与 MCP 执行模型或持久化 ES/IS；VeriCarry 无法仅凭「它用的是本地模型」接管这类执行。

## 2. 方式 A：本地模型 OpenAI-compatible 入口

### 2.1 端点

- Base URL：`http://127.0.0.1:<APIPort>/v1`（默认 `8000`，设置项 `APIPort`，环境变量 `VERICARRY_PORT`）
- 本地监听默认绑定 `127.0.0.1`；不要在未加 TLS 的情况下暴露到回环之外。

| 路由 | 类别 | 行为 |
| --- | --- | --- |
| `POST /v1/chat/completions`、`/chat/completions` | 受管 | 生成前解析 ES demand → 检索 IS → 命中即 0 调用复用；成功后原子结算 |
| `POST /v1/responses` | 受管 | 同上；wire 上没有 VeriCarry 自造的续接/消费字段（2026-12-27 撤除，见 §3.6 注） |
| `POST /v1/completions`、`/completions` | **声明的兼容旁路** | 不做 ES 前置、不做 IS 复用、不写结算；wire 上始终带 `vericarry: {"managed": false, "reason": "legacy_text_completions"}` |
| `GET /v1/models`、`GET /v1/models/<id>` | 只读 | 列模型；列表响应顶层带 `vericarry` 自举声明（§2.1.1） |

**2026-12-21 复核补充**：`POST /v1/messages`（Anthropic Messages surface）现在也是受管入口——`HTTPServerAnthropic.swift` 用同一组 IR 适配器读请求，Cloud profile 声明 `anthropic` wire 时以客户端请求为底稿、把宿主渲染结果（消费合同 / IS 块 / digest 替换 / 折叠腿，见 `CloudOutbound`）写回其 content blocks 后转发，本地模型用同一词汇作答（旧文「不支持 Anthropic 原生 wire」已过时，见 §4 表）。Agent 直接读写 IS/ES 的 HTTP 面是 `/v1/vericarry/*`：`search`、`is/object`、`is/status`、`es/consume`、`chats/rounds`、`es/settle`、`roots`、`notes`、`brief` 等；`/mcp` 自 2026-12-12 起固定返回 `410 mcp_retired`。

`/v1/completions` 的旁路是声明行为而非遗漏：它的 prompt 是续写文本，不是信息需求。
把 `managed=false` 写进响应体，使这个边界可从外部核验。

### 2.1.1 自举发现：`GET /v1/models` 的 `vericarry` 对象（#149）

`GET /v1/models` 仍是标准模型列表；响应顶层另有一个 `vericarry` 对象，供 Agent 在第一次
请求前发现「这是 VeriCarry、能保留什么、如何声明作用域」。忽略该键的客户端看到的 `data`
与模型对象与之前完全相同。

| 键 | 内容 |
| --- | --- |
| `schema_version` | 自举协议版本（当前 `1`），与数据库 schema 无关 |
| `capabilities` | `es`、`is`（含 `search` 与 `mcp` 路由）、`memory_kv_cache`、`external_api_intake`（兼容入口；受管 Chat / Responses 由 VeriCarry 自行结算，常规路径不依赖 MCP） |
| `request_scopes` | 声明键（`metadata.vericarry_request_scope`、`client_metadata.vericarry_request_scope`、header `X-VeriCarry-Request-Scope`）、内部值（`internal` / `internal_operation` / `internal-op`）、默认 `ordinary`，以及三条 wire 的受管状态 |
| `carrier` | `kv_cache.mode = memory`（KV 只在进程内存中，不落盘）；`information_space` 为磁盘对象存储 |
| `runtime_status` | `health`（`ok` / `unavailable`）与 `observed_at`（ISO-8601 观测时间） |

边界：

- **只发现，不授权。** `vericarry` 不读取 ES/IS，不返回计数、路径、数据库位置、PID 或
  校准数据；它不是第二套结算或检索权威。
- `runtime_status` 是探针结果快照。`observed_at` 是判断它是否过期的唯一依据；不要把
  上一次读到的 `ok` 当作当前可用性。
- 独立信息空间宿主（§3.1）的 `/v1/models` 也带这个对象；它的 `health` 反映宿主监听器
  自身是否在运行（`ok`），不代表任何模型可用 —— 该宿主的推理路由一律拒绝。
- **不要假设所有 OpenAI 客户端都会请求 `/v1/models`。** 不读模型列表的客户端仍可
  直接调用受管路由，或走 §3 的 MCP；本文档与 MCP 配置是兼容补充，不是唯一的自举渠道。

**历史状态（2026-11-05 主线快照）：** 当时受管推理只由本地引擎（MLX 或 llama.cpp）承接；VeriCarry 尚未恢复产品 Cloud API 上游代理，带自有云端 API 的 Agent 需通过方式 B 的 MCP 兼容入口显式提交结果。

**当前分支状态（2026-11-28 双后端路由）：** 受管治理已扩展到本地 Runtime 与 OpenAI-compatible Cloud API 两条上游。两者共用同一认证 Client 命名空间、IS demand 检索、Brief、来源上下文、权威结算与 Digest 路径；差异限于模型身份、KV 表示和缓存读数。本地 Runtime 保有其已实现的 ES/KV 能力；Cloud API 不获得本地 KV、branch 或 ES 快照续接权限。该分支的具体行为见 §4。

### 2.1.2 Agent 形状：一套内置规则，一个判定，一行日志

VeriCarry 的核心只认规则（需求、摘要、结算），不为某个客户端写分支，表里也没有客户端名。
三家已测客户端（codex / qoder / zcode）在替换上的差异只有一个变量：**哪一块是这一轮的问题**；
其余（折叠 assistant/tool、carrier 不替换、注入落在问题块）是同一个机制。

规则按顺序生效（前一条认领，后面的不再看），由 `HTTPServer.userBlockKinds` 一处判定，
渲染路径按同一个结果走，不存在"报告一套、执行另一套"：

1. **标签块**：剥掉 `<system-reminder>` / `<user_info>` / `<environment_context>` 后什么都不剩的块是载体，
   按块移除、不按位置（`InformationLoop.envelopeStripped`）。
2. **已知开场白**：客户端自己的压缩摘要（`Another language model started…`）是载体。这是跨客户端的
   协议字符串，不是某个客户端的适配。
3. **位置**：剩下的最后一个 user 就是这一轮的问题。载体和问题挤在同一条时，这条就是问题，
   前缀在取查询词时剥掉（qoder / zcode 就是这么发的）。
4. **降级**：最后一个候选若达到摘要体量（≥1500 字）且前面还有候选，判它是"开场白没认出来的客户端摘要"，
   降为 `trailing_summary`，这一轮落到它前面那条。一个 agent 每轮只发一个问题，所以"前面还有一条"
   是它作为摘要的凭据；单独一条的长问题不会被降级。

新客户端如果脚手架不带这三个标签，也不会多出一套适配代码：它落到规则 3/4，判定照常。
只有标签表本身需要补一个字符串，判定代码不变。

证据在日志，不落文件：

```
[SHAPE] session=… wire=responses users=39 carriers=1 demoted=0 question=202 inject=202+3894B folded=83 legs=60/62
```

`demoted>0` 或 `question` 指到了不像问题的那条，就是该形状的某条规则没兜住；按证据修规则，不加客户端分支。

### 2.1.3 本地模型：列表里只有一个 `local`

`/v1/models` 的本地一侧只公布 `local`，它是「本机当前加载的那个」的别名：
`state`（`loaded`/`loading`/`on_disk`）、`serves`（真实权重 id）与 `engine` 随行。
本机只服务一个引擎，磁盘上的其余权重是「切换」，不是第二个模型，因此不逐条公布；
Agent 导入列表时只会看到 `local` 和云端模型。请求里写 `local` 即可，VeriCarry 解析它，
客户端不必猜模型名。

本机可装载哪些权重由设置面板登记与选择，扫描不绑定某一个目录：

| 位置 | id 形态 | 说明 |
| --- | --- | --- |
| Hugging Face 缓存（`HF_HUB_CACHE` → `HF_HOME/hub` → `~/.cache/huggingface/hub`） | `org/repo` | 取仓库最新 snapshot |
| 设置面板登记的模型目录（可多个，含子目录，深至 6 层） | 相对该目录的路径，如 `Qwen/Qwen3-8B-4bit`、`stash/qwen3-8b-q4` | 目录本身是可装载模型即不再下钻 |

识别规则只承认两种引擎真正能吃下的结构：`config.json` 里带 MLX 自己的
`quantization` 且有 `.safetensors/.bin/.weights`；或目录里有主 GGUF（`mmproj`、
`dflash`、`mtp` 是它的兄弟文件，不算模型）。

换本地模型就是换引擎：MLX 与 llama.cpp 互斥、旧引擎先卸载，代价是一次冷 prefill；
操作者在设置面板选中后由 VeriCarry 完成切换，Agent 不承担 load/poll。云端模型名
（不带 `/`，无前缀）不是切换，只是把请求交给 VeriCarry 已注册的转发路由。

### 2.2 每轮自动发生什么

调用方不需要额外字段。每次受管请求：

1. 取最后一条 `user` 消息（裁剪空白）作为本轮 query；取不到则本轮不进入治理，直接生成。
2. 按作用域检索 IS 并解析 demand，生成的用户消息与（可选）IS 上下文块一起进入模型。
3. 生成前检查能否复用（见 2.4）；命中则不调用模型。
4. 生成成功后写入一条权威事务：子 ES 状态 + 结算（含 payload 摘要）+ 生产者身份绑定 + advancement。

### 2.3 身份与作用域

作用域决定「同一问题」的判定范围。解析顺序（JSON 字段优先，其次 header）：

- **会话**：`session_id` → `conversation_id` → `client_metadata.session_id` → `metadata.session_id`
  → header `x-vericarry-session` → header `x-session-id`
- **Agent**：`agent_id` → header `x-vericarry-agent` → header `x-agent-id` → `agent`
  → `metadata.agent_id` → `metadata.agent`
- **Responses 线程**：`thread_id` → `threadId` → `client_metadata.thread_id` → `metadata.thread_id`
  → header `x-codex-turn-metadata`（其内 `thread_id` 字段）

Chat 的作用域 = 显式会话；否则由 `agent_id` + 会话开头的 system/user 消息摘要派生
（`info-<digest>`），同一段对话每轮得到同一作用域。**作用域里不含逐请求 UUID**。

Responses 的作用域 = 显式会话 → `codex-thread:<thread>` → 同样的消息摘要派生。
只给 `previous_response_id` 的 Agent 会解析出父会话，不会每轮换作用域。

> 请求带上稳定的会话标识，才能获得跨轮次的「同一问题」判定。不带标识时，作用域由
> 开头消息决定 —— 只要 Agent 每轮重发相同开头，仍然稳定。

### 2.4 复用的条件：两个硬拒 + 一组风险提示

**硬拒——只有这两种情况不读旧结果：**

1. 该作用域内这个**完全相同的问题**（裁剪空白后逐字相等）没有已结算的结果：记录不存在，或被标记为迁移旧数据（`MIGRATED_LEGACY`）；
2. 已结算结果的**内容为空**。

**其余一律可复用，风险随结果一起交回。** 结果自身失效、上游失效或缺失、来源变化、
payload digest 与结算时不符（数据被改写），都不是拒绝读取旧结果的理由——它们作为
`SettlementRiskNotice` 随结果返回，由当前任务决定是否重算。**这里没有开关**：把失效
当作硬拒，等于让任何上游变动都抹掉账本里已有的结论；这个区分是产品合同，不是一个
可调的严格度。

语义复用也**不以本轮 resolve 的 demand identity 为门**——那是 KV / ES 阶段的判据，
不是语义结果复用的门。

引擎身份不是条件：IS 里的已结算结果可跨模型复用，`model` / `tokenizer` 只作溯源记录。
真正需要绑定某个引擎的任务，必须把它声明成语义依赖或结果合同约束，而不是从后端推断。

> **本节按 2026-11-05 快照写，现行口径以本仓 [README](../README.md) 与
> [Open Problems #1](knowledge/open-problems/README.md) 为准。** 原文把「回答结算仍然
> valid」列为复用条件之一；该条件已撤销（研究仓裁定 R-35 / R-37 / R-39，2026-11-11 至
> 2026-12-12）。原文关于「自动答案 shortcut 尚未显式要求 demand_id 与本轮 demand
> identity 一致」的审查注记**已关闭**：语义结果复用不以 demand identity 为门。
> 冻结块刷新与旁路请求的现行规则见下两段。

**冻结块的刷新边界**：冻结的检索块只在**提问边界**刷新，工具循环中途不刷新——中途
刷新会改写已提交的字节，使引擎每轮重新预填。中途唯一允许刷新的理由是「有候选但没有
留存块」；候选变化本身只留读数（`frozenStale`），不触发改写。

**旁路请求只读不落账**：客户端在会话旁边单问一句（标题、建议类 side call）由三个结构性
读数判定——无工具表、无 assistant / tool 元素、开头表面与本会话不同。它在检索块与
digest 基线之前返回：透传就是全部处理。不记账，否则会留下一条空答案轮次，它的文本
锚不住任何东西（曾把会话卡在 `anchor_order` 上千次请求）。

**不复用的已知情况**：Chat 请求带非空 `tools` 时跳过复用短路（工具轮不当作可复用问答）；
这类轮次仍然前置检索并结算。Responses 的复用短路同样跳过工具续轮：请求尾部（最后一条
user 之后）含 `role: tool` 项，或父响应 output 含 `function_call` 项时 `isToolCont`
为真，两条 Responses 路径都直接进入生成
（`VeriCarry/Protocol/Wire/HTTPServerResponses.swift:963`、`:1313`、`:1855`）。

> 原缺陷 **D-1**（Responses 在工具续轮上仍可命中复用，返回不带 `function_call` 的旧文本、
> 截断工具循环）已由上述守卫关闭。原始登记与三选项分析保留在
> `ES-IS-research:` 的 vericarry-es-is-realmodel-20261026 运行记录（`STAGE1-GAP-MATRIX-20261028.md`，未随仓收录） §4.8 / §4.16。

### 2.5 线上可核验的标记

| 路径 | 标记 |
| --- | --- |
| Chat 非流式 | 响应体顶层 `vericarry: {answer_reuse: true, model_calls: 0, settlement_id, demand_id, source_state_id}` |
| Chat 流式 | 首个 `chat.completion.chunk` 的 `delta.content` 带结算文本，同一 chunk 顶层带上述 `vericarry` 块；随后 `finish_reason: "stop"` 与 `data: [DONE]`，不发模型输出 |
| Responses（流式/非流式） | `response.vericarry` 同形；流式合成 `response.created → output_item.* → response.completed` |
| Completions | `vericarry: {managed: false, reason: "legacy_text_completions"}` |

复用是**读**：不写新结算、不建新的 ES 状态；只追加一条 assistant 会话行和一条
`information_reuse_events` 消费边（`model_calls = 0`）。

### 2.6 诊断开关

| 环境变量 | 默认 | 作用 |
| --- | --- | --- |
| `VERICARRY_IS_ANSWER_REUSE` | 开（`!= "0"`） | 置 `0` 关闭复用短路，用于证明读数来自模型而非 IS |
| `VERICARRY_IS_CONTEXT_FREEZE` | 开（`!= "0"`） | 置 `0` 恢复每轮新鲜注入块（诊断前缀漂移用） |

> 「默认开」与已登记的裁定 R1-A（「默认关闭」）不一致，默认态**尚未裁定**。在裁定前不要
> 按默认关闭撰写对外说明。

### 2.7 鉴权边界

- **明文回环监听**：受管路由不要求 LOCALB 证明（Owner 裁定 2026-10-26）。这是本地工具面，
  响应带 `unprotected-by-LOCALB` 语义。任何非回环暴露都必须走 TLS。
- **TLS 监听**：保留完整 B3 证明链。签名请求**不接受**用 header 选身份（`x-vericarry-agent`、
  `x-session-id`、`x-codex-turn-metadata` 等一律拒绝）；身份只能来自签名 JSON 字段。
- **TLS 上的注册 Client Bearer**：`Authorization: Bearer <token>` 解析出的注册 `client_id`
  就是 IS 消费路由的授权（`informationRead` / `srsWrite` / `inference`），无需 LOCALB 证明；
  读写仍按该 `client_id` 命名空间隔离，owner-only 路由照旧拒绝
  （`SIMGIO_ROUTE_REQUIRES_OWNER_IDENTITY`）。`.branchControl` 不在此列，仍走完整证明链；
  TLS 上没有凭证的回环 peer 仍视为 owner 并须证明。
- **信任前提**：当前按「单机、单人、局域网、生产环境可信」运行；多人多权限所需的是
  VeriCarry 侧的认证与写闸，不属于 IS 语义。裁定见
  `docs/decisions/TRUST_BOUNDARY_SINGLE_USER_VS_MULTI_USER_20261112.md`。

### 2.8 `reasoning_content`（#148）

开启 thinking 的 GGUF 模型会在引擎 SSE 里输出 `delta.reasoning_content`。VeriCarry 把它
原样转到 Chat 响应的独立字段：

| wire | 形态 |
| --- | --- |
| Chat 非流式 | `choices[0].message.reasoning_content`（仅当模型实际产生非空推理时存在） |
| Chat 流式 | `choices[0].delta.reasoning_content`，与 `delta.content` 按到达顺序交错，互不混用 |

口径：

- 只透出模型自己输出的推理，**不伪造、不把 `content` 复制进来**；模型没给就没有该字段。
- 不进入普通聊天 `content`、不进入 IS 结算、不进入 IS 检索索引、不作为 ES 已完成结果。
- 默认不持久化：推理只在本次响应生命周期内存在，会话账本、结算与检索都只保存答案。
  复用轮没有新的引擎推理，因此重放不带该字段，也不会补造一个。
- 独立长度上限 64 KiB（65,536 字符）。超过后保留前缀并在 `vericarry.reasoning` 标记：
  `{"truncated": true, "limit_chars": 65536}`；流式与非流式同形。
- 推理截断不改变答案自己的终止判定：`finish_reason` 与 `vericarry.completion=capped`
  仍由引擎的终止原因决定；截断的推理不会被当成完整交付，完整答案也不因此改判。

Responses 与 `/v1/completions` 目前不暴露该字段：Responses 的 reasoning item 合同尚未
纳入；`/v1/completions` 是声明的 legacy 旁路，wire 上没有该字段。

## 3. 方式 B：Agent 经 HTTP API/MCP

### 3.1 传输

- 端点：与 HTTP 入口同一 host:port 的 `POST /mcp`；`GET /mcp` 被拒绝（不发起服务端流）。
- **路径 1：本机本地模型**直接由本机推理 Runtime 进入 ES/IS，固定使用 `owner`；
  不经过 HTTP 或 MCP，Runtime 执行、结算与续接通道保持原生。
- **路径 2：本机 Agent API/MCP**通过 loopback 地址（`127.0.0.1` / `localhost`）接入，
  固定进入 `owner`。VeriCarry 内置 Agent、Qoder、Codex、ZCode 等共用同一个 owner 空间；
  `clientInfo`、`provider`、`session_id` 与 MCP `_meta` 均不能改变身份。
- **路径 3：LAN 外部 Client**通过服务端 TLS listener，并在 API 或 MCP HTTP 请求上发送
  `Authorization: Bearer <token>`。凭证只由 loopback 管理入口
  `POST /v1/vericarry/clients` 创建（token 仅返回一次），服务端只保存 SHA-256 digest；
  对外返回的 64 位十六进制 `client_id` 就是稳定 ES/IS 命名空间。
  同一 token 用于 `/v1/*` 和 `/mcp` 会得到同一个 `client_id`；不同 Client 的
  ES、IS demands、settlements、chat sessions 与项目简报彼此隔离。撤销通过本机
  `POST /v1/vericarry/clients/revoke`，body 为 `{"client_id":"<client_id>"}`。
- MCP `initialize` 只协商协议，不签发、返回或重放身份；`tools/call.params._meta`
  不参与身份解析。所有 LAN API/MCP 请求共用同一 HTTP Bearer ingress，凭证缺失、
  未知或已撤销均拒绝访问；本机 Agent 必须使用 loopback 地址进入 owner。
- **数据可见性**：Client 的 Chat/Responses、IS search、ES 与 settlement 只在自身
  `client_id` 命名空间中运行。注册在本机的 host-file roots 仍归 `owner`，外部 Client
  不能枚举、登记或搜索这些文件。无 Client 归属检查的全局环境、roots、carrier
  status、dependency、file/object 和 branch lifecycle HTTP 路由，以及 MCP
  `vericarry_is_status`、roots、reconcile 工具，仅对 `owner` 开放。Settlement read
  与 reuse declaration 按 settlement 所属 Client 单独校验。
- LOCALB 签名请求授权仍按路由权限独立执行：它验证请求与权限，不创建或选择
  `client_id`，LOCALB `clientKeyID` 也不等同于 ES/IS Client 身份。LAN 客户端仍须
  验证服务端 TLS 证书；持注册 Client Bearer 时即满足 IS 消费路由
  （`informationRead` / `srsWrite` / `inference`）的权限要求，无需 LOCALB 证明，
  `.branchControl` 仍须 LOCALB 证明。
- **独立信息空间宿主**：App 启动流程可自动拉起一个**不加载模型**的监听器
  （`modelId = vericarry-information-space`，占用同一个 API 端口）；模型服务启动时接管该端口，
  停止模型后自动回落到宿主。宿主持有 HTTP listener、`POST /mcp` 与 IS 读路由，不需要先加载
  MLX / llama.cpp，也不需要云端后端配置。其推理路由一律拒绝（`backendNotAvailable`）。
  本机 Agent 可在不加载 VeriCarry 本地模型时使用该宿主；模型调用仍由 Agent 自己执行。
- 协议：JSON-RPC 2.0，无状态 Streamable-HTTP 子集；单条、批量、通知均可；
  通知返回 `202`。`initialize` 返回 `protocolVersion: "2025-06-18"`，能力只有 `tools`。
- 方法与 HTTP 路由共用同一个 `ESISDatabase` / `InformationLoop`，不存在第二套
  数据库或第二套结算权威。
- 复用契约声明另有一条 HTTP 兄弟路由 `POST /v1/vericarry/is/declare-reuse`（body 就是条款
  JSON，见 §3.7），与 MCP 工具 `vericarry_is_declare_reuse` 落到**同一个库调用**，因此不存在
  第二套声明权威。该路由属 SRS-write：明文回环免证明；TLS 下配对的读客户端默认只带
  `.inference` + `.informationRead`（`LOCALBRegistryStore` 的配对默认权限），签不到这条请求。

### 3.2 工具

| 工具 | 必填 | 作用 |
| --- | --- | --- |
| `vericarry_is_search` | `query` | 解析需求并返回摘要校验过的可引用片段；相同需求复用已结算结果 |
| `vericarry_is_status` | — | 载体状态：schema 版本、对象数、索引/依赖条目、完整性计数 |
| `vericarry_roots_list` | — | 列出已登记的工作根 |
| `vericarry_root_register` | `path` | 登记绝对目录并建索引（只存定位符 + 摘要 + 大小，不复制文件字节） |
| `vericarry_is_reconcile` | — | 重新推导已登记根的有效性；根缺失只标记，不清空索引 |
| `vericarry_is_settlement` | `settlement_id` | 读回一条结算：payload、`payload_sha256`、有效性、绑定、依赖修订 |
| `vericarry_is_declare_reuse` | `settlement_id`、`contract_id`、`demand_class`、`contract_version`、`query` | 声明**一条**结算可被逐字消费的复用条款；未声明者消费一律 `contract_undeclared`（见 §3.7） |
| `vericarry_es_begin` | `state_id`（新执行须为 UUID）；`model`、`tokenizer` 可选，仅记录为溯源 | 开始（或恢复）一次执行；不记录任何结果 |
| `vericarry_es_settle` | `state_id`、`output`；`model`、`tokenizer` 可选，仅记录为溯源 | 提交外部结果，按同一结果合同封装；不比较引擎身份 |
| `vericarry_es_fail` | `state_id`、`detail` | 追加式记录失败；**永不产生结算**，也不改变执行状态 |
| `vericarry_es_discard` | `state_id` | 退役一个 active 且未结算的执行（→ `discarded`）；默认 `es_list` 不再列出，可用 `include_discarded=true` 审计；被丢弃者不可 resume/settle/当父状态；已结算历史不可丢弃 |
| `vericarry_chat_round` | `request_id`、`user`、`assistant`；`session_id` 可选（缺省落到该身份的 `rounds-*` 作用域） | 把外部模型写的一轮问答以 external 来源写入会话，并在同一次调用里提升为 `committed`；幂等键是（session, request） |
| `vericarry_external_research` | `query`（可选 `max_sources` 1–10） | 经本地网关 `POST /v1/research` 取一次外部材料，带出处写入 IS（`source_kind=external-web`）；仅在配置网关时出现；不增加 `chat_messages` 行 |

> **本表非穷举（2026-11-16 注记）**：本表只登记接入合同关心的工具，行数少于 `/mcp` 实际暴露的
> 工具数；未列入的 `vericarry_chat_correct`、`vericarry_project_brief`、`vericarry_project_note`
> 属会话更正与项目简报面，其合同由另一条线负责，本表不代为补全，只在此登记漂移。
> 工具个数是死数，不进标题也不写进注记。

> **2026-12-28 注记**：`vericarry_es_begin` / `vericarry_es_fail` / `vericarry_es_discard` /
> `vericarry_es_list` 的实现（`HTTPServerExecutionStateTools.swift`）已删除——`/v1/vericarry/*`
> 从未映射这四个工具名，`/mcp` 自 2026-12-12 起已关闭；`vericarry_es_settle` 不传 `state_id`
> 时自行铸造 state（`settle-<digest>`）。表中相关行保留为历史记录。

外脑配置：`VERICARRY_GATEWAY_URL` + `VERICARRY_GATEWAY_TOKEN`，或 `~/.vericarry/external-brain.json`
（`{"base_url": "...", "token": "..."}`）。未配置时该工具不出现在工具表里。

### 3.2.1 轮次账本（`turn_index`）

MCP 工具由调用方自己决定调不调，协议里没有任何东西能让 VeriCarry 知道"这一轮没进来"。`turn_index` 是这个缺口的唯一可验证解：

- 调用方在本会话内对每一轮按 **1、2、3…** 连续编号，随每轮一起传；
- VeriCarry 把（session, turn_index）写进 `chat_turn_ledger`，返回 `turn_ledger`
  （`entered` 已进入轮数、`highest` 最大轮号、`missing` 缺失轮号、`continuous`）；
- 跳号即缺口：第 4 轮没调，第 5 轮到达时 `missing=[4]`，菜单栏读数立刻显示
  "轮次 4 进入 / 缺 1（4…）"。

不传 `turn_index` 时工具行为不变（入库照常），但账本无法判断缺口——**"每轮都进入"
只有传了编号才能被检查，否则只能被声称**。重复传同一轮号是幂等的，不会改写已有行。

账本的主键是（session_id, turn_index）。两个 agent 若共用同一个 `session_id`，各自的
第 3 轮会撞在同一个槽位上：账本保留先到者，后到者**不覆盖、也不静默合并**，返回里带
`conflict=<先到者的 request_id>`。看到 `conflict` 说明命名冲突，不是轮次丢失——
给每个 agent 一个前缀（`codex-…` / `qoder-…`）即可。

### 3.3 生命周期接线

```
vericarry_es_begin([state_id, parent_state_id], [session_id, query], [model, tokenizer])
  └─ 创建/恢复一个 begun-but-unsettled 的 ES state；永不返回历史答案（`reusable_answer` 恒为 null）
  └─ Agent 调用自己的云端 API 产出 output
vericarry_es_settle(state_id, output, [model, tokenizer],
                 [session_id, query], [demand_id + retrieval_settlement_id], [dependencies],
                 [reuse_contract])
  或
vericarry_es_fail(state_id, detail, [phase, evidence, model_calls, settlements_written])
```

`reuse_contract` 是可选的**内联声明**（形状③，见 §3.7）：`settlement_id` 取本次刚写入的
结算、`query` 缺省取该结果所答之 query，其余条款仍须给全。

### 3.4 「MCP 连通 ≠ 结果已记录」

三条判据，全部可从数据库与工具返回核验：

1. 只有 `vericarry_es_settle` 会写入**可被当作回答复用**的结算：payload 含顶层 `content`，且在
   给出 `session_id`+`query`（发布一条新的已答 demand）或 `demand_id`+`retrieval_settlement_id`
   （推进该检索 demand）时被置为 `ADVANCED`；两者都不给时结算仍然权威，只是不发布已答
   demand。MCP 面当前不提供答案复用：`reusable_answer` 恒为 null，已答 demand 只会被
   Chat/Responses 的复用门在各自线上消费。`vericarry_is_search` 也会写一条结算，但那是**检索结算**
   （id 为 `is-retrieval:<demand_id>`，`validation_status = IS_RETRIEVAL`，payload 是检索结果
   JSON）：demand 停在 `RESOLVED`、不产生 advancement，且复用门控要求载荷含非空顶层
   `content`，所以它只能被引用为 `retrieval_settlement_id`；
2. 只 `begin` 不 `settle` 的执行保持 begun-but-unsettled，不会出现在可复用答案里；
3. `vericarry_es_fail` 只落审计，不产生结算，不改变该执行「未结算」的状态。
   begun-but-unsettled 的孤儿用 `vericarry_es_discard` 显式退役（active → discarded，先写审计）；
   默认 `es_list` 隐藏 discarded，`include_discarded=true` 仍可审计；已结算的历史不可丢弃。

### 3.5 settle 的前置条件（违反即整体拒绝，不部分写入）

- 该 `state_id` 必须已经 `begin`；未开始的执行不能结算。
- `model` / `tokenizer` 只是溯源，不参与结算判定：换模型不必新开 state，结果也不绑定引擎。
- 一个 state 只结算一次。
- `demand_id` 与 `retrieval_settlement_id` 必须**同时给或同时不给**；给了检索结算，它必须仍为 `valid`。
- `dependencies[].content_address` 必须是载体中**已封存的对象 id**（例如某条先前结算的
  `payload_sha256`）；未封存的地址会让整次 settle 拒绝。
- 结算后的返回报告的是**库里实际提交的**依赖行，不是调用方提交的清单。
- 返回的 `state_id` 是本次结算产生的**子执行状态**，不是入参里 begin 的 `state_id`；
  继续续跑或对结果再次引用时用返回的这个值（入参的那个 state 已结算、不可复用）。
- `reuse_contract` **不在**本节「整体拒绝」之列：它是加法性的。条款被拒时返回里只多一个
  `reuse_contract_error`，已提交的结算原样权威，绝不会被报成 settle 失败。

### 3.6 begin 不做答案复用（`reusable_answer` 恒为 null）

`vericarry_es_begin` **从不返回历史答案**，即使同一 `session_id`+`query` 已有可复用的已结算
回答：返回值里 `reusable_answer` 恒为 null。begin 只创建（或恢复）一个 begun-but-unsettled
的 ES state；把一个已结算结果变成新 ES 的内容需要一次**显式消费**——来源结算、派生结算与
新 ES 推进三件事一起发生。若 Agent 拿到历史答案提示就直接跳过模型调用而不 settle，该 state
仍是 begun-but-unsettled——把只读提示包装成已完成的 ES 消费正是 begin 不做复用的原因。
显式零模型调用消费走 `vericarry_es_consume`（`POST /v1/vericarry/es/consume`）；
零模型路径必须以显式消费操作的形式设计，而不是恢复一个无消费语义的提示。
Responses wire 上的 `settlement_consumption` 扩展字段已于 2026-12-27 按 owner 裁定撤除
（连同 `previous_es_state_id`、`continuation_settle`、`result_contract`、
`recompute_policy`、`idempotency_key`、`consumer_es_state_id`）：请求里再带这些键
只是未知字段，被 trace 后忽略。

> 历史注记：早期版本的 begin 曾按 session+query 返回过 `reusable_answer` 只读提示（缺陷
> **D-2** 记录了 `vericarry_is_search` 不接受 `session_id` 时的复用失配，已随该工具接受
> `session_id`/`request_id`/`session_ids` 而关闭，见
> `VeriCarry/Protocol/Wire/HTTPServerMCP.swift`）。该只读提示行为已按 2026-11-08 合同裁定移除：
> begin 不暴露历史答案，本节与工具描述以当前代码为准。

### 3.7 复用契约声明（显式零调用消费的前置）

可复用性是结算的**被声明属性**，不从文本相似度推断。显式消费（`vericarry_es_consume`）
在写事务里第一步就读 `settlement_reuse_contracts`
（`SettlementConsumption.consume`）：**未声明者一律拒绝、零生成**——库内是
`Refusal.contractUndeclared`（`SettleConsume.swift:157`），无论其文本与来源多么一致。
这是合同要求，不是缺陷。

2026-11-16 owner 裁定开了三个入口，**同一个门**（都落到同一个库调用，无第二套声明权威）：

| 形状 | 入口 |
| --- | --- |
| ① | MCP 工具 `vericarry_is_declare_reuse` |
| ② | `POST /v1/vericarry/is/declare-reuse`（SRS-write，见 §3.1） |
| ③ | `vericarry_es_settle` 携带 `reuse_contract`（加法性，见 §3.5） |

条款：`settlement_id`、`contract_id`、`demand_class`、`contract_version`、`query` 必填；
`root_ids`、`extract_field`（缺省 `content`）可选。条款不命名引擎：IS 里放的是已结算结果，
可跨模型复用，`model` / `tokenizer` 不参与声明，也不进复用判定。

行为边界：

- **产品不代为声明。** 三个入口都要调用方给出条款；缺条款即拒，不默认补全。
- **同条款重复声明幂等**（仍一行）。
- **改条款被拒**：消费者可能已经依赖的条款不被静默重写；库里保留已提交的原条款。
- 返回报告的是**库里已提交的**条款（含 `canonical_digest` 与 `declared_at`），
  不是调用方请求的原文。
- HTTP 入口上：条款缺失、结算不存在或改条款都是 `400`（`REUSE_DECLARATION_REFUSED`，
  拒绝原因在 `detail`），成功是 `200`；body 不是 JSON 对象则 `400 INVALID_BODY`。

## 4. 首版明确不支持 / 未验证

| 项 | 状态 |
| --- | --- |
| Agent 进程内直接加载模型 | 不支持接管（见 §1） |
| OpenAI-compatible Cloud API provider 作为**受管上游** | 支持（2026-11-28 双后端路由）；非 OpenAI-compatible provider 仍不支持 |
| Anthropic 原生 wire（`POST /v1/messages`） | 支持（2026-12-21 复核：`HTTPServerAnthropic.swift` 受管入口；Cloud profile 的 `anthropic` wire 见 §4.2） |
| MCP 工具粒度鉴权 | 未做 per-tool scopes。本机 loopback 共用 owner；LAN Client 的 API/MCP 共用 HTTP Authorization Bearer digest 命名空间 |
| MCP 身份自证 | 远程 bearer 只标识可撤销的客户端命名空间，不证明自然人或 Agent 软件身份；`model` / `tokenizer` 仍由调用方自报 |
| 跨模型复用（语义值） | 允许。IS 准入不比较消费者身份（`ISAdmission.admit` 保留签名但不使用 `consumer`，2026-11-12 裁定，见 [`docs/decisions/TRUST_BOUNDARY_SINGLE_USER_VS_MULTI_USER_20261112.md`](decisions/TRUST_BOUNDARY_SINGLE_USER_VS_MULTI_USER_20261112.md)）；真实引擎 A→B 换模型的读数未取 |
| 跨模型复用（物理 KV） | 不成立。产品只在进程内保留内存前缀池，同一前缀的身份不匹配即回落冷 prefill，见 `NativeMLXPrefixPool` |
| 推理内容的持久化与审计 | 不支持；默认只在响应生命周期内处理，未来若需审计须单独授权的保留设计 |


### 4.1 2026-11-28：Agent / IS 职责归属（MCP 不再是主路径）

从本节双后端路由起，Agent 的常规推理生命周期归 VeriCarry 管理，而不是让 Agent 通过 MCP 替 VeriCarry 编排 ES/IS：

| 原 MCP 职责 | VeriCarry 原生主路径 |
| --- | --- |
| 模型选择与推理 | `GET /v1/models` 发现模型；`POST /v1/chat/completions` 或 `POST /v1/responses` 用 `model` 选择模型：云端写模型名本身，本地写 `org/name` 或 `local` |
| `vericarry_is_search` | 每个受管问答自动运行 IS demand 检索；需要独立检查时使用 `GET/POST /v1/vericarry/search` |
| `vericarry_project_brief` | Brief 索引自动进入受管问答上下文；精确读取使用 `GET /v1/vericarry/brief?section=...` |
| `vericarry_es_begin / settle / fail / discard` | 由 VeriCarry 的请求、执行与结算路径管理；模型调用方不再手工拼接生命周期 |
| `vericarry_chat_round` | Chat / Responses 的受管完成轮直接进入同一会话与 IS 结算路径；不再另发一条 MCP 记录 |
| settlement / dependency / status / roots / reuse 读写 | 使用已存在的 `/v1/vericarry/is/*`、`/v1/vericarry/roots` 与 `/v1/vericarry/search` HTTP 资源；权限仍由认证 Client 与 LOCALB 路由策略决定 |

本地与 Cloud API 是同一 IS 中的平等语义推理参与者：两者使用同一认证 Client 命名空间、需求检索、Brief、来源校验、结算与 Digest 路径。平等指 IS 参与资格与结算语义一致，不表示 KV 表示相同；Cloud API 不获得本地 KV、分支或 ES 快照续接权限。

（2026-12-12 起 `/mcp` 已由 owner 裁定关闭，固定 `410 mcp_retired`；本段其余内容保留为 2026-11-28 的历史说明。）`/mcp` 当时保留为旧 MCP Agent 的兼容入口，供仍在 VeriCarry 外部自行调用模型、并显式提交外部结果的旧工作流使用。它不是本地模型或 Cloud API 模型接入 IS 的前置条件。常规受管 Agent 不需要 `initialize`、`tools/list`、`tools/call`，也不需要自行执行 `begin → infer → settle`。

该边界不把手工项目治理操作（例如显式 Topic 变更、项目判断修订或历史消息更正）伪装成普通问答副作用；这些仍是独立的显式写入行为。后续若要完全移除 MCP 对这些兼容操作的依赖，应为它们设计各自的原生资源接口，而不是把全部工具塞进一个通用的 HTTP `operation` RPC。


### 4.2 2026-12-04：上游协议由 profile 声明（wire 表）

一个 Cloud API profile 声明它的上游**说的是哪种协议**，VeriCarry 只做一次查表，把该协议的路径接上去；不探测、不按 URL 猜、不预判能力。

| `wire` | 追加的路径 | base URL 填什么 | 备注 |
| --- | --- | --- | --- |
| `chat`（缺省） | `/chat/completions` | 供应商 API 前缀，例如 `https://host/compatible-mode/v1` | 缺省值；旧 profile 的 JSON 缺 `wire` 时也落在这里，行为不变 |
| `responses` | `/responses` | 同一前缀，例如 `https://host/compatible-mode/v1` | Codex、Qoder、zcode 客户端使用 Responses 协议 |
| `anthropic` | `/v1/messages` | **app 根**，例如 `https://host/apps/anthropic` | 不要填到 `/v1` 为止，否则会拼成 `/v1/v1/messages` |

约定是「base URL 就是前缀，VeriCarry 只追加协议那一段」。前缀里已经写了什么，VeriCarry 不再检查，也不再改写。


## 5. 最小自检

```bash
BASE=http://127.0.0.1:8000

# A. 受管问答（同一 session 同一问题重复两次，第二次应 0 调用）
curl -s $BASE/v1/chat/completions -H 'content-type: application/json' -d '{
  "model":"local","stream":false,"session_id":"demo-1",
  "messages":[{"role":"user","content":"where is the vault"}]}' | jq '.vericarry'

# B. 旁路声明（必须 managed=false）
curl -s $BASE/v1/completions -H 'content-type: application/json' -d '{
  "model":"local","prompt":"VeriCarry is"}' | jq '.vericarry'

# C. 信息空间状态读回（信息空间宿主即可满足，无需本地模型；/mcp 已退役，固定 410）
curl -s $BASE/v1/vericarry/is/status | jq '{schema_match, corrupt_objects, dangling_references}'

# D. 自举发现（旧客户端忽略 vericarry；新客户端读它）
curl -s $BASE/v1/models | jq '.vericarry'
```

## 6. 本文件的更新触发点

- R1-A 默认态裁定落地后，改 §2.6；
- 未来若引入非云端的 provider adapter，改 §4 对应行；
- 自举对象的键、`schema_version` 或 `request_scopes` 声明变化时，同步 §2.1.1；
- `reasoning_content` 的字段、上限或结算边界变化时，同步 §2.8；
- 任何路由、身份键、复用门控或 MCP 工具合同的改动，同步改对应小节。
- 新增或移除 MCP 工具时，同步 §3.2 的表与其 dated 注记；**工具个数不写进标题**（「十个工具」
  已因增删过期一次）。
- 复用契约的条款、拒绝语义或入口形状变化时，同步 §3.7 与 §3.2/§3.3/§3.5 的相应行。


## 4. 2026-11-28：本地 / Cloud API 双后端的统一 IS 接入

本节描述双后端路由的代码行为（2026-11-28 落位；**2026-12-18：已合并并随 v2.2.8-41 发行**，安装版能力以 [RELEASE.md](../RELEASE.md) 与发布说明为准）。

- 同一 VeriCarry HTTP listener 接收 Chat Completions / Responses。缺省 `model` 走当前本地模型；`model=<provider-model>` 走已配置的 Cloud API provider，路由只看 id 形态（含 `/` 为本地，否则云端），不需要任何前缀。两种请求进入同一 InformationTurn、IS demand、来源片段注入、权威结算和 Digest 替换路径。
- Cloud API 模型不取得本地 KV / branch 权限；带本地分支语义的字段（`fork_from_branch`）继续 fail-closed。普通 IS 检索范围（例如 owner 的 `root_ids`）不是 KV 快照权限，仍由共同的 IS 检索路径校验和使用。
- 当前 Brief 的稳定章节索引会随 IS 上下文自动注入本轮提示；不依赖 MCP 握手。需要精确正文时，Agent 可直接请求受保护的 `GET /v1/vericarry/brief?section=<section-number>`，或用 `?query=<term>` 取匹配章节。默认 `GET /v1/vericarry/brief` 返回章节索引。响应始终限定在 HTTP 认证身份的 Brief 命名空间，并要求 `.informationRead` 权限。
- `GET /v1/models` 顶层 `vericarry.capabilities.is.brief` 会公布 Brief 的直接读取能力、`index/section/query` 三种读法及 `authenticated_client` 作用域，供 Agent 自发现；MCP 能力仍保留为兼容项。
- `GET /v1/vericarry/search` / `POST /v1/vericarry/search` 是同一 InformationLoop 的 HTTP 检索面；普通 Chat / Responses 请求本身也会自动检索 IS 并把已校验片段注入模型上下文。Agent 不需要 MCP 就能完成常规 IS 检索、Brief 读取和模型回答结算。MCP 工具保留为向后兼容入口，不再是 Cloud API / 本地 API 接入 IS 的前置依赖。
- Chat Completions 与 Responses 继续经主线 L41 `IRNormalization` 归一为共同的 canonical IR；文本、角色、tool calls / tool results 和 function schema（含 `strict`）保持共同语义。IR 仅用于语义判定与对账，wire 仍保留 OpenAI-compatible 原形；最小 IR 不支持的合法 wire 形状继续回落原解析，不静默丢字段。
- 完整结算的本地或 Cloud API 回答写入同一 IS 账本；工具轮中间输出和未完成输出仍不冒充最终 settlement。云端回答的模型身份记录为其模型名本身，不会伪装成当前本地权重身份。
- Digest 规则：摘要恒为确定性机械抽提——零模型调用、毫秒级、不占 backend，不区分「本地模型是否空闲」。不存在「本地模型生成高质量摘要」，也不存在「机械先落、模型后到再升级」的候补（升级会把已折好的前缀打断一次）。机械摘要经相同的来源载体、问答源 SHA-256 校验与持久化路径，后续仍由既有 Digest substitution gate 决定是否替换历史前缀。

验收边界（2026-12-18 更新）：本路径已合并并随 v2.2.8-41 发行；CI、安装版本机读数与各层证据见 [验收证据索引](ACCEPTANCE_EVIDENCE.md)。代码修改和测试用例不等同于构建通过、真机通过或发行完成。
