# 2027-01-01 云端综合评价：核对与采纳记录

**来源**：2027-01-01 的云端综合评价（《VeriCarry 综合评价》7.2/10，基于 2027-01-01 的仓库、源码结构、CI、发行记录与自述证据）及其后续三轮问答（物理 → 语义 → 物理路线、第一阶段实验是否重要、研究仓实验数据是否要进产品仓）。文本为外部粘贴件，非本仓产出。

**性质**：本轮（2027-01-01）按该评价与建议做的核对、采纳与记录。它不是裁定，不改变任何产品行为。

## 1. 评价的核心判断（原文要点）

- 定位：技术野心较大、工程投入扎实、架构有差异化的 Agent 基础设施；目前更接近成熟度较高的研究型工程产品，而非已充分验证的通用生产级 Agent Runtime。
- 分项（主观评分）：架构设计 8.5、核心实现 8.0、代码组织 7.0、测试与 CI 8.5、文档与证据管理 8.5、安全与发行 6.5、产品成熟度 5.5、生态和社区 4.5；整体 7.2/10。
- 主要保留意见：核心架构主张缺系统级端到端证据；复杂度高；安全边界非企业级多租户；有未关闭的工程问题；社区与维护集中。
- 后续问答修正：把「第一阶段端到端实验缺口」等同于「产品核心实现不完整」是**不准确**的；第一阶段实验重要在**架构闭环的独立验证**（语义有效性 → 物理可复用性），不是产品功能补课。

## 2. 事实核对（对 2027-01-01 仓库状态）

| 评价里的说法 | 仓库核对 | 结论 |
|---|---|---|
| 最新发布对应的 release CI 13 个 Job 全成功（run 53090879411） | `gh run view 53090879411`：event=release，head `d3681379`，conclusion=success，13 个 job 全 success | 属实 |
| 实测执行数：Runtime 合同 836、Windows / Ubuntu 会话 227、LOCALBCore 75、macOS P0/P1 28、macOS 定向 9 | 该 run 日志可读到 `Executed 836 tests`、`Executed 227 tests`、`Executed 75 tests` 行；28 / 9 同见为该 run 内套件级计数 | 与日志一致 |
| 327 个 Swift 文件 / 116,584 行 | [docs/code-map/README.md](../code-map/README.md) 快照 `6d0961ed`：327 文件 / 116,584 行 | 属实 |
| Open Problems 仍有本地路径缺少身份字段、Agent 类别取证、W4 样本污染、断连重试前缀保留、Digest 自由文本语义充分性、冻结刷新成本读数 | [docs/knowledge/open-problems/README.md](../knowledge/open-problems/README.md) 第 4 / 5 / 6 / 7 / 15 / 1 条 | 属实（条目状态以该页为准） |
| macOS 发布包 ad-hoc 签名、未公证 | [RELEASE.md](../../RELEASE.md)：ad-hoc，未公证 | 属实 |
| build 91 没有证明安装版完成真实模型请求验收 | [PACK 91](../releases/PACK_v2.2.8-build91_20270101.md)「未证 / 边界」：未在装机件 91 上发真模型请求 | 属实 |
| build 47 `cacheHitTokens=11488`、`cacheEff=0.98`、`mode=prefix`、`promptTokens=199` | [PACK 47](../releases/PACK_v2.2.8-build47_20261220.md)：Codex CLI 实跑本地 MLX 一轮读数 | 属实（build 47 的读数） |
| build 49 记录了前缀追加、Digest 替换与工具腿折叠的真实 trace | [PACK 49](../releases/PACK_v2.2.8-build49_20261220.md)：`append` 35 / `diverged` 3、`gate=1` 39、`ELEMENT_PREFIX` 38 | 属实 |
| ES-IS-research 当前是 Private | 2027-01-01 GitHub API：visibility=`PRIVATE` | 属实 |
| 最近 30 条提交全部来自 `slamfinger`；当前无公开 Open Issues / PRs | `gh issue list` / `gh pr list` 均为空 | 属实 |
| 研究仓 README 说第一阶段 carrier independence / KV invalidation 已有真实模型运行级证据 | 与 `ES-IS-research` 记录一致：EP-1（MLX）、EP-2／EP-3（GGUF） | 属实，但见 §4 的补充 |

