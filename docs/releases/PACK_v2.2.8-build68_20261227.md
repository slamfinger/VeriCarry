# VeriCarry v2.2.8 (build 68) 打包记录

**性质**：本轮打包与本机实机验证的读数，不是推断。每条写明已证/未证。

**状态**：`main` 上的本机候选构建记录。**打包时点** `main` 在 `782253f2`
（第十七/十八轮修复 + CI 车道补挂 + bump 68），其前 `b4808f50` 的 push run
[`52020848810`](https://github.com/slamfinger/VeriCarry/actions/runs/52020848810)
completed **success**。打包时点未打 tag；本次发布在同一窗口完成：tag `v2.2.8-68` 打在
含本记录的发布提交上，资产与签名见 `RELEASE.md`。当前发布状态一律以 git 历史、远端
与 `RELEASE.md` 为准。

## 产物

| 项 | 值 |
| --- | --- |
| DMG | `VeriCarry-v2.2.8-68-a5fca400.dmg` |
| 大小 | 23,691,285 bytes |
| DMG SHA-256 | `99798d7b9c4ec01833b63e203a9251e97e17e0158008d8dcd24fa9ab89d4d4b1` |
| 版本 | CFBundleShortVersionString 2.2.8 / CFBundleVersion 68 |
| DMG 内可执行文件 SHA-256 | `a5fca400a1b19473f812b15e72bd13a92a0fabc789681b19dae67d0453b64b05`（擦除路径并 adhoc 重签后计算，与文件名一致） |
| 签名 | adhoc（flags=0x2，TeamIdentifier 未设置），未公证 |
| 包内文件 | 24 个，不含 sqlite / jsonl / log |

## 源码身份

- 分支 `main`，基点 `6110224a`（build 67 的发布收口）。相对 build 67 的改动：

  | commit | 内容 |
  | --- | --- |
  | `354a5fc4` | 仅测试构建卫生：`Package.swift` 把 format-swap 夹具排除出 contract 测试 target（对 App 二进制与 portable server 零影响） |
  | `db98820a` | 第十七轮（多模态）：非文本内容部件（图片等）穿过 IR 规范化/适配、前缀挂接、digest 替换与云端出站写回；共 4 类 6 处 |
  | `5ebfb018` | 第十八轮：非流式 `/v1/chat/completions` 带上 `usage`（有计数才出键）；`NonStreamingKeepalive` 用单一 `Locked<Int>` 状态把「占 200 头」与「先结算」做成互斥，头与终态体同走串行 `sendQueue` |
  | `b4808f50` | CI：把 `GenerationCompletionHTTPTests/testChatNonStreamingCarriesUsage` 挂进 macOS answer-reuse 隔离车道（`--expected-cases` 6→7），补一行 SCOPE |
  | `782253f2` | `chore(release): bump build to 68`（`CURRENT_PROJECT_VERSION` 67 → 68，`MARKETING_VERSION` 仍 2.2.8） |

- **这一版修的是什么**
  - 内容部件只保留文本：入站被拒收/在 IR 归一化和 digest 渲染里丢掉非文本部件
    （图片等），提示前缀挂接与摘要替换路径都会把它抹成纯文本；云端出站写回同样只写
    `content_text`。现在非文本部件在 IR、前缀挂接、digest 替换、云端写回四处都保留。
  - 非流式 `chat.completion` 从不返回 `usage`（只有流式 `include_usage` 块有）；现在
    `result.usage` 非空时按 OpenAI 形状输出 `prompt_tokens` / `completion_tokens` /
    `total_tokens`（含缓存计数时带 `prompt_tokens_details.cached_tokens`），引擎没给计数
    就不加键，响应形状不变。
  - 非流式 keepalive 的 240 s 边界竞态：定时器「查 `settled` → 置 `headCommitted` →
    发头」与处理器「置 `settled` → 读 `headCommitted`」各查各的锁，可出现 body 先于
    200 头入队或同一响应两个头；且头走连接直发、终态体走串行队列，两条路不同队。

## 已验证（本机）

- **源码与清单**：打包前 `git status` 干净；`python3 tools/release_manifest.py check`
  → `PASS: release manifest complete -- 792 input(s), 7 exclusion record(s),
  799 candidate(s) accounted, no directory glob, every record hash-checked against the tree`。
- **打包核对**：`tools/make_release_dmg.sh`（无参自建 Release，`ENABLE_CODE_COVERAGE=NO`）
  退出 0；`redact_binary_paths.py` 对 `/Users/` 与 `mr.simi` 各 3,208 处等长擦除
  （`size 75,008,224 -> 75,008,224`），`leftover forbidden literals: none`，随后 adhoc
  重签；`hdiutil verify` → `checksum of "…VeriCarry-v2.2.8-68-a5fca400.dmg" is VALID`；
  `codesign -dv` 读回 `flags=0x2(adhoc)`、`Signature=adhoc`、`TeamIdentifier=not set`；
  卷内 `Info.plist` 为 `2.2.8` / `68`；卷内可执行 SHA-256
  `a5fca400a1b19473f812b15e72bd13a92a0fabc789681b19dae67d0453b64b05` 与文件名 8 位一致；
  包内 `VeriCarry.app` 共 24 个文件，sqlite / jsonl / log 0 个；DMG 大小 23,691,285 bytes，
  SHA-256 `99798d7b9c4ec01833b63e203a9251e97e17e0158008d8dcd24fa9ab89d4d4b1`。
- **装机**：`tools/install_dmg.sh VeriCarry-v2.2.8-68-a5fca400.dmg --dry-run` 先读回卷内
  `v2.2.8 (68) a5fca400`；正式装机输出 `已装 v2.2.8 (68) a5fca400 并已启动；旧包留在
  /Applications/VeriCarry.app.bak-20261227-114543`。落位后：`CFBundleVersion` 68、
  二进制 SHA-256 前 16 位 `a5fca400a1b19473`、进程 PID 8213、trace
  `ℹ️ [READY] http://127.0.0.1:8000/v1 host=informationSpace`（`11:45:45.262`）；
  `GET /v1/vericarry/is/status` → 200，`GET /v1/models` → 200（26 个模型名）。
- **CI**：push run `52020848810`（head `b4808f50`，attempt 5 收口）= **completed success**，
  12 success + 1 skipped（「Attach portable packages to the release」只在发布 Release 时运行）。
  - attempt 1 里四个 `xcode-27` 任务并发排队，**全部在排队满 15 分钟整被 GitHub cancelled**
    （22:52:03 建单 / 23:07:03 取消；不是测试失败，run `52011263398` 的 22:14:46→22:29:47 同因）。
    改为按当前 attempt 逐个 `POST /actions/jobs/<id>/rerun`（attempt 2..5）后四件全部 success：
    `macOS answer-reuse regressions (isolated)`、`macOS P0/P1 HTTP and MCP tests`、
    `macOS targeted tests (supported toolchain)`、`VeriCarryRuntime contract tests (isolated source target)`。
  - 隔离车道日志实证（本轮新挂的回归）：`Executed 7 tests, with 0 failures (0 unexpected) in
    7.750 seconds`，并有
    `Test Case '-[VeriCarryTests.GenerationCompletionHTTPTests testChatNonStreamingCarriesUsage]' passed (1.033 seconds)`。
  - 前一个 run `52011263398`（head `5ebfb018`）attempt 1 的两件 macOS 任务同因被取消，
    attempt 3 的 `macOS targeted tests` 已重跑 success；该 run 被 `b4808f50` 的新 run 取代。
- **本地隔离跑（未成，非代码问题）**：`tools/run_isolated_tests.sh` 在
  `/Applications/VeriCarry.app`（装机前 PID 75703，装机后 8213）活着时直接拒绝启动
  （「a VeriCarry instance is running; quit it first」）；打包前试的 iso18/18g/18h 记录是
  `concurrent_vericarry_instance=true` + `exit_code 143` + `** BUILD INTERRUPTED **`
  （窗口被杀），没有一条是测试失败。该回归的实际执行证据来自上面 CI 隔离车道。

## 未证 / 边界

- **便携资产不在本记录的证据里**：win zip / linux tar.gz / setup.exe / deb / rpm 与 SHA256SUMS 由 Release 发布触发的 CI 车道产出，本记录的读数只覆盖 DMG。
- **两处修复没有装机件上的真实流量读数**：非流式 `usage` 与 keepalive 240 s 边界都只在
  单测/隔离车道（stub 引擎）与代码读数下有证据；未用真模型对装机件发一次非流式 chat 完成。
- **多模态修复（第十七轮）的证据是隔离车道 157/0 + 50/0 与单测**，未在装机件上带真实
  图片输入走一次 `/v1/chat/completions`。
- 装机件上的 `is/status`、`/v1/models` 只证明新二进制起得来、IS 可用；未跑真库写入路径。
- 未做全新机器零配置首启与第三方环境；ad-hoc 签名、未公证。
