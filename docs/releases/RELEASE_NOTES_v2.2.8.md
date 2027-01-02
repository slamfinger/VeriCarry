# VeriCarry v2.2.8 发布说明

## 一、版本

| 项 | 值 |
| --- | --- |
| 版本 / 构建号 | 2.2.8 / 66 |
| 版本性质 | 正式发布（构建 62 之后的增量版本：第十五/十六轮审核采纳项——消费协议路由与聊天工具桥的命名空间边界修复；62 已发布，63–65 是本机候选，未发布） |
| 分支 / 提交 | `main`；发布时以 tag 指向的提交为准 |
| 平台 | Apple Silicon macOS 26.4+ |
| 产物 | `VeriCarry-v2.2.8-66-eae5b808.dmg` |
| 大小 | 23,780,054 bytes |
| DMG SHA-256 | `f28bba6f45833c082813fcf0528a24e196cd14b2e377695c1f481d074bfc7ff2` |
| 可执行文件 SHA-256 前八位 | `eae5b808` |
| 签名 | ad-hoc，未公证；首次打开需在「系统设置 → 隐私与安全性」放行 |

DMG 内 `VeriCarry.app` 共 24 个文件，不含任何 sqlite / jsonl / log。

产品是什么、安装形态与能力面，见 [v2.2.7 说明](RELEASE_NOTES_v2.2.7.md)。第一至九节保留
构建 33 的说明与证据；第十二节写构建 41 相对 33 的变化；第十三节写构建 48 相对 41 的变化；
第十四节写构建 50 相对 48 的变化；
第十五节写构建 51 相对 50 的变化；第十六节写构建 52 相对 51 的变化；
第十七节写构建 53 相对 52 的变化；第十八节写构建 54 相对 53 的变化；
第十九节写构建 55 相对 54 的变化；第二十节写构建 56 相对 55 的变化；
第二十一节写构建 57 相对 56 的变化；第二十二节写构建 61 相对 57 的变化
（构建 58–60 只在本机验证、从未发布，合并写在第二十二节）；第二十三节写构建 62
相对 61 的变化；第二十四节写构建 66 相对 62 的变化（构建 63–65 只在本机验证、
从未发布）。

## 二、一处配置

设置散落在各处的问题在本版收口：`~/.vericarry/config.json` 成为唯一入口。

- **安装即生成**：首启向导落位时写出 `config.json`；缺项按内置默认补齐，已有值不动。
- **硬编码参数外置**：窗口、预填、并发、检索、摘要、预算等常量改为从配置读取，改完重启生效。
- **大模型参数搬进来**：以前写在 plist 里的模型参数，现在由 `config.json` 承载并统一读写。
- **外部依赖自举**：`hf` 不再要求本机已装 Homebrew —— 有 brew 就用 brew，没有就用受管虚拟环境
  装 `huggingface_hub[cli]`，与 llama.cpp 一样落到 `~/.vericarry/bin`。

## 三、产品仓只留产品代码

- 研究资料整体迁出到 `ES-IS-research`，产品仓只留迁移记录（#463）。
- 无头实验入口与测量工具、四个研究开关一并移出（#471 / #472）。
- 首页重写为产品实现介绍，不再是研究专项的落地页（#489）。

## 四、接入：契约给方向，护栏不设门

- 消费契约挂进 agent 的指令块（#434），交付点收敛为一处（#435）。
- 拆掉三道曾把正常请求挡在门外的判据：`unknown_tool`、`session_id`、复用准入。
  工具是否可用是 agent 使用者的职责，VeriCarry 不再替客户端判定。
- 本地模型代称统一：客户端写 `local` 即接当前已加载的模型；换模型不再切断云端转发（#409）。
- 原行检索只在共享两个查询词时准入（#465），相关度排序、时间携带、关键词作为数据处理（#483）。

## 五、前缀、折叠与重建

- 分叉时用已结算的 digest 重建被客户端删掉的历史（#456）。
- 折叠跟随客户端数组：问句之后的腿不算（#459），重复问句折到最近一次（#404）。
- 一条拓扑规则取代客户端形状表（#482）；prompt 形状改为一次测量的 trace，不再落表、不再生成文件。
- 预填步长按本轮真实工作量取档，暖会话不再被误降档（#481）。

## 六、平台边界与界面

- 平台边界、模块划分与并发隔离声明（#485）：引擎、协议、信息空间分层，为移植 Windows / Linux 让路。
- 菜单与版本页：模型行即开关（点开即启动、再点即停），版本页收拢 API 地址（本地 / 局域网，可复制）
  与日志入口，设置面板变短（#484）。

## 七、本版内的修复

- **流式失败轮先落账，再发终止事件**：两条流式 lane 原本在 `defer` 里关闭待定轮，而终止事件已经
  进了发送队列；连接可能先关，账本比客户端自己的历史晚一轮。现在失败路径在发终止事件之前关闭待定轮
  （`terminalizePendingInfoTurn` 幂等，`defer` 再跑一次是空操作）。
- 摘要首行是标题不是结论（#457）；压缩应答在发送队列上收口（#460）；超限时保最新轮（#461）。
- 云端流在 `[DONE]` 之后没有 `finish_reason` 是供应商的省略，不再判成半截流（#407）。

## 八、证据

- CI：`Open Source CI` run 49091821389（head `77a959ca`），9 项成功、1 项预注册跳过
  （Real MLX smoke）。P0/P1 的 12 个用例组、answer-reuse 回归、targeted tests、
  Windows / Ubuntu 跨平台车道、LOCALB 核心包与 Release audit 全绿。
- 本地：Xcode Release 构建（`ENABLE_CODE_COVERAGE=NO CLANG_COVERAGE_MAPPING=NO`）无错误。
- 发布链：`release_chain.py` 7/7 PASS；`release_manifest.py check` PASS（567 输入 / 7 排除 /
  574 候选）；`open_source_audit.sh` 全 PASS。
- 打包核对：`hdiutil verify` VALID；`codesign --verify --deep --strict` 通过（adhoc）；
  包内 2.2.8 / 33，24 个文件，无 sqlite / jsonl / log；可执行文件路径字面量已擦除。

## 九、边界（这一版没有证明的）

- **流式失败轮的顺序修复没有本地复现**：原竞态在本机 5 次运行都没有出现，证据是 CI 上该 job 由红转绿。
  这是「按代码路径改对了」，不是「抓到了现场」。
- **安装版复验已做（本机）**：每次打包后都装进 `/Applications` 启动并跑真实请求，不是只在
  构建目录里跑。当前安装实例为 2.2.8 (36)（备份 35），进程自 2026-12-14 00:31 起服务，
  `~/.vericarry/logs/native_mlx_trace.log` 里是该实例写下的 `[DIGEST_*]`／`[ELEMENT_PREFIX]` 行。
  仍未做的是全新机器上的零配置首启与第三方用户环境。
- ad-hoc 签名、未公证；换机器首次打开要放行。
- `config.json` 的迁移只在开发机上验证：从旧 plist 读到的值与写入 `config.json` 的值一致，
  没有在全新机器上跑「零配置首启」。

## 十、本构建（2）相对（1）

- `/v1/models` 一行一个名字：本地只公布 `local`，云端行用供应商自己的模型 id（#494）。
  客户端按名字选模型时，不再看到本机导入清单里的多行本地副本，也不会把
  `Cloud API · …` 这类展示名当成模型名回送。
- 发布页正文与 `RELEASE.md` 对齐到实际上传的资产：上一版正文写的是重建前的哈希，
  与下载到的文件不一致；本版正文里的文件名、大小与 SHA-256 都取自这颗 DMG。

## 十一、本构建（33）相对（2）

### 平台：从"部分模块可编译"到"宿主端到端"

- 协议 / 传输 / 推理宿主的依赖边界拆开（#495–#513）：`Network`、`Security`、MLX 都退到守卫内，
  libc 收敛到 `LibC.swift` 一门，Windows 的文件层补上（#490），摘要换 swift-crypto（#496）。
- 完整 Wire 层（`VeriCarryHTTPServer`）与便携宿主（`vericarry-server`）在 windows-latest 与 ubuntu-24.04
  车道真编译并跑端到端：models、chat completion、本地引擎、上游路由（#533 的 run 49063256007）。
- 便携宿主支持本地 llama.cpp 引擎（`VERICARRY_ENGINE_GGUF`，别名 `local`）与多上游表
  （`chat` / `responses` / `anthropic` 三种 wire）；启动子进程前先清扫被 `-9` 打死留下的孤儿引擎
  （#533）。分支 fork / delete 仍拒绝——它们需要本地分支存储。
- 现状与缺口按模块记在 `docs/code-map/PORTABILITY.md`（#527 刷新）。

### 接入：MCP 面关闭

- MCP facade 收掉（#515）：客户端不再经 MCP 读 IS，一切以契约为准；契约块内的顺序钉住（#510）。

### 复用：失效是提示，不是拒绝

- 失效开关删除（#516、#529）：上游依赖失效、缺失、内容被改写，都保留原结算并按风险提示复用；
  只有自身记录缺失、内容为空这类完整性缺口继续拒绝。
- 复用不再要求 `demand_id` 对齐（#507、#524）；检索准备失败时仍以已结算答案服务（#506 / #509）。

### 折叠与替换：去门，预算进配置

- 位置折叠按 R-33 首次到达（#508）；一条腿是一次操作而不是一段文本（#531）。
- 尺寸门槛删除：折与不折只看"比原文短"，渲染预算从 `~/.vericarry/config.json` 读（#534）。
- 压缩标尺改量渲染后的轮（问句 + 折叠指针 + digest 头），不再按原始 leg 字节（#528）。

### 构建

- llama.cpp 按锁定版本重建，不再拉取会移动的 UI 资源（#530）。
- Xcode 构建告警清零（#526）。

## 十二、本构建（41）相对（33）

### VeriCarry 首包

- 产品名与显示名统一为 VeriCarry（`CFBundleDisplayName = VeriCarry`），首页移除名称说明。
- 本包是 VeriCarry 名称下第一颗发布的 DMG；ad-hoc 签名、未公证。

### 本地模型

- 推理请求里的 `reasoning_effort` / `reasoning` 不再强制把本地模型思考开关改成关闭；
  本地模型按配置的 `disableThinking` 执行，显式 `enable_thinking` / `disable_thinking`
  才覆盖模型配置。
- 卸载或挂起本地模型时清空所有已捕获线程的 MLX compile cache；GGUF 指纹改为在复用缓冲上
  原地 SHA-256，避免每 4 MB 块生成 `Data` 临时分配。

### 平台与外壳（构建 33 之后）

- macOS / Windows / Linux 壳统一为托盘 + 设置窗口；无浏览器页面，宿主不提供 `/ui`。
- Windows / Linux 设置窗可安装引擎、下载模型、按目录采集；Linux 托盘接入
  StatusNotifierItem / DBusMenu；Windows / Linux 局域网 TLS 路径补齐。
- CI 打包 Windows / Linux 的 SwiftPM resource bundles（#575）；Codex 模型目录只保留
  一个管理标记键（#577 后的单拼写修复）。

