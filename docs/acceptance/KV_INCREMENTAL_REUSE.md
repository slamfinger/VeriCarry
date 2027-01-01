# KV 增量复用证据（真实前缀命中 · `cacheHitTokens` · Digest 替换 · 增量追加）

**性质**：证据桥摘要，读数全部来自产品仓既有打包记录（build 47 / build 49）与 [README](../../README.md)「证据边界」的架构口径；本文不新增读数。

**它回答**：真实本地推理后端有没有报告物理前缀复用（`cacheHitTokens` / `reuse=true`）；Digest 替换、工具腿折叠与消息前缀追加在同一条真实链路上是否同时成立。

**它不回答**：token 节省比例、推理速度或成本；跨引擎（MLX ↔ llama.cpp）的可移植 KV；build 91/92 上的真机读数（build 93 的读数见 §5）。

## 1. 证据总表

| 编号 | 日期 | 产品版本 | 二进制 SHA-256 | 载体 / 模型 | 读数 | 原始记录 |
|---|---|---|---|---|---|---|
| KV-1 | 2026-12-20 | build 47（提交 `660891cd`） | `4f58f9a3…08cba6`（DMG SHA-256 `cdd51130…455f9c`） | 本机 MLX `ornith-ai/Ornith-1.5-35B-A3B-MLX-4bit` | `reuse=true`，`cacheHitTokens=11488`，`cacheEff=0.98`，`mode=prefix`，`promptTokens=199`（Codex CLI 实跑）；另一直连 `/v1/responses` 两轮 `cacheHitTokens=2990`，`cacheEff=0.48` | [PACK 47](../releases/PACK_v2.2.8-build47_20261220.md)「已验证（本机）」 |
| KV-2 | 2026-12-20 | build 49（提交 `6ea2e29c`） | `a59e3770…152f14`（DMG SHA-256 `63cda556…452013d`） | 本地 MLX（trace 窗口） | `action=append` 35 / `diverged` 3 / `DIGEST_SPAN folded` 增长；`gate=1` 39 次、`substituted=1` 39 次；`ELEMENT_PREFIX` 38 次、`legs_replaced` 15（25 次）/ 16（14 次）；`ERROR` 0、`REJECT` 0 | [PACK 49](../releases/PACK_v2.2.8-build49_20261220.md)「已验证（本机）」 |
| KV-3 | 2026-12-14 23:58 | 架构不变量（跨版本） | — | — | `prefix_sha` 三次不变；`kept` 595 → 598 → 600 | [README](../../README.md)「证据边界」 |

---

## 2. KV-1 · build 47（2026-12-20）：元素折叠入账后的物理前缀复用

### 2.1 装置身份

- DMG `VeriCarry-v2.2.8-47-4f58f9a3.dmg`（23,734,214 bytes）；卷内可执行文件 SHA-256 `4f58f9a3aafa17a44f43bb2a06e831f964e2b74e8d64d784858e3d1ea508cba6`；装机入 `/Applications/VeriCarry.app`（落位后二进制同 hash），进程 PID 67472，监听 `*:8000`。
- 打包基点：`main` 提交 `660891cd`（`chore(release): bump build to 47`），父 `d25d299e`；adhoc 签名、未公证。
- 模型：本机 MLX `ornith-ai/Ornith-1.5-35B-A3B-MLX-4bit`。
- build 47 修的是 build 46 的缺陷：`finalizeCompletedGeneration` 把生成原文写进 `managed.history`，下一轮渲染却把同一元素折叠成摘要（build 46 实测 index 21 stored 335 字 vs incoming 272 字）→ 前缀门判 `reuseMiss prefix=false`，整段 18,628 token 冷 prefill。修法：`TurnDigestRendering.foldedElementText` 成为唯一纯规则，渲染与引擎入账共用同一串字节。

### 2.2 读数（同一安装版窗口内）

