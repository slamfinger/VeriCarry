# 产品证据桥（docs/acceptance）

**状态**：2027-01-01 建立，回应同日云端综合评价的建议（把三条核心证据的精简、可审计版本放进产品仓，并澄清 30 分钟入口与研究仓表述的差异）。评估本身与采纳记录见 [CLOUD_EVALUATION_20270101.md](CLOUD_EVALUATION_20270101.md)。

**它是什么**：研究仓 `ES-IS-research` 里已有的关键实验数据（跨进程语义连续性、KV 失效后续接、物理前缀增量复用、Digest 证据边界）在**产品仓**的精简验收落点。每份只写已经存在、可复核的读数及其边界，并写明实验当时绑定的产品版本与二进制身份。

**它不是什么**：不是研究档案，不搬研究仓——预注册、失败实验、原始日志与裁定历史仍留 `ES-IS-research`；不替代源码、测试和原始打包记录；不把历史读数升格为当前版本读数。

**为什么需要**：研究仓当前为 **private**（2027-01-01 用 GitHub API 核实 `slamfinger/ES-IS-research` visibility=`PRIVATE`），外部读者能读产品仓、读不到研究仓。所以「作者取得了实验数据」「产品仓宣称某项能力」「第三方能独立核查」三件事不能自动画等号；本目录是公开可读的证据落点。

## 文档

| 文件 | 回答的问题 | 读数当时绑定的版本 |
|---|---|---|
| [ES_IS_PHYSICAL_CONTINUITY.md](ES_IS_PHYSICAL_CONTINUITY.md) | 进程死 / KV 失效之后，已结算信息还能不能被新执行消费或续接 | 2026-11-10 `29217b0`（MLX）；2026-11-10 `346beda`、2026-11-16 `014b6f9`（GGUF） |
| [KV_INCREMENTAL_REUSE.md](KV_INCREMENTAL_REUSE.md) | 真实推理后端是否报告了物理前缀复用（`cacheHitTokens`）、Digest 替换与增量追加的读数 | build 47 / build 49（2026-12-20） |
| [DIGEST_EVIDENCE_BOUNDARIES.md](DIGEST_EVIDENCE_BOUNDARIES.md) | 字符压缩、Token、召回、语义充分性各自证明了什么、没证明什么 | 2026-12-14 读数窗口；2026-12-12 100 轮实验（安装版 build 28） |
| [EXTERNAL_REPRODUCTION.md](EXTERNAL_REPRODUCTION.md) | 第三方用公开仓库能跑到哪一层、需要什么前置、哪些跑不了 | 2027-01-01 现状 |
| [THREE_LAYER_PREREG_20270101.md](THREE_LAYER_PREREG_20270101.md) | 当前基线（build 93）三层统一实验的预注册：步骤、判据、负控、证伪条件 | build 93（`3f3d7597`，二进制 `303d436d…`） |
| [THREE_LAYER_RESULTS_20270101.md](THREE_LAYER_RESULTS_20270101.md) | 三层统一实验：同 turn tool 腿续接装置下 Attempt 5/6 闭合；预注册复跑 Attempt 10 验证 digest 转换后连续三次续接均物理复用（14/14 PASS） | build 93（`3f3d7597`，二进制 `303d436d…`） |
| [GGUF_CARRIER_PREREG_20270101.md](GGUF_CARRIER_PREREG_20270101.md) | 第二载体（llama.cpp / GGUF）同一三层判据的预注册：读数装置（usage.cached_tokens）、23 条判据、Attempt 1 失败与修订 | build 93（`3f3d7597`，二进制 `303d436d…`） |
| [GGUF_CARRIER_RESULTS_20270101.md](GGUF_CARRIER_RESULTS_20270101.md) | GGUF 载体链：Attempt 2 23/23 PASS（digest 转换后连续三次续接复用，SIGKILL 重启后同形再成立）；Attempt 1 FAIL 保留 | build 93（`3f3d7597`，二进制 `303d436d…`） |
| [MINIMAX_SUPPLEMENT_PREREG_20270102.md](MINIMAX_SUPPLEMENT_PREREG_20270102.md) | 2027-01-01 MiniMax Code 审核建议的三项补充实验（X1 装机件真模型链 / X2 断连重试 / X3 源变更失效传播）的预注册：步骤、判据、负控、证伪 | build 94（`2765be56`，二进制 `e0005f9a…`） |
| [MINIMAX_SUPPLEMENT_RESULTS_20270102.md](MINIMAX_SUPPLEMENT_RESULTS_20270102.md) | 三项补充实验的读数：X1 21/23、X1b 21/22、X2 11/11、X3 5/7（FAIL 原样保留并写根因） | build 94（`2765be56`，二进制 `e0005f9a…`） |
| [DIGEST_TASK_AB_PREREG_20270102.md](DIGEST_TASK_AB_PREREG_20270102.md) | 通用任务集 A/B（raw vs digest）的预注册：12 任务 4 族、判分与失败分类、装置成立判据（跑前写定） | build 94（`2765be56`，二进制 `e0005f9a…`） |
| [DIGEST_TASK_AB_RESULTS_20270102.md](DIGEST_TASK_AB_RESULTS_20270102.md) | 通用任务集 A/B 的读数：装置 26/26 过；第 1 轮 24/24 全对，第 2 轮 raw 6/12、digest 5/12；两臂各 5 条 completion 封顶空回复；prompt −0.8% | build 94（`2765be56`，二进制 `e0005f9a…`） |
| [MINIMAX_EVALUATION_20270102.md](MINIMAX_EVALUATION_20270102.md) | 2027-01-01 MiniMax Code 审核的逐条核对与处置（采纳 / 部分采纳 / 接受为边界 / 未动） | — |
| [CLOUD_EVALUATION_20270101.md](CLOUD_EVALUATION_20270101.md) | 2027-01-01 云端综合评价的逐条核对与采纳 / 驳回记录 | — |
| [kp_migration_audit_20270102/README.md](kp_migration_audit_20270102/README.md) | KP schema 步（设计文档 v75 / 实际 ledger v76）在真实 v74 库副本上的迁移审计 M1–M15（15/15 PASS，含真实 v73 样本升级路径） | `e6cb29dc`（server `1c868068…`） |