### 本包验证

- Xcode Release 构建（`ENABLE_CODE_COVERAGE=NO CLANG_COVERAGE_MAPPING=NO`）无错误。
- `swift test --package-path Packages/VeriCarryRuntime` 通过；App 目标测试
  `HTTPChatParamsTests`（47）与 `MLXCompileCacheTests`（1）共 48 项通过。
- `release_manifest.py check` PASS（610 输入 / 7 排除 / 617 候选）。
- `hdiutil verify` VALID；挂载后 `codesign --verify --deep --strict` 通过；Info.plist 为
  2.2.8 / 41、显示名 VeriCarry；包内 24 个文件，无 sqlite / jsonl / log；可执行文件路径
  字面量已擦除。

## 十三、本构建（48）相对（41）

### 本地模型与响应路径修复

- **元素折叠形态入账，消除第二次冷 prefill**：助手回复在流式完成后按下一轮渲染会产生的
  折叠形态写入 `managed.history`；渲染与引擎入账共用 `TurnDigestRendering.foldedElementText`。
  实机读数为 `[ELEMENT_PREFIX] elements=1 replaced=1` 后接 `reuse=true ... mode=prefix`。
- **丢弃模型自发的开头 `...` 占位符**：无正文只发工具调用的回合，流层过滤独立的开头省略号行，
  客户端与对话账本不再看到该 stub；行内省略号保留。
- **409 `information_demand_conflict` 修复**：被后续评估取代（`SUPERSEDED`）的 demand 在依据回来、
  且存储结果按当前评估逐字段复核一致时复位为 `RESOLVED`；relay 路径包上降级转发，IS 读失败
  不再让本轮失败。
- **云端模型探针三态化**：`listed / notListed / unavailable` 分开；只对已完成列表里确实没有该 id
  做负缓存，临时失败以可重试 503 暴露，不再折叠成 404。

### 协议、摘要与重构（行为不变）

- 协议层 / 推理层 / 信息空间层按领域拆出大文件：`HTTPServerChat`、`HTTPServerResponses`、
  `HTTPServer` 传输与管理面、`TranscriptTailer`、`ESISDatabase`、`NativeMLX` 生成阶段、
  `Service` / `Settings` / 工具层；公开 API、wire 名称、HTTP 路由、JSON 字段与 trace 标签保持。
- `responses` 结算消费合同按 R-42 对齐；Digest 前缀门的失败原因 `ledger_gap` 与
  `l3_source_budget` 有测试固定；退役 MCP IR 适配面。
- 协议请求解析、响应写入、SSE 与 `ConnectionContext` 拆分；NativeMLX 完成规则与 trace 行抽出并
  由 `NativeMLXCompletionRulesTests` 固定。

### 平台与发行

- Windows 每用户安装器（NSIS，免管理员）与 Linux deb / rpm 包随跨平台车道出包；
  发布触发的 CI 把 zip / tar.gz / exe / deb / rpm 与校验和附到同一 Release。
- 便携宿主支持本地 GGUF 引擎、多上游表与设置窗；Linux 托盘接入 StatusNotifierItem / DBusMenu。

### 本包验证

- Xcode Release 构建（`ENABLE_CODE_COVERAGE=NO CLANG_COVERAGE_MAPPING=NO`）通过；
  `hdiutil verify` VALID；`codesign --verify --deep --strict` 通过（adhoc）；
  Info.plist 为 2.2.8 / 48；包内 24 个文件，无 sqlite / jsonl / log；可执行文件路径字面量已擦除。
- `xcodebuild build-for-testing` 通过；app-hosted 隔离套件 989 tests / 19 skipped / 0 failures
  （测试执行成功；因本机安装版同时运行，隔离脚本的 noninterference 检查为 false）。
- 安装版真实请求：`GET /v1/models` 200（26 项）；`POST /v1/vericarry/search` 200 `settled`、
  `fts5-trigram`、items 2；`GET /v1/vericarry/is/status` 200、`object_count=82865`、
  `index_entries=105886`、`turns_without_digest=0`、`preflight.ok=true`；
  `POST /v1/vericarry/es/consume` 新探针 `miss`；`POST /v1/responses`（云端）
  200 `completed`；未知模型探针 404；build 48 trace 窗口 `reuseMiss 0`、`ERROR 0`。
- 更完整的打包、装机与请求读数见
  [`PACK_v2.2.8-build48_20261220.md`](PACK_v2.2.8-build48_20261220.md)。

## 十四、本构建（50）相对（48）

### llama.cpp：跟随上游最新，并保留精确重建

- **默认改为跟随上游最新**：`LlamaCppInstaller` 不再要求 `pinnedRef`；新装 `clone --depth 1`
  上游默认分支 HEAD，已有检出 `fetch --depth 1 origin HEAD` + `reset --hard FETCH_HEAD`；
  解析到的 commit 写入日志与引擎身份账本。旧默认 pin 自动迁移为 `pinnedRef = nil`。
- **Rebuild Exact Revision**：`EngineRecipe.isExactRevision` 只接受 40 位 commit SHA；
  `exactRevisionCloneCommands` / `exactRevisionCheckoutCommands` 用 `fetch <sha>` +
  `checkout --detach`（无 `git pull`）；`EngineIdentityLedger.latestExactRevision` 取最新记录的
  精确 commit；`EnvManager.rebuildLlamaCppExactRevision()` 与
  `LlamaCppInstaller.setupEnvironment(force:exactRevision:)` 按该提交重建，不短路已安装二进制，
  账本无记录时 fail-closed（不静默退回 Latest）。

### 有界重构（行为不变）

- ESISDatabase 迁移拆分、InfoLoop 检索流程拆分、NativeMLX 职责拆分并继续抽出 prefill 准备 /
  流入口 / 会话淘汰决策与回收阶段；Responses 流式拆成 prepare/execute/finish 再拆 execute
  四阶段；EnvManager 拆出下载 / 进程 / HF 自举 / llama.cpp 安装 / 模型下载后，再拆
  llama.cpp 安装为源码准备 / 编译 / 安装 / 验证阶段；测试套件按行为拆分（ESISDatabase 6 套、
  InformationLoop 5 套、DigestPrefixSubstitution 4 套）。
- 本轮新增的 21 个阶段助手按引用审计收紧为 `private`，不扩大跨文件可见性。

### 文档

- README 证据边界「增量重建」口径改为「在 digest 替换和增量重建下，物理前缀命中属于架构必然结果。」

### 本包验证

- Xcode Release 构建（`ENABLE_CODE_COVERAGE=NO CLANG_COVERAGE_MAPPING=NO`）通过；
  `hdiutil verify` VALID；`codesign --verify --deep --strict` 通过（adhoc）；
  Info.plist 为 2.2.8 / 50；包内 24 个文件，无 sqlite / jsonl / log；可执行文件路径字面量已擦除。
- `xcodebuild build-for-testing` 通过；`swift test --filter EngineRecipeTests` 16 / 0；
  `release_manifest.py check` 与 `ruling_landings.py` PASS。
- 安装版真实请求：`GET /v1/models` 200（26 项）；`GET /v1/vericarry/env` 200（schema 69）；
  `GET /v1/vericarry/is/status` 200（`preflight.ok=true`、`corrupt_objects=0`、
  `dangling_references=0`）；`POST /v1/vericarry/search` 200；未知模型探针 404。
- build 50 trace 窗口（`READY` 00:03:30.392 起 178 行）：`ERROR` 0，`REJECT` 1（本轮未知模型探针）。
- 更完整的打包、装机与请求读数见
  [`PACK_v2.2.8-build50_20261221.md`](PACK_v2.2.8-build50_20261221.md)。

## 十五、本构建（51）相对（50）

### 未识别的工具腿完整回退原文（规则版本 v4）

- `MechanicalDigest` 删除 `headTailDigest`：无提取器匹配的形态、提取为空的形态
  （命名检索零坐标、代码无结构行、文档标题不足 4 个）与行数不足以分段（`minLines`）
  一律原样返回源字节。`commandDigest` 的命令行头/尾切分不是兜底，保留。
- `MechanicalDigest.version` 3 → 4；trace `[ELEMENT_PREFIX]` 的 `rule=` 读作 `v4`。
- 与裁定的关系：R-43 写的是 head/tail 兜底并加 `[leg 未识别 …]` 标注，旧实现是遵守 R-43；
  「不能可靠处理就保留原文」是更严的失败策略，v4 是产品侧收紧，研究仓裁定未改。
- 文档：不变量第 4 条与当前性复核、`ADR_TOKEN_PREFIX_REUSE` §0 更正行、
  `ACCEPTANCE_EVIDENCE` §5、`Open Problems` 第 15 条、`docs/code-map` 快照刷新。
- 测试：`MechanicalDigestTests` 23/23（含 `testProseIsKeptVerbatim`、
  `testEmptyExtractionKeepsSourceVerbatim`）；`ElementDigestSubstitutionTests` 的
  first-sight 夹具换成 42 行构建日志。

### 本包验证

- Xcode Release 构建（`ENABLE_CODE_COVERAGE=NO CLANG_COVERAGE_MAPPING=NO`）通过；
  `hdiutil verify` VALID；`codesign` 读回 adhoc、TeamIdentifier 未设置；
  Info.plist 为 2.2.8 / 51；包内 24 个文件；可执行文件路径字面量已擦除。
- 安装版真实请求：`GET /v1/models` 200（26 项）；`GET /v1/vericarry/env` 200（schema 69）；
  `GET /v1/vericarry/is/status` 200（`preflight.ok=true`、`corrupt_objects=0`、
  `dangling_references=0`）；`POST /v1/vericarry/search` 200；未知模型探针 404。
- build 51 trace 窗口（`READY` 03:24:55.820 起 178 行）：`[ELEMENT_PREFIX]` 6/6 `rule=v4`、
  `legs_replaced` 4–5、`[RENDER_SHAPE] action=append` 5 次；`ERROR` 0，
  `REJECT` 1（未知模型探针）。
- 更完整的打包、装机与请求读数见
  [`PACK_v2.2.8-build51_20261221.md`](PACK_v2.2.8-build51_20261221.md)。

## 十六、本构建（52）相对（51）

### 形状门按行计票（`logShaped`）

- 三条绝对计数门（`run ≥ 6`、方括号行 `≥ 5`、`∃ 一条 path:line`）换成一条占比门：
  非空行里 ≥ 一半带机器输出形态证据（相邻同模板重复行、`bracketPrefix`、`strictFileLine`）才折。
- 非相邻重复不算证据；文档结构行（`- ` / `* ` / `|` / `#` / `> `）不拿重复票。
- `MechanicalDigest.version` 仍为 4（改的是形状门，不是失败策略）；trace `rule=` 仍读作 `v4`。
- 12-22 审核采纳项一并入包（`50866680`）：方括号标签须带正文、markdown 预算与标题计数、
  code 行号区间取真实 min-max、`fileLine`/`strictFileLine` 行首解析、toolDigest 不切行不超长、
  未折回落调用方原始字节、tool 元素走原始文本。
