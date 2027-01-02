# MiniMax Code 审核建议 · 补充实验结果（2027-01-02，build 94，llama.cpp / LFM2.5-24B-A2B-GGUF）

**预注册**：[MINIMAX_SUPPLEMENT_PREREG_20270102.md](MINIMAX_SUPPLEMENT_PREREG_20270102.md)（判据跑前写定）。
**逐条处置**：[MINIMAX_EVALUATION_20270102.md](MINIMAX_EVALUATION_20270102.md)。

**最终状态（2027-01-02 19:28–19:43 +0800）**

| 实验 | 会话 / 脚本 | 判据数 | 结果 |
|---|---|---|---|
| X1 装机件真模型链（含 SIGKILL 冷重启） | `vcmm-x1`，`tools/gguf_carrier_probe.py` | 23 | **21 PASS / 2 FAIL**（G6、G7） |
| X1b X1 同参数复跑（新会话） | `vcmm-x1b`，同上 | 22 | **21 PASS / 1 FAIL**（G7.2） |
| X2 断连 → 重试前缀保留（Open Problem #7） | `vcmm-dc1` / `vcmm-dc2` / `vcmm-dc3n`，`tools/disconnect_retry_probe.py` | 11 | **11 PASS** |
| X3 源文件变更 → 失效传播 → 复用风险提示 | `vcmm-inv1`，`tools/source_invalidation_probe.py` | 7 | **5 PASS / 2 FAIL**（I5、I6） |

FAIL 按预注册原样保留，不改判据、不改写记录。四条 FAIL 的根因写在 §1.2（模型空回复引出的 fail-open 路径）、§1.3（模型未发 tool_call）与 §3.2（预注册判据与实现口径不齐）。

## 0. 运行身份（四条实验共用）

- 产品：`main` @ `2765be56`（build 94；本轮只加验收文档与探针，产品代码与 build 94 相同）
- 安装件：`/Applications/VeriCarry.app/Contents/MacOS/VeriCarry`，sha256 `e0005f9a32c5c21aca8d35f7606966696a222b3a8d66c007c52a7d53fdef0ac7`（与 build 94 DMG 内可执行文件同一 hash；ad-hoc 签名）
- 载体 / 模型：llama.cpp `~/.vericarry/bin/llama-server` 子进程，`LiquidAI/LFM2.5-24B-A2B-GGUF`（`LFM2.5-24B-A2B-Q6_K.gguf`，HF cache）；启动参数含 `--parallel 1 --cache-prompt --slots --cache-type-k q4_0 --cache-type-v q4_0 -ngl 99 --ctx-size 131072 --flash-attn on`
- 实例：live `~/.vericarry`，`:8000`；每步前后核对 `local.state=loaded / engine=llama / serves=LiquidAI/LFM2.5-24B-A2B-GGUF`
- 采样：请求级 `temperature=0` + `disable_thinking=true`（宿主回显 `vericarry.generation.applied=true`）
- 证据目录：`docs/acceptance/minimax_20270102/{x1,x1b,x2,x3}/`（每一步的请求/响应 JSON、`summary.json`、`console.txt`）
- 读数装置（与 [GGUF_CARRIER_RESULTS_20270101.md](GGUF_CARRIER_RESULTS_20270101.md) §1 相同）：响应 `usage.prompt_tokens_details.cached_tokens`（宿主读 llama-server 的 `timings.cache_n`）为主读数，trace 的 `[RENDER_SHAPE] action/lcp`、`[DIGEST_SPAN] folded=`、`[llama.cpp]` 行数为旁证

## 1. X1 / X1b · build 94 装机件真模型链

命令（同预注册 §3）：
`python3 tools/gguf_carrier_probe.py --session vcmm-x1 --kill-restart --repeat-legs 2 --temperature 0 --disable-thinking --out docs/acceptance/minimax_20270102/x1`，复跑把 `--session` 换成 `vcmm-x1b`、`--out` 换成 `…/x1b`。

