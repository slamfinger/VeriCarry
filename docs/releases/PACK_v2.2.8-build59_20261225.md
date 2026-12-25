# VeriCarry v2.2.8 (build 59) 打包记录

**性质**：本轮打包与本机实机验证的读数，不是推断。每条写明已证/未证。

**状态**：`main` 上的本机候选构建记录。**打包时点** `main` 已把第九轮修复与 bump
推到远端（push run [`51741912583`](https://github.com/slamfinger/VeriCarry/actions/runs/51741912583)，
head `f148d90b`，排队中、尚无结果），本记录提交尚未推送。**未打 tag、未发 Release**；
`RELEASE.md` 仍记录已发布的 build 56。当前状态一律以 git 历史与远端为准。

## 产物

| 项 | 值 |
| --- | --- |
| DMG | `VeriCarry-v2.2.8-59-9401bd7b.dmg` |
| 大小 | 23,719,481 bytes |
| DMG SHA-256 | `036f5efdc296d2c20775b426e76e3cc5ebbceccf64754a3ecb2ce395733a92ac` |
| 版本 | CFBundleShortVersionString 2.2.8 / CFBundleVersion 59 |
| DMG 内可执行文件 SHA-256 | `9401bd7bc1da683e0a6f8522df90edea7e058d728b290114662e3a02708962db`（擦除路径并 adhoc 重签后计算，与文件名一致） |
| 签名 | adhoc（flags=0x2，TeamIdentifier 未设置），未公证 |
| 包内文件 | 24 个，不含 sqlite / jsonl / log |

## 源码身份

- 分支 `main`，基点 `4fefe9ca`（`docs(ci): record run 51702097589 going green on attempt 1`，
  即 build 58 收尾）。
- 打包提交 `f148d90b`（`chore(release): bump build to 59`）：`CURRENT_PROJECT_VERSION` 58 → 59
  （`MARKETING_VERSION` 仍 2.2.8）。
- 相对 build 58（`e6ef3f7c`）的源码改动是第九轮复审的三个提交：
  - `3b58a206`（`fix(budget)`）：观测键 / 拒绝缓存键由 `a|b|c|digest` 拼接串改为 `Hashable`
    结构体（`a|b`+`c` 与 `a`+`b|c` 不再共用一格）；`recordObservedAttempt` 拒收非有限/超过
    6 h 的耗时（`.infinity` 原本会在下次 `decide` 里 `Int(inf)` trap）；所有
    `Double → Int` 毫秒投影饱和（`tokens: Int.max` 不再 trap）；超预算判定改用未取整毫秒
    （45 000.45 ms 以前截断成 45 000 被放行）；等时间戳样本显式 tie-break（慢的先）；
    校准文件加载加锁（并发首个 `decide` 不再看到「已加载但空表」）。测试 +8。
  - `86528388`（`fix(tuning)`）：env 覆盖的负值不再原样进下游——预算/计数负值回默认，
    触发阈值负值夹到 0（保持关闭），`VERICARRY_DIGEST_COMPACTION_KEEP` 负值视为未设置、
    0 仍是显式关，`VERICARRY_LIVE_SESSION_MAX_BYTES` 非正覆盖在解析处丢弃；
    `prefillStepTier` 对空/单项/反序/非正 bounds 回退冻结默认 64k/96k，非正分块回退 2048。
    测试 +5。
  - `ec26fb19`（`ci`）：`RequestBudgetTests.swift`（41 条：controller 32 + gate 9）此前从未被
    任何 CI 调用选中，已加进 P0/P1 gate 的 `core_files` 与 build/run 两处 `-only-testing`
    （discovery 本地实跑：core 418 → 459，`unselected` 为空）。
- **本轮复审**：第九轮由 gpt-6-luna（`model_reasoning_effort=high`，`codex exec`）执行，审的是
  `RequestBudget.swift`、`RuntimeTuning.swift`、`RequestBudgetTests.swift`；9 条候选全部采纳，
  逐条核对见 `work/review9_reply.md`。

## 这一版是什么（相对 build 58）

- **预算门不再串身份**：身份字段带 `|` 时（`model "m|t"` + `tokenizer "x"` 与 `model "m"` +
  `tokenizer "t|x"`）以前会共用同一观测/拒绝缓存槽，现在按结构体键区分。
- **预算门不再能被异常输入打死**：非有限/荒谬的观测耗时不再落库；极大 token 数给出饱和的
  拒绝估算（`Int.max`）而不是 `Int(...)` trap；估算与预算的比较用未取整毫秒。
- **同证据同结果**：等时间戳样本按「慢的先」入窗，p10 不依赖不稳定排序；并发首次判定等
  校准加载完成。
- **动态调参不再把负值当设置**：负预算/负计数回默认，负触发阈值保持关闭，KEEP 负值不生效。
- **prefill 分档**：`tuning.prefillStepTierBounds` / `prefillStepChunks` 畸形时回退默认
  （64k/96k、2048），不再产生分块表没有的档位或 0 字节分块。
- 默认配置（无 env 覆盖、无畸形 bounds）下判定数学与 build 58 一致。

## 已验证（本机）

- **打包核对**：`hdiutil verify` → VALID；`codesign -dv` 读回 `flags=0x2(adhoc)`、
  `Signature=adhoc`、`TeamIdentifier=not set`；装后 `Info.plist` 为 `2.2.8` / `59`；
  `redact_binary_paths.py` 对家目录前缀与用户名各 3,210 处等长擦除
  （`size 75,064,976 -> 75,064,976`），`leftover forbidden literals: none`，随后 adhoc 重签；
  包内 `VeriCarry.app` 共 24 个文件，sqlite / jsonl / log 0 个。
- **装机**：`tools/install_dmg.sh VeriCarry-v2.2.8-59-9401bd7b.dmg` 把 build 59 换入
  `/Applications/VeriCarry.app`（卷内 `v2.2.8 (59) 9401bd7b`，与文件名 hash 核对一致），
  旧包 build 58 留在 `/Applications/VeriCarry.app.bak-20261225-144628`；新进程 PID 44876
  （14:46:28 起）；落位后二进制 SHA-256 为 `9401bd7b…962db`，与卷内一致；
  `[READY]` 在 `14:46:29.243`；启动预算行
  `[DIGEST_BUDGET] head=900 tail=240 total=1200 line=160 builtin=900/240/1200/160 clamped=0`
  （`14:46:29.195`）。
- **安装版真实请求**（对 `127.0.0.1:8000`，14:47 前后）：
  - `GET /v1/models` → 200，26 个模型。
  - `GET /v1/vericarry/env` → 200（`managed_root=/Users/mr.simi/.vericarry`、schema 69）。
  - `GET /v1/vericarry/is/status` → 200，`schema_match=true`、`declared_schema_version=69`、
    `corrupt_objects=0`、`dangling_references=0`、`object_count=84092`、`index_entries=107624`、
    `turn_digests=11200`、`settlement_summaries=2908`、`unaddressed_chat_messages=0`、
    `preflight.ok=true`（装机后实例自身仍在写入，这些计数随时间增长）。
  - `POST /v1/vericarry/search`（`digest 折叠`，limit 2）→ 200，`status=settled`，2 条（kind=note）。
- **构建与测试**：
  - `xcodebuild build-for-testing`（Debug，`build/test`，`ENABLE_CODE_COVERAGE=NO
    CLANG_COVERAGE_MAPPING=NO`）→ `TEST BUILD SUCCEEDED`；`xcodebuild build`（Release，`build/release`，
    同两个开关）→ `BUILD SUCCEEDED`；`tools/make_release_dmg.sh` 自建 Release 并打包成功。
  - 隔离实跑（`tools/run_isolated_tests.sh --cache-write-not-required`，仅在测试期间用 `pkill`
    停掉在跑的安装版实例，跑完已被自动拉回）：
    - `review9b`：RequestBudgetControllerTests 32/32（原 24 + 新 8）、
      RequestBudgetGateHTTPTests 9/9、KVCacheSettingsTests 19/19（原 14 + 新 5）、
      DigestCompactionSubstitutionTests 13/13，合计 **73/73**，`TEST EXECUTE SUCCEEDED`，
      审计 `passed: true`、noninterference 0 写。
    - `review9c` 回归面：DigestPrefixCompactionPureTests 12、DigestPrefixSubstitutionTests 28、
      RequestAdmissionHTTPTests 4、SessionAdoptionTests 36、LifecycleRaceTests 2（1 skipped）、
      LiveSessionCeilingEviction / MemoryReliefRealModel 各 1 skipped，合计 **84（3 skipped）/ 0 failures**，
      `passed: true`。

## 未证 / 边界

- **打包时点 CI 未回**：push run `51741912583`（head `f148d90b`）打包时仍在排队；
  `ec26fb19` 把 RequestBudgetTests 加进 P0/P1 gate 之后，`EXPECTED_CORE_CASES` 由 418 变 459，
  该 run 是第一次在 CI 里实跑这两组预算门测试，结果以 run 页面为准。
- **未打 tag、未发 Release**：无跨平台便携资产；`RELEASE.md` 仍停在 build 56。
- **本轮改动的实机对照未做**：改动都在预算门判定数学与 env 解析的边界上，没有为本轮造一条
  真实超预算/并发首判的会话来读 trace；证据是本机单测（含并发、trap、边界毫秒用例）与 CI 车道。
- 未做全新机器零配置首启与第三方环境；ad-hoc 签名、未公证。
