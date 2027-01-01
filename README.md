# VeriCarry

> **做完的工作结算成信息，下一轮接着用，不重算。**
>
> Settle completed work into information the next run can reuse — without recomputing it.

> 信息保留来源、版本与依赖；Digest 替换冗长历史和工具调用上下文，后续只追加增量。

一次模型调用会结束，一个会话可以关闭，模型进程和它的 KV Cache 也可以被释放。但已经完成、已经结算的工作，不应该因此消失。

VeriCarry 为本地与云端 Agent 提供持久化的信息空间与执行连续性运行时：把结果连同来源、版本、依赖与有效性依据结算保存，让后续执行重新检索、核验并消费，而不必把全部历史重新塞进上下文。**它不是推理引擎，也不是 Agent Planner**；模型负责推理，Agent 负责规划和工具调用，VeriCarry 管理它们周围的信息与执行生命周期。

## 它是什么

**ES（Execution State）** 记录执行身份、谱系、位置、分支与推进关系，决定一次执行如何继续；它不是模型进程，也不是 KV Cache 的别名。

**IS（Information Space）** 是语义有效性的账本：结果不只是文本，而带有内容完整性、来源、版本、依赖闭包、有效性与结算合同。**完整性**是硬条件——记录缺失、迁移旧数据、内容为空都不可复用；**新鲜度**是风险状态——来源变化、上游失效、内容被改写仍可复用，风险随结果交给消费方。失效推翻的是「它仍然适用于现在」，不是「它曾经被正确结算」。

**Backend / 载体**：MLX、llama.cpp、模型进程与 KV Cache 承担实际计算和物理状态；它们可以替换，但不替代 ES 的执行权威或 IS 的信息有效性判断。物理前缀 / KV 复用仍受模型、tokenizer、KV 布局、命名空间与前缀内容约束。

**Digest 替换 + 增量** 把 ES 与 IS 闭合在同一份字节上：已结算轮次先变成带来源的机械摘要，替换历史消息与工具调用内容；重建只追加新结算轮、块首固定，已提交前缀不因语义增长而重写。冻结块在进程内 `ISContextLedger`，进程重启后重建一次；磁盘表 `is_render_snapshots` 只服务压缩摘要文本重建，不是 KV（[已废止 ADR](docs/decisions/ADR_IS_RENDERING_SNAPSHOT_PERSISTENCE_20261122.md)）。Digest 改变的是送入模型的上下文呈现，IS 决定信息是否仍可消费，KV 层决定物理表示是否可复用——三者配合，但不是同一项能力。

**IS 知识重构（`/is-refine`）** 是可反复进行的语义整合，不是一次性压缩或增量搬运：会话切到重构协议后，模型按 `isrefine prompt` 给出的房间规则块把原始问答流水打散重组为少量核心主题与依据边，`isrefine` 护栏校验 plan 后写入工作副本，`isrefine finish` 用新库替换旧库、旧库移入 backup 不删。新结算的轮次回到 inbox，下次再按增量 / 全库 / 单房间切片与既有知识一起整合。前提或数据更新导致的重算属于**过时**而非错误，保留或以 `supersedes` 指向新结论；失效不推翻可复用性。同代只按保留窗（默认 7 天）清理 per-request 行，知识对象与索引只增不删。

一句话：**完成 → 结算（ES/IS）→ 机械摘要 → 替换历史与工具调用内容 → 增量追加 → 下次执行检索/核验/复用。**

## 能力

| 能力 | 当前实现 |
|---|---|
| 受管推理入口 | 单端口提供 `/v1/chat/completions`、`/v1/completions`、`/v1/responses`、`/v1/messages` |
| Agent 接入 | `/v1/vericarry/*` HTTP 路由与信息空间消费协议；Codex、Qoder、ZCode 等走同一套路由 |
| 模型 | 内置 MLX；llama.cpp / GGUF 受管路径；也可接 Ollama、LM Studio、SGLang；支持云端上游路由 |
| 信息空间 | SQLite 持久化内容寻址对象、结算、来源与依赖、有效性与检索；轮次写入时生成机械摘要与关键词并按内容归入房间 |
| 知识重构 | `/is-refine` 会话协议＋`isrefine` CLI：`begin → rooms → prompt → apply → finish` 换代链，room 切片，plan 护栏校验（来源锚定、有界重试），换代换库留 backup；`sweep` 同代保留窗，`stats`/`audit`/`snapshot` 只读诊断 |
| 会话采集 | Markdown、Codex 日志、ChatGPT 导出、Google AI Studio、DeepSeek `conversations.json` |
| Digest 替换 | 按内容折叠历史消息与工具调用内容；覆盖校验不足时有界回退原文 |
| 配置与安全 | `~/.vericarry/config.json` 统一管理 `settings` / `models` / `tuning`，密钥在 macOS Keychain；默认只监听回环，局域网需 TLS 与客户端凭证 |
| 操作者界面 | macOS 菜单栏应用；Windows 托盘 + 原生 Win32 设置窗口；Linux 托盘（StatusNotifierItem）+ 原生 GTK3 设置窗口。无浏览器页面，宿主不提供 `/ui`；设置只在 `config.json`（云端 Key 在凭据存储） |

