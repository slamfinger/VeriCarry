# VeriCarry v2.2.8 (build 55) 打包记录

**性质**：本轮打包与本机实机验证的读数，不是推断。每条写明已证/未证。

**状态**：`main` 上的本机候选构建记录。**打包时点**未推送（`main` 领先 `origin/main`
3 个提交）、未打 tag、无 GitHub Release、无跨平台便携资产、无 CI 记录；推送与发布在此之后，
当前状态一律以 git 历史与远端为准。

## 产物

| 项 | 值 |
| --- | --- |
| DMG | `VeriCarry-v2.2.8-55-89518cb2.dmg` |
| 大小 | 23,696,159 bytes |
| DMG SHA-256 | `b9c8f327801847f61d0d24495355ef363b1831adc7a59c1ff8edbbba3415f25a` |
| 版本 | CFBundleShortVersionString 2.2.8 / CFBundleVersion 55 |
| DMG 内可执行文件 SHA-256 | `89518cb2eec34914bf6cd232703d89059b43fce5cd41b37f7ea6699b05bdb9b3`（擦除路径并 adhoc 重签后计算，与文件名一致） |
| 签名 | adhoc（flags=0x2，TeamIdentifier 未设置），未公证 |
| 包内文件 | 24 个，不含 sqlite / jsonl / log |

## 源码身份

- 分支 `main`，基点 `d8d8290c`（build 54 发布提交 + 两个测试提交）。
- 打包提交 `2f59a32a`（`chore(release): bump build to 55`），其前：
  - `e0e1f893`（`fix(digest): compare the fold gate against the source, not its trimmed core`）——
    第四轮 gpt-6-luna 复审采纳项 1：`MechanicalDigest.best()` 与 `commandDigest` 的折叠门槛
    从 `trimmed.count` 改为 `text.count`；首尾空白占原文绝大部分时，本可折的输入不再原样返回。
    测试 +1：`testBlankPaddedSourceStillFolds`（10k 空格填充的 search 与 command 两处）。
  - `aa84c9bd`（`test(digest): wait for the in-flight warm writer instead of polling memory`）——
    第四轮复审采纳项 2：`TurnDigestScheduler` 增加 warm 写入在飞计数
    （`warmDigestBegan/Ended` + `waitForWarmDigestIdleForTesting`），`produceWarmDigest` 包首尾，
    测试夹具 `seedDigest` 改在种子前/后等 warm 空闲并复记，删掉 60 ms 稳定轮询。
    只改测试健壮性，不改产品行为。
- 版本 bump：`CURRENT_PROJECT_VERSION` 54 → 55（`MARKETING_VERSION` 仍 2.2.8）。
- 构建：`tools/make_release_dmg.sh`（自建 Release，`ENABLE_CODE_COVERAGE=NO CLANG_COVERAGE_MAPPING=NO`，
  derivedData `build/release`）。

## 这一版是什么（相对 build 54）

- **折叠门槛只比原文**：`best()` / `commandDigest` 判断「候选是否比原文短」时与调用方原文
  `text.count` 比较，不再与 `trimmed.count` 比较；一条 20 KB 级空白填充的搜索命中或命令
  arguments 现在能折（build 54 会原样返回）。
- **规则版本仍是 v4**（`MechanicalDigest.version = 4`）：trace 的 `rule=` 仍读作 `v4`。
- **对现场的预期影响**：只影响「首尾空白占原文绝大部分」的工具腿；普通工具腿判定与 build 54 一致。

## 已验证（本机）

- **打包核对**：`hdiutil verify` → VALID；挂载后 `codesign` 读回 `flags=0x2(adhoc)`、
  `TeamIdentifier=not set`；包内 `CFBundleShortVersionString=2.2.8`、`CFBundleVersion=55`；
  `redact_binary_paths.py` 对本机家目录前缀与用户名各 3,210 处等长擦除
  （`size 75,031,856 -> 75,031,856`），`leftover forbidden literals: none`，随后 adhoc 重签；
  包内 `VeriCarry.app` 共 24 个文件，无 sqlite / jsonl / log。