### 1.1 X1（会话 `vcmm-x1`，19:28:11–19:33:45）

| 步 | 读数 | 判定 |
|---|---|---|
| G0 | `/v1/models` 200，`state=loaded engine=llama serves=LiquidAI/LFM2.5-24B-A2B-GGUF`；恰一个 llama-server（pid 97233，含 `--cache-prompt`）；VeriCarry pid 78371 | PASS |
| G1 | 答 `VCG-F6D8`；`prompt=3152 cached=0 comp=582`；`[llama.cpp]` +3；无 `answer_reuse` | PASS |
| G2 | digest 转换：tool_call `WQaY41…`；`prompt=3135 cached=0 comp=125`；`[DIGEST_SPAN] folded=1`（渲染两次，读数 `[1,1]`） | PASS |
| G3 | `prompt=3170 cached=2619 comp=774`；`[RENDER_SHAPE] 3→5 lcp=3 append` | PASS |
| G3.2 | `prompt=3228 cached=3166 comp=1717`；`5→7 lcp=5 append` | PASS |
| G3.3 | `prompt=3258 cached=3224 comp=3651`；`7→9 lcp=7 append` | PASS |
| G3a | kill 前唯一 pid 78371；`kill -9` rc=0；旧 pid 消失；`GET /v1/models` 非 200 | PASS |
| G3b | 1.3 s 后 listener 回来（200）；新 pid 97561 ≠ 78371；exe sha256 相等；`models/load` 前 `state=on_disk` | PASS |
| G3c | `models/load` → `state=loaded`；新 llama-server 97571 ≠ 97233 | PASS |
| G4 | 重发 G1 原问句：`answer_reuse=true`、`model_calls=0`、答案相等、`[llama.cpp]` 零新增、`usage=null`；settlement `33257934-C6E4-4023-9D22-50D99F5E1C1F` | PASS |
| G5 | 负控（新会话 `vcmm-x1n`、新 nonce）：无 `answer_reuse`、真实生成、`cached=0`、`[llama.cpp]` +27；**但 `content=""`、`comp=4096`（撞上限）、`state=cancelled committed=0`** | PASS（判据只要求真生成） |
| G6 | tool_call `ZEcPZ…`；`prompt=3099 cached=0 comp=245`；`digest_spans=[]`（无 `[DIGEST_SPAN]`） | **FAIL** |
| G7 | `prompt=3133 cached=2583 comp=657`；`[RENDER_SHAPE] prev=0 cur=5 lcp=0 action=first` | **FAIL** |
| G7.2 | `prompt=3190 cached=3129 comp=3147`；`5→7 lcp=5 append` | PASS |
| G7.3 | `prompt=3220 cached=3186 comp=297`；`7→9 lcp=7 append` | PASS |

### 1.2 X1 两条 FAIL 的根因（读日志回填，不改判据）

两条都来自 G5 那一轮的空回复，不是复用层回归：

- 19:32:07.950 trace：`[CHAT_TURN_TERMINAL] session=vcmm-x1n state=cancelled committed=0`；19:32:07.953 `[DIGEST_NOREPLY] session=vcmm-x1n turn=1 digest=empty`。G5 的 `comp=4096` 撞上限、`content=""`，这一轮**已覆盖但 digest 为空**（`covered=1`）。
- G6 的渲染（19:32:08）：`[DIGEST_PREFIX] … ledger=1 covered=1 brief=0 dense=1 history_folded=2`，紧跟一行 `[DIGEST_PREFIX] … ledger=1 covered=1 no_index=1 history_kept=1` —— 唯一被覆盖轮的 digest 为空 ⇒ 索引文本为空 ⇒ `HTTPServerDigestRendering.digestISOnlyBaseline` 的 fail-open 分支（`guard !indexText.isEmpty`）原样交回 messages，于是没有 `[DIGEST_SPAN]`（`digest_spans=[]`）。
- 同一原因是 G7 的读数：G6 的 messages 里 assistant 内容是空串，`carriesConversation` 为假 ⇒ 那次渲染不记 `[RENDER_SHAPE]` ⇒ G7 没有 previous，`prev=0`、`action=first`（判据要 `append` 且 `lcp==prev`）。
- 同参数复跑 X1b（新会话 `vcmm-x1bn`，G5 正常答出 `VCG-7FC5`）⇒ G6 `digest_spans=[1,1]` PASS、G7 `3→5 lcp=3 append` PASS（§1.3）；X1 自己的 G7.2/G7.3 也照常 PASS（cached 3129 / 3186）。

