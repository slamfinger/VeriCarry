# VeriCarry v2.2.8 (build 77) 打包记录

**性质**：本轮打包与本机实机验证的读数，不是推断。每条写明已证/未证。

**状态**：`main` 上的发布构建记录。**打包时点** `main` 在 `b1c5745e`
（`chore(release): bump build to 77`），其父 `fe354660`。本次同窗发版：tag `v2.2.8-77`，
GitHub Release 资产见 `RELEASE.md`。当前发布状态一律以 git 历史、远端与 `RELEASE.md` 为准。

## 产物

| 项 | 值 |
| --- | --- |
| DMG | `VeriCarry-v2.2.8-77-56f55c67.dmg` |
| 大小 | 23,644,431 bytes |
| DMG SHA-256 | `883d2ea47326a727fd7f2a419d1293e65ec5d6aa5454b46a29ecc4d6f06d2fec` |
| 版本 | CFBundleShortVersionString 2.2.8 / CFBundleVersion 77 |
| DMG 内可执行文件 SHA-256 | `56f55c672a73a70268aac8e704f9d6817780f215f21338c828318a01f89946be`（擦除路径并 adhoc 重签后，与文件名 8 位一致） |
| 签名 | adhoc（flags=0x2(adhoc)；TeamIdentifier 未设置），未公证 |
| 包内文件 | 24 个，不含 sqlite / jsonl / log |

## 源码身份

- 分支 `main`，打包基点 `b1c5745e`（build 75 的 tag `v2.2.8-75` 之后 19 个提交，含 bump 76 → 77）：

  | commit | 内容 |
  | --- | --- |
  | `70f1217f` | 云端路由同 `(wire, name)` 冲突留痕 `[CLOUD_ROUTE] conflict`；probe 给每个列出该名字的 profile 装路由；Anthropic 流式 `message_start` 的 message 对象也带 vericarry 复用块 |
  | `f1532cff` | IS 读路径：`notes?kind=` 白名单；读错误分级（字节/地址/摘要失配 409，其余 500）；`is/object` 单次读取并校验被服务的字节；supersede 查询按 kind 限定 + `@` 段边界；`is/settlement` 非 UTF-8 走 `encoding` + base64 |
  | `44ee5622` | LAN 模式：配置端口（8000）只绑 loopback 明文 owner API，TLS 挪到相邻 `lanListenerPort`（8001）；「地址前缀」按请求实际到达的 origin 改写 |
  | `bff6bafd` | 读改名前的 SimiGo 签名钥匙（`com.simigo.localb-production-signer`）与 `SIMIGO_…` 哈希域 journal |
  | `4bc212fe` | TLS 上已注册 Client Bearer 授权 IS 契约路由（后被 `ca0e33d8` 删除） |
  | `a35af8cd` | 删无路由的 execution-state 工具门（`vericarry_es_begin/fail/discard/list`）与 Package.swift 行；settle 文案改为「omit state_id so es/settle mints one」 |
  | `54b0f7a1` `187f0d97` | bump 76；build 76 打包记录（未发版） |
  | `c67f8dfd` | supersede 查询按 kind 限定（`headProjectNote` 同规则）；`VERICARRY_CORE_PACKAGE` 下补 `VeriCarryInferenceHost` import |
  | `1e768f2f` | tool governance：REJECTED / RESULT / FAILED 三终态 + 孤儿扫描按终态、孤儿行带 call-time generationId；PortableHost LAN 请求认证挂上 |
  | `cef7dd0c` | PortableHost LAN 分支从自己的 store 解析 checkpoint（keychain store 建在 hostDirectory 下）；PortableHostLANTests、ToolGovernanceTests |
  | `b9752f2d` `7cd11e7f` | 一次「删 LAN Client 路径」的提交与同窗回退（净效果 = 回到 `cef7dd0c` 形态） |
  | `ca0e33d8` | 删 LAN Client Bearer 豁免（`clientBearerPermissions` / `clientBearerSatisfies`）：TLS 受保护路由重新统一走 LOCALB proof 门 |
  | `5559a141` | `PortableHostLANTests` 钉死：已注册 Client Bearer 只算身份，缺 proof → 401 `LOCALB_CLIENT_PROOF_MISSING` |
  | `22a46413` `fe354660` | 文档：LAN Client Bearer 只是身份；build 76 记录补「豁免已删」 |
  | `b1c5745e` | `chore(release): bump build to 77`（`CURRENT_PROJECT_VERSION` 76 → 77，`MARKETING_VERSION` 仍 2.2.8） |

## 已验证（本机）

- **打包**：`tools/make_release_dmg.sh`（自建 Release，`ENABLE_CODE_COVERAGE=NO`）退出 0；
  `redact_binary_paths.py` 等长擦除 `size 74,799,088 -> 74,799,088`（家目录前缀与用户名各
  3,188 处），`leftover forbidden literals: none`，随后 adhoc 重签；`hdiutil verify` → `checksum of
  "…VeriCarry-v2.2.8-77-56f55c67.dmg" is VALID`；卷内 version/build `2.2.8` / `77`；卷内可执行
  SHA-256 `56f55c67…946be`（与文件名 8 位一致）；包内 `VeriCarry.app` 24 个文件，
  sqlite / jsonl / log 0 个。
- **装机**：`tools/install_dmg.sh VeriCarry-v2.2.8-77-56f55c67.dmg` → `卷内: v2.2.8 (77) 56f55c67`，
  `已装 v2.2.8 (77) 56f55c67 并已启动；旧包留在 /Applications/VeriCarry.app.bak-20261229-203624`。
  落位后：`CFBundleVersion` 77，可执行 SHA-256 前缀 `56f55c672a73a702`，PID 84445；
  trace `[READY] http://127.0.0.1:8000/v1 host=informationSpace`（20:36:25.721）；
  `GET /health` → 200，`GET /v1/models` → 200（28 个模型名）；`GET /v1/vericarry/is/status` → 200
  （schema_version 69、schema_match true、preflight.ok true、corrupt_objects 0、dangling_references 0）。
- **IS 读路径白名单（装机件 77）**：`GET /v1/vericarry/notes?kind=brief` → 200；
  `GET /v1/vericarry/notes?kind=status@owner` → 400 `INVALID_REQUEST`，
  detail `kind must be one of brief, contract, digest`。
- **CI**：push run [`52521680517`](https://github.com/slamfinger/VeriCarry/actions/runs/52521680517)
  （head `b1c5745e`）在本记录写入时 `queued`（部分 job 已 success）；上一提交 `fe354660` 的 push
  run [`52496960569`](https://github.com/slamfinger/VeriCarry/actions/runs/52496960569) 已
  completed success（12 success + 1 skipped；attempt 1 两条 xcode-27 车位未获配 cancelled，
  `gh run rerun --failed` 后 attempt 2 全绿）。release 事件 run 与便携资产见 `RELEASE.md` / Release 页。

## 未证 / 边界

- push run `52521680517` 未等完成；Windows/Linux 便携资产由 `release: published` 车道上产，
  本记录不含它们的读数。
- 未在装机件 77 上发真模型请求；本轮改动由 CI 与隔离测试覆盖。
- ad-hoc 签名、未公证；首次打开需在「系统设置 → 隐私与安全性」放行。
- build 76 的 LAN/TLS + Client Bearer 成功读数已不适用于 77（该豁免已被 `ca0e33d8` 删除）。
