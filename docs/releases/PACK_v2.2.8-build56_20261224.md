# VeriCarry v2.2.8 (build 56) 打包记录

**性质**：本轮打包与本机实机验证的读数，不是推断。每条写明已证/未证。

**状态**：`main` 上的本机候选构建记录。**打包时点** `main` 已推送到 `160f7d07`
（第五轮复审两个修复），本记录与 bump 提交 `612e5a89` 尚未推送；无 tag、无 GitHub Release、
无跨平台便携资产。推送与发布在此之后，当前状态一律以 git 历史与远端为准。

## 产物

| 项 | 值 |
| --- | --- |
| DMG | `VeriCarry-v2.2.8-56-3009298a.dmg` |
| 大小 | 23,695,752 bytes |
| DMG SHA-256 | `8df16b520df195cd0468b1fe3da9e2f4face385408430cbeeee386ea62206681` |
| 版本 | CFBundleShortVersionString 2.2.8 / CFBundleVersion 56 |
| DMG 内可执行文件 SHA-256 | `3009298ac0a893301412b59696058aad8e75ec18553c7260ca93ba610408c9ab`（擦除路径并 adhoc 重签后计算，与文件名一致） |
| 签名 | adhoc（flags=0x2，TeamIdentifier 未设置），未公证 |
| 包内文件 | 24 个，不含 sqlite / jsonl / log |

## 源码身份