- **装机**：`tools/install_dmg.sh VeriCarry-v2.2.8-55-89518cb2.dmg` 把 build 55 换入
  `/Applications/VeriCarry.app`（卷内二进制 `89518cb2` 与文件名一致），旧包 build 54 留在
  `/Applications/VeriCarry.app.bak-20261223-004610`；新进程 PID 18664；落位后二进制 SHA-256 为
  `89518cb2eec34914bf6cd232703d89059b43fce5cd41b37f7ea6699b05bdb9b3`，与卷内一致；
  `[READY]` 在 `00:46:11.750`（`~/.vericarry/logs/native_mlx_trace.log`）。
- **安装版真实请求**（对 `127.0.0.1:8000`）：
  - `GET /v1/models` → 200，26 个模型。
  - `GET /v1/vericarry/env` → 200。
  - `GET /v1/vericarry/is/status` → 200，`schema_match=true`、`declared_schema_version=69`、
    `corrupt_objects=0`、`dangling_references=0`、`object_count=83621`、`index_entries=106936`、
    `turn_digests=11135`、`settlement_summaries=2857`、`unaddressed_chat_messages=0`、
    `preflight.ok=true`。
  - `POST /v1/vericarry/search`（`digest 折叠`，limit 2）→ 200，`status=settled`，2 条。
  - 未知模型探针 `POST /v1/responses`（`model=__vericarry_probe_nonexistent__`）→ 404（预期）。
- **折叠门槛的实机对照**（session `verify55-gate`，`POST /v1/responses`，
  `model=deepseek-v4.1-flash-1214`，`max_output_tokens=16`）：
  - 一条 `function_call`（`name=exec`）的 `arguments` = 10,000 空格 + `{"command": "rsync -a dest"}`
    + 10,000 空格（20,028 B）；一条 `function_call_output`（`call_id` 指向 `name=grep` 的调用）
    = 10,000 空格 + `/repo/Foo.swift:12: let needle = 1` + 10,000 空格（20,034 B）。
  - 读数：`[ELEMENT_PREFIX] session=verify55-gat elements=2 replaced=2 legs=2 legs_replaced=1
    bytes_in=40062 bytes_out=207 total_in=28267 total_out=8343 unit=bytes rule=v4`
    ——`bytes_in=40062=20028+20034`，`bytes_out=207=96+111`（命令摘要 96 B、搜索摘要 111 B，
    用同码独立复算一致）。
  - 对照 build 54 口径：两条候选（96 B / 111 B）都比 `trimmed`（28 / 34 字）长，54 会把两条都
    原样返回（`replaced=0`）；55 两条都折。
  - `[SHAPE] folded=2 legs=2`。
- **构建与测试**：`VeriCarryRuntimeContractTests` 775/775（含 `MechanicalDigestTests` 42/42，+1）；
  `xcodebuild build-for-testing` 通过；隔离跑 `DigestPrefixSubstitutionTests` 13、
  `DigestCompactionSubstitutionTests` 28、`DigestSubstitutionLiveSettlementTests` 8，共 49/49 通过；
  `tools/make_release_dmg.sh` 的 Release 构建通过。

## 未证 / 边界

- **打包时点未推送、未发布**：本记录写于推送之前（`main` 领先 `origin/main` 3 个提交，无 tag、
  无 GitHub Release、无跨平台便携资产、无 CI 结果）；推送与发布在此之后，本记录不追写其后状态。
- **app-hosted 套件未全量重跑**：只跑了三个 digest 替换套件（49/49）与 contract 包（775/775）。
- **探针构造 400**：首版探针在 `/v1/responses` 的 `input` 里直接给 `role=tool`，服务端按
  `Invalid role value: 'tool'` 拒绝（400）；改用 `function_call` / `function_call_output` 后 200。
  这是探针构造问题，不是本包行为。
- **探针 incomplete**：`max_output_tokens=16` 时 `status=incomplete`（`max_output_tokens`），
  属探针参数，与折叠门槛无关。
- **warm 写入在飞计数**：不改变产品行为（只给测试夹具一个可等待屏障），无实机可观察面。
- 未做全新机器零配置首启与第三方环境；ad-hoc 签名、未公证。
- 「未识别即原文」仍是失败策略，不是通用语义充分性判定（Open Problems 第 15 条仍开）。
