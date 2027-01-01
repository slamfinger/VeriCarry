# 外部复现指南

**性质**：2027-01-01 现状下的复现入口清单。回答：一个第三方拿**公开仓库**能跑到哪一层、需要什么前置、哪些跑不了。

**现状先行**：研究仓 `slamfinger/ES-IS-research` 当前为 **private**（2027-01-01 核实）。因此下列「研究侧装置」对外部读者不可直接运行，需 owner 开放研究仓或另行外发；本仓（公开）能独立跑的是产品侧测试、CI 与工具。**本页不构成对外发研究仓的授权。**

## 1. 零模型 / 零构建（公开仓内，任何人可跑）

| 命令 / 车道 | 需要 | 证明什么 | 不证明什么 |
|---|---|---|---|
| `python3 tools/ruling_landings.py` | python3 | 产品仓引用的研究裁定（R-ID）都有本仓落点 | 任何实验结论 |
| `python3 tools/release_manifest.py check` | python3 | 发布输入清单与现树一致 | 运行行为 |
| `python3 tools/test_release_manifest.py`、`test_release_sanitize.py`、`test_release_staging_audit.py`、`test_release_chain.py`、`test_ruling_landings.py` | python3 | 发布链工具自身 | 运行行为 |
| GitHub Actions `Open Source CI`（push / PR / release 事件，`.github/workflows/ci.yml`） | GitHub runner | 当前 CI 读数：2027-01-01 release 事件 run [`53090879411`](https://github.com/slamfinger/VeriCarry/actions/runs/53090879411)（head `d3681379`）13 个 job 全 success，日志可读到 `Executed 836 tests`（Runtime contract）、`227`（Transcript collection，三平台）、`75`（LOCALB core）等行 | 安装版真机、第三方模型 |
| `swift test --filter 'VeriCarryRuntimeContractTests\\.'`（根包 `swift build --build-tests`） | Swift 工具链 | RuntimeContract 合同测试（CI 读数 836 例） | 载体 / 真机 |
| `python3 tools/digest_metrics.py` | 本机 `~/.vericarry/logs/native_mlx_trace.log*` | 重算字符口径读数（见 [DIGEST_EVIDENCE_BOUNDARIES.md](DIGEST_EVIDENCE_BOUNDARIES.md) §1） | 没有日志则跑不出；日志不入仓 |

这些都不需要模型、不需要 App 构建，也不依赖研究仓。

## 2. 产品侧真机（需要本机模型、权重与硬件）

前置：Apple Silicon macOS + Xcode（`xcodebuild` 在 PATH）+ 用户自备模型权重（本仓不分发）+ 已构建的 App。

### 2.1 隔离测试运行器

```bash
tools/run_isolated_tests.sh \
  --app <.../Build/Products/Debug/VeriCarry.app> \
  --base-xctestrun <.../VeriCarry_VeriCarry_macosx*.xctestrun> \
  --only-testing VeriCarryTests/<Suite> \
  --expected-cases N \
  [--gguf-model /abs/path.gguf --gguf-bin /abs/path/llama-server] \
  [--cache-write-not-required]
```

要点（研究记录 §6 与 [PACK 47](../releases/PACK_v2.2.8-build47_20261220.md) 实遇）：

- **`--expected-cases N` 是判据**：缺注入时真机套件全部 `XCTSkip`，而「全跳过」默认仍可能退出 0。
- `--base-xctestrun` 必须显式传（`build/test/Build/Products/` 下可能有多个候选）。
- 注入绝对路径模型时带 `--cache-write-not-required`（否则隔离 cache 检查不适用，exit 6）。
- 运行器 fail-closed：隔离根外任何用户态写入都会导致非零退出；它只删自己建的隔离根（标记 `.isolation-root`）。

当前 `main` 上的 GGUF 真机套件（2027-01-01 现存）：`GGUFModelIdentityTests`（14 例，纯身份，不需模型也能跑）、`GGUFManagedEntryRealModelE2ETests`（1 例，需要 `--gguf-model/--gguf-bin`）。

### 2.2 GGUF D6 四臂（**只对 2026-11-16 基线有效**）

```bash
tools/run_isolated_tests.sh --app <...> --base-xctestrun <...> \
  --gguf-model <gemma-4-12b-it-Q4_K_M.gguf> --gguf-bin <llama-server> \
  --only-testing VeriCarryTests/GGUFContinuationD6InvalidationTests \
  --expected-cases 4
```

**注意**：`GGUFContinuationD6InvalidationTests` 已在 2026-12-27 随续接／消费扩展字段撤除（`f41d0c00`）。这条命令只在 `f41d0c00^` 及更早的基线（2026-11-16 的 `014b6f9` 等）上存在；当前 `main` 与 build 91/92 上**没有**这条路径（详见 [ES_IS_PHYSICAL_CONTINUITY.md](ES_IS_PHYSICAL_CONTINUITY.md) §5）。原记录 §6 还带 `--only-testing` 另两个套件与 `--expected-cases 19` 的 19 例合并跑法。

### 2.3 载体独立性驱动（EP-1）

装置 `tools/baseline/carrier_driver.py` 与 `runs/carrier-independence-20261110/` 在**研究仓**（private）。复现需要研究仓访问 + 已构建的 Release 二进制 + 本地 MLX 权重 + 隔离 `VERICARRY_HOME`/`VERICARRY_CACHE_ROOT`/端口/实验库；命令形态见 `ES-IS-research:docs/research/experiments/EXPERIMENT_CARRIER_INDEPENDENCE_V0.1_20261110.md`「复现」节（原记录里的路径 `~/Documents/VeriCarry-new-root` 对应现在的 `~/Documents/VeriCarry`）。

### 2.4 物理前缀复用读数（KV-1 / KV-2）

trace 原件在运行机 `~/.vericarry/logs/native_mlx_trace.log*`，**不入仓**；重跑需要安装对应 build、用 Codex CLI（或直连 `/v1/responses`）对本地 MLX 模型发多轮请求，然后读 `[MLX] session=… reuse=… cacheHitTokens=…` 与 `[ELEMENT_PREFIX]`／`[RENDER_SHAPE]`／`DIGEST_*` 标签。重跑得到的是**新窗口的新读数**，不能与 PACK 47 / 49 的旧窗口逐行对账。

### 2.6 build 93 三层统一链（修正装置：tool-leg continuation）

```bash
python3 tools/three_layer_probe.py --session vc3l-h1 --kill-restart --out <dir>
# 重复续接臂（digest 转换后连续三次 tool 腿都命中）：
python3 tools/three_layer_probe.py --session vc3l-h1 --kill-restart --repeat-legs 2 --out <dir>
```

需要：运行中的 VeriCarry（build 93，`:8000`）且 `local` 已 loaded（重启后脚本用 `POST /v1/vericarry/models/load`
载入 `ornith-ai/Ornith-1.5-35B-A3B-MLX-4bit`）；`--app` 指向安装的 app；trace 默认 `~/.vericarry/logs/native_mlx_trace.log`。
脚本按 §8 的步序发请求并逐条打印 PASS/FAIL（S0 模型就绪 / S1 真实生成 / S2 digest 转换 miss / S3 tool 续接 `reuse=true` /
S4 SIGKILL 后同问句 `answer_reuse=true model_calls=0` / S5 负控 / S6–S7 重启后的转换与复用）。
`--repeat-legs 2` 会在 S3/S7 之后继续追加两次 tool 腿（S3.2/S3.3、S7.2/S7.3），并在 tool 结果末尾
写下一腿 echo 指令以驱动模型继续调用；判据仍是每次 HTTP 200、新 `[MLX]` 一行、`reuse=true`、
`cacheHitTokens>0`、`usage.cached_tokens>0`、`[RENDER_SHAPE] action=append`。build 93 的预注册复跑
（Attempt 10）14/14 PASS，见 [THREE_LAYER_RESULTS_20270101.md](THREE_LAYER_RESULTS_20270101.md) §13。
`--kill-restart` 的重启断言是 fail-closed 的（Attempt 11，21/21 PASS，§14）：`kill -9` rc=0、旧 PID 消失、
端口 8000 关闭、新 PID ≠ 旧 PID、重启后同一二进制 sha256、`models/load` 前 `local.state != loaded`。
`--kill-restart` 会 `kill -9` 并重新打开 app（中断正在使用该网关的其他会话）；不要它则只跑到 S3。

**坑（装置，不是产品）**：**一个请求走完一个 turn** 的装置读不到 `reuse=true` —— settle 即写 digest，
下一请求把上一 turn 折成 `[Earlier turn tN digest]`（或 `[Earlier turn tN]` 指针），每请求都是一次 raw↔digest 转换
（`HTTPServerDigestRendering.swift` 注释：转换「rewires committed bytes once per transition」）。
要读到物理前缀命中，必须在同一 turn 内用 tool 腿续接（`[SETTLE_SKIP] … reason=tool_leg` 不结算、不写 digest）。
见 [THREE_LAYER_RESULTS_20270101.md](THREE_LAYER_RESULTS_20270101.md) §7–§9。

### 2.7 build 93 GGUF 载体链（第二载体：llama.cpp）

```bash
python3 tools/gguf_carrier_probe.py --session vcgguf-g2 --kill-restart --repeat-legs 2 \
    --temperature 0 --disable-thinking --out <dir>
```

需要：运行中的 VeriCarry（build 93，`:8000`）且 `local` 已 loaded 为 llama.cpp 载体
（`GET /v1/models`：`local.engine=llama`、`local.serves=<gguf 模型名>`，`llama-server` 子进程带
`--cache-prompt`）；`--app` 指向安装的 app；trace 默认 `~/.vericarry/logs/native_mlx_trace.log`。
`--model` 传 `/v1/models` 里 `local.serves` 的模型 id（本轮 `LiquidAI/LFM2.5-24B-A2B-GGUF`），
重启后脚本用它 `POST /v1/vericarry/models/load`。

**与 §2.6 的差别（只有读数装置）**：llama.cpp 载体不发 `[MLX]` trace 行；复用主读数是响应里的
`usage.prompt_tokens_details.cached_tokens`（宿主透出 llama-server 的 `timings.cache_n`），
旁证是 `[RENDER_SHAPE] action=append`（`lcp==prev`）、`[DIGEST_SPAN] folded≥1` 与 `[llama.cpp]` 行数。
判据 23 条：G0 身份×2、G1 真实生成、G2 digest 转换首次不一致（`cached=0`）、G3/G3.2/G3.3 三次续接复用、
G3a/G3b/G3c 重启 fail-closed 断言×10（含「新 llama-server PID ≠ 旧 PID」）、G4 零调用语义取回、
G5 负控、G6 重启后 digest 转换、G7/G7.2/G7.3 三次续接复用。

**坑（装置）**：模型是 reasoning 模型，`temperature=0` 的贪心解码可能绕到 `max_tokens` 上限给出空答案
（Attempt 1 的 G1）；请求带 `disable_thinking=true` 与更短措辞（预注册 §9）后稳定。
llama.cpp 路径**不转发 `tool_choice`**（`GGUFEngineClient.requestBody` 无该字段），
结构化 tool_call 靠模型自己产生；模型偶发把调用写成正文 JSON 文本（Attempt 1 的 G2）。
本轮 Attempt 2 23/23 PASS，见 [GGUF_CARRIER_RESULTS_20270101.md](GGUF_CARRIER_RESULTS_20270101.md)。

### 2.5 100 轮 Digest 实验

需要语料（`ES-IS-research:evidence/spike-a-h100-deeppress-20261122` 的 turns / needle / keys，private）、独立 `VERICARRY_HOME` 与端口、安装版 App、云端模型密钥（warm 用 `qwen3.6-flash`，第 101 轮用 `deepseek-v4.1-flash-1017`）。记录：`ES-IS-research:docs/research/prefix/DIGEST_SUFFICIENCY_100TURN_20261212.md`。

## 3. 跑不了 / 只有原件可查的东西

| 项 | 原因 |
|---|---|
| 研究仓装置与证据包（`rig/`、`evidence/`、`runs/`） | 研究仓 private；对外发放需 owner 决定 |
| D6 2026-11-10 那遍的原始 xcodebuild 日志 | 盘上已无；owner 2026-11-16 裁定原始日志不入仓（账本 A-11），只有 `346beda` 提交信息转写 |
| D6 2026-11-16 run2 的完整 xcodebuild 输出（68,204 B） | 留在 gitignored 的 `build/test-isolation/…`，会随清理丢失；入仓的是抽出的 53 行 `run2_test_cases.txt` 与四件 JSON（`evidence/gguf-real-machine-20261116/`） |
| 实验 SQLite 库、模型权重、二进制本体 | 不入仓（各记录里以 SHA-256 定位；同 hash 二进制副本唯一，重建源码不保证同 hash） |
| 安装版 build 91/92 的真机读数 | 未做（PACK 91「未证 / 边界」） |

## 4. 复现纪律

- **复现得到的是新读数，不是对旧读数的逐项对账**；引用旧读数时必须带它自己的版本与日期。
- 不把低门槛层（零构建、单测、CI）的通过冒充高门槛层（安装版真机、跨进程、跨载体）的结论。
- 跨引擎只有值能过，KV 表示不移植；单侧读数不外推为统一 conformance。
- 时延读数受并行实例与内存压力污染（EP-1 `contaminated=true`；EP-2/3 时延不作区间比较）。

## 5. 相关入口

- [30 分钟外部入口](../REVIEW_ENTRY_30MIN.md)（三层最小链与诚实范围）；
- [ES_IS_PHYSICAL_CONTINUITY.md](ES_IS_PHYSICAL_CONTINUITY.md)、[KV_INCREMENTAL_REUSE.md](KV_INCREMENTAL_REUSE.md)、[DIGEST_EVIDENCE_BOUNDARIES.md](DIGEST_EVIDENCE_BOUNDARIES.md)；
- [ACCEPTANCE_EVIDENCE.md](../ACCEPTANCE_EVIDENCE.md)（分层索引）；[Open Problems](../knowledge/open-problems/README.md)。
