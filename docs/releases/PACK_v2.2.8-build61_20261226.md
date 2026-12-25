# VeriCarry v2.2.8 (build 61) 打包记录

**性质**：本轮打包与本机实机验证的读数，不是推断。每条写明已证/未证。

**状态**：本轮**发布件**。基点 `main` @ `52239f34`（第十一轮复审的 5 个提交），
打包提交 `ecb25fda`（`chore(release): bump build to 61`）。tag `v2.2.8-61`，
`RELEASE.md` / `docs/releases/RELEASE_NOTES_v2.2.8.md` 同步更新。

## 产物

| 项 | 值 |
| --- | --- |
| DMG | `VeriCarry-v2.2.8-61-803eccae.dmg` |
| 大小 | 23,718,780 bytes |
| DMG SHA-256 | `674e4ca62c3b2bbc320dc4ba41bd466dcd1effed94eafe4b67a5a7ff942f2949` |
| 版本 | CFBundleShortVersionString 2.2.8 / CFBundleVersion 61 |
| DMG 内可执行文件 SHA-256 | `803eccaed4a76fbac99ba78dcd88093c33bee5ac986112bf14c6de347be1aa24`（擦除路径并 adhoc 重签后计算，与文件名一致） |
| 签名 | adhoc（flags=0x2，TeamIdentifier 未设置），未公证 |
| 包内文件 | 24 个，不含 sqlite / jsonl / log |

## 源码身份

- 分支 `main`，基点 `52239f34`。相对 build 60（`39aa4323`）的改动只有第十一轮复审的 5 个提交：

  | commit | 内容 |
  | --- | --- |
  | `f2b36bcf` | `readRequest`：头的大小按定界符位置判（head 文本 ≤ `maxHeaderBytes`），不再把同一次读里的 body 字节算进头上限 |
  | `1af816fb` | `errorBody`：`errorKind` 有值而 `reasonCode` 为 nil 时显式写 JSON `null`（不再把 nil Optional 装箱交给 `JSONSerialization`） |
  | `e4c1ff71` | `serializeHead`：响应头按 key 排序写出（同一响应逐字节可复算） |
  | `cc74cfb3` | `HTTPRequestBoundaryTests` 32 → 38：head 上界 4 条（跨上限的定界符、正好到上限、无定界符超上限、头与大 body 同读）、错误体 nil reason 1 条、响应头键序与字节稳定 1 条 |
  | `52239f34` | CI：`HTTPRequestBoundaryTests` + `HTTPChatParamsTests` 补进 P0/P1 门（两套此前从未被 `-only-testing` 选中） |

  其中 `f2b36bcf` 是真行为改变（合法请求由误报 413 变为正常受理），另两条在 Darwin 上
  wire 字节不变（`reason_code` 仍是 `null`，响应头只是顺序固定）。
- 更早的 build 58 / 59 的产品代码改动（第八、九轮复审：IR 归一化的宽数字/空文本/重复
  custom call，`RequestBudget` / `RuntimeTuning` 的观测键与负值守卫）已在构建 58 / 59
  的记录里，仍包含在 build 61 内；build 60 相对 build 59 没有产品代码改动。
- **本轮复审**：第十一轮由 gpt-6-luna（`model_reasoning_effort=high`，`codex exec`）执行，
  审的是前十轮都没给过的 HTTP 传输层（`HTTPServerParsing` / `HTTPServerParamExtract` /
  `HTTPServerConnectionContext` / `HTTPServerSSE` / `HTTPServerResponseHelpers` + 两套测试）。
  5 条意见里采纳 3 条（上表前三条）、驳回 1 条（Host authority 格式校验：`request.authority`
  唯一消费者是 `HTTPServerLOCBAuthorization` 的签名口，`LOCALBHTTPRequestV1.init` 里
  `isCanonicalAuthority` 已 fail-closed 校验）、测试缺口采纳 6 条；逐条核对见
  `work/review11_reply.md`。

## 这一版是什么（相对 build 56 发布件）

- **HTTP 头的大小上限改为按头文本判**：此前 `readRequest` 在 `append(chunk)` 之后拿整个读
  缓冲与 64 KiB 上限比，定界符之后的 body 字节也算进了头 —— 头文本在 64 KiB 以内但
  `CRLFCRLF` 跨过上限的请求、头文本正好 64 KiB 的请求、头与大 body 同一次读进来的请求
  都会被误判 413。现在先找定界符，找到只按定界符位置判（`head 文本 ≤ 65536`），定界符
  之后的字节交给 `Content-Length` / `maxBodyBytes`（16 MiB）。
- **结构化错误体的 `reason_code` 缺省值**：`ContinuationTerminal.settleWithoutAnchor` 这类
  「有 `error_kind`、无 `reason_code`」的终端错误，在 portable Foundation 上原本可能整个响应
  编不出来（`sendJSON` 静默 return）；现在显式写 `null`，Darwin 上字节不变。
- **响应头确定可复算**：`serializeHead` 按 key 排序，不再依赖 Dictionary 的进程级遍历序。
- **CI 门补齐**：`HTTPRequestBoundaryTests`（38 条）与 `HTTPChatParamsTests`（48 条）第一次
  在 P0/P1 门里执行，`EXPECTED_CORE_CASES` 461 → 547。
- 构建 58 / 59 带来的产品改动（第八、九轮复审采纳项）也在本包内：见发布说明第二十二节。

## 已验证（本机）