### 1.3 X1b（会话 `vcmm-x1b`，19:36:57–19:38:10）

| 步 | 读数 | 判定 |
|---|---|---|
| G0 | 同上（VeriCarry pid 97561，llama-server 97571） | PASS |
| G1 | 答 `VCG-4E80`；`prompt=3152 cached=2635 comp=602`（cached 是上一会话留在单词槽的前缀，判据不要求 G1 cached=0） | PASS |
| G2 | tool_call `bd3Yep…`；`prompt=3135 cached=0 comp=168`；`digest_spans=[1,1]` | PASS |
| G3 / G3.2 / G3.3 | `3169/2619` → `3225/3165` → `3253/3221`；`3→5`、`5→7`、`7→9` 均 `lcp==prev append` | PASS |
| G3a / G3b / G3c | pid 97561 → 97878；llama-server 97571 → 97888；`on_disk` → `loaded`；1.3 s | PASS（10 条断言） |
| G4 | `answer_reuse=true`、`model_calls=0`、答案相等、llama 零活动；settlement `6B8DF6B4-90A1-45C7-844A-840E2A358206` | PASS |
| G5 | 负控答 `VCG-7FC5`；`prompt=3152 cached=0 comp=513` | PASS |
| G6 | tool_call `v3JUv1…`；`prompt=3135 cached=0 comp=131`；`digest_spans=[1,1]` | PASS |
| G7 | `prompt=3170 cached=2619 comp=2224`；`3→5 lcp=3 append` | PASS |
| G7.2 | G7 的响应是正文 `VCG-8A89`、**没有 tool_call** ⇒ 探针无法构造下一条腿（`no tool_call in previous response; cannot build the next leg`） | **FAIL** |
| G7.3 | 因上一条未执行 | — |

G7.2 的 FAIL 是模型行为（temperature=0 下这一腿改答正文而非调 echo），不是产品读数；判据原样保留。

### 1.4 判读

- **build 94 装机件第一次有真模型请求读数**。此前 [README.md](README.md) 的「当前状态」写着 build 94 的打包记录只做卷内验证、没有真模型请求读数（[PACK 94](../releases/PACK_v2.2.8-build94_20270102.md)「未证 / 边界」）；本节的读数绑定 `e0005f9a…` 这一枚二进制。
- 与 build 93 GGUF 载体链（[GGUF_CARRIER_RESULTS_20270101.md](GGUF_CARRIER_RESULTS_20270101.md) §3）同形：真模型生成并结算 → digest 转换后第一次 cold（`cached_tokens=0`）→ 同 turn 连续三次续接物理复用（X1 `2619→3166→3224`；X1b `2619→3165→3221`）→ SIGKILL 冷重启（`state=on_disk`）→ 同问句零调用复用（`model_calls=0`、`[llama.cpp]` 零活动）→ 重启后同形链再成立（X1b G6/G7 `digest_spans=[1,1]`、`3→5 append`）。
- 不宣称：n=1 / 步；单载体（llama.cpp / 一个 GGUF 模型）；不是通用语义充分性评测；不是「换机」、首次启动或第三方环境复验。

## 2. X2 · 断连 → 重试的前缀保留（Open Problem #7）

命令：`python3 tools/disconnect_retry_probe.py --out docs/acceptance/minimax_20270102/x2`（会话名在脚本里固定为 `vcmm-dc1` / `vcmm-dc2` / `vcmm-dc3n`）。