## 证据边界

我们区分**代码已实现**、**测试覆盖**、**真实机器读数**与**跨后端验收**，不把它们互相替代。

本机读数（2026-12-14 23:58 复算）：Digest 历史 **−49.4%**、被替换元素 **−64.3%**，逐日 −45.5% ~ −54.8%；下表是 22:11 快照。

- 渲染合同（纯函数、形状不变、易失层不落表、腿按操作分派、折与不折是结果比较）是当前产品不变量，见 [渲染是纯函数](docs/knowledge/invariants/INVARIANT_RENDER_IS_A_PURE_FUNCTION.md)。
- 引用研究裁定必须在本仓有落点，由 [裁定落点表](docs/knowledge/ruling-landings.tsv) 登记并由 `tools/ruling_landings.py` 校验。

| 读数 | 数值（2026-12-14 22:11 快照，字符口径） | 口径 |
|---|---|---|
| Digest 折叠 | 19.0 亿 → 9.6 亿字符（−49.5%） | 元素折叠前后；不含轮级替换自身节省与 `tool_calls.arguments` |
| 被替换元素 | 16.0 亿 → 5.6 亿字符（−64.4%） | 含工具调用参数 |
| 单请求节省 | 中位 −48.1%；p10 −19.0%；p90 −61.1% | 只统计发生折叠的行 |
| 增量重建 | `prefix_sha` 三次不变；`kept` 595 → 598 → 600 | 在 digest 替换和增量重建下，物理前缀命中属于架构必然结果；这是前缀内容与顺序的架构保证。后端是否真实复用对应 KV 另由运行读数（如 `cacheHitTokens`）证明，不由架构推断。 |

窗口随日志轮转滚动，数值会变：同一脚本 2026-12-14 23:31 复算为 8,253 行、−49.4% / −64.3%、中位 −47.8%。**引用必须带快照时刻**；复现 `python3 tools/digest_metrics.py`，完整口径见 [Digest 读数 ADR](docs/decisions/ADR_DIGEST_METRICS_20261214.md)。这些是渲染层读数；折叠量还取决于当时生效的 `tuning.digest*Chars` 预算（默认 900/240/1200/160，启动时读一次），不是产品常量。

研究假设、实验设计与原始读数在研究仓；本页只把已落地的实现与读数当产品事实，不把研究中的目标当成已交付能力。

## 安装与使用

- **下载**：前往 [GitHub Releases](https://github.com/slamfinger/VeriCarry/releases)；以对应版本的 [RELEASE.md](RELEASE.md) 核对提交身份、签名状态、文件大小与 SHA-256。主分支版本号不等于正式发布。
- **首次启动**：在 `~/.vericarry` 下初始化信息空间、配置和运行目录；已有数据库与配置按版本迁移，不应被当作可随意覆盖的临时缓存。
- **接入 Agent**：本机使用 OpenAI-compatible API 与 `/v1/vericarry/*` 路由；局域网客户端使用注册的客户端凭证。端点、身份与请求合同见 [Agent 接入说明](docs/AGENT-ACCESS.md)。
- **配置**：`~/.vericarry/config.json` 分 `settings` / `models` / `tuning`；缺失字段用代码默认值，云端密钥不写入该文件。便携宿主 `vericarry-server` 读同一份 `settings`，环境变量优先且只读不写。

## 文档

- [30 分钟外部入口](docs/REVIEW_ENTRY_30MIN.md)：读三样 · 跑一条最小链 · 给出判断。
- [Agent API 接入合同](docs/AGENT-ACCESS.md) · [文档导航](docs/README.md) · [代码地图](docs/code-map/README.md)
- [验收证据索引](docs/ACCEPTANCE_EVIDENCE.md)：多 Agent 客户端、本机大模型、跨平台发行与 Digest 各层级的证据位置与边界。
- [产品证据桥](docs/acceptance/README.md)：跨进程语义连续性、KV 增量复用、Digest 证据边界与外部复现指南的精简验收摘要；每条读数绑定读数当时的产品版本与二进制，不随新版 CI 自动升级。
- [可移植性底账](docs/code-map/PORTABILITY.md) · [当前未关闭问题](docs/knowledge/open-problems/README.md)
- [架构决策索引](docs/decisions/README.md) · [裁定落点表](docs/knowledge/ruling-landings.tsv)
- [研究仓 ES-IS-research](https://github.com/slamfinger/ES-IS-research)：研究假设、实验设计、原始读数与裁定记录。
- [当前发布记录](RELEASE.md) · [发布历史](docs/releases/README.md) · [部署与源码构建](部署指南.md)

## License

源码与参考实现采用 Apache-2.0；文档采用 CC-BY-4.0；VeriCarry 名称与官方品牌标识不随源码许可授予。模型权重不随本仓库分发。详见 [LICENSE](LICENSE)、[LICENSE-DOCS](LICENSE-DOCS)、[NOTICE](NOTICE)、[OPEN_SOURCE.md](OPEN_SOURCE.md)。
