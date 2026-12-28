# VeriCarry v2.2.8 (build 75) 打包记录

**性质**：本轮打包与本机实机验证的读数，不是推断。每条写明已证/未证。

**状态**：`main` 上的发布构建记录。**打包时点** `main` 在 `b6202b5e`
（`Merge pull request #579 from slamfinger/feat/cloud-wire-alias`），其树与分支末提交
`f4fb5422`（`chore(release): bump build to 75`）一致。本次同窗发版：tag `v2.2.8-75`，
GitHub Release 资产见 `RELEASE.md`。当前发布状态一律以 git 历史、远端与 `RELEASE.md` 为准。

## 产物

| 项 | 值 |
| --- | --- |
| DMG | `VeriCarry-v2.2.8-75-4bae94ec.dmg` |
| 大小 | 23,643,011 bytes |
| DMG SHA-256 | `8edb580c5b6a0dcde9badb86b87146dae6728df295ca8c6c0108581e44637e24` |
| 版本 | CFBundleShortVersionString 2.2.8 / CFBundleVersion 75 |
| DMG 内可执行文件 SHA-256 | `4bae94ecc2ba07ed94db4ff1bf79f685d27def2ad14a2344877c4f6efd2155de`（擦除路径并 adhoc 重签后，与文件名 8 位一致） |
| 签名 | adhoc（flags=0x2，TeamIdentifier 未设置），未公证 |
| 包内文件 | 24 个，不含 sqlite / jsonl / log |

## 源码身份

- 分支 `main`，基点 `b6202b5e`（PR #579 合并提交；树 = `f4fb5422`）。相对已发布 build 69
  的 23 个提交，分三条线：

  | commit | 内容 |
  | --- | --- |
  | `7337e42f` `36cff370` `ac7daed3` `f288beb0` `31d41744` `00d3a778` `1d120d42` `d54d3b1c` | 构建 70 段（另一窗）：Anthropic stop_reason 映射、流式心跳在终端帧前停、chat 流分块模型名、缓冲文本到达即发、digest 把 input_text/output_text 当文本、managed 保留 content 数组部件 |
  | `f41d0c00` `26d4cc96` `84fbcb54` `b423ddbb` | 构建 70 段：撤除 `/v1/responses` 上自造的续接/消费扩展字段与三条头前拒绝终端；重导清单；修 Release audit；bump 70 |
  | `eb5879f7` `19d6f9ed` `a87abb6c` | 云端 API 按 `(wire, model)` 路由 + 可选 `alias`；删掉 4 处硬编码 wire 不匹配 400；设置页删两个 cloud-profile 输入框；bump 72 |
  | `e3a39ab2` `e8368c35` `d79e3d1a` | `/v1/messages` 适配 Claude Code（`role:"system"` 入站、IS 注入、digest 前缀、工具腿折叠、出站回写）；responses/anthropic 两条 wire 的答案复用；settle 轨迹写出 wire；bump 73 |
  | `6f17013b` `ffc6987e` `96000ad9` `1563c143` | Messages 线重建压缩历史；压缩请求由 IS 直接回答（0 模型调用）；署名声明下的摘要也认；bump 74 |
  | `795ade5d` `f4fb5422` `b6202b5e` | 认 Claude Code 2.1.358 的 `/compact` 文本前导（实测发现：开场是 `CRITICAL: Respond with TEXT ONLY. Do NOT call any tools.`，原开场白在第 8 行）；bump 75；PR #579 合并 |

## 已验证（本机）

- **单元测试（build 75 树，隔离车道）**：`AgentShapeProfileTests`、`AnthropicMessagesTests`、
  `ChatAnswerReuseHTTPTests`、`DigestPrefixSubstitutionTests`、`ForkRebuildReplacementTests`、
  `ResponsesAnswerReuseHTTPTests`、`CloudAPIWireTests`、`CloudOutboundTests`、`HTTPChatParamsTests`、
  `TurnDigestRenderingTests` → **182 tests / 0 failures**（修复提交后先跑 56/0 定向）。
  注：隔离脚本自身 exit 6，只因「并发实例写真实用户库」一项审计（装机件在跑并在服务真流量），
  与今日前几次运行同一原因；测试结果行如上。
- **打包核对**：`tools/make_release_dmg.sh` 退出 0；`hdiutil verify` → `checksum of
  "…VeriCarry-v2.2.8-75-4bae94ec.dmg" is VALID`；包内 `VeriCarry.app` 24 个文件，
  sqlite/jsonl/log 0 个；卷内版本 2.2.8 / 75；卷内可执行 SHA-256 前缀 `4bae94ec`，与文件名一致。
- **装机**：`tools/install_dmg.sh VeriCarry-v2.2.8-75-4bae94ec.dmg` → `卷内: v2.2.8 (75) 4bae94ec`，
  `已装 v2.2.8 (75) 4bae94ec 并已启动`；`CFBundleVersion` 75，PID 17792，`GET /v1/models` → 200。
- **路由读数**：`/v1/models` 中 `claude-sonnet-5` → wire=anthropic、provider_model
  `deepseek-v4.1-flash-1214`；`deepseek-v4.1-flash-1214` 同时存在 anthropic 与 responses 两条。
- **真流量（装机件）**：
  - Claude Code 2.1.358 CLI（session `88888888`）一轮问答走 `/v1/messages` 正常（`收到`）；随后
    `/compact`：`[COMPACT_ANSWER] wire=anthropic … model_calls=0`、
    `[SETTLE_SKIP] wire=anthropic reason=compaction_call … settlement_written=0 turn_index=0`；
    Claude Code 自身会话的 `isCompactSummary` 行里是 `[VeriCarry rebuild]` 块；追问「暗号是什么」
    → 答 `VC75`。
  - 压缩后的数组重建（build 74 同树读数，session `44444444`）：`[REBUILD] … vanished=4 index=1
    chars=527 replay=0 action=replace`，下一轮 `[REBUILD] … replay=1 action=replay`。
  - Claude 桌面会话 `3b5ab017` 在 `/v1/messages` 上：`[SHAPE] wire=messages … inject=1+6154B
    folded=9 legs=44`、`[DIGEST_PREFIX] substituted=1`、`[CLOUD_OUTBOUND] wire=anthropic`。
- **CI**：PR #579 的 run [`52192366966`](https://github.com/slamfinger/VeriCarry/actions/runs/52192366966)
  （head `f4fb5422`）completed **success**（第 3 次尝试；attempt 1–2 的 macOS/xcode-27 车道没拿到
  hosted runner 被 cancelled，不是失败）。合并后 main 的 push run `52229859473`（`b6202b5e`）排队中。

## 未证 / 边界

- 合并后 main 的 push run `52229859473` 未等完成；Windows/Linux 便携资产由 `release: published`
  车道上产，本次记录不含它们的读数（发布后见 Release 资产）。
- 真模型实证走云端 `anthropic` 线（百炼 `deepseek-v4.1-flash-1214`）；本地大模型路径本轮
  未发真模型请求（该路径本轮无改动）。
- ad-hoc 签名、未公证；首次打开需在「系统设置 → 隐私与安全性」放行。
- 装机重启 listener 的约 2 s 窗口内，正在跑的连接由客户端重试。