| 步 | 读数 | 判定 |
|---|---|---|
| D0 | `state=loaded engine=llama serves=…`；恰一个 VeriCarry pid 97878、一个 llama-server 97888（`--cache-prompt`）；exe sha `e0005f9a…` | PASS |
| dc1-D1 | 答 `VCD-B4B7`；`prompt=3152 cached=2636 comp=1066` | PASS |
| dc1-D2 | tool_call `Y4V9VE…`；`prompt=3135 cached=0 comp=128`；`folded=[1,1]` | PASS |
| dc1-D3a | `stream:true` 发出后 0.25 s 直接关 TCP（`mode=immediate`，`got=none`）；进程存活；重试前 `[llama.cpp]` 无新增 | PASS |
| dc1-D4a | ~1 s 后原样重发（非流式）：200，`dt=39.2s`；`prompt=3141 cached=3137 comp=1719`；`[RENDER_SHAPE] 5→5 lcp=5 append`；有 tool_call | PASS |
| dc2-D1 | 答 `VCD-F84B`；`prompt=3151 cached=2636 comp=3208` | PASS |
| dc2-D2 | tool_call `3kxRXn…`；`prompt=3132 cached=0 comp=114`；`folded=[1,1]` | PASS |
| dc2-D3b | 同请求 `stream:true`，读到第一个 SSE 块（`HTTP/1.1 200 OK…`）后立刻关 TCP（`mode=sse`）；进程存活 | PASS |
| dc2-D4b | ~1 s 后原样重发：200，`dt=12.9s`；`prompt=3138 cached=3134 comp=510`；`5→5 lcp=5 append`；正文 8 字符 | PASS |
| N1 | 新会话 `vcmm-dc3n` 一次性发同样的 messages 数组（无 ledger ⇒ 无 digest 替换）：`prompt=3112 cached=0 comp=1671`；`prev=0 cur=5 lcp=0 first` | PASS |

**判读**：两种断连时机（prefill 中；首块已出）之后原样重试，`cached_tokens` 都是 `>0 且 <prompt`（3137/3141、3134/3138），渲染 sha 链 `lcp==prev==5`（同一数组，`append`）；负控 N1 在无 ledger 的新会话里 `cached_tokens=0`，所以 D4 的 cached 只能来自断连前已提交 prefill 的那段前缀。
**边界**：两种时机各 n=1；同一载体、同一模型、同一 build；不宣称「所有断连时机」或跨引擎。是否据此关闭 Open Problem #7 由后续裁定，本文件只给读数。

## 3. X3 · 源文件变更 → 失效传播 → 自动复用风险提示

命令：`python3 tools/source_invalidation_probe.py --out docs/acceptance/minimax_20270102/x3`（临时 root `/tmp/vcmm-src-20270102/plan.md`，内容含编号；会话 `vcmm-inv1`）。

| 步 | 读数 | 判定 |
|---|---|---|
| I0 | `/v1/models` loaded / llama | PASS |
| I1 | `PUT /v1/vericarry/roots {"path":"/tmp/vcmm-src-20270102"}` → 200，`root_id=work-000000006bd2f551`；`content_settle`：`scanned=1 settled=1 objects_created=1` | PASS |
| I2 | `POST /v1/vericarry/search {"query":"VCMM-B8F2"}` → 200，`items=1`、`kinds=['file']` | PASS |
| I3 | 带 `root_ids` 真生成：答 `VCMM-B8F2`，无 `answer_reuse` | PASS |
| I4 | 同问句原样重发：`answer_reuse=true`、`model_calls=0`、答案相等、无 `risk_notices` | PASS |
| I5 | 改 `plan.md`（`VCMM-B8F2`→`VCMM-C4A9`）后 `POST /v1/vericarry/is/reconcile {"category":"work","max_age_seconds":0}` → 200，`changed=1 scanned=1 settled_roots=1`，**`invalidated_settlements=0`** | **FAIL** |
| I6 | 同问句再来：`answer_reuse=true`、`model_calls=0`、答案仍 `VCMM-B8F2`；`risk_notices` 的 `code` = `['invalidated','upstream_invalidated']`；**`detail` = `source-item-revision:da53b41f-fd99-4e6f-83b1-8bfdce6bb093`（不含 `plan.md`）** | **FAIL**（仅 detail 一项） |

