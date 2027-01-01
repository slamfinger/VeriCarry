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
构建（42–47、49、57–60、63–65、76、79–90）只在本机用于验证、从未发布。

| 项 | 值 |
| --- | --- |
| Release | [VeriCarry v2.2.8 (91)](https://github.com/slamfinger/VeriCarry/releases/tag/v2.2.8-91)（Latest） |
| tag | `v2.2.8-91` |
| 文件 | `VeriCarry-v2.2.8-91-48411f86.dmg` |
| 大小 | 23,928,270 bytes |
| DMG SHA-256 | `7628e0b7ad2a53f77798eb79dff363c22aedae0f7f3f05a38f3da89c7826ba3c` |
| 可执行文件 SHA-256 | `48411f86ad65332cf3367e4a557a126e01526a486b995c793593c7b182bb6351` |
| 版本字段 | `MARKETING_VERSION = 2.2.8`，`CURRENT_PROJECT_VERSION = 91` |
| 签名 | ad-hoc，未公证。首次打开需在「系统设置 → 隐私与安全性」放行 |
| 平台 | Apple Silicon，macOS 26.4 及以上 |
| 便携包 | 同一 Release 下另附 `VeriCarry-v2.2.8-91-win-x64.zip`、`VeriCarry-v2.2.8-91-linux-x64.tar.gz`、`vericarry_2.2.8-91_x64-setup.exe`、`vericarry_2.2.8-91_amd64.deb`、`vericarry-2.2.8-91.x86_64.rpm` 与 `VeriCarry-v2.2.8-91-SHA256SUMS.txt`（Open Source CI 跨平台车道在发布后上产；zip/tar.gz 解压即用，Windows 安装器按用户安装免管理员，deb 用 `sudo dpkg -i` 安装，rpm 用 `sudo dnf install ./vericarry-2.2.8-91.x86_64.rpm` 安装） |

## 安装形态

打开 DMG，把 `VeriCarry.app` 拖入 `Applications`。首次运行进入向导：建立外部工作目录、
检测或按上游最新构建 llama.cpp、按需自举 `hf`、在 `~/.vericarry` 根写出 `config.json`。

覆盖安装会重新进入首启向导，但不动 `~/.vericarry` 下的库与配置——升级不重置信息空间。
DMG 内 `VeriCarry.app` 共 24 个文件，不含任何 sqlite / jsonl / log。

## 这一版是什么

构建 91 是构建 78 之后的下一个发布构建：IS 知识重构（`/is-refine`）落地（schema v75）＋一轮护栏收缩与 CI 收口。

- **IS 知识重构（`/is-refine`）**：会话切到重构协议后，模型按 `isrefine prompt` 的房间规则块把问答流水打散重组为核心主题与依据边；`ESISRefinement` 护栏校验（每个节点锚到引用原文，结论要有依据链，旧节点逐个 retain / update / merge / split / retire）；`isrefine` CLI 走 `begin → rooms → prompt → apply → finish`，换代时旧库留 backup 并用 store 指纹拒绝在库已增长时收尾；`sweep` 只按 7 天保留窗清 per-request 行。`ISRefineDaily` 每天 22:00 窗口且空闲时触发一次增量。
- **消费契约的 authority 护栏收缩**：手写的 IPv6 / IPv4 文法解析换成行安全形状检查（空白 / 控制字符 / `@` / 路径 / 未加括号的冒号 / 端口 1…65535）；LAN 节点 `apiPort` 65535 在配置边界就被拒绝（它没有相邻 TLS 端口），`AppConfig` 不再拼 `:0` 地址。
- **迁移与平台**：v70 / v71 迁移自带 `space_turns` DDL（空库上 inbox 视图有依赖表，Linux 的 SQLite 3.45 不再被 `foreign_key_check` 中断 v71）；`isrefine` 补 `WinSDK` 的 `stderr` / `exit` 垫片，Windows 车道能编译。
- **测试与 CI**：摘要测试、smoke 引擎窗口（4096）、gap 测试收口；push CI 全绿。

规则版本仍为 v4；schema 版本 75。细节与**未证明的边界**见 [发布说明](docs/releases/RELEASE_NOTES_v2.2.8.md)
第三十一节与 [`PACK_v2.2.8-build91_20270101.md`](docs/releases/PACK_v2.2.8-build91_20270101.md)。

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