- 测试：`MechanicalDigestTests` 33/33（+3）、`VeriCarryRuntimeContractTests` 766/766。

### 本包验证

- `hdiutil verify` VALID；`codesign` 读回 adhoc、TeamIdentifier 未设置；
  Info.plist 为 2.2.8 / 52；包内 24 个文件；可执行文件路径字面量已擦除。
- 安装版真实请求：`/v1/models` 200（26 项）；`/v1/vericarry/env` 200；`/v1/vericarry/is/status` 200
  （`preflight.ok=true`、`corrupt_objects=0`、`dangling_references=0`）；`/v1/vericarry/search` 200；
  未知模型探针 404。
- 形状门实机对照（session `verify52-gat`）：三条工具腿（散文夹一条 `path:line`、bullet 列表、
  方括号构建日志）→ `elements=3 replaced=1 bytes_in=2221 bytes_out=59 rule=v4`，只有日志被折。
- build 52 trace 窗口（`READY` 10:26:45.217 起 958 行）：`[ELEMENT_PREFIX]` 39/39 `rule=v4`、
  `[RENDER_SHAPE]` 36 `append` / 0 `diverged`、`[PREFIX_SHAPE]` 40/40 `match=1`、`ERROR` 0、
  `REJECT` 1（未知模型探针）。
- 更完整的读数与边界见
  [`PACK_v2.2.8-build52_20261222.md`](PACK_v2.2.8-build52_20261222.md)。

## 十七、本构建（53）相对（52）

### 第二轮审核采纳项（`35477900`）

- `logShaped` 按源行切 run：空行断 run（与渲染分 run 一致），投票只跳空行不提分母。
- `bracketPrefix`：方括号内须是 ASCII 机器记号（含字母或数字，如 `[INFO]`、`[1/37]`、
  `[2026-12-22 10:00:00]`），`]` 后不能是 `(`（Markdown 链接）；`[背景] …` 这类散文标签不再算证据。
- `Budgets` 自钳制：`head≥200` / `tail≥60` / `total≥400` / `line≥40` 落在 `init` 里，字段 `private(set)`；
  `StatusBarCoordinator` 改为读钳制后结果判定 `clamped`。`Int.min` 不再溢出，负 cap 不再陷阱。
