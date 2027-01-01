# ES/IS 物理连续性证据（跨进程存活 · KV 失效 · IS 消费 · 新 ES 续接）

**性质**：证据桥摘要。读数来自产品仓与研究仓既有记录，本文不新增读数；每条写明绑定版本、二进制身份、判据、样本量与边界。原始记录在 `ES-IS-research`（当前 private，路径照抄）。

**它回答**：一个已经结算的工作，在旧进程死亡、旧 KV 被主动失效或引擎重启之后，还能不能被新的执行取回（零模型调用消费）或接着推进（带模型调用的续接）。

**它不回答**：跨模型 / 跨平台的普遍支持；当前发布版本（build 91/92）上的复现——见 §6。

## 1. 证据总表

| 编号 | 日期 | 产品基线 | 载体 / 模型 | 结果 | 样本量 | 原始记录 |
|---|---|---|---|---|---|---|
| EP-1 | 2026-11-10 | `main` `29217b0`，Release 二进制 sha256 `4398b5aa…85fc5` | MLX · `mlx-community/Qwen3-Coder-30B-A3B-Instruct-4bit`（快照 `6e302ea6…`） | SIGKILL → 冷启动 → `outcome=consumed`、`model_calls=0`、值相等 | n=1（单结算、单轮消费） | `ES-IS-research:docs/research/experiments/EXPERIMENT_CARRIER_INDEPENDENCE_V0.1_20261110.md` |
| EP-2 | 2026-11-10 | `346beda` | GGUF · 真 `llama-server`（引擎口径见 §4） | D6 四臂 `Executed 4 tests, 0 skipped, 0 failures`，23 s | n=1（单模型加载、单 checkpoint） | `ES-IS-research:docs/research/experiments/gguf-d6-kv-invalidation-20261110/README.md` |
| EP-3 | 2026-11-16 | `014b6f9`（代码提交 `f0a8988`；后并入 `main` `d752f49`，PR #223） | GGUF · `gemma-4-12b-it-Q4_K_M.gguf` | 19 executed / 0 skipped / 0 failures（D6 四臂 + managed-entry 1 + 模型身份 14） | n=1 | `ES-IS-research:docs/research/settlement/REAL_MACHINE_GGUF_ARM_20261116.md`，证据包 `ES-IS-research:evidence/gguf-real-machine-20261116/` |

---

## 2. EP-1 · MLX：SIGKILL → 冷启动 → 零调用消费（2026-11-10）

### 2.1 装置身份

| 件 | 值 |
|---|---|
| 代码基线 | `HEAD 29217b0`（工作树净） |
| 二进制 | DerivedData Release，sha256 `4398b5aa15a24261d28057dd64ddec90fb2d960018846f56089d182007d85fc5` |
| 模型 | `mlx-community/Qwen3-Coder-30B-A3B-Instruct-4bit`（快照 `6e302ea6…`），加载 2 次（`global_load_ledger` seq 1/2） |
| 实验库 | `/tmp/esis-carrier/home/vericarry.sqlite3`（全新；生产库 sha 前后恒等） |
| 驱动 | `tools/baseline/carrier_driver.py` v1；产物 `runs/carrier-independence-20261110/`（ledger / manifest / summary / server-s1.log / server-s2.log） |
| 并行实例 | 生产 VeriCarry 实例（PID 20844）全程并行 → 全部时延读数 `contaminated=true`，不作区间引用 |

### 2.2 步骤与读数

| # | 步骤 | 读数 |
|---|---|---|
| 1 | 会话 1 spawn → `[READY]` → 注册 root | root `work-000000004991ef4b` |
| 2 | S0 真实生成（chat，max_tokens 256） | 7.828 s（contaminated）；结算 `15BA56DE…` / state `chat-d7b43f19…` |
| 3 | 声明复用契约 | `DECLARED` |
| 4 | 载体在场 | RSS 1.83 GB；`state/runtime.json`：backend=MLX Native、in_flight=1、RUNNING |
| 5 | **SIGKILL**（非优雅退出） | pid 44022 死亡、graceful=False、端口 8321 释放 |
| 6 | 会话 2 spawn（同一实验库，全新进程） | 新 pid 44049；`[READY]`；root 幂等重注册 |
| 7 | C 臂：显式消费杀前结算（`allow_recompute=false`） | `outcome=consumed`、`model_calls=0`、consumer ES `es-a557c956…`、派生结算 `5CD75C36…`（DERIVED_CONSUMPTION）、值经 get-value 准入读路径比对**相等**、0.022 s（contaminated） |
| 8 | 回库补验 | `settlement_consumptions` 1 行（`model_calls=0`）+ `dependency_edges` kind=`settlement-consumption` 1 行 |
| 9 | R 控制臂：冷启动服务器对不同 demand 真生成 | 134 chunks、`answer_reuse` 缺席——零调用不是服务器死 |

