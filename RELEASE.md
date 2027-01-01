# 当前发布记录：VeriCarry v2.2.8

本文是**当前**可下载产物的身份与安装形态记录。发布说明正文在
[docs/releases/RELEASE_NOTES_v2.2.8.md](docs/releases/RELEASE_NOTES_v2.2.8.md)，
产品能力与安装要求见该文件。

历史候选构建的身份记录已移到
[docs/releases/HISTORICAL_CANDIDATE_v2.2.4-34.md](docs/releases/HISTORICAL_CANDIDATE_v2.2.4-34.md)，
不再代表当前产物。

## 产物身份

本表只记录**已发布**的那一颗产物。主线源码的构建号会继续前进，它与本记录不是同一件事：
主分支版本号不等于正式发布，发行状态一律以本表为准。构建号在发布之间不连续，是因为中间的
构建（42–47、49、57–60、63–65、76、79–90、92–93）只在本机用于验证、从未发布。

| 项 | 值 |
| --- | --- |
| Release | [VeriCarry v2.2.8 (94)](https://github.com/slamfinger/VeriCarry/releases/tag/v2.2.8-94)（Latest） |
| tag | `v2.2.8-94` |
| 文件 | `VeriCarry-v2.2.8-94-e0005f9a.dmg` |
| 大小 | 23,971,000 bytes |
| DMG SHA-256 | `161c8c82b0d04942b01e328a2aa29db047e2631be2cb71a4414b570deece4f51` |
| 可执行文件 SHA-256 | `e0005f9a32c5c21aca8d35f7606966696a222b3a8d66c007c52a7d53fdef0ac7` |
| 版本字段 | `MARKETING_VERSION = 2.2.8`，`CURRENT_PROJECT_VERSION = 94` |
| 签名 | ad-hoc，未公证。首次打开需在「系统设置 → 隐私与安全性」放行 |
| 平台 | Apple Silicon，macOS 26.4 及以上 |
| 便携包 | 同一 Release 下另附 `VeriCarry-v2.2.8-94-win-x64.zip`、`VeriCarry-v2.2.8-94-linux-x64.tar.gz`、`vericarry_2.2.8-94_x64-setup.exe`、`vericarry_2.2.8-94_amd64.deb`、`vericarry-2.2.8-94.x86_64.rpm` 与 `VeriCarry-v2.2.8-94-SHA256SUMS.txt`（Open Source CI 跨平台车道在发布后上产；zip/tar.gz 解压即用，Windows 安装器按用户安装免管理员，deb 用 `sudo dpkg -i` 安装，rpm 用 `sudo dnf install ./vericarry-2.2.8-94.x86_64.rpm` 安装） |

## 安装形态

打开 DMG，把 `VeriCarry.app` 拖入 `Applications`。首次运行进入向导：建立外部工作目录、
检测或按上游最新构建 llama.cpp、按需自举 `hf`、在 `~/.vericarry` 根写出 `config.json`。

覆盖安装会重新进入首启向导，但不动 `~/.vericarry` 下的库与配置——升级不重置信息空间。
DMG 内 `VeriCarry.app` 共 24 个文件，不含任何 sqlite / jsonl / log。

## 这一版是什么

构建 94 是构建 91 之后的下一个发布构建：2027-01-01 的静态代码审核经九轮修复—复核收口（P1/P2 归零），
外加 GGUF/llama.cpp 第二载体的 `tool_choice` 与运行时治理、Anthropic 流式编码失败消费、Oversized
`maxTokens` 有效值规则，以及三层统一实验的证据桥。构建 92–93 只在本机验证、从未发布。

- **代码审核修复—复核闭环**（`4a25c0a3` … `ac577355`）：配置前置条件（`tuning.maxConnections <= 0` 不再触发 `RequestLimits.production` trap）与采样参数浮点域、id 控制字符；Oversized `maxTokens` 按 MLX 主路语义解析有效值（请求值 >0 用请求值，否则回退 `baseConfig.maxTokens`），并在请求边界夹取 `max_tokens`；Anthropic frame 编码失败要 trace、发 error 帧并拒绝后续帧，`encodeFailed` 必须有消费者（失败即 `closeStream` 返回 `.failed` 且不 `sink.settle`）；GGUF 工具治理补齐全套（`generate` 开头 `pruneExpired()`、成功后只对 pending id 调 `resultObserved`、一把锁内幂等 `ignoreIfNotAwaiting`、`stop()` 先等引擎停再 `cancelAll` 再 `reportOrphans`、drain 5s 超时、in-flight 以 UUID 为键带 `requestId`）；`ISContextLedger` 锁外持久化、迁移后 store 缓存校验。复核侧核实 `LifecycleGates.swift` 在 `c990373e..HEAD` 零改动，整条修复链只碰 7 个产品文件；到 review9（基线 `f46fb0ff`）无 P1/P2，只剩 1 条 P2 设计建议与 5 条 P3。
- **GGUF / llama.cpp 第二载体**：`tool_choice` 透传给 llama.cpp 并在其契约不被满足时 fail closed（`c7778ec9`）；GGUF 载体链预注册与两轮 Attempt（Attempt 2 23/23 PASS，Attempt 1 FAIL 保留）；三层统一实验在 build 93 上从 Attempt 1 跑到 Attempt 11（21/21 PASS），`three_layer_probe.py` 脚本化、重启断言 fail-closed。
- **IS 与平台**：IS 消费协议 v20 删除内置第 6 条外部咨询并重排编号（build 92）；`ESISRefinement.swift` 拆成职责文件（build 93，行为不变）；产品证据桥与 review-entry 证据状态表。
- **测试与 CI**：CI 的 macOS 车道跑在 GitHub 托管 **`xcode-27`** runner 上（5 个 job 的 `runs-on: xcode-27`）；该标签车位紧张时 job 排队满 15 分钟会被 GitHub 标 `cancelled`（不是测试失败），`gh run rerun --failed` 重跑到获配即可；push CI 全绿。

规则版本仍为 v4；schema 版本 75。细节与**未证明的边界**见 [发布说明](docs/releases/RELEASE_NOTES_v2.2.8.md)
第三十二节与 [`PACK_v2.2.8-build94_20270102.md`](docs/releases/PACK_v2.2.8-build94_20270102.md)。

## 本版未包含

- Developer ID 签名与公证：本机没有相应凭据，发布件是 ad-hoc 签名，离线可分发的
  免 Gatekeeper 安装未做。
- 全新机器上的零配置首启：本机已验证 Release 构建、签名、结构与可执行文件路径擦除；
  未在换机、首启向导与第三方环境上复验。
- Windows / Linux 桌面外壳已落地（macOS 的 App 壳仍依赖 AppKit / SwiftUI，不在两条车道内）。
  外壳形状（2026-12-15 定）：**Windows 与 macOS 同形——托盘 + 设置窗口，无浏览器页面**
  （宿主 `/ui` 已删除）。`Packages/VeriCarryTray` + `vericarry-tray` 随 cross-platform 车道编译，
  Windows 行同时出包（`vericarry-tray.exe` + `vericarry-server.exe` + 运行时 DLL）。
  Linux 托盘（StatusNotifierItem + DBusMenu，D-Bus 会话总线）已随同一 target 落在
  `LinuxTray`，CI 用假会话总线测协议、用 `dbus-run-session` 测真实 libdbus 握手，
  同一条车道出包 `VeriCarry-linux-x64.tar.gz`（可执行体 + 运行时库，runpath 钉在包目录）。
  在 Ubuntu 24.04 GNOME 桌面会话里已验：向真实 watcher 注册、菜单布局、`dbusmenu` 点击退出并
  停掉子宿主；尚未取证的是人工鼠标点击与面板图标视觉外观。
  两条车道已补：设置窗可安装引擎、下载模型（`vericarry-server --install-model <url>`）、
  按目录一键采集（`vericarry-server --collect`）、DPAPI / libsecret 凭据后端、开机自启、
  Windows NSIS 安装器与 Linux deb / rpm 安装器；仍缺 GGUF 分支与更新检查。
  见 `docs/decisions/ADR_PORTABLE_SHELL_20261215.md`。
- 流式失败轮顺序修复的现场复现：本机 5 次运行都没有触发原竞态，证据是 CI 转绿。
- 构建 68 两处修复与多模态保留没有装机件上的真实流量读数：证据是隔离车道（157/0、50/0、7/0）、单测与代码读数，未用真模型/真图片对装机件各发一次请求。
