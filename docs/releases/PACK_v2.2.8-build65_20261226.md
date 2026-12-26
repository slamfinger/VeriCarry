# VeriCarry v2.2.8 (build 65) 打包记录

**性质**：本轮打包与本机实机验证的读数，不是推断。每条写明已证/未证。

**状态**：`main` 上的本机候选构建记录。**打包时点** `main` 已在 `0d8d2d7c`
（`9d8cd0a8` 云端出站回写 + `0d8d2d7c` bump；`9d8cd0a8` 已推送，push run
[`51949971033`](https://github.com/slamfinger/VeriCarry/actions/runs/51949971033)）。本记录与
`8c9b58b1`（CI 车道补选两个测试类）尚未推送。**未打 tag、未发 Release**；`RELEASE.md` 仍记录
已发布的 build 62。当前状态一律以 git 历史与远端为准。

## 产物

| 项 | 值 |
| --- | --- |
| DMG | `VeriCarry-v2.2.8-65-2741cc7f.dmg` |
| 大小 | 23,779,933 bytes |
| DMG SHA-256 | `a881bb066e4f4e28b9cb1ff158f8f1145aabab8bf0f801bfbcefe02f3971d296` |
| 版本 | CFBundleShortVersionString 2.2.8 / CFBundleVersion 65 |
| DMG 内可执行文件 SHA-256 | `2741cc7fb9eeaec7b41d94fd7e368ddebb939f8ccdcb97515e74aaf2df7476c2`（擦除路径并 adhoc 重签后计算，与文件名一致） |
| 签名 | adhoc（flags=0x2，TeamIdentifier 未设置），未公证 |
| 包内文件 | 24 个，不含 sqlite / jsonl / log |

## 源码身份

- 分支 `main`，基点 `9d8cd0a8`（+ bump `0d8d2d7c`）。相对 build 64（`846b9ff0`）的改动只有一个
  行为提交：

  | commit | 内容 |
  | --- | --- |
  | `9d8cd0a8` | 云端出站把宿主渲染结果写回客户端自己的请求体（16 文件，+1809/−82） |
  | `0d8d2d7c` | `chore(release): bump build to 65`（`CURRENT_PROJECT_VERSION` 64 → 65，`MARKETING_VERSION` 仍 2.2.8） |
  | `8c9b58b1` | CI P0/P1 车道把 `CloudOutboundTests`、`ConsumptionContractAttachTests` 选进来并计入派生期望：`EXPECTED_CORE_CASES` 547 → 572 |

- **这一版修的是什么**：build 64 及之前，云端 relay 发上游的请求体只在 system 槽位加了消费合同；
  宿主算出来的 IS 块、digest 替换、折叠工具腿**没有进上游**（`TurnLifecycle.withHostTurn` 只留
  `information.turn`，没把 `information.messages` 交给 relay）。`9d8cd0a8` 新增
  `CloudOutbound.swift`（944 行）：渲染器按 chat 形态产出的每个元素映射回客户端自己的那条
  （chat `messages`、Responses `instructions`/`input` 条目、Anthropic `system` 与 content 块），
  只把文本发生变化的字段写回去；三种 wire 一致生效。
  - 逐调用写工具参数：JSON 参数原样保留，散文 digest 跳过并留痕，不回滚其它调用。
  - 不碰渲染器不建模的东西：媒体 part、`cache_control`、`thinking`、`tool_use`、脱敏块、不透明
    reasoning 条目都保持客户端原样。
  - 槽位对不齐就闭回「只加合同」的旧形态（`previous_response_id` 父历史、适配器拒收的形状），
    合同从请求体读回，跳过的槽位不会把合同一起丢掉。
  - `VERICARRY_CLOUD_OUTBOUND_RENDER=0` 可退回旧路径。
  - 本地 Anthropic 生成也改成吃渲染后的数组。
  - 注释与断言同步改写：`HTTPServerResponsesStreaming.swift`、`HTTPServerChatStreaming.swift`、
    `HTTPServerChatInfo.swift`、`HTTPServerAnthropic.swift`、`ConsumeContractRenderer.swift`、
    `ResponsesPassthrough.swift`、`HTTPServerWireRelay.swift`、`TurnLifecycle.swift`、
    `ChatPassthroughTests.swift`、`ConsumptionContractAttachTests.swift`，新增
    `CloudOutboundTests.swift`（17 条）。

## 已验证（本机）

- **打包核对**：`hdiutil verify` → VALID；`codesign -dv` 读回 `flags=0x2(adhoc)`、
  `Signature=adhoc`、`TeamIdentifier=not set`；卷内 `Info.plist` 为 `2.2.8` / `65`；
  `redact_binary_paths.py` 对家目录前缀与用户名各 3,212 处等长擦除
  （`size 75,147,552 -> 75,147,552`），`leftover forbidden literals: none`，随后 adhoc 重签；
  包内 `VeriCarry.app` 共 24 个文件，sqlite / jsonl / log 0 个；卷内可执行 SHA-256
  `2741cc7f…f7476c2` 与文件名 8 位一致。
- **装机**：`tools/install_dmg.sh VeriCarry-v2.2.8-65-2741cc7f.dmg` 把 build 65 换入
  `/Applications/VeriCarry.app`（卷内 `v2.2.8 (65) 2741cc7f`），旧包 build 64 留在
  `/Applications/VeriCarry.app.bak-20261226-213354`；新进程 PID 35242（21:33:55 起）；落位后
  二进制 SHA-256 为 `2741cc7f…f7476c2`，与卷内一致；
  `[DIGEST_BUDGET] head=900 tail=240 total=1200 line=160 builtin=900/240/1200/160 clamped=0`
  （`21:33:56.129`）、`[READY] http://127.0.0.1:8000/v1 host=informationSpace`（`21:33:56.180`）。
- **安装版真实请求**（对 `127.0.0.1:8000`，21:34）：
  - `GET /v1/models` → 200，26 个模型。
  - `GET /v1/vericarry/env` → 200（`database.schema_version` 69、`database.path` 指向
    本机 `~/.vericarry/vericarry.sqlite3`）。
  - `GET /v1/vericarry/is/status` → 200，`schema_match=true`、`declared_schema_version=69`、
    `corrupt_objects=0`、`dangling_references=0`、`object_count=84507`、`index_entries=108280`、
    `turn_digests=11259`、`settlement_summaries=2953`、`unaddressed_chat_messages=0`、
    `preflight.ok=true`（装机后实例自身仍在写入，这些计数随时间增长）。
- **这一版的核心读数（装机后的真实云端请求，21:34:28–21:38:41）**：另一个窗在装的 build 65 上
  发了 **60 笔** Responses 云端请求，日志里每笔一条 `[CLOUD_OUTBOUND]`：
  - `wire=responses`，`changed` 4–12 / 总槽位 153–277，**没有一笔是 0**（60/60 都写回了渲染结果）；
    首笔 `21:34:28.859 changed=4/153`，末笔 `21:38:41.741`。
  - 同一批请求里能看到上游三件事同时在：`[CONTRACT] relay wire=responses slot=instructions
    bytes=2301`（消费合同进 `instructions`）、`[IS] contextInject … block_index=49 bytes=6249
    demand=6164864709d5`（本轮 IS 块进客户端自己的消息）、`[DIGEST_PREFIX] … gate=1 anchored=33
    covered=33 ledger=44 no_reply=2 runs=41` 与 `[DIGEST_COMPACTION] … eligible=31
    rendered_chars=10012`（历史替换与折叠）。
  - 这是**观测到的出站回写**，不是端到端语义打分：本机没有比对上游实际收到的字节，也没有对
    云端回答做正确性评测。
- **测试（改动树上，未改动的同一份代码）**：
  - 应用隔离套件（`tools/run_isolated_tests.sh`，全新隔离根，非干扰检查 0 写入）：
    7 个类 50 条全过 —— `CloudOutboundTests` 17、`ConsumptionContractAttachTests` 8、
    `AnthropicMessagesTests` 7、`InformationPreparationDegradeTests` 5、`ResponsesPassthroughTests` 5、
    `ChatPassthroughTests` 4、`ConsumptionContractRendererTests` 4
    （evidence `build/test-isolation/20261226T124517Z`，50/0/0）。
  - 只跑 CI 新增选中的两类：25 条（17+8），0 失败、0 跳过、隔离非干扰干净
    （`build/test-isolation` 最新 `build65-cilist-1`，`"passed": true`）。
  - CI：push run [`51949971033`](https://github.com/slamfinger/VeriCarry/actions/runs/51949971033)
    （head `9d8cd0a8`）attempt 1：9 个 job success、1 skipped，3 个 macOS job（LOCALB core package
    tests、macOS targeted tests、macOS answer-reuse regressions）因 `xcode-27` hosted runner 未获配被
    `cancelled`；`gh run rerun --failed` 后 attempt 2 里 LOCALB core package tests 转 success，另两个
    仍在排队时被下一次推送取代，run 收为 `cancelled`（`cancelled: 2, success: 10, skipped: 1`）。
  - push run [`51955708078`](https://github.com/slamfinger/VeriCarry/actions/runs/51955708078)
    （head `76b4ab01`，含 `8c9b58b1` 的车道改动）的 `macOS P0/P1 HTTP and MCP tests` 已 success，
    gate 读数 `core_expected_cases=572` / `executed=572 passed=572 failed=0 skipped=0`、
    `localb_secure 28/28`、`overall_verdict=PASS`；日志里 `CloudOutboundTests` 17 条、
    `ConsumptionContractAttachTests` 8 条全部 passed —— 这两类此前在 CI 上一条都没跑过。
    该 run 其余 macOS job 写就时仍在排队（以 run 页为准）。
- **发现并补上的一个洞**：`9d8cd0a8` 新增的 `CloudOutboundTests` 与改过断言的
  `ConsumptionContractAttachTests` **都不在 CI 的固定选类列表里** —— 也就是说上一轮的断言
  改动在 CI 上从来没跑过。`8c9b58b1` 把两类加进 `core_files` 与两处 `-only-testing`，派生步
  本地实测 `EXPECTED_CORE_CASES=572`、`EXPECTED_LOCALB_CASES=28`（推导脚本退出 0）。

## 未证 / 边界

- **未打 tag、未发 Release**：无跨平台便携资产；`RELEASE.md` 仍停在 build 62。
- **只有 Responses wire 的实机读数**：本机 60 笔真实请求全是 `wire=responses`；chat 与 Anthropic
  两条 wire 的回写只有 `CloudOutboundTests` 的单测证据，没有实机请求。
- **上游字节未比对**：读数来自 VeriCarry 自己打的 `[CLOUD_OUTBOUND]` 行，不是抓包或供应商回执。
- 云端回答的语义收益（摘要/替换后模型是否给出更好结果）未评测。
- 启动时 `[time] 启动补时间失败 … database is locked` 在 21:34:06 出现过一次（17:47 也有），
  是既有现象，与本轮改动无关，未修。
- 未做全新机器零配置首启与第三方环境；ad-hoc 签名、未公证。