### 2.3 判据

消费判据五件套（`consumed` / `model_calls=0` / 新 consumer ES / 新 DERIVED_CONSUMPTION 结算 / 消费账行 + 边）全部相对杀前账本为真；返回值与源结果相等。

### 2.4 勘误（2026-11-12，研究仓原文已并列）

- 原记录第 4 行「KV/carrier 绑定类表：schema 中不存在」与结论「零表」**不成立**：基线 `29217b0` 的 `ESISDatabase.swift`（:282）已有 `CREATE TABLE settlement_bindings(...)`，`SettlementKVBinding` 以 `kv.pool_key` / `kv.cache_fingerprint` 写入该表。
- 读到 `{}` 是测量器缺陷：`carrier_driver.py` 的 `kv_binding_reading()` 只枚举表名含 `%kv%` / `%carrier%` 的表，`settlement_bindings` 不匹配。
- 正确表述是「**本装置没有读到 KV 绑定行**」，不是「schema 没有这张表」；当日库里是否真有 `kv.*` 行已无法回查。其余读数（SIGKILL、冷启动、`consumed / model_calls=0`、控制臂 134 chunks）不受影响。
- 另一处已修的口径错误：消费账行 `new_consumption_rows=0` 是 v1 装置跨表 rowid 比较器口径错误，修正读数以回库直查为准（上表第 8 行）。

### 2.5 本实验不主张

- n=1：单结算、单轮消费，不构成样本。
- 时延全部 contaminated。
- 「KV 随进程释放」是 OS 进程死亡的直接推论 + RSS 归零观测，**未做逐层 KV 内部取证**。
- 消费的 demand 是 exact-repeat 类、C 臂显式 opt-in；自动答案复用路径不在这轮。

---

## 3. EP-2 · GGUF D6 四臂：KV 失效 / 引擎重启后经 IS 续接（2026-11-10）

### 3.1 装置身份

- 装置：`VeriCarryTests/GGUFContinuationD6InvalidationTests.swift`（隔离根，真 `llama-server`）；提交 `346beda`（「D6 四臂补正控与重启重试；真机 4/4 通过」）。**该测试文件已于 2026-12-27 随续接合同撤除（§6），`346beda` 与 2026-11-16 基线里才有。**
- 证据形态：研究记录由 `346beda` 提交信息与测试源码断言整理，**没有**随仓的 `xcodebuild` 原始日志或账本。owner 于 2026-11-16 裁定原始日志不入仓（账本 A-11）；11-10 那遍的读数**只能靠提交信息转写**，第三方能核对的路径只有重跑（重跑得到的是新读数，不能逐项对账）。

### 3.2 四臂（每条臂先正控再失效，负控用幽灵锚 422 拒绝）

| 臂 | 失效方式 | 失效后发送带 `previous_es_state_id` 的续接 |
|---|---|---|
| A | `POST /slots/{id}?action=erase`（`n_erased`，同提示重放 `cached_tokens=0`） | |
| B | 引擎 sleep → 下次请求 wake（`--cache-ram 0`） | |
| C | 无 RAM prompt cache，父 slot 被覆盖后擦除（`--cache-ram 0`） | |
| D | 同一 `ManagedGGUFRuntime` stop → start；重启前端口释放、重启后 slot 表全零 | |

### 3.3 读数

- `Executed 4 tests, 0 skipped, 0 failures`，23 秒；四臂分别 5.6 / 5.6 / 3.9 / 6.8 秒。
- 每条臂的续接请求：`cached_tokens=0`、`input_tokens>0`、`output_tokens>0`——**真的调用了模型且没有旧 KV 贡献**；回答里的数字只可能来自 IS 准入取回的值（客户端这一轮不带任何数字）。
- 子结算 payload 摘要与父结算相等；子 ES 的 parent 指向父 ES；父结算没有被重写；隔离根外真实用户态写入 0。

### 3.4 两条仍未关闭的产品发现（2026-11-16 未重新验证，状态不变）

1. **能结算的续接只能复述准入取回的值**：续接结算施加 `referenceResultContractJSON`（`^RESULT=(.+)$` + `equals_binding`，content 钉在 `next_input` 上）；实测 `ANSWER=<值+1>` 流完 40 字节仍被 422 `NATIVE_RESULT_CONTRACT_REJECTED / PRODUCER_RESULT_FIELD_MISSING` 拒掉。
2. **失效不沿续接链传播**：子结算的 `upstreamDependencyClosure` 不含父结算，父被失效时子不会跟着失效；这条链上唯一的血缘是 ES 的 parent 边。

