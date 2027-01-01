# VeriCarry v2.2.8 (build 91) 打包记录

**性质**：本轮打包与本机实机验证的读数，不是推断。每条写明已证/未证。

**状态**：`main` 上的发布构建记录。**打包时点** `main` 在 `6581bf30`
（`chore(release): bump build to 91` 是 `7e288933`，其后还有 4 个提交）。本次同窗发版：
tag `v2.2.8-91`，GitHub Release 资产见 `RELEASE.md`。当前发布状态一律以 git 历史、远端与
`RELEASE.md` 为准。

## 产物

| 项 | 值 |
| --- | --- |
| DMG | `VeriCarry-v2.2.8-91-48411f86.dmg` |
| 大小 | 23,928,270 bytes |
| DMG SHA-256 | `7628e0b7ad2a53f77798eb79dff363c22aedae0f7f3f05a38f3da89c7826ba3c` |
| 版本 | CFBundleShortVersionString 2.2.8 / CFBundleVersion 91 |
| DMG 内可执行文件 SHA-256 | `48411f86ad65332cf3367e4a557a126e01526a486b995c793593c7b182bb6351`（擦除路径并 adhoc 重签后，与文件名 8 位一致） |
| 签名 | adhoc（flags=0x2(adhoc)；TeamIdentifier 未设置），未公证 |
| 包内文件 | 24 个，不含 sqlite / jsonl / log |

## 源码身份

- 分支 `main`，打包基点 `6581bf30`（build 78 的 tag `v2.2.8-78` 之后 12 个提交）：

  | commit | 内容 |
  | --- | --- |
  | `c1086d36` | 收缩消费契约的 authority 护栏（IPv6 / IPv4 手写文法换成行安全形状检查）；LAN `apiPort` 65535 在配置边界就被拒绝并给出原因（`InferenceNodeDefaults.lanPortRejection`），`AppConfig` 不再拼 `:0` 地址 |
  | `afacabcc` | 代码注释中文译英文（纯注释，无行为变化） |
  | `b2e7c2c7` | `/is-refine` 知识重构＋版本化换代（schema v75）：`ESISRefinement` 护栏、`ESISRefinementEngine` 编排、`ESISRefinementGeneration` 换代（旧库留 backup）、`ESISRefinementSweep` 保留窗、`isrefine` CLI、`/is-refine` 协议与 `ISRefineDaily` 每日空窗触发 |
  | `7e288933` | `chore(release): bump build to 91`（`CURRENT_PROJECT_VERSION` 78 → 91，`MARKETING_VERSION` 仍 2.2.8） |
  | `5f4a85c5` | smoke 失败时保留最后一次检索答案与宿主日志尾 |
  | `ccc60266` | v70 / v71 迁移自带 `space_turns` DDL，空库上 inbox 视图有依赖表可解析（Linux 的 SQLite 3.45 不再被 `foreign_key_check` 中断 v71） |
  | `a9dd6c39` | 本地 smoke 引擎窗口 2048 → 4096 |
  | `ca05e1df` | 摘要测试把 trunk 读成带协议前缀块的尾段 |
  | `6d0961ed` | `isrefine` 在 Windows 上编译（`WinSDK` 的 `stderr` / `exit` 垫片）；gap 测试不再依赖 room 表 |
  | `1a45c2e3`、`f20103f3` | 代码图谱快照刷新（7e288933 → 6d0961ed）：327 文件 / 116,584 行 |
  | `6581bf30` | 首页补 IS 知识重构（`/is-refine`）一段与能力表一行 |

## 已验证（本机）

- **打包**：`tools/make_release_dmg.sh`（自建 Release，`ENABLE_CODE_COVERAGE=NO`）退出 0；
  `redact_binary_paths.py` 等长擦除 `size 75,562,176 -> 75,562,176`（家目录前缀与用户名各
  3,202 处），`leftover forbidden literals: none`，随后 adhoc 重签；`hdiutil verify` → `checksum of
  "…VeriCarry-v2.2.8-91-48411f86.dmg" is VALID`；二进制里没有 `___profc_`（脚本先查再包）；
  卷内 version/build `2.2.8` / `91`；卷内可执行 SHA-256 `48411f86…bb6351`（与文件名 8 位一致）；
  包内 `VeriCarry.app` 24 个文件，sqlite / jsonl / log 0 个；签名 adhoc、TeamIdentifier 未设置。
- **装机**：`/Applications/VeriCarry.app` 已是 v2.2.8 (91)，可执行 SHA-256 前缀 `48411f86`
  ——与本次 DMG 卷内二进制同一颗 hash（07:56 由同 hash 的构建落位，旧包留在
  `/Applications/VeriCarry.app.bak-20270101-075615`），PID 97960 运行中。本轮未再跑一次
  `install_dmg.sh`：卷内与装机件的二进制 hash 相同，重装只会多一次重启。
- **装机件读数**（对 127.0.0.1:8000 实读）：`GET /health` → 200 `{"model":"local","status":"ok"}`；
  `GET /v1/models` → 200（28 个模型名）；`GET /v1/vericarry/is/status` → 200：`schema_version` 75、
  `declared_schema_version` 75、`schema_match` true、`db_writable` true、`objects` / `object_count`
  1,236、`object_bytes` 949,767、`index_entries` 43、`spaces` 5、`turn_digests` 14、
  `settlement_summaries` 8、`corrupt_objects` 0、`dangling_references` 0；`preflight` 4 项里 3 项 ok，
  未 ok 的是 `brief_readable`（`brief@owner` 未写），不是失败。
- **CI**：push run [`53063334084`](https://github.com/slamfinger/VeriCarry/actions/runs/53063334084)
  （head `6581bf30`）completed success（12 success + 1 skipped，45m58s）。

## 未证 / 边界

- Windows / Linux 便携资产由 `release: published` 车道（`portable-release-assets`）上产，
  本记录不含它们的读数。
- 未在装机件 91 上发真模型请求；本轮改动由 CI 与隔离测试覆盖。
- 本轮未在本机重跑 `xcodebuild` 隔离测试套件与 `swift test`，测试读数以 push CI 为准。
- ad-hoc 签名、未公证；首次打开需在「系统设置 → 隐私与安全性」放行。