- 分支 `main`，基点 `160f7d07`（第五轮复审两个修复；其 push run [`51477295883`](https://github.com/slamfinger/VeriCarry/actions/runs/51477295883)
  attempt 3 `completed/success`）。其前：`3c604af4`（docs(ci) 记录前一轮转绿）。
- 打包提交 `612e5a89`（`chore(release): bump build to 56`），其前：
  - `cd9e1b9a`（`fix(digest): keep a short command whole instead of overlapping head and tail`）——
    第五轮 gpt-6-luna 复审采纳项 2：`commandDigest` 的 `trimmed.count <= headChars + tailChars`
    时直出整条命令（`[leg 命令 N 字]\n` + 全文），不再让头 900 与尾 240 覆盖同一段、在 `…`
    两边重复显示；更长的命令仍走 token 边界头尾切分。测试 +1：`testCommandHeadAndTailDoNotOverlap`。
  - `160f7d07`（`fix(digest): hold every shape to the total budget, not only the log render`）——
    第五轮复审采纳项 3：`MechanicalDigest.best()` 只在 `candidate.count <= totalBudget`
    且比原文短时接受候选；code / markdown / diff / search 这些形状提取器在 `lineCap` 被配得
    比预算宽时，也不会再把超预算的摘要折出去（改前 `totalBudget 400 + lineCap 2000` 实测
    code 2087 / diff 1116 / search 1071 字仍折）。测试 +1：`testOverBudgetShapeDigestKeepsSource`。
- 版本 bump：`CURRENT_PROJECT_VERSION` 55 → 56（`MARKETING_VERSION` 仍 2.2.8）。
- 构建：`tools/make_release_dmg.sh`（自建 Release，`ENABLE_CODE_COVERAGE=NO CLANG_COVERAGE_MAPPING=NO`，
  derivedData `build/release`）。
- **本轮咨询**：发单前按协议先咨询，gpt-6-luna → gpt-5.6-luna → gpt-5.6-terra 依次调用都因网络
  不通超时（`chatgpt.com` / `api.openai.com` 连不上，`workspace routing discovery timed out`），
  未取得意见（`work/consult_build56.out` 停在重连日志）；本条是「没问成 + 为什么」，不是已咨询。

## 这一版是什么（相对 build 55）

- **短命令不再头尾重叠**：被空白填充、但去空白后不超过「头 + 尾」两者之和的命令，现在原样给出
  整条命令，不再在 `…` 上下重复同一段；更长的命令判定与 build 55 一致。
- **预算成为所有形状的硬顶**：`totalBudget` 现在是 code / markdown / diff / search 的硬上限；
  超预算时回退原文，与日志渲染路径的「放不下就不折」同口径。默认配置（`900/240/1200/160`）
  下行为不变，只在 `lineCap` 被手工配得比 `totalBudget` 宽时生效。
- **规则版本仍是 v4**（`MechanicalDigest.version = 4`）：trace 的 `rule=` 仍读作 `v4`。

## 已验证（本机）

- **打包核对**：`hdiutil verify` → VALID；挂载后 `codesign` 读回 `flags=0x2(adhoc)`、
  `TeamIdentifier=not set`、`Signature=adhoc`；包内 `CFBundleShortVersionString=2.2.8`、
  `CFBundleVersion=56`；`redact_binary_paths.py` 对 `/Users/` 与 `mr.simi` 各 3,210 处等长擦除
  （`size 75,031,856 -> 75,031,856`），`leftover forbidden literals: none`，随后 adhoc 重签；
  擦除后二进制里 `/Users/mr.simi` 出现 0 次；包内 `VeriCarry.app` 共 24 个文件，无 sqlite / jsonl / log。
- **装机**：`tools/install_dmg.sh VeriCarry-v2.2.8-56-3009298a.dmg` 把 build 56 换入
  `/Applications/VeriCarry.app`（卷内 `v2.2.8 (56) 3009298a`），旧包 build 55 留在
  `/Applications/VeriCarry.app.bak-20261224-153002`；新进程 PID 67747；落位后二进制 SHA-256 为
  `3009298ac0a893301412b59696058aad8e75ec18553c7260ca93ba610408c9ab`，与卷内一致；
  `[READY]` 在 `15:30:04.733`（`~/.vericarry/logs/native_mlx_trace.log`）；启动预算行
  `[DIGEST_BUDGET] head=900 tail=240 total=1200 line=160 builtin=900/240/1200/160 clamped=0`。
- **安装版真实请求**（对 `127.0.0.1:8000`）：
  - `GET /v1/models` → 200，26 个模型。
  - `GET /v1/vericarry/env` → 200。
  - `GET /v1/vericarry/is/status` → 200，`schema_match=true`、`declared_schema_version=69`、
    `corrupt_objects=0`、`dangling_references=0`、`object_count=83902`、`index_entries=107353`、
    `turn_digests=11172`、`settlement_summaries=2887`、`unaddressed_chat_messages=0`、
    `preflight.ok=true`。
  - `POST /v1/vericarry/search`（`digest 折叠`，limit 2）→ 200，`status=settled`，2 条。
  - 未知模型探针 `POST /v1/responses`（`model=__vericarry_probe_nonexistent__`）→ 404（预期）。
- **短命令不再重叠的实机对照**（session `verify56-gate`，`POST /v1/responses`，
  `model=deepseek-v4.1-flash-1214`，`max_output_tokens=16`）：
  - 输入同 verify55：一条 `function_call`（`name=exec`）的 `arguments` = 10,000 空格 +
    `{"command": "rsync -a dest"}` + 10,000 空格（20,028 B）；一条 `function_call_output`
    （`call_id` 指向 `name=grep` 的调用）= 10,000 空格 + `/repo/Foo.swift:12: let needle = 1`
    + 10,000 空格（20,034 B）。
  - 读数：`[ELEMENT_PREFIX] session=verify56-gat elements=2 replaced=2 legs=2 legs_replaced=1
    bytes_in=40062 bytes_out=158 total_in=28091 total_out=8167 unit=bytes rule=v4`
    ——`bytes_in=40062=20028+20034`，`bytes_out=158=48+110`（命令摘要 48 B、搜索摘要 110 B，
    用同码独立复算一致）；`[SHAPE] folded=2 legs=2`。
  - 对照 build 55 口径（同输入同码）：命令摘要 `[leg 命令 28 字，头 28 尾 28]\n…\n…` 97 B
    （同一段命令在 `…` 上下各出现一次），合计 97+110=207 B —— 正是 verify55 记的 207；
    56 的命令摘要 `[leg 命令 28 字]\n{"command": "rsync -a dest"}` 48 B，无 `…`、无重复。
- **构建与测试**：`MechanicalDigestTests` 44/44（+2）、隔离包 `VeriCarryRuntimeContractTests`
  777/777 本地通过；push run `51477295883`（head `160f7d07`，attempt 3）全绿，含
  `macOS answer-reuse regressions (isolated)`（三个 digest 替换套件，attempt 2 success）、
  隔离 `VeriCarryRuntime contract tests`、`LOCALB core package tests`、
  `macOS P0/P1 HTTP and MCP tests` 与 cross-platform 车道。

## 未证 / 边界

- **打包时点未推送、未发布**：写本记录时 `main` 本地比 `origin/main` 多 bump 提交 `612e5a89`，
  无 tag、无 GitHub Release、无跨平台便携资产；推送与发布在此之后，本记录不追写其后状态。
- **预算硬顶没有实机对照**：它只在 `lineCap` 比 `totalBudget` 宽时生效，而本机
  `config.json` 是 `lineCap=160 / totalBudget=1200`（见上 `[DIGEST_BUDGET]`），
  没有为了探针去改 owner 的配置；证据是单元测试 `testOverBudgetShapeDigestKeepsSource` 与
  同码复算。
- **app-hosted 套件未在本机重跑**：本轮只本地跑了隔离包（777/777），三个 digest 替换套件的
  证据来自 CI run `51477295883` 的 `macOS answer-reuse regressions (isolated)`。
- **探针 incomplete**：`max_output_tokens=16` 时 `status=incomplete`，属探针参数，与折叠无关；
  窗口内 `[ERROR]` 0 条、`[REJECT]` 1 条（就是那条 404 未知模型探针）。
- **未能咨询**：三个咨询模型都因网络不通超时（见上）。
- 未做全新机器零配置首启与第三方环境；ad-hoc 签名、未公证。
- 「未识别即原文」仍是失败策略，不是通用语义充分性判定（Open Problems 第 15 条仍开）。
