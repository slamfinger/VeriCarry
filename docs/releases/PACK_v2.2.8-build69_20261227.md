# VeriCarry v2.2.8 (build 69) 打包记录

**性质**：本轮打包与本机实机验证的读数，不是推断。每条写明已证/未证。

**状态**：`main` 上的本机候选构建记录。**打包时点** `main` 在 `c2458f28`
（第十九轮修复 + bump 69），其前 `3e05cc6c` 的 push run
[`52058251548`](https://github.com/slamfinger/VeriCarry/actions/runs/52058251548)
completed **success**（12 success + 1 skipped）。打包时点未打 tag；本次发布在同一窗口
完成：tag `v2.2.8-69` 打在含本记录的发布提交上，资产与签名见 `RELEASE.md`。当前发布
状态一律以 git 历史、远端与 `RELEASE.md` 为准。

## 产物

| 项 | 值 |
| --- | --- |
| DMG | `VeriCarry-v2.2.8-69-9f57f02d.dmg` |
| 大小 | 23,691,299 bytes |
| DMG SHA-256 | `96b6a8bba4889e11697dac8b6c93392547b7dd8276685efd6bcf43f6378e1283` |
| 版本 | CFBundleShortVersionString 2.2.8 / CFBundleVersion 69 |
| DMG 内可执行文件 SHA-256 | `9f57f02df0221ea8db1fabfa1619604e0754956591cbc514200725600e7d8ca7`（擦除路径并 adhoc 重签后计算，与文件名一致） |
| 签名 | adhoc（flags=0x2，TeamIdentifier 未设置），未公证 |
| 包内文件 | 24 个，不含 sqlite / jsonl / log |

## 源码身份

- 分支 `main`，基点 `d585b01b`（build 68 的发布收口）。相对 build 68 的改动：

  | commit | 内容 |
  | --- | --- |
  | `3e05cc6c` | 第十九轮（云端审核 6 条逐条核对）：`DigestPrefixCompaction` 锚点承诺注释改成实情；`ResponsesContinuationRealModelE2ETests` 用回 `input` 参数并加因果断言；`docs/ACCEPTANCE_EVIDENCE.md` 与 `docs/code-map/README.md` 快照刷新 |
  | `c2458f28` | `chore(release): bump build to 69`（`CURRENT_PROJECT_VERSION` 68 → 69，`MARKETING_VERSION` 仍 2.2.8） |

- **这一版修的是什么**
  - 锚点承诺与实现不符的注释：`DigestPrefixCompaction` 原注释写「精确事实进锚点、永不被截」，
    实际 `anchorLine` 在锚点预算（分组 brief 只给一半）用尽后整 token 停止，尾部事实被省略。
    现注释写明：锚点里出现的 token 都是逐字原文、装不下的整 token 省略、逐轮遗漏由
    `TurnMemoryAccount`（anchorKept/anchorTotal）计量且可从 IS 找回。**无行为变化、无渲染
    字节变化**（加「省略 N 个事实」会改 prompt 字节）。
  - 真模型续接 E2E 测试证明不了恢复值影响生成：`responsesBody(input:anchor:)` 把 `input`
    丢掉（`_ = input`）、固定发 "Reply with exactly the single word: OK"。现在真的发
    `input`、提示要求模型报告被追加的续接行、`temperature: 0`，并断言回复文本包含
    `GATE-CONTINUATION-PROBE-7143`。
  - 验收文档过期：`docs/ACCEPTANCE_EVIDENCE.md` 头行基线 → `main @ d585b01b` /
    `v2.2.8-68`；`docs/code-map/README.md` 快照 → `d585b01b` 并写清计数筛选式
    （336 文件 / 111,947 行），逐模块表标注仍是 2026-12-21 的读数。
  - 云端另外三条未改码：Digest 语义充分性（研究/验收建议）；v69 一次性建库边界（库层
    已有测试与拒绝提示，产品层边界写进验收索引）；`MechanicalDigest.budgets` 是
    `nonisolated(unsafe)` 全局可变（风险真实，但改注入代价大于收益，留作后续）。

## 已验证（本机）

- **源码与清单**：打包前 `git status` 干净；`bash tools/open_source_audit.sh` → 0；
  `python3 tools/release_manifest.py check` → `PASS: release manifest complete -- 793 input(s),
  7 exclusion record(s), 800 candidate(s) accounted`。
- **编译**：`xcodebuild build-for-testing`（Debug，`build/test`，覆盖率关）→
  `** TEST BUILD SUCCEEDED **`（含改后的测试文件）。
- **打包核对**：`tools/make_release_dmg.sh` 退出 0；`redact_binary_paths.py` 对家目录前缀与
  用户名各 3,208 处等长擦除（`size 75,008,224 -> 75,008,224 (must be equal)`），
  `leftover forbidden literals: none`，随后 adhoc 重签；`hdiutil verify` →
  `checksum of "…VeriCarry-v2.2.8-69-9f57f02d.dmg" is VALID`；`codesign -dv` 读回
  `flags=0x2(adhoc)`、`Signature=adhoc`、`TeamIdentifier=not set`；卷内 `Info.plist` 为
  `2.2.8` / `69`；卷内可执行 SHA-256 `9f57f02d…d8ca7` 与文件名 8 位一致；包内
  `VeriCarry.app` 共 24 个文件，sqlite / jsonl / log 0 个；DMG 大小 23,691,299 bytes，
  SHA-256 `96b6a8bb…e1283`。
- **装机**：`tools/install_dmg.sh VeriCarry-v2.2.8-69-9f57f02d.dmg` 先读回卷内
  `v2.2.8 (69) 9f57f02d`，输出 `已装 v2.2.8 (69) 9f57f02d 并已启动；旧包留在
  /Applications/VeriCarry.app.bak-20261227-135451`。落位后：`CFBundleVersion` 69、
  二进制 SHA-256 前 16 位 `9f57f02df0221ea8`、进程 PID 16100、trace
  `ℹ️ [READY] http://127.0.0.1:8000/v1 host=informationSpace`（`13:54:53.032`）；
  `GET /v1/vericarry/is/status` → 200，`GET /v1/models` → 200。
- **CI**：push run `52058251548`（head `3e05cc6c`，attempt 4 收口）completed **success**：
  12 success + 1 skipped。attempt 1 里 `xcode-27` 的 targeted / LOCALB / Runtime contract
  三件并发排队满 15 分钟被 cancelled（不是失败），按当前 attempt 逐个 `rerun` 后全绿；
  `macOS P0/P1 HTTP and MCP tests` 与 `macOS answer-reuse regressions (isolated)`
  （`Executed 7 tests, with 0 failures`）在 attempt 1 即 success。

## 未证 / 边界

- **便携资产不在本记录的证据里**：win zip / linux tar.gz / setup.exe / deb / rpm 与
  SHA256SUMS 由 Release 发布触发的 CI 车道产出，本记录的读数只覆盖 DMG。
- **真模型续接 E2E 未跑**：模型在本地缓存有（Qwen3-Coder-30B 4bit），但隔离跑被运行中的
  VeriCarry.app 拒绝，且 CI 不跑模型门控类；本轮改后的因果断言只有编译与代码读数。
- 锚点注释改动是纯注释，无行为验证可做；`TurnMemoryAccount` 的 anchorKept/anchorTotal
  读数沿用既有测试 `testTurnMemoryCountsWhatTheDigestKept`。
- 未做全新机器零配置首启；ad-hoc 签名、未公证。