## 统一口径（每份报告都记录）

- 产品 commit、build 与二进制 SHA-256；
- 模型、tokenizer、引擎版本与硬件；
- 实验步骤、控制臂与判定标准；
- 实际结果与样本量（n 如实标注）；
- 运行日志、关键回执与 SHA-256 清单（或在原始记录里的位置）；
- 已证 / 未证；
- 对应研究仓原始记录与历史修正（勘误、裁定）。

原始记录里没单列的字段（如 tokenizer 版本、硬件型号）如实标缺，不补造；硬件一律记到记录里写过的粒度（如「本机 Apple Silicon macOS」）。

## 版本绑定原则

每一项证据绑定到**当时真正运行的产品版本**；历史版本的读数不因最新版本通过 CI 而自动升级为新版本验收。例如 build 47 的 `cacheHitTokens=11488` 是 build 47 的读数，不是 build 91/92 的运行成绩。

## 当前状态（2027-01-02）

- 当前发布：`v2.2.8-94`（tag `v2.2.8-94` → `397890ca`，DMG `VeriCarry-v2.2.8-94-e0005f9a.dmg`，23,971,000 bytes，SHA-256 `161c8c82…e4f51`，可执行文件 `e0005f9a…0ac7`，ad-hoc）。见 [RELEASE.md](../../RELEASE.md) 与 [PACK 94](../releases/PACK_v2.2.8-build94_20270102.md)。release 事件 CI run [`53194673578`](https://github.com/slamfinger/VeriCarry/actions/runs/53194673578) 13 个 job 全 success，并补挂 5 个便携包与 `SHA256SUMS.txt`；push run [`53180994609`](https://github.com/slamfinger/VeriCarry/actions/runs/53180994609)（head `d1d3e656`）12 success + 1 skipped。**build 94 的打包记录只做卷内验证**（PACK 94「未证 / 边界」）；2027-01-02 的 MiniMax Code 补充实验（[MINIMAX_SUPPLEMENT_RESULTS_20270102.md](MINIMAX_SUPPLEMENT_RESULTS_20270102.md)）在 **build 94 装机件 `e0005f9a…` 上**发了真 GGUF 模型请求并做了 SIGKILL 冷重启、断连重试与源变更失效读数，这是 build 94 的第一批真模型读数。此前各报告仍各自绑定其运行版本（build 47/49/93 等），不因 94 发布或本轮读数而升级。
- 前一发布为 `v2.2.8-91`（DMG `VeriCarry-v2.2.8-91-48411f86.dmg`，SHA-256 `7628e0b7…ba3c`）；release 事件 CI run [`53090879411`](https://github.com/slamfinger/VeriCarry/actions/runs/53090879411)（head `d3681379`）13 个 job 全 success。构建 92–93 只在本机验证、从未发布。
- 91 → 94 之间：2027-01-01 静态代码审核走完九轮「报告 → 逐条修 → 推 main → CI → 再复核」闭环（`4a25c0a3` … `ac577355`；review9 基线 `f46fb0ff`，无 P1/P2），另加 GGUF/llama.cpp 载体的 `tool_choice` 与运行时治理、Anthropic 流式编码失败消费、Oversized `maxTokens` 有效值规则、IS 消费协议 v20（build 92）与 `ESISRefinement` 拆成职责文件（build 93）。逐条见 [发布说明](../releases/RELEASE_NOTES_v2.2.8.md) 第三十二节。
- build 93 的三层统一实验已在 live 实例闭合（Attempt 5/6；预注册重复续接 Attempt 10 14/14 PASS，见 [THREE_LAYER_RESULTS_20270101.md](THREE_LAYER_RESULTS_20270101.md)）。这是**已有安装版 + 模型权重 + 运行实例**前提下的复跑，不是零构建 30 分钟演示，也尚未经第三方独立复跑。
- 2026-12-27 起（`f41d0c00`），`/v1/responses` 上的续接／消费扩展字段（`previous_es_state_id`、`continuation_settle`、`result_contract`、`settlement_consumption`、`recompute_policy` 等）与对应 422／501 拒绝入口已整批撤除（owner 裁定）；当前产品保留 IS 路由（`/v1/vericarry/es/settle`、`/v1/vericarry/es/consume`）、IS 自动答案复用与 RuntimeContract 里的结算消费域代码。2026-11-10／11-16 的 GGUF D6 续接实验跑在被撤除的 `previous_es_state_id` 路径上，见 [ES_IS_PHYSICAL_CONTINUITY.md](ES_IS_PHYSICAL_CONTINUITY.md) §6。

## 证据状态区分表

| 验证对象 | 当前证据状态 |
|---|---|
| ES/IS 跨进程语义连续性（SIGKILL → 冷启动 → 零调用消费） | 有 MLX 真实实验（2026-11-10，n=1，`29217b0`） |
| KV 失效后新 ES 续接 | 有 GGUF 四臂真机实验（2026-11-10 `346beda`；2026-11-16 `014b6f9` 复跑 19/19） |
| 同进程 Digest 后的物理前缀增量复用 | 有真实 MLX 运行读数（build 47 `cacheHitTokens`、build 49 trace） |
| 两种载体对两种语义消费路径的普遍支持 | 尚未证明 |
| 三个层次合并为一条可公开复现的完整实验链 | 有 build 93 可复跑统一链（`tools/three_layer_probe.py`；Attempt 5/6 闭合，Attempt 10 重复续接 14/14 PASS） |
| 同一三层判据在第二载体（llama.cpp / GGUF）上成立 | 有 build 93 GGUF 载体链（`tools/gguf_carrier_probe.py`；Attempt 2 23/23 PASS，Attempt 1 FAIL 保留） |
| build 94 装机件上的真模型链（digest 转换 → 三次续接复用 → SIGKILL 冷重启 → 零调用复用 → 重启后同形再成立） | 有 2027-01-02 X1/X1b 读数（n=1/步，21/23 与 21/22 判据 PASS，FAIL 原样保留；`tools/gguf_carrier_probe.py`） |
| 断连 → 重试的物理前缀保留（Open Problem #7） | 有 2027-01-02 X2 读数（两种断连时机各 n=1，11/11 PASS；build 94 装机件，`tools/disconnect_retry_probe.py`） |
| 源文件变更 → 失效传播 → 自动答案复用带风险提示 | 有 2027-01-02 X3 读数（5/7 PASS：复用带 `invalidated` / `upstream_invalidated` 提示且答案未变；reconcile 计数与 notice `detail` 两条口径 FAIL 保留） |
| 通用任务集上的 token / 延迟 / 正确率 A/B（raw vs digest） | 有 2027-01-02 小样本读数（12 任务 × 2 臂，装置 26/26 过；第 2 轮 raw 6/12、digest 5/12，失败以 completion 封顶空回复为主，未观察到预注册的 C/D 族方向；prompt −0.8%；`tools/digest_ab_eval.py`） |
| Digest 自由文本摘要的通用语义充分性（Open Problems #15） | 尚未证明（上述 A/B 是边界探针，不关闭 #15） |

同一张表也写进了 [30 分钟外部入口](../REVIEW_ENTRY_30MIN.md) §2 与 [英文稿](../REVIEW_ENTRY_30MIN_EN.md)。

## 维护规则

- 新读数只向对应文档**追加带日期的条目**；不改写旧条目，不把未证升格为已证。
- 引用研究仓用 `ES-IS-research:<path>`；本仓不再复制研究原件。
- 读数与当前源码行为不一致时，以源码与最新打包记录为准，并在文档里写明版本差。
- 本目录引用的研究裁定（R-ID）必须已在 [裁定落点表](../knowledge/ruling-landings.tsv) 登记，由 `tools/ruling_landings.py` 校验。