### 3.2 两条 FAIL 的根因（DB / trace 回填，不改判据）

- 预注册要验证的实质在 I6 成立：复用带机器可读 `risk_notices`（`code` ∈ {`invalidated`, `upstream_invalidated`}）、`answer_reuse=true`、`model_calls=0`、答案未变（R-42：失效只翻状态，不撤销结果）。
- I5 的 `invalidated_settlements=0` 是**计数口径**：被失效的结算绑定在 **item 级**（`settlement_bindings.name = 'source-item:<id>'`，另见 `settlement_source_item_bindings`），而 `ESISDatabaseDependencies.affectedClosure(rootID:relativePath:)` 按注释「Item-level settlements are intentionally excluded from file-level affectedClosure」排除 `source-item:%`；`settleWorkRootContents` 的 `invalidatedSettlements` 只累计这条 file 级闭包。`invalidateRetrievalSettlesTx` 翻的 `retrieval_settlements.status='invalidated'` 也不进这个计数。
- 真正的失效事件在 DB 里可查到（`settlement_validity_events`，19:42:23.376）：`0CFEF287-93D0-45AF-8C39-B953275B896A`（回答结算）与 `is-retrieval:0cfe8e60…` 两条 `validity=invalid`，`cause=source-item-revision:da53b41f-fd99-4e6f-83b1-8bfdce6bb093` —— 正是 I6 的 `risk_notices.detail` 那个串。它落在 I6 自己那条请求的检索记录之后（trace：19:42:23.375 新 retrieval settlement `is-retrieval:4d26be59…` valid → .376 旧的回答与检索结算 invalid → .378 `[IS_REUSE_RISK] notices=invalidated@0CFEF287-93D,upstream_invalidated@is-retrieval session=vcmm-inv1`），即 item 级观察在下次检索时比对出修订并沿 `affectedClosure(sourceItemID:)` 传播。
- 所以预注册写的「I5 `invalidated_settlements ≥ 1`」与「I6 `detail` 提到 `plan.md`」两条不中：前者是报告字段不含 item 级失效，后者是 notice 的 `detail` 就是 cause 串（`source-item-revision:<item_id>`），人读不出是哪份文件变了。

### 3.3 判读

- 本轮读到的链路：源文件改写 → 下一次检索观察到 item 修订 → 回答结算与其检索结算被标记 `invalid`（cause `source-item-revision:<item>`）→ 自动答案复用带 `risk_notices` 返回原答案、零模型调用。
- 登记两处口径缺口（不改判据、不改产品行为）：`/v1/vericarry/is/reconcile` 的 `invalidated_settlements` 在 item 级绑定路径上为 0；`risk_notices.detail` 不带文件路径。
- 不宣称：新问句会自动用新值作答（未设该判据，未测）；不宣称跨 root 类别。

## 4. 本轮未做（与预注册 §6 一致）

- ~~通用任务集上的 token / 延迟 / 成本 / 正确率端到端 A/B~~ → **2027-01-02 晚已补做**：见 [DIGEST_TASK_AB_PREREG_20270102.md](DIGEST_TASK_AB_PREREG_20270102.md) 与 [DIGEST_TASK_AB_RESULTS_20270102.md](DIGEST_TASK_AB_RESULTS_20270102.md)（12 任务 × raw/digest 两臂，装置 26/26 过；第 2 轮 raw 6/12、digest 5/12，两臂各 5 条 completion 封顶空回复；prompt −0.8%；n=12 单模型）；
- 「换机」/ 首次启动 / 第三方环境复验（本轮以 build 94 装机件 + SIGKILL 冷启动为限）；
- 语义充分性（Open Problems #15 未关闭，本轮不宣称；AB RESULTS 是边界探针，不关闭 #15）。