- **打包核对**：`hdiutil verify` → VALID；`codesign -dv` 读回 `flags=0x2(adhoc)`、
  `Signature=adhoc`、`TeamIdentifier=not set`；装后 `Info.plist` 为 `2.2.8` / `61`；
  `redact_binary_paths.py` 对家目录前缀与用户名各 3,210 处等长擦除
  （`size 75,064,976 -> 75,064,976`），`leftover forbidden literals: none`，随后 adhoc 重签；
  包内 `VeriCarry.app` 共 24 个文件，sqlite / jsonl / log 0 个。
- **装机**：`tools/install_dmg.sh VeriCarry-v2.2.8-61-803eccae.dmg` 把 build 61 换入
  `/Applications/VeriCarry.app`（卷内 `v2.2.8 (61) 803eccae`，与文件名 hash 核对一致），
  旧包 build 60 留在 `/Applications/VeriCarry.app.bak-20261226-005613`；新进程 PID 68937
  （00:56:13 起）；落位后二进制 SHA-256 为 `803eccae…1aa24`，与卷内一致；
  `[READY]` 在 `00:56:14.392`；启动预算行
  `[DIGEST_BUDGET] head=900 tail=240 total=1200 line=160 builtin=900/240/1200/160 clamped=0`
  （`00:56:14.338`）。
- **安装版真实请求**（对 `127.0.0.1:8000`，00:56 之后）：
  - `GET /v1/models` → 200，26 个模型。
  - `GET /v1/vericarry/env` → 200（`managed_root` 指向本机 `~/.vericarry`；`database.schema_version` 69）。
  - `GET /v1/vericarry/is/status` → 200，`schema_match=true`、`declared_schema_version=69`、
    `corrupt_objects=0`、`dangling_references=0`、`object_count=84205`、`index_entries=107795`、
    `turn_digests=11220`、`settlement_summaries=2925`、`unaddressed_chat_messages=0`、
    `preflight.ok=true`（装机后实例自身仍在写入，这些计数随时间增长）。
  - `POST /v1/vericarry/search`（`head cap delimiter`，limit 2）→ 200，`status=settled`，2 条。
- **头大小上限的实机对照**（同一条探针：`GET /health HTTP/1.1` + `Host` + 填充头，头文本正好
  N 字节，后接 `CRLFCRLF`，整包一次 `sendall` 到 `127.0.0.1:8000`）：
  - **build 60**（换包前在跑的 PID 56316）：N = 1000 → 200；N = 65530 → 200；N = 65534 → **413**
    （trace `[REJECT] status=413 r=059f4f6b route=- peer=plain reason=Request body too large`，00:54:58.823）。
  - **build 61**（PID 68937）：N = 65528 / 65532 / 65534 / 65536 → **200**；
    N = 65537 / 65538 / 65600 → **413**（trace 3 条 `[REJECT] status=413`，00:56:56.663–.666）。
  - 边界与实现一致：head 文本 ≤ 65536 受理，65537 起拒绝；被拒的是头本身超限，不是 body。
- **构建与测试**（本轮基点 `52239f34` 上已跑过，见 `work/review11_reply.md`）：
  - `xcodebuild build-for-testing`（Debug，`ENABLE_CODE_COVERAGE=NO CODE_SIGNING_ALLOWED=NO`）
    → `TEST BUILD SUCCEEDED`；`tools/make_release_dmg.sh` 自建 Release（`build/release`，
    `ENABLE_CODE_COVERAGE=NO CLANG_COVERAGE_MAPPING=NO`）并打包成功。
  - 隔离实跑（`tools/run_isolated_tests.sh --cache-write-not-required`）：
    `HTTPRequestBoundaryTests` + `HTTPChatParamsTests` **86/86**，noninterference 0 写；
    回退 3 个源文件（保留新测试）后 38 条里 **3 条失败**，证明用例不是空过。
  - portable 目标：`swift build --package-path . --target VeriCarryHTTPServer` → Build complete；
    `swift test --package-path . --filter VeriCarryHTTPServerTests` → 41 条（1 skipped）0 失败。
  - CI：push run [`51778735718`](https://github.com/slamfinger/VeriCarry/actions/runs/51778735718)
    （head `52239f34`）attempt 3 `completed/success`：13 个 job 全 success；
    `GATE|core_log|executed=547 passed=547 failed=0 skipped=0`、`GATE|core_verdict|PASS`、
    `GATE|localb_secure|28/28`、`GATE|overall_verdict|PASS`；日志里
    `HTTPRequestBoundaryTests` 38 条、`HTTPChatParamsTests` 48 条通过。
    attempt 1 / 2 的 `macOS P0/P1 HTTP and MCP tests` 均因 `xcode-27` hosted runner 未获配
    排队 15 分钟后被 `cancelled`（其余 job 均 success），`gh run rerun --failed` 至 attempt 3 转绿。

## 未证 / 边界

- ad-hoc 签名、未公证；全新机器零配置首启与第三方环境未复验。
- 64 KiB 级请求头只在实机探针里验过（一条路由 `/health` + 填充头），没有在真实客户端
  （带长 prompt 头的 Agent）流量里取值；探针与测试走的是同一个 `readRequest`。
- 便携包（Windows / Linux）由 release 事件的 CI 车道构建并附到 Release，其身份见 Release
  页的 `VeriCarry-v2.2.8-61-SHA256SUMS.txt`；本记录不替它作证。