附带发现：子 ES 行的 `next_input` 在库里是 NULL（值只进内存投影），所以「取回值落盘」的可查证据是结算 payload 摘要。

### 3.5 本实验不主张

- 单次模型加载、`--parallel 1`、单 checkpoint、单引擎构建，不构成样本；只覆盖 D6 四臂那一条续接路径；MLX 侧与 `settlement_consumption` 路径本轮未测。
- 这是**带模型调用的 continuation，不是零调用消费**。
- 引擎口径未闭合（账本 A-13）：`346beda` 自陈引擎 `llama.cpp @ 0878f7c，0.7.0-dev build 1`，而本记录原句把 erase 语义 pin 在 `b11720`；两者 build 号不同（自管二进制在无 git 元数据源码树上构建，build=1 是 rev-list 计数）。重跑前先确认引擎，不要把 `b11720` 当已核事实。

---

## 4. EP-3 · GGUF 真机复跑：当前引擎 19 例（2026-11-16）

### 4.1 装置身份

| 件 | 值 |
|---|---|
| 代码基线 | 分支 `feat/r16-r17-consumption-and-root-identity`，tip `014b6f9`（代码提交 `f0a8988`，自 `main`=`f98e180`）；后以 PR #223 merge commit `d752f49` 并入 `main` |
| App 二进制 | `build/test/Build/Products/Debug/VeriCarry.app/Contents/MacOS/VeriCarry`，41,104 B，sha256 `d47b667d189f47a1b1c32bd5d9962a0549c851d0b3bdd3136082bbbfe36f8b66` |
| 引擎 | `~/.vericarry/bin/llama-server`，49,984 B，sha256 `3941efec3bdcd1e1378c85af3e392031b80f5e453153179e9d8bfb1bb05121fb`，`--version` = `0.7.0-dev (build 1, commit 0878f7c)` |
| 模型 | `gemma-4-12b-it-Q4_K_M.gguf`，7,121,861,440 B，sha256 `0a270ec9fe6b34f4a0d33992b6135117b484ebc4766ab76b51d4ae8c457e4c42` |
| 并行实例 | live app pid 55934（2.2.7-3）全程在跑；非干扰审计：真库 0 写入、hf cache 0 变化 |
| 证据包 | `ES-IS-research:evidence/gguf-real-machine-20261116/`（5 件，`MANIFEST.md` 逐件给 sha256） |

### 4.2 读数（run2，正式口径，`passed: true`，12 项检查全 true）

| 套件 | 用例 | 结果 | 耗时 |
|---|---|---|---|
| `GGUFContinuationD6InvalidationTests` | 4 | 0 failures | 24.497 s（5.348 / 5.711 / 4.785 / 8.652） |
| `GGUFManagedEntryRealModelE2ETests` | 1 | passed | 4.994 s |
| `GGUFModelIdentityTests` | 14 | 0 failures | 0.189 s |
| 合计 | 19 | `Executed 19 tests, with 0 failures (0 unexpected)` | 29.681 s |

**哈希口径注意**：证据包 `run2_test_cases.txt` 在 11-16 记录里的 sha256 是 `86a327c8…5d8db4`（5,544 B，抓取当时）；2026-12-17 的 SimiGo→VeriCarry 更名提交（`054716c`）只把文件里的套件名 `SimiGoTests` 改为 `VeriCarryTests`（40 行同构替换），当前树里该文件为 5,664 B、sha256 `cf93351136f5951601e46a9dc41086dcd849dae13f8cc5e9c69095af05f5ba81`。**行数、耗时与通过状态未变**。研究仓 2027-01-01 已补勘误（`ES-IS-research:docs/research/records/CORRECTIONS_20270101_RENAME_HASH_DRIFT.md`，提交 `5760eee` / PR #56）：`evidence/gguf-real-machine-20261116/MANIFEST.md` 刷新为现值、更名前旧值留档。

### 4.3 本实验不主张（研究记录 §5 七条原样成立）

1. **R-16 未证项 1 仍未闭合**：19 例里没有一例驱动 GGUF 上的零调用结算消费——「GGUF 真机不再出现 `.consumptionAuthorityUnavailable`」仍是推论。本轮证的是 R-16 把 handler 改为载体中立之后，GGUF 的续接 / managed-entry / 身份路径无回归；两者不得互替。
2. n=1，不与 11-10 四臂、不与 11 对 paired trials 合并。
3. 引擎对照未做（未在 `b11720` 二进制上复跑），「同 commit 不同构建产物行为一致」是推论。
4. MLX 侧真机对照未做。
5. 日志不含断言内部值（无 `n_erased` / `cached_tokens` 的 stdout 打印），读数形态是「断言全部成立 → passed」。
6. `GGUFManagedEntryHTTPTests`（15 例）未纳入；全量套件未跑。
7. 合并（`d752f49`）不把本轮读数升级为自己的验收：19 例仍是 n=1、仍是 `014b6f9` 那棵工作树上跑的。