## 3. 建议的采纳

| 建议 | 处理 | 落点 |
|---|---|---|
| 建立产品证据桥 `docs/acceptance/`，四份报告各带统一字段 | **采纳** | [README.md](README.md)、[ES_IS_PHYSICAL_CONTINUITY.md](ES_IS_PHYSICAL_CONTINUITY.md)、[KV_INCREMENTAL_REUSE.md](KV_INCREMENTAL_REUSE.md)、[DIGEST_EVIDENCE_BOUNDARIES.md](DIGEST_EVIDENCE_BOUNDARIES.md)、[EXTERNAL_REPRODUCTION.md](EXTERNAL_REPRODUCTION.md) |
| 每项证据绑定当时运行的产品版本与二进制，不因最新版 CI 通过而升级为最新版验收 | **采纳**（写入证据桥「版本绑定原则」） | [README.md](README.md) |
| 澄清 `REVIEW_ENTRY_30MIN.md` 与研究仓的表述差异：加一张「验证对象 → 当前证据状态」区分表 | **采纳** | [REVIEW_ENTRY_30MIN.md](../REVIEW_ENTRY_30MIN.md) §2、[REVIEW_ENTRY_30MIN_EN.md](../REVIEW_ENTRY_30MIN_EN.md) |
| 不搬运研究仓；研究仓产生和检验主张，产品仓实现并提供交付验收，两仓用版本 / 哈希 / 证据索引连接 | **采纳**（本目录只做摘要，原件留研究仓） | [README.md](README.md) |
| 100 轮 Digest 实验不作为通用语义充分性证明 | **采纳**（证据边界文档照此写） | [DIGEST_EVIDENCE_BOUNDARIES.md](DIGEST_EVIDENCE_BOUNDARIES.md) §3 |
| 路线建议：优先证明 ES/IS 实际系统价值；与 LangGraph / Letta / vLLM prefix caching / LMCache 做系统级对比；控制架构复杂度；增加独立维护与审查 | **记录，本轮不改产品行为**（路线建议，不是文档缺陷；对比实验与独立审查属后续工作） | 本文件 |
| 原评价「成熟研究型工程产品，但核心系统级实现还不够完整」的笼统定位 | **评价方已在后续问答中自行撤回**；本仓采纳修正后的定位：完整客户端已有，待补的是「核心架构主张的系统级独立验证」 | 区分表 |

## 4. 核对后的补充 / 保留

1. **GGUF 续接证据的版本边界**：评价把「KV 失效后新 ES 续接」列为「有 GGUF 四臂真机实验」，属实；但该实验走的是 `previous_es_state_id` 续接合同，该合同已于 2026-12-27 由 owner 裁定整批撤除（`f41d0c00`），对应测试套件也已删除。因此这条证据只绑定 2026-11-10 `346beda` 与 2026-11-16 `014b6f9` 两个基线，当前 build 91/92 上没有这条路径可复跑。证据桥里写明（[ES_IS_PHYSICAL_CONTINUITY.md](ES_IS_PHYSICAL_CONTINUITY.md) §5、§6）。
2. **EP-1 的勘误随证据走**：MLX 跨进程实验的「KV 绑定表不存在」一说是测量器误读（原记录 2026-11-12 已勘误）；证据桥照录勘误，不引用「零 KV 绑定表」的说法。
3. **原始记录缺项如实标注**：评价建议的统一字段里，tokenizer 与硬件型号在原始记录中未逐项单列（只有「本机 Apple Silicon macOS」一类的载体/模型/引擎身份）。证据桥不补造，按「缺项标缺」处理。
4. **D6 原始日志不存在**：owner 2026-11-16 已裁定不入仓（账本 A-11）；评价没有提到这点，证据桥与复现指南把它写明（[EXTERNAL_REPRODUCTION.md](EXTERNAL_REPRODUCTION.md) §3）。

## 5. 外部咨询

本轮未咨询外部模型（协议里的 `gpt-6-luna` 一档）：这是以仓库与研究仓既有记录为据的文档 / 记录整理，不含需要外部判断的代码改动；核对一律以本仓 `gh` 查询与源文件为准。
