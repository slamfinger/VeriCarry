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
构建（42–47、49、57–60、63–65）只在本机用于验证、从未发布。

| 项 | 值 |
| --- | --- |
| Release | [VeriCarry v2.2.8 (75)](https://github.com/slamfinger/VeriCarry/releases/tag/v2.2.8-75)（Latest） |
| tag | `v2.2.8-75` |
| 文件 | `VeriCarry-v2.2.8-75-4bae94ec.dmg` |
| 大小 | 23,643,011 bytes |
| DMG SHA-256 | `8edb580c5b6a0dcde9badb86b87146dae6728df295ca8c6c0108581e44637e24` |
| 可执行文件 SHA-256 | `4bae94ecc2ba07ed94db4ff1bf79f685d27def2ad14a2344877c4f6efd2155de` |
| 版本字段 | `MARKETING_VERSION = 2.2.8`，`CURRENT_PROJECT_VERSION = 75` |
| 签名 | ad-hoc，未公证。首次打开需在「系统设置 → 隐私与安全性」放行 |
| 平台 | Apple Silicon，macOS 26.4 及以上 |
| 便携包 | 同一 Release 下另附 `VeriCarry-v2.2.8-75-win-x64.zip`、`VeriCarry-v2.2.8-75-linux-x64.tar.gz`、`vericarry_2.2.8-75_x64-setup.exe`、`vericarry_2.2.8-75_amd64.deb`、`vericarry-2.2.8-75.x86_64.rpm` 与 `VeriCarry-v2.2.8-75-SHA256SUMS.txt`（Open Source CI 跨平台车道在发布后上产；zip/tar.gz 解压即用，Windows 安装器按用户安装免管理员，deb 用 `sudo dpkg -i` 安装，rpm 用 `sudo dnf install ./vericarry-2.2.8-75.x86_64.rpm` 安装） |

## 安装形态

打开 DMG，把 `VeriCarry.app` 拖入 `Applications`。首次运行进入向导：建立外部工作目录、
检测或按上游最新构建 llama.cpp、按需自举 `hf`、在 `~/.vericarry` 根写出 `config.json`。

覆盖安装会重新进入首启向导，但不动 `~/.vericarry` 下的库与配置——升级不重置信息空间。
DMG 内 `VeriCarry.app` 共 24 个文件，不含任何 sqlite / jsonl / log。

## 这一版是什么

构建 75 是构建 69 之后的第一个发布构建，包含三条线：

- **云端 API 多协议 + 别名**：路由表按 `(wire, model)` 存，同一个模型 id 可同时挂
  `responses` 与 `anthropic`；新增可选 `alias` 字段，客户端填的模型名（如 Claude Code 的
  Model ID）路由到 profile 的上游模型名；硬编码 wire 不匹配 400 改成按路由表列出实际 wire。
- **Claude Code（`/v1/messages`）适配**：`role:"system"` 入站、IS 注入、digest 前缀替换、
  工具腿折叠、出站回写；两条 wire 的答案复用；压缩后数组重建（`[REBUILD]`）；压缩请求由
  IS 直接回答（`[COMPACT_ANSWER] … model_calls=0`）且不写轮次；摘要前署名声明、2.1.358 的
  `/compact` 文本前导都能认。
- **构建 70 段的另一窗改动**：撤除 `/v1/responses` 自造的续接/消费扩展字段与三条头前拒绝
  终端；若干流式/协议修正（Anthropic `stop_reason` 映射、心跳在终端帧前停、chat 流模型名、
  digest 把 `input_text`/`output_text` 当文本、managed 保留 content 部件）。

规则版本仍为 v4。细节与**未证明的边界**见 [发布说明](docs/releases/RELEASE_NOTES_v2.2.8.md)
第二十八节与 [`PACK_v2.2.8-build75_20261228.md`](docs/releases/PACK_v2.2.8-build75_20261228.md)。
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