---

## 5. 与当前产品的关系（2026-12-27 撤除；build 91/92 现状）

- 提交 `f41d0c00`（2026-12-27，owner 裁定）从 `/v1/responses` 撤除 VeriCarry 自造的续接／消费扩展字段：`previous_es_state_id`、`continuation_settle`、`result_contract`、`settlement_consumption`、`recompute_policy`、`idempotency_key`、`consumer_es_state_id`，以及三个 200 头之前的流式终态（422 `INPUT_ADMISSION_REFUSED`、501 `SETTLEMENT_UNSUPPORTED_ON_STREAM`、501 `SETTLEMENT_CONSUMPTION_UNSUPPORTED_ON_STREAM`）。删除 `HTTPServerResponsesCont.swift`、`ResponsesContPayloads.swift`、`Protocol/Continuation/`（留 `BranchLifecycle.swift`），并删掉以这些入口为前提的 11 个测试套件——其中包含 `GGUFContinuationD6InvalidationTests.swift`（647 行）。
- **保留**：IS 路由（`/v1/vericarry/es/settle`、`/v1/vericarry/es/consume`、`v1/vericarry/search`、`/is/object`、`chats/rounds`）、IS 自动答案复用、RuntimeContract 里的结算消费与 reusable-contract 域代码、分支 fork/delete、前缀内存池、`ExecutionStateGraph`。
- 后果：EP-2／EP-3 的续接走的是 `previous_es_state_id`，**build 91/92 上不存在这条 HTTP 路径**，不能在当前产品上按原命令复跑；这两条证据只对它自己绑定的基线成立。要在当前产品上重建同类读数，得改走 IS 的 `es/consume` 路由并重写装置。
- 当前产品里已有的零调用复用读数（同 scope 已结算答案）：**build 42** 安装版，`POST /v1/chat/completions`（`model=local`，已结算问句）→ `answer_reuse=true`、`model_calls=0`、带 `settlement_id`（[PACK 42](../releases/PACK_v2.2.8-build42_20261218.md) §已验证；[Open Problems](../knowledge/open-problems/README.md) 第 2 条已关闭）。**边界**：同 scope 自动复用，不是 SIGKILL→冷启动的跨进程场景，也不是 GGUF 工具。build 91 装机件未发真模型请求（[PACK 91](../releases/PACK_v2.2.8-build91_20270101.md)）。

## 6. 已证 / 未证

| 命题 | 结论 | 依据 |
|---|---|---|
| MLX 上结算跨进程死亡存活、全新进程零模型调用取回相等值（`29217b0`，n=1） | 已证（实验条件内） | EP-1 |
| 该实验中「KV 绑定」可观测面 | 只证「本装置未读到 KV 绑定行」；KV 内部状态未逐层取证 | EP-1 勘误 |
| GGUF 上四条 KV 失效 / 重启臂后经 IS 续接成功（`346beda`、`014b6f9`，n=1） | 已证（实验条件内；带模型调用，非零调用） | EP-2、EP-3 |
| GGUF 上的零调用结算消费 | 未证（R-16 未证项 1 未闭合） | EP-3 §4.3 |
| 两种载体 × 两条语义消费路径的普遍支持 | 未证 | 未测 |
| 当前发布版本（build 91/92）上的跨进程连续性复现 | 未测；续接入口已撤除 | §5 |
| 三层（物理 → 语义 → 物理）合并为一条公开可复现的全链 | 仍需独立验收 | [README](README.md) 状态表 |

## 7. 原始记录与修正

- EP-1：`ES-IS-research:docs/research/experiments/EXPERIMENT_CARRIER_INDEPENDENCE_V0.1_20261110.md`（含 2026-11-12 勘误段）。
- EP-2：`ES-IS-research:docs/research/experiments/gguf-d6-kv-invalidation-20261110/README.md`（含 2026-11-16 补充段：A-11 原始日志排除、三遍 D6 对账表、账本 A-13）。
- EP-3：`ES-IS-research:docs/research/settlement/REAL_MACHINE_GGUF_ARM_20261116.md` + `evidence/gguf-real-machine-20261116/`。
- 产品仓相关：`f41d0c00`（续接／消费扩展字段撤除）；[PACK 42](../releases/PACK_v2.2.8-build42_20261218.md)；[Open Problems](../knowledge/open-problems/README.md) 第 2 条。