1. **直连 `/v1/responses` 两轮**（session `verify47-fold2`）：
   - 第 2 轮 `[ELEMENT_PREFIX] elements=1 replaced=1 bytes_in=2940 bytes_out=1354`；
   - `[MLX] session=verify47/fold2/main … reuse=true … cacheHitTokens=2990 cacheEff=0.48 mode=prefix promptTokens=3286`——无 `reuseMiss`。
2. **Codex CLI 实跑本地模型**（session `01a28f38-54c`，MLX key `986e88/main`）：
   - 第 1 轮冷 `promptTokens=11447`；
   - 工具回合后 `[ELEMENT_PREFIX] elements=1 replaced=1`；
   - 第 2 轮 `reuse=true … cacheHitTokens=11488 cacheEff=0.98 mode=prefix promptTokens=199`。
3. **trace 窗口**：`~/.vericarry/logs/native_mlx_trace.log`，`[READY]`（`00:46:48.313`）到 `00:59:02.663` 共 2,649 行：`MLX` 183、`[MLX] session=` 行 183 条里模型回合 `reuse=true` 10 / `reuse=false` 19；`reuseMiss` 0、`ERROR` 0；`ELEMENT_PREFIX` 103（44 条 `replaced>0`）；`[REJECT]` 3 条均为本轮刻意探针（冷启动 503、装载中 503、未知模型 404）。

### 2.3 本实验不主张

- 未上传 GitHub Release，只推 PR；Windows / Linux 便携资产未在本轮重建。
- `...` 占位符过滤（`d25d299e`）只有单测证据与「代码在安装包内」；本轮实机未复现模型输出 `...`，未做剥离前后对照。
- 是 build 47 的读数，**不要写成 build 91/92 的成绩**。

---

## 3. KV-2 · build 49（2026-12-20）：前缀追加、Digest 替换与工具腿折叠

- DMG `VeriCarry-v2.2.8-49-a59e3770.dmg`（23,679,971 bytes）；卷内可执行文件 SHA-256 `a59e37707bcb154901fc5ce65bf04da9a4321bfa1b774444041090bb70152f14`；装机（PID 74004）；打包提交 `6ea2e29c`。
- trace 窗口：`[READY] 17:18:43.826` → `21:22:21`，972 行；`ERROR` 0、`REJECT` 0。
- `RENDER_SHAPE action`：`append` 35 / `first` 1 / `keep_turn` 5 / `diverged` 3 / `same_pair` 36；diverged 均伴随新的 digest 就地折叠改写（`DIGEST_SPAN folded` 增长）。
- Digest 替换：`gate=1` 39 次，`substituted=1` 39 次；`DIGEST_COMPACTION` 39 次。
- 工具腿折叠：`ELEMENT_PREFIX` 38 次，`rule=v3` 39 次，`legs_replaced` 15（25 次）/ 16（14 次）。
- 本窗口是**同进程多轮 trace**，不是跨进程场景；`action=diverged` 是 digest 折叠造成的合法改写，不是前缀丢失。

---

## 4. KV-3 · 架构保证与运行读数的分界（README / ADR 口径）

- 增量重建与 digest 替换下，已提交前缀的字节与顺序保持不变：`prefix_sha` 三次不变、`kept` 595 → 598 → 600（2026-12-14 23:58 复算）。这是**前缀内容与顺序的架构保证**。
- 「后端是否真实复用对应 KV」不由架构推断，只能由运行读数证明（如 `cacheHitTokens`）。KV-1 / KV-2 是后者的实例。
- 相关 ADR：[ADR_TOKEN_PREFIX_REUSE_20261122.md](../decisions/ADR_TOKEN_PREFIX_REUSE_20261122.md)、[ADR_IS_RENDERING_KV_DECOUPLING_20261121.md](../decisions/ADR_IS_RENDERING_KV_DECOUPLING_20261121.md)、[ADR_DIGEST_METRICS_20261214.md](../decisions/ADR_DIGEST_METRICS_20261214.md)。
- 2026-12-14 的 −49.4% / −64.3% 是**渲染层字符口径**，与 KV 命中、TTFT、速度无关；口径见 [DIGEST_EVIDENCE_BOUNDARIES.md](DIGEST_EVIDENCE_BOUNDARIES.md)。

