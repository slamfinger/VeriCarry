# VeriCarry v2.2.8 (build 66) 打包记录

**性质**：本轮打包与本机实机验证的读数，不是推断。每条写明已证/未证。

**状态**：`main` 上的本机候选构建记录。**打包时点** `main` 已在 `d8a3cecd`
（第十五/十六轮修复 + 发布输入分类 + bump；已推送，push run
[`51967008201`](https://github.com/slamfinger/VeriCarry/actions/runs/51967008201)）。
**未打 tag、未发 Release**；`RELEASE.md` 仍记录已发布的 build 62。当前状态一律以 git 历史与远端为准。
打包装机后补了一个**仅测试**的 Linux 编译修复 `30822933`（push run
[`51968078301`](https://github.com/slamfinger/VeriCarry/actions/runs/51968078301)）：
`ChatToolNamespaceTests` 的 `client` 属性在 corelibs 上遮蔽了嵌套 URLProtocol stub 的
`client`，且 Linux 的 URLSession/URLProtocol 在 FoundationNetworking 模块。生产代码零改动，
装机件 66 的二进制与 `d8a3cecd` 所产一致，不需要重新打包装机。

## 产物

| 项 | 值 |
| --- | --- |
| DMG | `VeriCarry-v2.2.8-66-eae5b808.dmg` |
| 大小 | 23,780,054 bytes |
| DMG SHA-256 | `f28bba6f45833c082813fcf0528a24e196cd14b2e377695c1f481d074bfc7ff2` |
| 版本 | CFBundleShortVersionString 2.2.8 / CFBundleVersion 66 |
| DMG 内可执行文件 SHA-256 | `eae5b808d1be3a48490d2efe3ed0837980ff856a4f953d2f07f93a821823d4b9`（擦除路径并 adhoc 重签后计算，与文件名一致） |
| 签名 | adhoc（flags=0x2，TeamIdentifier 未设置），未公证 |
| 包内文件 | 24 个，不含 sqlite / jsonl / log |

## 源码身份

- 分支 `main`，基点 `fae95c0c`（build 65 的 CI 读数记录）。相对 build 65 的行为改动是两轮审计的修复：

  | commit | 内容 |
  | --- | --- |
  | `9180c9bc` | 第十五轮：note_id 前缀读按调用方命名空间过滤（`projectNotesMatching` 加必填 scope，owner 保留 legacy 无 @ 行） |
  | `691637d9` | 第十五轮：reconcile 非空坏 body 拒绝（`reconcileArguments` 纯函数，400 INVALID_BODY） |
  | `f9ee2e31` | 第十五轮：身份解析矩阵 + settlement 可见性 12 条测试（此前全仓零覆盖） |
  | `d293ed42` | 第十六轮：聊天工具桥恢复 Client 命名空间前缀（MCP 门面删除时丢失的 26ce7751 规则；round/correct 两入口统一 `scopedClientSessionID`） |
  | `8ae988ce` | 第十六轮：chat multipart relay 契约挂载补 marker 幂等守卫 |
  | `64944b65` | 发布输入清单分类本轮 5 个新测试文件（`release_manifest.py derive`，check PASS：791 inputs / 7 exclusions / 798 candidates） |
  | `d8a3cecd` | `chore(release): bump build to 66`（`CURRENT_PROJECT_VERSION` 65 → 66，`MARKETING_VERSION` 仍 2.2.8） |
  | `30822933` | 仅测试：`ChatToolNamespaceTests` Linux 编译修复（属性改名 + FoundationNetworking 条件导入）；macOS 读数不变 12/12 |

- **这一版修的是什么**：
  - build 65 及之前，`GET /v1/vericarry/notes?note_id=<前缀>` 只按 note_id 匹配，注册 LAN Client
    可凭 8 位前缀读 owner/他 Client 的 note 全文（kind 路径早已按 scope 隔离）。现在前缀读与
    kind 读同口径：`kind@scope` 过滤，owner 兼读 legacy 无 scope 行（生产库 3665 行中 1 行）。
  - `POST /v1/vericarry/is/reconcile` 非空但解析失败/非对象/字段错类型的 body 此前静默按默认
    category=work 全量执行并回 200；现在 400 INVALID_BODY，空 body 仍为默认。
  - 聊天工具桥（`POST /v1/vericarry/chats/rounds` 与模型工具调用里的 `vericarry_chat_correct`）
    自 05e76772 删除 MCP 门面后丢失 session 身份前缀包装，注册 Client 可写 owner 会话轮次、
    更正 owner 聊天行。现在两入口统一 `scopedClientSessionID`：provider 提示读未加前缀的名字，
    request_id 查到他命名空间时重扫后无行可改、按 unknownMessage 拒绝。
  - chat wire multipart system 的契约挂载不查 marker，relay 可累积重复契约；补与 anthropic
    同形的幂等守卫。

## 已验证（本机）

- **测试（改动树上）**：根包全量 `swift test` **893 条 0 失败**（10 个 xctest bundle，含隔离契约
  796 与本轮新增 31 条：ProjectNoteScopeTests 4、VericarryReconcileArgumentsTests 7、
  VericarryIdentityBoundaryTests 12、ChatToolNamespaceTests 7、ConsumeContractRelayTests 5）。
  回退验证：第十五轮旧行为 shim 9 处断言失败；第十六轮 HEAD 旧代码 8 条失败（含跨命名空间更正
  「did not throw」直接确证旧代码可越权写）。
- **打包核对**：`hdiutil verify` → VALID；`codesign -dv` 读回 `flags=0x2(adhoc)`、
  `Signature=adhoc`、`TeamIdentifier=not set`；卷内 `Info.plist` 为 `2.2.8` / `66`；
  `redact_binary_paths.py` 对家目录前缀与用户名各 3,212 处等长擦除
  （`size 75,147,744 -> 75,147,744`），`leftover forbidden literals: none`，随后 adhoc 重签；
  包内 `VeriCarry.app` 共 24 个文件，sqlite / jsonl / log 0 个；卷内可执行 SHA-256
  `eae5b808…823d4b9` 与文件名 8 位一致。
- **装机**：`tools/install_dmg.sh VeriCarry-v2.2.8-66-eae5b808.dmg` 把 build 66 换入
  `/Applications/VeriCarry.app`（卷内 `v2.2.8 (66) eae5b808`），旧包 build 65 留在
  `/Applications/VeriCarry.app.bak-20261226-232002`；新进程 PID 49738（23:20:02 起）；落位后
  二进制 SHA-256 为 `eae5b808…823d4b9`，与卷内一致；
  `[DIGEST_BUDGET] head=900 tail=240 total=1200 line=160 builtin=900/240/1200/160 clamped=0`
  （`23:20:03.397`）、`[READY] http://127.0.0.1:8000/v1 host=informationSpace`（`23:20:03.450`）。
- **安装版真实请求**（对 `127.0.0.1:8000`，23:2x）：
  - `GET /v1/models` → 200，26 个模型。
  - `GET /v1/vericarry/env` → 200（`database.schema_version` 69、`database.path` 指向
    本机 `~/.vericarry/vericarry.sqlite3`）。
  - `GET /v1/vericarry/is/status` → 200，`schema_match=true`、`declared_schema_version=69`、
    `corrupt_objects=0`、`dangling_references=0`、`object_count=84604`、`index_entries=108441`、
    `turn_digests=11280`、`settlement_summaries=2968`、`unaddressed_chat_messages=0`、
    `preflight.ok=true`（装机后实例自身仍在写入，这些计数随时间增长）。
  - **本轮修复的实机行为读数**：`POST /v1/vericarry/is/reconcile` 带坏 body `{not json` →
    **400** `{"error":"INVALID_BODY","detail":"invalid arguments: a JSON object is required when a body is present"}`
    （build 65 对同一请求回 200 并执行默认全量 reconcile）；
    `GET /v1/vericarry/notes?note_id=406796E9`（owner，legacy 无 scope 行）→ 仍读回
    kind=guardrail 原 note，owner 的 legacy 兼容未破坏。
- **CI**：push run `51967008201`（head `d8a3cecd`）的 Ubuntu 车道在「Process support tests」步
  编译失败——`ChatToolNamespaceTests.swift:24-39` 在 corelibs 上的两类编译错误（`client` 遮蔽、
  URLSession/URLProtocol 需 FoundationNetworking），其后各步 skipped；这是本轮新增测试文件的
  Linux 兼容问题，不是生产代码缺陷。`30822933` 修复后由 push run `51968078301` 重跑，读数见下方补记。
  重跑已转绿的车道（写就时）：
  - `VeriCarryRuntime contract tests (isolated source target)` **success**：gate
    `EXPECTED_CASES=796`、`DISCOVERY func_test=796 / test_files=70`、
    `GATE|verdict|PASS - executed==expected, skipped==0, failed==0`（792→796 即本轮
    ProjectNoteScopeTests 4 条进入派生期望）。
  - `VeriCarryCore cross-platform tests (ubuntu-24.04)` **success**：日志逐条可见
    `ChatToolNamespaceTests` 7 条、`ConsumeContractRelayTests` 5 条、
    `VericarryIdentityBoundaryTests`、`VericarryReconcileArgumentsTests` 在 Linux 全 passed，
    Contract tests 类循环含 `ProjectNoteScopeTests`；「Process support tests」编译步转绿。
  - `Transcript collection package (ubuntu-24.04 / macos-26)` success。
  - `Transcript collection package (windows-latest)` **failure**：`compnerd/gha-setup-swift@main`
    工具链安装步失败（基础设施，与本轮改动无关；上一 run 同步骤曾成功）。
  - `macOS P0/P1 HTTP and MCP tests` **success**（12m54s）：gate
    `core_expected_cases=572 / executed=572 passed=572 failed=0 skipped=0`、
    `localb_secure 28/28`、`overall_verdict=PASS`（本轮未新增应用车道测试文件，期望仍 572）。
  - `macOS targeted tests (supported toolchain)`、`macOS answer-reuse regressions (isolated)` success。
  - `VeriCarryCore cross-platform tests (windows-latest)` **success**：Portable server tests
    （含本轮 4 个新测试类）与 Contract tests 类循环（含 ProjectNoteScopeTests）全绿；
    Process support tests 编译步在 Windows 同样转绿。
  - attempt 1 收口：9 success、1 cancelled（LOCALB core package tests，xcode-27 hosted runner
    未获配，与 build 65 同一现象）、1 failure（Windows collection 的 gha-setup-swift 基础设施步）、
    2 skipped（聚合与 Release 挂载，依赖前者）。`gh run rerun --failed` 后 attempt 2 读数见下方补记。
  - **attempt 2 收口：run conclusion = success**（12 success、1 skipped——「Attach portable
    packages to the release」只在发布 Release 时运行，未发布故跳过）。补跑的两件均转绿：
    `LOCALB core package tests` gate `EXPECTED_CASES=73 / executed=73 passed=73 failed=0 skipped=0`、
    `GATE|verdict|PASS`；`Transcript collection package (windows-latest)` 工具链安装步重试后成功，
    聚合 `Transcript collection package` success。
  - 至此本 run 全部车道绿：macOS P0/P1（572/572 + 28/28）、隔离契约（796/796）、LOCALB core
    （73/73）、macOS targeted、macOS answer-reuse、Ubuntu 与 Windows cross-platform、三平台
    collection 与聚合。本轮 5 个新测试类在 macOS / Ubuntu / Windows 三平台均有 CI 通过读数。

## 未证 / 边界

- **未打 tag、未发 Release**：无跨平台便携资产；`RELEASE.md` 仍停在 build 62。
- **命名空间修复没有真实 LAN Client 流量读数**：越权与修复的证据是单测 + 回退验证（旧代码
  跨命名空间更正成功、新代码拒绝），没有在装机件上起第二个 TLS Client 实发请求。
- **relay 幂等只有单测证据**：没有真实 chat multipart relay 流量读数。
- 装机件上的 note 前缀越权修复只验了 owner 侧 legacy 兼容；client 侧隔离由单测覆盖。
- 未做全新机器零配置首启与第三方环境；ad-hoc 签名、未公证。
