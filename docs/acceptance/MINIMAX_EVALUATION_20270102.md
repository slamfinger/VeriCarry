# 2027-01-01 的 MiniMax Code 审核：逐条核对与处置

**来源**：2027-01-01 22:48 的 MiniMax Code 会话（`mvs_5f1c4fd04dfe45dbb47603c7851ebd08`），经其服务端抓取 GitHub API / README / SECURITY.md / CONTRIBUTING.md / ci.yml 后给出的审核结论（「最有价值的主张」「5 条风险」「建议」「最需质疑的说法」）。文本为外部审核件，非本仓产出。

**性质**：本轮（2027-01-02）按该审核逐条核对与处置（采纳 / 部分采纳 / 接受为边界 / 未动），补的实验见 [MINIMAX_SUPPLEMENT_RESULTS_20270102.md](MINIMAX_SUPPLEMENT_RESULTS_20270102.md)（预注册 [MINIMAX_SUPPLEMENT_PREREG_20270102.md](MINIMAX_SUPPLEMENT_PREREG_20270102.md)）；逐条判读见 RESULTS。不是裁定，不改变产品行为（只修了两处文档漂移）。

## 1. 审核的要点（原文要点）

- 最有价值 / 最具差异化的主张：把 Agent 的执行连续性与持久化知识从模型进程与上下文窗口里剥离，并让可复用信息带来源、版本、依赖与有效性状态；**方向可信，但「架构描述可信度高于效果证据可信度」**。
- 5 条风险：① 正确性——压缩不等于安全复用，自动答案复用需要失效传播证据；Digest 自由文本语义充分性、断连重试前缀保留仍在 Open Problems。② 成熟度——build 91 没在装机件发真模型请求、没换机/首启/第三方复验；`SECURITY.md` 仍写 v2.2.8 (33)（文档漂移）。③ 可维护性——337 文件 / 11.7 万行 Swift、单人维护、大文件多。④ 社区——0 star/0 fork/无外部 PR；研究仓 API 404。⑤ 安全与许可边界——单用户本地运行时、ad-hoc 未公证、源码 Apache-2.0 / 文档 CC-BY-4.0 / 名称与品牌不授权 / 模型权重不分发。
- 建议：最有说服力的下一步不是再堆字符节省数字，而是公开**可独立复跑的评测**：任务集、模型与 tokenizer、原始提示与摘要、token/延迟/成本变化、答案正确率与失败分类，并含跨会话、依赖变更、断连重试与升级后的状态恢复。
- 最需要被质疑的公开说法：「已完成工作后续可以复用、无需重算」。

## 2. 逐条处置

