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
| Release | [VeriCarry v2.2.8 (67)](https://github.com/slamfinger/VeriCarry/releases/tag/v2.2.8-67)（Latest） |
| tag | `v2.2.8-67` |
| 文件 | `VeriCarry-v2.2.8-67-214dd0f8.dmg` |
| 大小 | 23,692,927 bytes |
| DMG SHA-256 | `53db7e112214e5deeee62f0755886b7df589e74bbf1ec4f81d3f351b6f7183a8` |
| 可执行文件 SHA-256 | `214dd0f84c5ded0140315375635b80e0269ebe5d2a3795b33b68e72ecb5855d2` |
| 版本字段 | `MARKETING_VERSION = 2.2.8`，`CURRENT_PROJECT_VERSION = 67` |
| 签名 | ad-hoc，未公证。首次打开需在「系统设置 → 隐私与安全性」放行 |
| 平台 | Apple Silicon，macOS 26.4 及以上 |
| 便携包 | 同一 Release 下另附 `VeriCarry-v2.2.8-67-win-x64.zip`、`VeriCarry-v2.2.8-67-linux-x64.tar.gz`、`vericarry_2.2.8-67_x64-setup.exe`、`vericarry_2.2.8-67_amd64.deb`、`vericarry-2.2.8-67.x86_64.rpm` 与 `VeriCarry-v2.2.8-67-SHA256SUMS.txt`（Open Source CI 跨平台车道的构建；zip/tar.gz 解压即用，Windows 安装器按用户安装免管理员，deb 用 `sudo dpkg -i` 安装，rpm 用 `sudo dnf install ./vericarry-2.2.8-67.x86_64.rpm` 安装） |

## 安装形态

打开 DMG，把 `VeriCarry.app` 拖入 `Applications`。首次运行进入向导：建立外部工作目录、
检测或按上游最新构建 llama.cpp、按需自举 `hf`、在 `~/.vericarry` 根写出 `config.json`。

覆盖安装会重新进入首启向导，但不动 `~/.vericarry` 下的库与配置——升级不重置信息空间。
DMG 内 `VeriCarry.app` 共 24 个文件，不含任何 sqlite / jsonl / log。

## 这一版是什么

构建 67 是构建 66 之后发布的增量版本，只有一件行为改动：**一次性建库 v69，1–69 迁移
阶梯退役**（owner 裁定 2026-12-27：只有本机一个数据库、已在 schema 69，无外部 pre-69
库需要升级）。新库从阶梯终态逐字捕获的现行 schema 单事务一次性建成（FK 收口检查）；
旧于 69 的库被明确拒绝（`migrationMismatch`，不静默重建、不部分升级）；旧二进制遇到
新库先判 ahead 只读兼容、不再先 VACUUM。删阶梯前做了三方等价性对比（旧阶梯实跑 ==
一次性建库，逐字节一致），产品对象黄金指纹钉入测试。根包全量 947/947（隔离契约 778，
逐版本升级测试随阶梯退役、新增基线钉扎 4 条）。构建 66 含的全部命名空间与输入边界
修复仍在包内。规则版本仍为 v4，trace 的 `rule=` 仍读作 `v4`。
细节与**未证明的边界**在 [发布说明](docs/releases/RELEASE_NOTES_v2.2.8.md) 里（第二十五节），不在本文复述。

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
