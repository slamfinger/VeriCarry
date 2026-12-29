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
构建（42–47、49、57–60、63–65、76）只在本机用于验证、从未发布。

| 项 | 值 |
| --- | --- |
| Release | [VeriCarry v2.2.8 (77)](https://github.com/slamfinger/VeriCarry/releases/tag/v2.2.8-77)（Latest） |
| tag | `v2.2.8-77` |
| 文件 | `VeriCarry-v2.2.8-77-56f55c67.dmg` |
| 大小 | 23,644,431 bytes |
| DMG SHA-256 | `883d2ea47326a727fd7f2a419d1293e65ec5d6aa5454b46a29ecc4d6f06d2fec` |
| 可执行文件 SHA-256 | `56f55c672a73a70268aac8e704f9d6817780f215f21338c828318a01f89946be` |
| 版本字段 | `MARKETING_VERSION = 2.2.8`，`CURRENT_PROJECT_VERSION = 77` |
| 签名 | ad-hoc，未公证。首次打开需在「系统设置 → 隐私与安全性」放行 |
| 平台 | Apple Silicon，macOS 26.4 及以上 |
| 便携包 | 同一 Release 下另附 `VeriCarry-v2.2.8-77-win-x64.zip`、`VeriCarry-v2.2.8-77-linux-x64.tar.gz`、`vericarry_2.2.8-77_x64-setup.exe`、`vericarry_2.2.8-77_amd64.deb`、`vericarry-2.2.8-77.x86_64.rpm` 与 `VeriCarry-v2.2.8-77-SHA256SUMS.txt`（Open Source CI 跨平台车道在发布后上产；zip/tar.gz 解压即用，Windows 安装器按用户安装免管理员，deb 用 `sudo dpkg -i` 安装，rpm 用 `sudo dnf install ./vericarry-2.2.8-77.x86_64.rpm` 安装） |

## 安装形态

打开 DMG，把 `VeriCarry.app` 拖入 `Applications`。首次运行进入向导：建立外部工作目录、
检测或按上游最新构建 llama.cpp、按需自举 `hf`、在 `~/.vericarry` 根写出 `config.json`。

覆盖安装会重新进入首启向导，但不动 `~/.vericarry` 下的库与配置——升级不重置信息空间。
DMG 内 `VeriCarry.app` 共 24 个文件，不含任何 sqlite / jsonl / log。

## 这一版是什么

构建 77 是构建 75 之后的下一个发布构建（构建 76 只在本机打包验证、未发布），包含四条线：

- **IS 读路径加固**：`notes?kind=` 加可读 kind 白名单（brief / contract / digest）并精确匹配；
  读错误分级（字节 / 地址 / 摘要失配 409，其余 500）；`is/object` 只读一次并按地址校验所返回
  的字节；supersede 查询按 kind 限定、前缀锚在 `@` 段边界；`is/settlement` 非 UTF-8 走
  `encoding` + base64 回退。
- **LAN 模式双入口**：配置端口（8000）只绑 127.0.0.1 明文 owner API（本机 Claude Code、桌面
  应用），TLS 挪到相邻的 8001（`https://<host>.local:8001/v1`）；消费契约的「地址前缀」按请求
  实际到达的 origin 改写。TLS 上受保护路由统一走 LOCALB challenge / proof；已注册 Client
  Bearer 只是身份（确定 client_id 命名空间），不是 LOCALB 证明的豁免（4bc212fe 加过的豁免
  已被 ca0e33d8 删除，5559a141 钉死缺 proof 头 → 401 `LOCALB_CLIENT_PROOF_MISSING`）。
- **LOCALB 改名兼容**：读改名前的 SimiGo 签名钥匙（`com.simigo.localb-production-signer`
  及 hex 文本形式）与 `SIMIGO_…` 哈希域的 journal。
- **云端 API / 协议与工具治理**：路由冲突留痕（`[CLOUD_ROUTE] conflict`）、probe 装全每条
  wire、Anthropic 流式 `message_start` 的 message 对象也带 vericarry 复用块；删掉无路由的
  execution-state 工具门（`vericarry_es_begin/fail/discard/list`）；tool governance 的
  REJECTED / RESULT / FAILED 三终态与孤儿扫描按终态判定、孤儿行带 call-time generationId。

规则版本仍为 v4。细节与**未证明的边界**见 [发布说明](docs/releases/RELEASE_NOTES_v2.2.8.md)
第二十九节与 [`PACK_v2.2.8-build77_20261229.md`](docs/releases/PACK_v2.2.8-build77_20261229.md)。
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