| # | 审核里的说法 / 建议 | 仓库核对 | 处置 | 落点 |
|---|---|---|---|---|
| 1 | 核心效果证据只有渲染层字符口径（−49.5% / −64.4% / 中位 −48.1%），缺 token / 延迟 / 成本 / 正确率 | 属实；[DIGEST_EVIDENCE_BOUNDARIES.md](DIGEST_EVIDENCE_BOUNDARIES.md) 已写明同一界限 | **已补做**：X1/X1b/X2/X3 逐请求记下 `prompt_tokens` / `cached_tokens` / `completion_tokens` / 墙钟与 nonce 正确性；通用任务集 A/B（12 任务 × raw/digest 两臂，判分与失败分类，token/墙钟）见 [DIGEST_TASK_AB_RESULTS_20270102.md](DIGEST_TASK_AB_RESULTS_20270102.md)：装置 26/26 过，第 1 轮 24/24 全对，第 2 轮 raw 6/12、digest 5/12，两臂各 5 条 completion 封顶空回复，prompt −0.8%；n=12 单模型，未观察到预注册的 C/D 族方向，不宣称正确率相等或语义充分性 | RESULTS §1–§3、§4；AB RESULTS |
| 2 | 断连 → 重试的前缀保留（Open Problem #7）触及核心价值 | 属实；[open-problems/README.md](../knowledge/open-problems/README.md) 第 7 条状态「未关闭，待安装版验收」 | **采纳**：X2 在 build 94 装机件上按两种断连时机实测（prefill 中 close / 首块后 close），11/11 PASS；重试 `cached=3137/3141`、`3134/3138`，负控新会话 `cached=0` | RESULTS §2；`tools/disconnect_retry_probe.py` |
| 3 | 自动答案复用若没有可靠的失效传播，会把陈旧信息变成隐蔽的正确性故障 | 属实；R-42 的设计是「失效只翻状态、不撤销结果，复用随带风险提示」 | **采纳**：X3 实测源文件改写 → 失效（`settlement_validity_events`：`invalid`，cause `source-item-revision:<item>`）→ 复用带 `risk_notices`（`invalidated` / `upstream_invalidated`）、答案未变、零模型调用；两条预注册判据 FAIL 原样保留（reconcile 计数 0；notice `detail` 不含文件路径） | RESULTS §3 |
| 4 | build 91 没在装机件发真模型请求、没换机/首启/第三方复验 | 属实（[PACK 91](../releases/PACK_v2.2.8-build91_20270101.md)「未证 / 边界」；build 94 的打包记录同样只做卷内验证） | **部分采纳**：X1/X1b 在 build 94 装机件（`e0005f9a…`）发真 GGUF 模型请求并 SIGKILL 冷重启：`on_disk` → `models/load` → 零调用复用 → digest 后三次续接复用 → 重启后同形再成立。「换机」「第三方环境」仍未做 | RESULTS §1 |
| 5 | `SECURITY.md` 仍写最新版 v2.2.8 (33)（与 v2.2.8 (91) 不一致） | 属实，文档漂移 | **采纳（直接修）**：改为不钉 build 号，指向 `RELEASE.md` / `README.md` | `SECURITY.md` |
| 6 | `CONTRIBUTING.md` 称 macOS targeted-test job 允许失败，但 `ci.yml` 无 `continue-on-error` | 属实（`ci.yml` 没有 `continue-on-error: true` 的 job；macOS job 都在 `xcode-27` 上且阻断） | **采纳（直接修）**：改为「每个 job 都阻断；macOS job 排不到 runner 被 GitHub 标 cancelled 时重跑，不当测试失败」 | `CONTRIBUTING.md` |
| 7 | Digest 自由文本摘要的通用语义充分性未证明 | 属实；[open-problems/README.md](../knowledge/open-problems/README.md) 第 15 条未关闭 | **未动（本轮不宣称、不做通用语义评测）**；2027-01-02 起作为单独研究课题立项：`ES-IS-research:docs/research/digest-sufficiency/TOPIC_DIGEST_SEMANTIC_SUFFICIENCY_20270102.md` 与同日 A/B 边界探针（DIGEST_TASK_AB_RESULTS_20270102.md，12 任务）——两者都不关闭第 15 条 | RESULTS §4；AB RESULTS |
| 8 | 可维护性：337 文件 / 11.7 万行 Swift、大文件多、单人维护 | 属实（[code-map](../code-map/README.md) 快照） | **接受为边界**（不是实验可证） | — |
| 9 | 0 star / 0 fork / 无外部 PR / 提交全为本人 | 属实（GitHub API，2027-01-01） | **接受为现状边界**；本轮不改 | — |
| 10 | 研究仓 API 404 削弱研究依据的可核验性 | 属实，但原因是 **private**（2027-01-01 GitHub API：`visibility=PRIVATE`，[README.md](README.md) 已写明），不是仓库缺失 | **记录（已写明边界）**；本轮不搬运研究仓 | [README.md](README.md)「它是什么」 |
| 11 | ad-hoc 签名、未公证；单用户本地运行时，不是加固多租户服务 | 属实（[RELEASE.md](../../RELEASE.md)、`SECURITY.md`「Current security boundary」） | **接受为边界**；许可 / 边界做静态审计（§3），不当作实验 | §3 |
| 12 | 最需质疑：「已完成工作后续可以复用、无需重算」 | — | **部分回应**：X1 G4 与 X1b G4 的零调用复用（`model_calls=0`、答案相等、`[llama.cpp]` 零活动）与 X2/X3 是这条的窄口径读数；通用任务上的正确率仍未证明 | RESULTS §1.4、§2、§3 |

审核给潜在用户 / 潜在贡献者的建议（用可丢弃数据目录试用、实测 token/延迟/正确率、不把本地 API 暴露到不可信网络、先按具体模型 + Agent 组合验收、贡献先选边界清楚的模块并带可复现测试、核对许可证范围）**接受为对外说明，非本仓行动项**：对应边界已写在 `SECURITY.md`「Current security boundary」、`CONTRIBUTING.md`「Scope / Licensing / Release hygiene checks」、`TRADEMARKS.md` 与上面的 §3；「通用任务集正确率」的缺口登记在 RESULTS §4。

## 3. 许可 / 边界静态审计（不当作实验）

- 源码 Apache-2.0（`LICENSE`）；文档 CC-BY-4.0（`LICENSE-DOCS`）；`TRADEMARKS.md` 写明 `VeriCarry` 是临时公开名、名称/标志不属于源码或文档许可的授权、不宣称注册或独占；`THIRD_PARTY_NOTICES.md` 列出 12 个运行时依赖（MIT / Apache-2.0）、llama.cpp 为可选外部进程（MIT，用户自装）、不分发模型权重；`NOTICE` / `OPEN_SOURCE.md` 同界。
- 与审核一致：不能把「代码 Apache-2.0」读成所有资产无约束。本轮静态审计未发现需要改的新矛盾。

## 4. 外部咨询

本轮未咨询 `gpt-6-luna`：处置按已冻结的预注册判据与本仓既有记录执行，无新的架构分歧需外部裁决；本轮没有产生需要「先咨询再发单」的代码缺陷单（X1/X1b/X3 的 FAIL 已按预注册原样登记为装置 / 口径问题，见 RESULTS §1.2、§1.3、§3.2）。

同日的 digest 任务集 A/B（[DIGEST_TASK_AB_RESULTS_20270102.md](DIGEST_TASK_AB_RESULTS_20270102.md)）同样未咨询 `gpt-6-luna`：判分规则与装置判据在跑前已随预注册写定，结果是确定性子串判分，没有新的架构分歧或需外部裁决的代码缺陷；本轮的失败（completion 封顶空回复）按预注册原样登记，不改判据。
