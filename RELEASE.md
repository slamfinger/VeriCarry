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
| Release | [VeriCarry v2.2.8 (66)](https://github.com/slamfinger/VeriCarry/releases/tag/v2.2.8-66)（Latest） |
| tag | `v2.2.8-66` |
| 文件 | `VeriCarry-v2.2.8-66-eae5b808.dmg` |
| 大小 | 23,780,054 bytes |
| DMG SHA-256 | `f28bba6f45833c082813fcf0528a24e196cd14b2e377695c1f481d074bfc7ff2` |
| 可执行文件 SHA-256 | `eae5b808d1be3a48490d2efe3ed0837980ff856a4f953d2f07f93a821823d4b9` |
| 版本字段 | `MARKETING_VERSION = 2.2.8`，`CURRENT_PROJECT_VERSION = 66` |
| 签名 | ad-hoc，未公证。首次打开需在「系统设置 → 隐私与安全性」放行 |
| 平台 | Apple Silicon，macOS 26.4 及以上 |
| 便携包 | 同一 Release 下另附 `VeriCarry-v2.2.8-66-win-x64.zip`、`VeriCarry-v2.2.8-66-linux-x64.tar.gz`、`vericarry_2.2.8-66_x64-setup.exe`、`vericarry_2.2.8-66_amd64.deb`、`vericarry-2.2.8-66.x86_64.rpm` 与 `VeriCarry-v2.2.8-66-SHA256SUMS.txt`（Open Source CI 跨平台车道的构建；zip/tar.gz 解压即用，Windows 安装器按用户安装免管理员，deb 用 `sudo dpkg -i` 安装，rpm 用 `sudo dnf install ./vericarry-2.2.8-66.x86_64.rpm` 安装） |

## 安装形态

打开 DMG，把 `VeriCarry.app` 拖入 `Applications`。首次运行进入向导：建立外部工作目录、
检测或按上游最新构建 llama.cpp、按需自举 `hf`、在 `~/.vericarry` 根写出 `config.json`。

覆盖安装会重新进入首启向导，但不动 `~/.vericarry` 下的库与配置——升级不重置信息空间。
DMG 内 `VeriCarry.app` 共 24 个文件，不含任何 sqlite / jsonl / log。

## 这一版是什么

构建 66 是构建 62 之后发布的增量版本（63–65 是本机候选，从未发布；62 仍是上一发布）。
四处消费协议的命名空间与输入边界修复（第十五/十六轮 gpt-6-luna 审核采纳项）：
note_id 前缀读按调用方命名空间过滤（注册 Client 此前可凭 8 位前缀读 owner/他 Client 的
note 全文；owner 保留 legacy 无 scope 行的兼容）；reconcile 非空坏 body 拒绝并 400
（此前静默按默认全量执行回 200）；聊天工具桥恢复 Client 会话命名空间前缀（MCP 门面删除时
丢失的规则——注册 Client 此前可写 owner 会话轮次、更正 owner 聊天行）；chat multipart
relay 的契约挂载补 marker 幂等守卫（此前可累积重复契约）。新增 5 个测试类 31 条；
隔离契约包 796/796、根包全量 893/893、CI 三平台全绿。构建 62 含的全部改动（结算依赖
前缀按字符、闭包有序、依赖上界 256 等）仍在包内。规则版本仍为 v4，trace 的 `rule=` 仍读作 `v4`。
细节与**未证明的边界**在 [发布说明](docs/releases/RELEASE_NOTES_v2.2.8.md) 里（第二十四节），不在本文复述。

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