- Windows 盘符（`C:\` / `C:/`）算路径的一部分：`strictFileLine` / `searchHit` / `fileLine` 接受反斜杠路径。
- 行号上限 `9_999_999`，`searchHit` / `splitLineNumber` / `strictFileLine` / `fileLine` 统一走 `lineNumber()`。
- `MechanicalDigest.version` 仍为 4（改的是形状门与解析，不是失败策略）；trace `rule=` 仍读作 `v4`。
- 测试：`MechanicalDigestTests` 38/38（+5）、`VeriCarryRuntimeContractTests` 771/771。

### 本包验证

- `hdiutil verify` VALID；`codesign` 读回 adhoc、TeamIdentifier 未设置；
  Info.plist 为 2.2.8 / 53；包内 24 个文件；可执行文件路径字面量已擦除。
- 安装版真实请求：`/v1/models` 200（26 项）；`/v1/vericarry/env` 200；`/v1/vericarry/is/status` 200
  （`preflight.ok=true`、`corrupt_objects=0`、`dangling_references=0`）；`/v1/vericarry/search` 200；
  未知模型探针 404。
- 形状门实机对照（session `verify53b-gate`，5 条工具腿）：方括号中文散文（1,111 B）与空行分隔的
  `step N completed`（217 B）保持原文；Windows 路径日志（1,038 B）、24 行编译日志（1,325 B）、
  20 处 Windows `grep` 命中（2,641 B）被折 →
  `[ELEMENT_PREFIX] elements=5 replaced=3 bytes_in=5004 bytes_out=1696 rule=v4`。
- build 53 trace 窗口（`READY` 17:42:39.599 起 553 行）：`[ELEMENT_PREFIX]` 22/22 `rule=v4`、
  `[RENDER_SHAPE]` 16 `append` / 4 `first` / 2 `diverged`（探针 session 第二轮 IS 账本路径）、
  `[PREFIX_SHAPE]` 24/24 `match=1`、`ERROR` 0、`REJECT` 1（未知模型探针）。
- 更完整的读数与边界见
  [`PACK_v2.2.8-build53_20261222.md`](PACK_v2.2.8-build53_20261222.md)。

## 十八、本构建（54）相对（53）

### 第三轮审核采纳项（`e70a8cd7`）

- `toolDigest` 的行网格改从调用方原文切：首部空行是 L1（不再被 trim 掉），尾部换行只终止最后一行；
  header 的 `lines=` / `bytes=` 报原文。首部空行不再把引用坐标整体挪一行。
- `lineNumber` 要求纯 ASCII 数字、位数 ≤ 7、正数：`+1` 与 `0000000000000001` 在 `searchHit` /
  `strictFileLine` / `fileLine` / `splitLineNumber` 四处一律拒绝。
- `commandDigest` 尾部改走 `tokenBoundarySuffix`（从下一个空白起算，flag 不被切半）；
  head 的单 token 超预算按字符切保留为 shortcut；header 的「尾 N」写回退后的实际字数。
- `MechanicalDigest.version` 仍为 4（改的是坐标与解析，不是失败策略）；trace `rule=` 仍读作 `v4`。
- 测试：`MechanicalDigestTests` 41/41（+3）、`VeriCarryRuntimeContractTests` 774/774；
  976 条真实工具腿回放 build 53 vs 54 判定 0 翻转。

### 本包验证

- `hdiutil verify` VALID；`codesign` 读回 adhoc、TeamIdentifier 未设置；
  Info.plist 为 2.2.8 / 54；包内 24 个文件；可执行文件路径字面量已擦除。
- 安装版真实请求：`/v1/models` 200（26 项）；`/v1/vericarry/env` 200；`/v1/vericarry/is/status` 200
  （`preflight.ok=true`、`corrupt_objects=0`、`dangling_references=0`）；`/v1/vericarry/search` 200；
  未知模型探针 404。
- 形状门实机对照（session `verify54-gate`）：首部空行日志（271 B）折成 66 B（`lines=15`、`L2-15`）；
  `+1` 行号的 grep 输出（2,081 B）不折（53 会折成 1,100 B）；长 arguments（3,320 B）折成 1,164 B
  （尾从 `--exclude=dir…` 起）→ `elements=3 replaced=2 legs=3 legs_replaced=1
  bytes_in=3591 bytes_out=1230 rule=v4`。
- build 54 trace 窗口（`READY` 19:37:11.393 起 297 行）：`[ELEMENT_PREFIX]` 11/11 `rule=v4`、
  `[RENDER_SHAPE]` 9 `append` / 2 `first` / 0 `diverged`、`[PREFIX_SHAPE]` 11/11 `match=1`、
  `ERROR` 0、`REJECT` 2（探针非 JSON arguments 的 400 + 未知模型 404）。
- 更完整的读数与边界见
  [`PACK_v2.2.8-build54_20261222.md`](PACK_v2.2.8-build54_20261222.md)。

## 十九、本构建（55）相对（54）

### 第四轮审核采纳项

- `e0e1f893`：`MechanicalDigest.best()` 与 `commandDigest` 的折叠门槛从 `trimmed.count`
  改为 `text.count`——首尾空白占原文绝大部分时，本可折的输入不再原样返回。测试 +1
  （`testBlankPaddedSourceStillFolds`）。
- `aa84c9bd`：`TurnDigestScheduler` 增加 warm 写入在飞计数，`produceWarmDigest` 包首尾，
  测试夹具 `seedDigest` 改为等待 warm 空闲（原 60 ms 稳定轮询会在慢 warm 写入下输掉竞态，
  CI run 51048497795）。只改测试健壮性，不改产品行为。
- `MechanicalDigest.version` 仍为 4（改的是折叠门槛的比较对象，不是规则）；trace `rule=` 仍读作 `v4`。
- 测试：`MechanicalDigestTests` 42/42（+1）、`VeriCarryRuntimeContractTests` 775/775；
  三个 digest 替换套件隔离跑 49/49。

### 本包验证

- `hdiutil verify` VALID；`codesign` 读回 adhoc、TeamIdentifier 未设置；
  Info.plist 为 2.2.8 / 55；包内 24 个文件；可执行文件路径字面量已擦除。
- 安装版真实请求：`/v1/models` 200（26 项）；`/v1/vericarry/env` 200；`/v1/vericarry/is/status` 200
  （`preflight.ok=true`、`corrupt_objects=0`、`dangling_references=0`）；`/v1/vericarry/search` 200；
  未知模型探针 404。
- 折叠门槛实机对照（session `verify55-gate`）：10k 空格填充的 command arguments（20,028 B）
  与 grep 命中（20,034 B）→ `elements=2 replaced=2 legs=2 legs_replaced=1
  bytes_in=40062 bytes_out=207 rule=v4`（`40062=20028+20034`、`207=96+111`）；
  build 54 口径两条都不折。
- 更完整的读数与边界见
  [`PACK_v2.2.8-build55_20261223.md`](PACK_v2.2.8-build55_20261223.md)。

## 二十、本构建（56）相对（55）

### 第五轮审核采纳项

- `cd9e1b9a`：`commandDigest` 在 `trimmed.count <= headChars + tailChars` 时直出整条命令
  （`[leg 命令 N 字]\n` + 全文）——被空白填充的短命令不再让头 900 与尾 240 覆盖同一段、
  在 `…` 上下重复显示；更长的命令仍走 token 边界的头尾切分。测试 +1
  （`testCommandHeadAndTailDoNotOverlap`）。
- `160f7d07`：`MechanicalDigest.best()` 只在 `candidate.count <= totalBudget` 且比原文短时
  接受候选——code / markdown / diff / search 在 `lineCap` 被配得比预算宽时不再把超预算的
  摘要折出去（改前 `totalBudget 400 + lineCap 2000` 实测 code 2087 / diff 1116 / search 1071
  字仍折）；超预算回退原文，与日志渲染路径同口径。测试 +1
  （`testOverBudgetShapeDigestKeepsSource`）。
- 第五轮 gpt-6-luna 复审另 1 条（warm 在飞计数的「启动窗口」）经核对驳回：4 处调用都是内联
  `await produceWarmDigest(job)`，且 `produceWarmDigest` 进门先查行（查到 seed 行即返回），
  `insertIfAbsent` 也返回已有行；计数在查行之前已 +1，真正有竞态窗口已覆盖。
- `MechanicalDigest.version` 仍为 4（改的是短命令的呈现与预算硬顶，不是规则）；trace `rule=` 仍读作 `v4`。
- 测试：`MechanicalDigestTests` 44/44（+2）、`VeriCarryRuntimeContractTests` 777/777；
  CI push run [`51477295883`](https://github.com/slamfinger/VeriCarry/actions/runs/51477295883)
  （head `160f7d07`，attempt 3）全绿，含 `macOS answer-reuse regressions (isolated)`。

### 本包验证

- `hdiutil verify` VALID；`codesign` 读回 adhoc、TeamIdentifier 未设置；
  Info.plist 为 2.2.8 / 56；包内 24 个文件；可执行文件路径字面量已擦除。
- 安装版真实请求：`/v1/models` 200（26 项）；`/v1/vericarry/env` 200；`/v1/vericarry/is/status` 200
  （`preflight.ok=true`、`corrupt_objects=0`、`dangling_references=0`）；`/v1/vericarry/search` 200；
  未知模型探针 404。
- 短命令重叠的实机对照（session `verify56-gate`）：同 verify55 的两条腿（20,028 B 的 command
  arguments + 20,034 B 的 grep 命中）→ `elements=2 replaced=2 legs=2 legs_replaced=1
  bytes_in=40062 bytes_out=158 rule=v4`（`158=48+110`；build 55 口径 97+110=207，命令摘要在 `…`
  上下重复了同一段）。
- 更完整的读数与边界见
  [`PACK_v2.2.8-build56_20261224.md`](PACK_v2.2.8-build56_20261224.md)。

## 二十一、本构建（57）相对（56）

### 第六、七轮审核采纳项

- 第六轮 gpt-6-luna 复审（main @ `fbaf9f0c`）：`[SHAPE] inject=…B` 的比较与差值改按 UTF-8 字节
  （`2b26d0ee`）；`best()` 判据提为 `MechanicalDigest.preferred(_:over:)`，补总预算边界测试与
  markdown 超预算回退测试（`c41aded4`）。该轮「Brief 来源引用可能错配」经核对驳回——
  `briefPreservingSources` 按 `item.digest.hasSuffix(source)` 关联，与下标无关。
- 第七轮 gpt-6-luna 复审（main @ `0bf6764b`，首审 `DigestPrefixCompaction.swift`）采纳 3 条
  （`1cee3066`）：
  - 分组 brief 守 `budgetChars` 硬顶：行头与换行先计入预算，余量按项平分，装不下分组框架时退回
    不分组写法（旧码 `perItem = max(60, …)` 与总预算脱钩，组数多时会超出预算）。
  - 同组合并要轮次连续（`entry.turnIndex == last + 1`），不再把缺轮的同组合成 `t1–t3`。
  - 事实锚点按 `、` 整词装入（`anchorLine(_:budget:)`），不再在 token 中间截断（`155℃` → `15`）。
  - 「`boundary()` 无纯测试」经核对驳回：它已被 `DigestCompactionSubstitutionTests` 覆盖；
    顺带发现 `DigestPrefixCompactionPureTests` 从未被 CI 选中，已加进 P0/P1 gate（`d65ee5c3`）。
- `MechanicalDigest.version` 仍为 4；trace `rule=` 仍读作 `v4`。
- 测试：隔离包 778/778；本地隔离 xctestrun 下 `DigestCompactionSubstitutionTests` 13/13、
  `DigestPrefixCompactionPureTests` 12/12（原 8 + 新 4），合计 25/25。

### 本包验证

- `hdiutil verify` VALID；`codesign` 读回 adhoc、TeamIdentifier 未设置；Info.plist 为 2.2.8 / 57；
  包内 24 个文件；可执行文件路径字面量已擦除（`size 75,032,528 -> 75,032,528`）。
- 安装版真实请求：`/v1/models` 200（26 项）；`/v1/vericarry/env` 200；`/v1/vericarry/is/status` 200
  （`preflight.ok=true`、`corrupt_objects=0`、`dangling_references=0`、`object_count=84002`）；
  `/v1/vericarry/search` 200（`status=settled`）；`[READY]` 02:07:57.025。
- 更完整的读数与边界见
  [`PACK_v2.2.8-build57_20261225.md`](PACK_v2.2.8-build57_20261225.md)。

## 二十二、本构建（61）相对（57）

> 构建 58、59、60 是本机候选，从未单独发布；它们的产品代码改动一并落在本构建里。

### 第八、九轮审核采纳项（构建 58、59）

- 第八轮 gpt-6-luna 复审（main 上 IR 归一化：`IRCanonical` / `IRNorm` / `TurnLifecycle` /
  `IRAdapters`）采纳 3 条（`27d8777f`）：
  - Responses / Anthropic 的 `tool_result` 文本面里超过 `Int` 范围的 JSON 数字（如 `1e100`）
    不再在 `String(Int(number))` 处 trap，原样给出 `1e+100`；
  - `{"type":"input_text","text":""}` 之类的空文本面读作空串（不再被读成自己的 JSON）；
  - 同一 `input` 数组里重复的 `custom_tool_call` id 与 `function_call` 一样拒绝
    （`duplicate custom_tool_call for <id>`）。
- 第九轮 gpt-6-luna 复审（`RequestBudget` / `RuntimeTuning` / `RequestBudgetTests`）采纳
  （`3b58a206`、`86528388`、`ec26fb19`）：
  - 观测与拒绝缓存的键改为结构体（身份字段带 `|` 时不再串槽）；
  - 非有限 / 荒谬的观测耗时不再落库，极大 token 数给出饱和的拒绝估算（`Int.max`），
    估算与预算比较用未取整毫秒；等时间戳样本按「慢的先」入窗，p10 不依赖不稳定排序；
    并发首次判定等校准加载完成；
  - `RuntimeTuning` 拒绝负值 env 覆盖（负预算 / 负计数回默认、负触发阈值保持关闭、KEEP 负值
    不生效），`prefillStepTierBounds` / `prefillStepChunks` 畸形时回退默认（64k/96k、2048）；
  - `RequestBudgetTests` 补进 P0/P1 gate（`ec26fb19`）。
- 默认配置下判定数学与前一构建一致（`MechanicalDigest.version` 仍为 4，trace `rule=` 仍读作 `v4`）。

### 第十轮审核（构建 60，仅测试）

- 第十轮 gpt-6-luna 复审（答案复用 `HTTPServerAnswerReuse` 与两套 HTTP 测试）：生产代码没有
  确认到正确性缺陷；采纳 4 条测试缺口（`9088fe28`、`70567494`）：复用计数改按会话、
  复用开关 `VERICARRY_IS_ANSWER_REUSE=0` 的双线用例、36 000 字符 / 108 000 字节的大答案原样
  回送、来源失效后仍提交与会话外 `sourceNotValid` 的整事务回滚、空 / 空白答案的
  `empty_content`。「失效就不该把旧答案发出去」一条被驳回：失效只是状态位翻转，不删行。
- 构建 60 相对构建 59 无产品代码改动。

### 第十一轮审核采纳项（本构建）

- 第十一轮 gpt-6-luna 复审（main @ `92c3acb3`，HTTP 传输层 `HTTPServerParsing` /
  `HTTPServerParamExtract` / `HTTPServerConnectionContext` / `HTTPServerSSE` /
  `HTTPServerResponseHelpers`）采纳 3 条：
  - `f2b36bcf`：`readRequest` 先找 `CRLFCRLF` 再判头大小（head 文本 ≤ `maxHeaderBytes` = 65536），
    定界符之后的字节归 `Content-Length` / `maxBodyBytes`。此前是 `append(chunk)` 之后拿整个读
    缓冲与 64 KiB 比，于是「头文本 65534 字节 + 定界符 4 字节」「头文本正好 65536 字节」
    「头与较大 body 同一次读进来」三类合法请求都被误报 413。
  - `1af816fb`：`errorBody` 在 `errorKind` 有值而 `reasonCode` 为 nil 时显式写 JSON `null`
    （真实调用方是 `ContinuationTerminal.settleWithoutAnchor`）；Darwin 上字节不变，
    portable Foundation 上不再可能整个响应编不出来。
  - `e4c1ff71`：`serializeHead` 按 key 排序写出响应头（Dictionary 遍历序按进程 seed，
    同一响应两次运行字节可能不同）。
  - 驳回 1 条：Host authority 格式校验 —— `request.authority` 唯一消费者是签名口
    （`HTTPServerLOCBAuthorization` → `LOCALBHTTPRequestV1.init`，那里
    `isCanonicalAuthority` 已 fail-closed 校验），未配对路由不读 authority。
  - 测试 `cc74cfb3`：`HTTPRequestBoundaryTests` 32 → 38 条（head 上界 4 条、错误体 1 条、
    响应头键序与字节稳定 1 条）；`52239f34`：该套 38 条与 `HTTPChatParamsTests` 48 条补进
    P0/P1 gate，`EXPECTED_CORE_CASES` 461 → 547。
- 隔离实跑 86/86（回退三个源文件后 3 条失败）；portable 目标 `VeriCarryHTTPServerTests`
  41 条（1 skipped）0 失败；push run [`51778735718`](https://github.com/slamfinger/VeriCarry/actions/runs/51778735718)
  attempt 3 全绿（`GATE|core_verdict|PASS`，547/547）。

### 本包验证

- `hdiutil verify` VALID；`codesign` 读回 adhoc、TeamIdentifier 未设置；Info.plist 为 2.2.8 / 61；
  包内 24 个文件；可执行文件路径字面量已擦除（`size 75,064,976 -> 75,064,976`）。
- 安装版真实请求：`/v1/models` 200（26 项）；`/v1/vericarry/env` 200（schema 69）；
  `/v1/vericarry/is/status` 200（`schema_match=true`、`corrupt_objects=0`、`dangling_references=0`、
  `object_count=84205`、`preflight.ok=true`）；`/v1/vericarry/search` 200（`status=settled`）；
  `[READY]` 00:56:14.392。
- 头大小上限的实机对照（`GET /health` + 填充头，头文本 N 字节后接 `CRLFCRLF`，整包一次发出）：
  build 60 下 N=65534 → 413（N=65530 → 200）；build 61 下 N=65532 / 65534 / 65536 → 200，
  N=65537 / 65538 / 65600 → 413。
- 更完整的读数与边界见
  [`PACK_v2.2.8-build61_20261226.md`](PACK_v2.2.8-build61_20261226.md)。

## 二十三、本构建（62）相对（61）

### 第十二轮审核采纳项（本构建）

- 第十二轮 gpt-6-luna 复审（main @ `bfe2fd4c`，ES/IS 结算写入与消费：
  `ESISDatabaseSettleWrite` / `SettleConsume` / `DemandSettle` / `SettleSummary` 与
  `SettlementIdempotencyTests`、`SettlementConsumptionTests`）采纳 2 条、部分采纳 1 条：
  - `6c0df6b4`：`settlementDependencies(settlementID:)` 的前缀查询把 `prefix.utf8.count` 绑给
    SQLite `substr`（按字符计，不按字节）。多字节结算 id（如 `结算-1`：4 字符 / 8 字节）会多取
    字符，前缀永不相等、依赖列表读回 `[]`。改为 `substr(dependency_id, 1, length(?1)) = ?1`，
    长度与比较同一单位。既有 UUID 结算 id 是 ASCII，结果不变。
  - `aa32ee99`：`upstreamDependencyClosure` 的递归 CTE 末句、`transitiveDependents`（失效闭包
    的返回数组）与 `settlementDependencies` 的 boundStmt 去重查询都显式 `ORDER BY`；此前
    顺序交给查询计划（SQLite 的 `UNION` 去重临时表当下恰好按 id 吐行，所以旧码看不出乱序，
    这条把「恰好有序」变成契约）。
  - `ae624720`：`recordNativeSettleWithIDAndAdv` 对 `declaredDependencies` 与
    `settlementDependencies` 条数封顶 `ESISDatabase.maximumSettlementDependencies = 256`，
    超限整体拒绝、不截断。理由是 `vericarry_es_settle` 的 `dependencies` 数组来自请求体，
    16 MiB 上限下可塞 ~39 万条，每条还要一次对象查询、一条 ledger revision、一条 edge 行。
  - 驳回 1 条：「身份命中时丢失新操作键」是误报 —— `settlementReuse`
    （`ESISDatabaseSourceIdentity.swift`）在同一事务内已 `insertOperationKeyRow`，且
    `SettlementIdempotencyTests.swift:309` 已钉住；GPT 只拿到了调用方文件。
  - 驳回（逐字段字节上限）：HTTP 边界已有整包 16 MiB 上限（`HTTPServer.maxBodyBytes`），
    全仓没有逐字段上限惯例，凭空定数会拒掉合法的大结算（整篇 digest / 回答就是 payload 的常态）。
  - 测试 `a1ece29b`：`SettlementConsumptionTests` 14 → 17 条（非 ASCII 依赖前缀正/反例、
    闭包与失效返回有序、256 条受理 / 257 条拒绝且 `settlements` 与 `is_dependency_entries`
    计数不变）。
- 隔离契约包 784/784 通过（原 781 + 新 3）；回退三个源文件到 `bfe2fd4c` 后 4 处失败
  （前缀 1 处、上界 3 处），排序用例按上文口径仍通过 —— 用例不是空过。

### 本包验证

- `hdiutil verify` VALID；`codesign` 读回 adhoc、TeamIdentifier 未设置；Info.plist 为 2.2.8 / 62；
  包内 24 个文件；可执行文件路径字面量已擦除（`size 75,048,976 -> 75,048,976`，3,210 处）。
- 安装版真实请求：`/v1/models` 200（26 项）；`/v1/vericarry/env` 200（schema 69）；
  `/v1/vericarry/is/status` 200（`schema_match=true`、`corrupt_objects=0`、`dangling_references=0`、
  `object_count=84266`、`preflight.ok=true`）；`POST /v1/vericarry/search` 200（`status=settled`）；
  `GET /v1/vericarry/is/settlement?id=55116C04-1A72-442A-A1DA-8722FD2AD1D3` 200 读回 1 条依赖
  （走的就是本轮改过的那条前缀 SQL）；`[READY]` 02:37:29.793。
- 更完整的读数与边界见
  [`PACK_v2.2.8-build62_20261226.md`](PACK_v2.2.8-build62_20261226.md)。

## 二十四、本构建（66）相对（62）

构建 63–65 只在本机验证、从未发布（第十三/十四轮审核与云端出站写回重实现在其内，
读数见各自的 PACK 记录）。本构建是 62 之后的下一颗发布件，含第十五/十六轮
gpt-6-luna 审核采纳项，全部是消费协议的命名空间与输入边界修复：

### 第十五轮采纳项（/v1/vericarry/* 路由层 + LOCALB 门 + 身份边界）

- `9180c9bc`：`GET /v1/vericarry/notes?note_id=<前缀>` 此前只按 note_id 匹配，注册 LAN
  Client 可凭 8 位前缀读 owner/他 Client 的 note 全文（kind 路径早已按 scope 隔离）。
  `ESISProjectNotes.projectNotesMatching` 增加必填 `scope`，SQL 过滤 `kind@scope`；
  owner 兼读 legacy 无 scope 行，与 settlement 读侧的兼容规则同口径（生产库 3665 行
  note 中 1 行 legacy）。
- `691637d9`：`POST /v1/vericarry/is/reconcile` 非空但解析失败/非对象/字段错类型的 body
  此前静默按默认 category=work 全量执行并回 200。抽出纯函数 `reconcileArguments`，
  坏 body 与错类型字段 400 INVALID_BODY；空 body 仍为默认。
- `f9ee2e31`：身份解析矩阵（loopback owner/占位/注册/未注册、远端明文拒绝、TLS Bearer）
  与 settlement 可见性（owner legacy-NULL 例外、不存在与不可见同答）此前全仓零测试，
  补 `VericarryIdentityBoundaryTests` 12 条。
- 驳回 1 条：「db 句柄未显式 close = 泄漏」——`ESISDatabase` 的 deinit 与 close 共享
  一次性关闭（`ESISDatabase.swift:348-349`），ARC 出作用域即关，无泄漏路径。

### 第十六轮采纳项（聊天信息轮装配层 + 工具桥 + 契约 relay）

- `d293ed42`：聊天工具桥跨命名空间写回归。`26ce7751` 曾在 MCP 门面给 `session_id` 加
  身份前缀后再分发；`05e76772` 删除门面时把包装一并删掉，HTTP 桥原样透传——注册
  Client 可写 owner 会话轮次、更正 owner 聊天行。`runChatTool` 的 round/correct 两入口
  统一 `scopedClientSessionID`（与模型 API 同规则，owner 字节不变）：provider 提示读
  未加前缀的名字；request_id 查到他命名空间时重扫后无行可改，按 unknownMessage 拒绝。
- `8ae988ce`：chat wire multipart system 的契约挂载不查 marker，relay 可累积重复契约；
  补与 anthropic multipart 同形的幂等守卫。
- 驳回 1 条：「prepareInfoTurnDegrading 捕获过宽」——降级是文档明示设计，adopt 的行写入
  是最后一个可抛 DB 操作，成功后到 return 无可抛路径，半完成状态不存在。

### 测试与验证

- 新增 5 个测试类 31 条：`ProjectNoteScopeTests` 4、`VericarryReconcileArgumentsTests` 7、
  `VericarryIdentityBoundaryTests` 12、`ChatToolNamespaceTests` 7、`ConsumeContractRelayTests` 5。
  回退验证：第十五轮旧行为 shim 9 处断言失败；第十六轮旧代码 8 条失败（含跨命名空间
  更正「did not throw」直接确证旧代码可越权写）。
- `30822933`（仅测试）：`ChatToolNamespaceTests` 的 Linux 编译修复——`client` 属性在
  corelibs 上遮蔽嵌套 URLProtocol stub 的 `client`，且 URLSession/URLProtocol 在
  FoundationNetworking 模块。生产代码零改动。
- 根包全量 `swift test` 893/893（10 个 bundle）。CI run
  [51968078301](https://github.com/slamfinger/VeriCarry/actions/runs/51968078301)
  attempt 2 conclusion=success：macOS P0/P1 `core 572/572 + localb_secure 28/28`、
  隔离契约 `796/796`（792→796）、LOCALB core `73/73`、Ubuntu 与 Windows cross-platform
  全绿——5 个新测试类三平台均有 CI 通过读数。attempt 1 的 Ubuntu 编译失败即上述测试
  兼容问题；LOCALB core cancelled（xcode-27 runner 未获配）与 Windows collection 的
  gha-setup-swift 失败为基础设施，`--failed` 重跑转绿。

### 本包验证

- `hdiutil verify` VALID；`codesign` 读回 adhoc、TeamIdentifier 未设置；Info.plist 为
  2.2.8 / 66；包内 24 个文件、0 sqlite/jsonl/log；可执行文件路径字面量已等长擦除
  （`size 75,147,744 -> 75,147,744`，家目录前缀与用户名各 3,212 处，无残留）。
- 装机 `/Applications/VeriCarry.app`（旧 65 留 `.bak-20261226-232002`），PID 49738，
  `[READY]` 23:20:03.450。安装版真实请求：`/v1/models` 200（26 项）；`/v1/vericarry/env`
  200（schema 69）；`/v1/vericarry/is/status` 200（`schema_match=true`、`corrupt_objects=0`、
  `dangling_references=0`、`preflight.ok=true`）；**修复行为实机确证**：reconcile 坏 body
  `{not json` → 400 INVALID_BODY（build 65 对同一请求回 200 并执行），owner legacy note
  `406796E9` 前缀读仍回 kind=guardrail 原 note。
- 更完整的读数与边界见
  [`PACK_v2.2.8-build66_20261226.md`](PACK_v2.2.8-build66_20261226.md)。

### 未证明的边界（本构建）

- 命名空间修复没有真实 LAN Client 流量读数：越权与修复的证据是单测 + 回退验证，
  没有在装机件上起第二个 TLS Client 实发请求；relay 幂等同样只有单测证据。
- 装机件上的 note 前缀修复只验了 owner 侧 legacy 兼容；client 侧隔离由单测覆盖。
- 未做全新机器零配置首启与第三方环境；ad-hoc 签名、未公证。

## 二十五、本构建（67）相对（66）

本构建只有一件行为改动：**一次性建库 v69，1–69 迁移阶梯退役**（`890861d7`）。
owner 裁定（2026-12-27）：只有本机一个数据库（已在 schema 69），无外部 pre-69 库
需要升级。

### 改了什么

- 删除 `ESISDatabaseMigrationsV1ThroughV23/V24ThroughV46/V47ThroughV69` 三文件
  （约 1,925 行）；新增 `ESISDatabaseCurrentSchema.swift`（843 行）：从阶梯终态逐字
  捕获的 `currentSchemaV69`（全部表/索引/触发器/视图 + 69 行迁移账，原 checksum 字符串
  保留），`createCurrentSchemaV69` 单事务建库（表按字母序有前向引用，FK OFF 建表、
  恢复 FK ON、`foreign_key_check` 必须为空才收口）。
- `runMigrations`：v0 → 一次性建库；0<v<69 → `DatabaseError.migrationMismatch` 明确
  拒收（政策性拒绝，不是 SQL 故障；不会静默重建、不会部分升级）；v69 → 幂等维护；
  v>69 → 先判 ahead 只读兼容、**再跳过 freelist/VACUUM**——旧二进制不再重写它只
  部分理解的新库（咨询采纳项，回滚路径真正只读）。
- 咨询 gpt-6-luna（rounds turn 158）：采纳 ahead 先判、FTS5 影子表排除、
  `migrationMismatch`、FK 检查、失败回滚原子性测试；驳回「有路径 `try?` 吞掉迁移
  错误」（5 个调用点均 `try` 直传）。

### 等价性怎么证的（删阶梯之前）

- 三方对比：git worktree 实跑 HEAD `6d8866c1` 旧阶梯建库 vs 新代码一次性建库，
  规范化 dump **逐字节一致**（54 产品表 + 4 FTS5 影子表 / 53 索引 / 39 触发器 /
  3 视图 / 69 行账；全量 SHA256 `a3f22813…bad4`）。
- 产品对象指纹（排除引擎生成的 FTS5 影子表，跨 SQLite 版本稳定）
  `5c1382e2…1ef2` 钉入 `SchemaBaselineEquivalenceTests`；另有 pre-69 拒收、
  失败回滚原子性（中途失败无半成品、无账本盖章）、幂等重开共 4 条。
- 本机真库差异全部可解释：`simigo-*` 旧账名前缀（`schemaVersion()` 只读
  MAX(version)）；SimiGo 遗留产品表 VeriCarry 零引用；`space_turns` 等为运行时
  懒建（`CREATE IF NOT EXISTS`/`ALTER`），不属于阶梯终态，无捕获遗漏。

### 测试与验证

- 根包全量 `swift test` **947/947**（10 个 bundle；HTTPServer 1 skip 为既有跳过项）。
  隔离契约 796 → 778：逐版本升级测试随阶梯退役，新增基线钉扎 4 条。
- `release_manifest.py check` PASS（791 inputs / 7 exclusions）；`ruling_landings` PASS。
- 装机件实机：已在 69 的真库被新二进制**幂等打开**（`/v1/models` 200、
  `env.database.schema_version=69`、`is/status` `preflight.ok=true`、
  `corrupt_objects=0`、`dangling_references=0`）；真库未动。
- 更完整的读数与边界见
  [`PACK_v2.2.8-build67_20261227.md`](PACK_v2.2.8-build67_20261227.md)。

### 未证明的边界（本构建）

- 一次性建库路径未在装机件上对全新空库实跑（等价性由测试与三方 dump 对比证明）；
  pre-69 拒收无实机流量读数（owner 裁定无此类库，单测兜底）。
- 未做全新机器零配置首启与第三方环境；ad-hoc 签名、未公证。

## 二十六、本构建（68）相对（67）

两轮审计的修复（第十七轮多模态、第十八轮非流式应答层）＋一条 CI 车道补挂。

### 改了什么

- 内容部件（part）与多模态形态（`db98820a`）：非文本内容部件穿过 IR 规范化/适配、
  前缀挂接、digest 替换与云端出站写回四段链路（4 类 6 处）；此前它们在这些路径上被
  抹成纯文本。
- 非流式 `/v1/chat/completions` 带上 `usage`（`5ebfb018`）：`result.usage` 非空时按
  OpenAI 形状输出，含缓存计数则带 `prompt_tokens_details.cached_tokens`；引擎没给计数就
  不加键。
- 非流式 keepalive 的 240 s 边界竞态（`5ebfb018`）：`NonStreamingKeepalive` 改为单一
  `Locked<Int>`（0 等待 / 1 定时器已占头 / 2 处理器先结算），定时器在同一临界区内占头并把
  头入队（`sendRaw` → 串行 `sendQueue`），`settle()` 置 2；头与终态体同队。
- CI（`b4808f50`）：`GenerationCompletionHTTPTests/testChatNonStreamingCarriesUsage` 挂进
  macOS answer-reuse 隔离车道（`--expected-cases` 6→7）；此前该回归不被任何车道选中。
- 仅测试（`354a5fc4`）：format-swap 夹具排除出 contract 测试 target。

### 咨询与核对

- 第十七轮咨询 gpt-6-luna（high）：采纳 tool_calls + content 渲染修复、canonical-JSON
  往返不变量、「`MLXSessionOps.makeChatMessages` 保持纯文本（只在 wire 层保留）」；
  逐条核对代码后落地。
- 第十八轮咨询 gpt-6-luna（high）：唯一发现＝非流式缺 `usage`（核对成立，行号无误）；
  它没看出 keepalive 的 TOCTOU（题面点了 keepalive 时序），由自读代码补上。

### 测试与验证

- CI push run `52020848810`（head `b4808f50`）**completed success**：12 success + 1 skipped；
  隔离车道 `Executed 7 tests, with 0 failures`，含
  `testChatNonStreamingCarriesUsage passed (1.033 seconds)`。
- 打包与装机读数（DMG 身份、擦除、签名、卷内版本、装机后 200 读数）见
  [`PACK_v2.2.8-build68_20261227.md`](PACK_v2.2.8-build68_20261227.md)。

### 未证明的边界（本构建）

- 两处修复与多模态保留都没有装机件上的真实模型/真实图片流量读数；证据是隔离车道、
  单测与代码读数。
- ad-hoc 签名、未公证。

## 二十七、本构建（69）相对（68）

云端审核 6 条逐条核对后的文档与测试修正（第十九轮），无运行时行为变化。

### 改了什么

- 锚点注释说实情（`3e05cc6c`）：`DigestPrefixCompaction` 注释原写「精确事实进锚点、永不
  被截」，实际 `anchorLine` 在锚点预算用尽后整 token 停止（分组 brief 的锚点只拿一半）。
  现注释写明：锚点里的 token 都是逐字原文，装不下的整 token 省略，逐轮遗漏由
  `TurnMemoryAccount`（anchorKept/anchorTotal）计量且可从 IS 找回。渲染字节不变。
- 真模型续接 E2E 的因果断言（`3e05cc6c`）：`ResponsesContinuationRealModelE2ETests` 的
  `responsesBody` 原把 `input` 丢掉、固定发 "Reply with exactly the single word: OK"；现在
  真的发 `input`、提示要求报告追加的续接行、`temperature: 0`，断言回复含
  `GATE-CONTINUATION-PROBE-7143`。
- 验收文档刷新（`3e05cc6c`）：`docs/ACCEPTANCE_EVIDENCE.md` 头行基线 → `main @ d585b01b`
  / `v2.2.8-68`；`docs/code-map/README.md` 快照 → `d585b01b` 并写清计数筛选式（336 文件
  / 111,947 行）。
- 未改码的三条：Digest 语义充分性（研究/验收建议）；一次性 v69 建库边界（库层已有测试与
  拒绝提示）；`MechanicalDigest.budgets` 全局可变（风险真实，留作后续）。

### 测试与验证

- CI push run `52058251548`（head `3e05cc6c`）completed success：12 success + 1 skipped。
- 打包与装机读数（DMG 身份、擦除、签名、卷内版本、装机后 200 读数）见
  [`PACK_v2.2.8-build69_20261227.md`](PACK_v2.2.8-build69_20261227.md)。

### 未证明的边界（本构建）

- 真模型续接 E2E 未跑（隔离跑被运行中的 App 拒绝，CI 不跑模型门控类）。
- ad-hoc 签名、未公证。

## 二十八、本构建（75）相对（69）

云端 API 多协议/别名 + Claude Code（`/v1/messages`）适配 + Claude Code 压缩链路，另含
构建 70–74 之间另一窗的流式与字段撤除改动。

### 云端 API：按协议+模型路由，支持别名（`eb5879f7`、`19d6f9ed`）

- 云端路由表改按 `(wire, modelID)` 存：同一个模型 id 可以同时在 `responses` 与 `anthropic`
  上各挂一条 profile（如百炼 `…/v1` 与 `…/apps/anthropic`），互不覆盖；`passthroughRoute(modelID:wire:)`
  按端点自己的 wire 查，新增 `wires(forModelID:)`。
- `CloudAPIProfile.alias`（可选）：客户端能填的模型名（如 Claude Code 的 Model ID
  `claude-sonnet-5`），路由 id 用别名，上游 body 的 `model` 仍是 profile 的模型名。
- 删掉 4 处硬编码的「wire 不匹配」400，改为按路由表列出实际存在的 wire 与端点路径；
  设置页不再新增输入框（Model ID / Display name 填在 Claude Code 侧）。

### `/v1/messages` 适配 Claude Code（`e3a39ab2`、`d79e3d1a`、`6f17013b`、`ffc6987e`、`96000ad9`、`795ade5d`）

- 入站：`messages` 里的 `role:"system"`（Claude Code 实际会发）纳入 IR；IS 注入、digest 前缀
  替换、工具腿折叠、出站回写都走通；`responses` 与 `anthropic` 两条 wire 都接上答案复用；
  settle 轨迹写出自己读的是哪条 wire。
- 压缩重建：Claude Code 压缩是**整段替换数组**（一条摘要成为首条 user），现在在 Messages
  线上也重建（`[REBUILD]`），压缩后的下一轮复访同一块（replay）。
- 压缩请求由 IS 直接回答：`/compact`（及 auto-compact）的调用不再花模型调用，返回与 fork
  重建一致的块（`[COMPACT_ANSWER] … model_calls=0`），且不计轮次、不写 digest
  （`[SETTLE_SKIP] reason=compaction_call`）。
- 摘要前可能带 `<artifact-content-authored-by-others/>` 署名声明：先剥掉声明再认开场白。
- 认 Claude Code 2.1.358 的 `/compact` 实际 prompt：它以 `CRITICAL: Respond with TEXT ONLY. Do NOT
  call any tools.` 开头，`Your task is to create a detailed summary…` 在第 8 行（实测抓包发现）。

### 构建 70–74 之间另一窗的改动（同包内）

- 撤除 `/v1/responses` 上 VeriCarry 自造的 7 个续接/消费扩展字段与三条头前拒绝终端（`f41d0c00`），
  重导发布清单（`26d4cc96`）、修 Release audit 锚点（`84fbcb54`）。
- 流式/协议修正（`7337e42f`、`36cff370`、`ac7daed3`、`f288beb0`、`31d41744`、`00d3a778`、
  `1d120d42`、`d54d3b1c`）：Anthropic `stop_reason` 映射、心跳在终端帧前停、chat 流模型名、
  缓冲文本到达即发、digest 把 `input_text`/`output_text` 当文本、managed 保留 content 部件。

### 测试与验证

- 单测（隔离车道，build 75 树）：`AgentShapeProfileTests`、`AnthropicMessagesTests`、
  `ChatAnswerReuseHTTPTests`、`DigestPrefixSubstitutionTests`、`ForkRebuildReplacementTests`、
  `ResponsesAnswerReuseHTTPTests`、`CloudAPIWireTests`、`CloudOutboundTests`、`HTTPChatParamsTests`、
  `TurnDigestRenderingTests` → 182 tests / 0 failures。
- CI：PR #579 run `52192366966`（head `f4fb5422`）completed success（第 3 次尝试；前两次
  macOS/xcode-27 车位未获配被 cancelled）。
- 真机读数（DMG 身份、装机、`/v1/models` 路由、Claude Code `/compact` → `[COMPACT_ANSWER]`、
  `[REBUILD]`）见 [`PACK_v2.2.8-build75_20261228.md`](PACK_v2.2.8-build75_20261228.md)。

### 未证明的边界（本构建）

- 合并后 main 的 push run 未等完成；Windows/Linux 便携资产由 `release: published` 车道上产。
- 真模型实证只走云端 `anthropic` 线；本地大模型路径本轮未发真模型请求。
- ad-hoc 签名、未公证。

## 二十九、本构建（77）相对（75）

构建 77 在构建 75 之后；构建 76 只在本机打包验证、未发布。

### IS 读路径（`f1532cff`、`c67f8dfd`）

- `GET /v1/vericarry/notes?kind=…` 加可读 kind 白名单（`brief` / `contract` / `digest`）并要求精确
  匹配；`brief` 路由同规则。
- 读错误分级：只有字节 / 地址 / 摘要失配判 409，其余 SQL 失败是 500 读错误（不再一律
  「content unverified」）。
- `is/object` 单次读取 `objectRow` 并拿同一份字节做地址与长度校验；缺失 404、损坏 409。
- `currentProjectNotes` / `headProjectNote` 的 supersede 关系限定在同 kind 内，前缀锚在
  `@` 段边界（`briefcase@owner` 不再被 `brief` 前缀命中）；`is/settlement` 非 UTF-8 时按
  `encoding` + base64 回退，不再丢字节。
- Windows / Linux 包构建补 `VeriCarryInferenceHost` 条件 import。

### LAN 模式：8000 明文 loopback + 8001 TLS；TLS 回到 LOCALB proof（`44ee5622`、`4bc212fe`、`ca0e33d8`、`5559a141`）

- LAN 模式下配置端口（8000）只绑 127.0.0.1 明文 owner API（本机 Claude Code、桌面应用），
  TLS 监听挪到相邻端口（8001）——`https://<host>.local:8001/v1`；消费契约的「地址前缀」
  按请求实际到达的 origin 改写（含 TLS 判断），不再把 loopback 地址写给 LAN 客户端。
- 已注册的 Client Bearer 只用于校验凭证并确定 `client_id` 命名空间：TLS 上受保护路由仍走
  对应权限的 LOCALB challenge / proof（缺 proof 头 → 401 `LOCALB_CLIENT_PROOF_MISSING`；
  owner-only 路由先 403 `SIMGIO_ROUTE_REQUIRES_OWNER_IDENTITY`）。4bc212fe 一度加过的
  「Bearer 免 LOCALB 证明」豁免已由 ca0e33d8 删除；5559a141 把这个拒绝钉进
  `PortableHostLANTests`。
- `PortableHost` 的 LAN 请求认证与 checkpoint 解析走 host 自己的 store（`cef7dd0c`）。
- 本轮有过一次整笔 revert 与回退（`b9752f2d` → `7cd11e7f`），净效果是保留 8000/8001 双口，
  只删 Bearer 豁免。

### LOCALB 改名兼容（`bff6bafd`）

- 改名前的 SimiGo 档案仍能起 LAN：签名钥匙回退读 `com.simigo.localb-production-signer`
  （含 hex 文本形式），journal 回放接受 `SIMIGO_…` 哈希域；新记录仍用当前域。

### 云端 API、Anthropic 流式与工具治理（`70f1217f`、`a35af8cd`、`1e768f2f`）

- 云端路由同 `(wire, name)` 重复时留痕 `[CLOUD_ROUTE] conflict kept=… displaced=…`，不再
  静默顶替；`probeAndInstall` 给每个列出该名字的 profile 装路由；Anthropic 流式
  `message_start` 的 message 对象也带 vericarry 复用块。
- 删除无路由的 execution-state 工具门（`vericarry_es_begin` / `es_fail` / `es_discard` /
  `es_list` 及 `HTTPServerExecutionStateTools.swift`），settle 文案改为「omit `state_id` so
  es/settle mints one」。
- tool governance：REJECTED / RESULT / FAILED 三终态；孤儿扫描只报非终态、孤儿行带
  call-time generationId 与 toolCallId；请求过期清理用 (requestedAt, key) 稳定排序。

### 测试与验证

- 单测读数见各提交与 CI（隔离车道）：`ProjectNoteScopeTests` +3、`InformationSpaceHostE2ETests`
  +2、`ConsumptionContractRendererTests` +3、`ToolGovernanceTests` 17/17、`PortableHost` 17 tests
  （1 skipped）、`LOCALBCoreTests` 26/26 等。
- CI：上一提交 `fe354660` 的 push run `52496960569` completed success（12 success + 1 skipped；
  attempt 1 两条 xcode-27 车位未获配 cancelled，`gh run rerun --failed` 后 attempt 2 全绿）；
  bump 提交 `b1c5745e` 的 push run `52521680517` 与 release 事件 run 见 Release 页。
- 打包与装机读数（DMG 身份、擦除、签名、卷内版本、装机后 200 读数、`notes?kind=` 白名单）见
  [`PACK_v2.2.8-build77_20261229.md`](PACK_v2.2.8-build77_20261229.md)。

### 未证明的边界（本构建）

- 未在装机件 77 上发真模型请求；本轮改动由 CI 与隔离测试覆盖。
- Windows / Linux 便携资产由 `release: published` 车道上产；本记录不含它们的读数。
- ad-hoc 签名、未公证。

## 三十、本构建（78）相对（77）

构建 78 在构建 77 之后，只有一轮审核补丁（Claude Code 对 v2.2.8-75..77 的审核，补丁
`fix_v2.2.8-build77.patch`，`70ccc788`）与 bump 提交 `667088e7`。

### IS 读路径与错误分级（`70ccc788`）

- `is/object` 单次读取 `objectRow`：同一份字节做 `byteSize` 与 sha256 校验（`row.objectID == id`
  防损坏行），响应仍是 `object_id` / `created_order` / `verified: true` + payload；缺失 404、
  内容校验失败 409、读失败 500。
- `vericarryReadFailure`：只有「byte/address mismatch」与「digest mismatch」判 409；
  `MIGRATED_LEGACY` 结算的「… is not verifiable」从 409 改回 500 读失败（它是迁移期的拒绝，
  不是内容与地址不符）。

### 消费契约的 Host 授权门（`70ccc788`）

- `ConsumptionContractAddress.origin` 在改写「地址前缀」前先做 RFC 3986 authority 校验：
  ASCII host（不接受 Unicode homoglyph）、port 1…65535、括号 IPv6 字面量形状（含 IPv4-mapped
  尾段）、拒绝空白 / userinfo `@` / 路径 / 查询 / 控制字符；非法 authority 返回 nil，该行不改写。
- `cloudOutboundBody` 加 `origin:` 参数，三处 `carryingContract` 都传；`TurnLifecycle` 与
  `prepareInfoTurn` 的 6 个调用点都传 `isTLS: context.transportSecurity.isTLS`（`prepareInfoTurn`
  此前传 `isTLS: nil`，靠 loopback 结构推断）。
- `lanListenerPort(65535)` fail-closed 返回 0，不再回绕 65534。

### 测试与 CI（`70ccc788`）

- `ConsumptionContractRendererTests.testOriginFromAuthorityDistinguishesLoopbackFromLAN` 补
  hostile authority 列表（userinfo、path、双端口、端口 99999 / 0、空白、换行、`[]:8000`、
  `:8000`、`evil.example:`、`[:::]`、九组 IPv6、制表符、西里尔 е）与 IPv6 / IPv4-mapped 正例；
  该文件已列入 CI 的 core_files 派生清单与两处 P0/P1 `-only-testing`（此前这两组不跑它）。
- 本机：VeriCarryRuntime contract 隔离源目标 781 tests / 0 failures；`xcodebuild
  build-for-testing` `TEST BUILD SUCCEEDED`；应用内隔离套件 107 tests / 0 failures
  （noninterference 审计因装机实例存活判 false，以 CI 的隔离车道为准）。
- CI：push run `52531517710`（head `667088e7`）completed success（attempt 2：12 success +
  1 skipped；attempt 1 的 `LOCALB core package tests` 与 `Transcript collection package
  (macos-26)` 两条 hosted runner 未获配 cancelled，`gh run rerun --failed` 后全绿）；
  release 事件 run 见 Release 页。

### 打包与装机

- 读数见 [`PACK_v2.2.8-build78_20261229.md`](PACK_v2.2.8-build78_20261229.md)。

### 未证明的边界（本构建）

- 未在装机件 78 上发真模型请求；本轮改动由 CI 与隔离测试覆盖。
- Windows / Linux 便携资产由 `release: published` 车道上产；本记录不含它们的读数。
- ad-hoc 签名、未公证。
- 上轮审核点名但本构建未处理的：`ToolGovernance` 的 `.requested → .result` 映射、
  AGENT-ACCESS 表的状态口径、`HTTPServerResponsesStreamingPhases.swift` 一处缩进（不影响逻辑）。

## 三十一、本构建（91）相对（78）

构建 91 是构建 78 之后的下一个发布构建：IS 知识重构（`/is-refine`）落地（schema v75），
另有消费契约 authority 护栏收缩、迁移与 Windows 编译收口。构建 79–90 没有提交，只在本机
验证、从未发布。

### IS 知识重构：版本化换代（`b2e7c2c7`）

- **schema v75**：v69 一次性建库基线之上加 70…75 步（重构层、知识结构、版本化知识与证据、
  inbox、知识结构、source guard 的 `session_turn_highwater`）。
- **`ESISRefinement` 护栏**：房间级版本化知识（房间 brief、摘要、类型化结论、主题、类型化关系）；
  每个节点锚到引用原文，结论需要落地依据链，上一代每个节点都要给出
  retain / update / merge / split / retire。
- **`ESISRefinementEngine` 编排**：模型材料、plan JSON 编解码、defect 回灌与有界重试。
- **`ESISRefinementGeneration` 换代**：在线 SQLite backup → 只带知识的新库 → 换入现库
  （旧库留作 backup）；store 指纹（计数＋高水位）在库已增长时拒绝 finish。
- **`ESISRefinementSweep`**：同代 7 天保留窗，只清 per-request 行，不碰知识对象。
- **`isrefine` CLI**：`begin/rooms/prompt/apply/finish`、`stats/audit/snapshot`、
  `reopen/mark/sweep/gen-*`，作为产品可执行体进 `Package.swift`。
- **`/is-refine` 协议**：重构块在同一指令槽位替换消费契约，按会话粘滞（`ISContextLedger`）、
  按客户端身份隔离；消费协议正文改为代码常量 `ISConsumptionProtocol`，`contract@owner` 与
  Settings 追加栏变成可选补充。
- **`ISRefineDaily`**：22:00 窗口且 `ActivityClock` 判定空闲时触发一次增量重构，只写文件日志。
- **宿主**：`relayRefine` 把重构块写进云端系统槽；云端出站不对重构块再叠消费契约；
  `storeFileIdentity` 让长持有的 `ESIS` 句柄在换代后重开。
- **测试**：`ESISRefinementTests`、`ISRefineTurnTests`、`ISRefineProtocolTests`（进 CI 的 P0/P1 门）。

### 消费契约的 authority 护栏收缩（`c1086d36`）

- `isAuthority` 去掉手写 IPv6 / IPv4 文法解析（约 50 行），保留行安全形状检查
  （空白 / 控制字符 / `@` / 路径 / 未加括号的冒号 / 括号成对 / 端口 1…65535）：畸形但带括号的
  字面量原样放行，被拒的 authority 不改写「地址前缀」行。
- `InferenceNodeDefaults.lanPortRejection`：LAN 节点不能用的端口给出唯一一句面向操作者的原因
  （65535 没有相邻 TLS 端口）；localhost 仍可用 65535。`InferenceNodeConfiguration.configure`
  返回该原因并拒绝 LAN 配置（旧快照保留），覆盖 `Service.configureLANNode`、`Service` 的 init
  环境路径与 `MenuApp` 切换前的预检。
- `AppConfig.lanAPIAddress` / `lanAPIBaseURL`：端口被拒时不再拼出 `:0` 地址。

### 迁移、平台与测试收口

- `ccc60266`：`space_turns` 的 DDL 由 v70 / v71 迁移自带（`ensureRoomSchema` 仍懒建同一张表）；
  空库上 inbox 视图有依赖表可解析，Linux 的 SQLite 3.45 不再因 `foreign_key_check` 跨悬空视图而
  中断 v71。
- `6d0961ed`：`is-refine/main.swift` 按 `canImport(Glibc)` / `canImport(WinSDK)` 分支，Windows 用
  `WinSDK` 补 `stderr` / `exit` 垫片；gap 测试不再依赖 room 表。
- `a9dd6c39`：本地 smoke 引擎窗口 2048 → 4096。
- `5f4a85c5`：smoke 失败时保留最后一次检索答案与宿主日志尾。
- `ca05e1df`：摘要测试把 trunk 读成带协议前缀块的尾段。
- `afacabcc`：代码注释中文译英文（纯注释）。
- 文档：代码图谱快照刷新（`1a45c2e3` → 7e288933，`f20103f3` → 6d0961ed，327 文件 / 116,584 行）；
  首页补 `/is-refine` 一段与能力表一行（`6581bf30`）。

### CI

- push run `53063334084`（head `6581bf30`）completed success（12 success + 1 skipped，45m58s）。

### 打包与装机

- 读数见 [`PACK_v2.2.8-build91_20270101.md`](PACK_v2.2.8-build91_20270101.md)。

### 未证明的边界（本构建）

- 未在装机件 91 上发真模型请求；本轮改动由 CI 与隔离测试覆盖。
- Windows / Linux 便携资产由 `release: published` 车道上产；本记录不含它们的读数。
- 本轮未在本机重跑 `xcodebuild` 隔离测试套件与 `swift test`，以 push CI 为准。
- ad-hoc 签名、未公证。

## 三十二、本构建（94）相对（91）

构建 94 是构建 91 之后的下一个发布构建：2027-01-01 的静态代码审核经九轮修复—复核收口，
另加 GGUF/llama.cpp 第二载体的 `tool_choice` 与运行时治理、Anthropic 流式编码失败消费、
Oversized `maxTokens` 有效值规则、三层统一实验的证据桥。构建 92–93 只在本机验证、从未发布，
合并写在本节。

### 代码审核修复—复核闭环（`4a25c0a3` … `ac577355`）

- `4a25c0a3`：`tuning.maxConnections <= 0` 不再触发 `RequestLimits.production` trap；采样参数
  浮点域 clamp；id 控制字符清理；附 `RequestInputHardeningTests`。
- `c42a5164`：Oversized `maxTokens` 夹取；布尔采样参数不再误读；cancel/grant 测试去抖；打包记录
  里的本机绝对路径擦除。
- `9c550916`：一审遗留五条——编码失败 trace、`ISContextLedger` 锁外持久化、迁移后 store 缓存、
  下载参数加引号、工具查找 system-first。
- `be385c2d`：`max_tokens` 在请求边界夹取；Anthropic frame 编码失败不再静默（trace + error 帧 +
  后续拒发）；只投递被点名的工具调用；缓存 store 重新校验。
- `d5aaeaf0`：Anthropic `encodeFailed` 有消费者（回调 guard，生成后与 finish 后判失败即
  `closeStream` 返回 `.failed` 且不 `sink.settle`，compaction / reuse 同步）；GGUF 侧
  `deliversToolCall` 与 `policyDenied` 治理记录；缓存 store 监听 freelist。
- `f88bd682`：GGUF 工具治理补齐（`generate` 开头 `pruneExpired()`、成功后 `observeToolResults`
  只对 pending id 调 `resultObserved`）；frame 失败可注入；不再相信失败的缓存读。
- `2e0a828c`：GGUF `resultObserved` 一把锁内完成（新增 `ignoreIfNotAwaiting`）；`reportOrphans`
  移到 `engine.stop()` 之后；frame 失败钩子只在 debug 生效。
- `9e829054`：先 drain 被取消的生成再扫孤儿；把“静默”旗标改名说清楚它做什么。
- `f46fb0ff`：GGUF drain 加 5s 超时（`DrainGate` 首胜）；in-flight 以 UUID 为键带 `requestId`；
  store 探针加节流。
- `c5198f4f`：`cancelAll` 之后保持会话存活，只在完整 drain 后扫孤儿。
- `ac577355`：路径上没有文件时，不再相信缓存的 store 确认。
- 复核侧逐轮出 `vericarry-review2` … `vericarry-review9` 报告：核实 `LifecycleGates.swift` 在
  `c990373e..HEAD` 零改动（`git diff` 空），整条修复链只碰了 7 个产品文件；到 review9
  （基线 `f46fb0ff`）无 P1/P2，只剩 1 条 P2 设计建议与 5 条 P3。
- review9 逐条处置（2027-01-02 补记；报告正文 `vericarry-review9-2027-01-01.md` 第二节编号 1–8，
  其中 3 条采纳修改、2 条驳回、2 条接受；上一行的「5 条 P3」与正文 7 条 P3 编号对不上，以正文为准）：
  - **P2 设计建议（1）**：`cancelAll()` 的 `session.invalidateAndCancel()` 会废掉仍要复用的会话 →
    **采纳**：`c5198f4f` 把失效挪进 `shutdown()`（由 `ManagedGGUFRuntime.stop()` 调），
    `cancelAll()` 只取消在飞任务并保持会话可用（`GGUFEngineClient.swift` 的 `cancelAll()` / `shutdown()`，
    `ManagedGGUFRuntime.swift:227`；`GGUFEngineClientCancelTests`）。
  - **P3（2）**：drain 超时后仍 `reportOrphans` → **采纳**：`drainCancelled` 返回是否 5s 内全部
    unwind，只有完整 drain 才 `reportOrphans()`（`ManagedGGUFRuntime.swift:242-243`）。
  - **P3（3）**：`Set(toolNames) == [functionName]` 空调用 fail closed → **驳回**（非缺陷，与
    OpenAI 语义一致，`ToolChoiceSelectionTests` 已钉）。
  - **P3（4）**：`migratedStoreRecheckInterval` 是 `nonisolated(unsafe)` → **采纳**：收进 `Locked`
    （`HTTPServerTools.swift:295-299`）。
  - **P3（5）**：测试依赖迁移行号 68 → **接受不改**（注释已写 pre-baseline）。
  - **P3（6）**：`InFlight` / `requestId` → **驳回**（无问题）。
  - **P3（7）**：`Package.swift` 加 `CSQLite` 产品依赖 → **接受**（manifest 已覆盖，CI 绿）。
  - **P3（8）**：`nextCreatedEncoderFails` 进程级静态单例 → **采纳**：改 `Locked(false)` 并加
    `resetCreatedEncoderFrameFailureForTesting()`，测试 `defer` 复位
    （`AnthropicMessagesStream.swift:36-49`、`AnthropicStreamingFrameFailureHTTPTests.swift:53`）。
  - 同轮 `ac577355`（无文件时不信任缓存 store 确认）是 CI run 53159963522 暴露的缺陷，不属于
    review9 报告条目。
- `v2.2.8-94` 起，Oversized 入口按 MLX 主路语义解析 `maxTokens` 有效值（请求值 >0 用请求值，
  否则回退 `baseConfig.maxTokens`，最终有效值必须为正），不再是 `extractConfig` 里无条件
  `max(1, …)` 夹取。

### GGUF / llama.cpp 第二载体与验收证据

- `c7778ec9`：`tool_choice` 透传给 llama.cpp，其契约不被满足时 fail closed。
- `ef6f5b0b` / `5a81bc19` / `4ce2d3ca`：GGUF/llama.cpp 载体链预注册与两轮 Attempt：Attempt 2
  23/23 PASS（Attempt 1 FAIL 保留）。
- `3bc99f08` … `c990373e`：三层统一实验（build 93）Attempt 1 → Attempt 11（21/21 PASS）：
  `three_layer_probe.py` 脚本化、重启断言 fail-closed。
- `5954d9b9`：build 93 打包记录去掉字面本机绝对路径/用户名并刷新 manifest。

### IS 与平台

- `403d798a`：IS 消费协议 v20——删除内置第 6 条外部咨询并重排编号（build 92）。
- `5009e8ca`：`ESISRefinement.swift` 拆成职责文件（build 93，行为不变）。
- `96789768` / `8a17da65`：产品证据桥与 review-entry 证据状态表；GGUF 证据哈希说明指向研究仓勘误。

### CI（macOS 车道跑在 `xcode-27`）

- CI 的 macOS 车道跑在 GitHub 托管 **`xcode-27`** runner 上：`.github/workflows/ci.yml` 里 5 个
  job 的 `runs-on: xcode-27` —— `Transcript collection package (macos-26)`、
  `LOCALB core package tests`、`macOS P0/P1 HTTP and MCP tests`、
  `macOS targeted tests (supported toolchain)`、`macOS answer-reuse regressions (isolated)`。
- 已知特性：该标签车位紧张时，job 排队满 15 分钟会被 GitHub 标成 `cancelled`（不是测试失败）；
  `gh run rerun --failed` 重跑至获配即可，无需改代码。
- 2027-01-01 的 push run `53164894698`（head `ac577355`）attempt 1–3 均因 `xcode-27` 未获配
  `cancelled`，attempt 4 获配后全绿（12 success + 1 skipped，8m54s）。
- 本构建 push run `53180994609`（head `d1d3e656`）attempt 3 completed success（12 success + 1 skipped）：
  attempt 1 有 3 条 macOS job 因 `xcode-27` 车位未获配 `cancelled`（LOCALB core package tests、
  VeriCarryRuntime contract tests、macOS targeted tests），attempt 2 剩 contract tests 再 `cancelled`，
  attempt 3 获配转绿。
- release 事件 run `53194673578`（tag `v2.2.8-94`）attempt 2 completed success（13 个 job 全 success）：
  `Attach portable packages to the release` 车道把 5 个便携包与 `VeriCarry-v2.2.8-94-SHA256SUMS.txt`
  附到本 Release（共 7 个资产：DMG + 6）；attempt 1 的 macOS 车位未获配 `cancelled` 后重跑转绿。

### 打包与装机

- 读数见 [`PACK_v2.2.8-build94_20270102.md`](PACK_v2.2.8-build94_20270102.md)。
- DMG `VeriCarry-v2.2.8-94-e0005f9a.dmg`，23,971,000 bytes，SHA-256
  `161c8c82…deece4f51`，可执行 SHA-256 `e0005f9a…def0ac7`，ad-hoc 签名、未公证；
  本轮未重装 `/Applications`（装机仍为 build 93）。

### 未证明的边界（本构建）

- 未在装机件 94 上发真模型请求；本轮改动由 CI 与隔离测试覆盖。
- Windows / Linux 便携资产由 `release: published` 车道上产；本记录不含它们的读数。
- 本轮未在本机重跑 `xcodebuild` 隔离测试套件与 `swift test`，以 push CI 为准。
- ad-hoc 签名、未公证。