## 5. 当前版本（build 91–93）的读数状态

- build 51（2026-12-21）的 6 次真实 `/v1/responses` 请求全部 `[ELEMENT_PREFIX] rule=v4`、`legs_replaced` 4–5、`[RENDER_SHAPE] action=append`（[PACK 51](../releases/PACK_v2.2.8-build51_20261221.md)）；build 52 有形状门的实机对照。两者早于 build 91，同样不自动升级。
- **build 93（2027-01-01）**：`three_layer_20270101/attempt4|5|6`（[THREE_LAYER_RESULTS_20270101.md](THREE_LAYER_RESULTS_20270101.md) §7–§9）——本机 MLX，digest 转换（`DIGEST_SPAN folded>0`）之后同一 turn 的 tool 腿续接 `reuse=true`，`cacheHitTokens=3289 / 3331 / 5758 / 5882`，`cacheEff=0.99–1.00`，`mode=prefix`，`promptTokens=18–24`；每个转换点（`reuseMiss prefix=false`，raw↔digest 改写）各一次。**不跨进程**（重启后重新 prefill）。
- **build 93 重复续接（2027-01-01，Attempt 10，§13）**：`three_layer_20270101/attempt10/`——digest 转换的首次请求 cold 之后，同一 turn 连续三次 tool 腿续接全部 `reuse=true`、`RENDER_SHAPE action=append`：`3328→3410→3493`；SIGKILL 重启后 `3334→3418→3502`。仍是**同进程内**复用，不宣称 KV 跨进程持久化。
- **build 91 装机件未发真模型请求**（[PACK 91](../releases/PACK_v2.2.8-build91_20270101.md)「未证 / 边界」）；build 92（`403d798a`）只有构建/打包记录，未做真机模型请求。
- trace 原件在运行机 `~/.vericarry/logs/native_mlx_trace.log*`，不入仓；窗口随日志轮转滚动。

## 6. 已证 / 未证

| 命题 | 结论 | 依据 |
|---|---|---|
| 元素折叠后下一轮真实后端上报 `cacheHitTokens` 并 `reuse=true`（build 47，n=1 会话 + 一次直连两轮） | 已证（实验窗口内） | KV-1 |
| build 47 trace 窗口内 `reuseMiss` 计数为 0 | 已证（该窗口 2,649 行内） | KV-1 |
| 前缀追加 / Digest 替换 / 工具腿折叠在同一安装版 trace 内同时出现（build 49） | 已证（该窗口 972 行内） | KV-2 |
| `prefix_sha` 在 digest 替换与增量重建下不变 | 架构保证 + 单测；不代表后端复用 | KV-3 |
| Token 节省比例、时延收益、成本下降 | 未证 | 本文不主张 |
| 跨引擎 KV 表示可移植 | 未证（跨引擎只有值能过） | 30 分钟入口「诚实范围」 |
| build 91/92 上的物理前缀复用 | 未测 | §5 |
| build 93 上 digest 转换后连续三次 tool 腿续接均物理复用 | 已证（Attempt 10，n=1 预注册链；重启后另两次） | §5、`three_layer_20270101/attempt10/` |

## 7. 原始记录

- [PACK_v2.2.8-build47_20261220.md](../releases/PACK_v2.2.8-build47_20261220.md)、[PACK_v2.2.8-build49_20261220.md](../releases/PACK_v2.2.8-build49_20261220.md)、[PACK_v2.2.8-build51_20261221.md](../releases/PACK_v2.2.8-build51_20261221.md)、[PACK_v2.2.8-build91_20270101.md](../releases/PACK_v2.2.8-build91_20270101.md)。
- [README](../../README.md)「证据边界」；[ACCEPTANCE_EVIDENCE.md](../ACCEPTANCE_EVIDENCE.md) §3「本机大模型操作」。
