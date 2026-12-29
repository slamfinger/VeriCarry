# VeriCarry v2.2.8 (build 76) 打包记录

**性质**：本轮打包与本机实机验证的读数，不是推断。每条写明已证/未证。

**状态**：`main` 上的本机候选构建记录。**打包时点** `main` 在 `54b0f7a1`
（`chore(release): bump build to 76`），其前 `a35af8cd`。打包时点**未发版**
（未打 tag、未建 GitHub Release）；当前发布状态一律以 git 历史、远端与 `RELEASE.md` 为准。

## 产物

| 项 | 值 |
| --- | --- |
| DMG | `VeriCarry-v2.2.8-76-b82a324a.dmg` |
| 大小 | 23,641,210 bytes |
| DMG SHA-256 | `432d1b77b1a55487303bf38867913011defc9a50766555f692abcedd766aae79` |
| 版本 | CFBundleShortVersionString 2.2.8 / CFBundleVersion 76 |
| DMG 内可执行文件 SHA-256 | `b82a324a41252a207fb7b66317b2dd31ba8af30210a1aaba5367d6b0630b7f39`（擦除路径并 adhoc 重签后，与文件名 8 位一致） |
| 签名 | adhoc（flags=0x2(adhoc)；TeamIdentifier 未设置），未公证 |
| 包内文件 | 24 个，不含 sqlite / jsonl / log |

## 源码身份

- 分支 `main`，打包基点 `a35af8cd`（build 75 之后 5 个提交），bump 为 `54b0f7a1`：

  | commit | 内容 |
  | --- | --- |
  | `f1532cff` | ES/IS 读路径（第二十二轮审核）：notes `kind` 白名单（brief/contract/digest）；`vericarryReadFailure` 只把 byte/address、digest 失配判 409、其余 500；`is/object` 单次 `readObject` 并校验所返回字节；`currentProjectNotes` 同 kind 的 `NOT EXISTS` 与 `@` 边界前缀；`vericarry_is_settlement` 非 UTF-8 走 `encoding` + base64 回退 |
  | `44ee5622` | LAN 模式恢复 loopback 明文 owner 入口：配置端口（8000）只绑 127.0.0.1 明文，TLS 移到相邻端口（8001）；消费协议「地址前缀」按请求 origin 改写 |
  | `bff6bafd` | LOCALB 兼容 SimiGo 改名前的签名密钥（`com.simigo.localb-production-signer`，含 hex 文本形式）与 journal 的 `SIMIGO_…` 哈希域 |
  | `4bc212fe` | TLS 上已注册 Client Bearer 的 `client_id` 直接授权 IS 消费路由（`informationRead` / `srsWrite` / `inference`），不再要求 LOCALB 证明；`.branchControl`、owner-only 路由、未注册/撤销 token 仍不放行 |
  | `a35af8cd` | 删除无路由的 `HTTPServerExecutionStateTools.swift`（`vericarry_es_list/begin/fail/discard`）、`runInfoTool` 四名字分派与 Package.swift 行；测试 `beginMCPState()` 直接写 `ESISDatabase.recordExecutionState`；settle 的「call vericarry_es_begin first」文案改为「omit state_id so es/settle mints one」 |
  | `54b0f7a1` | `chore(release): bump build to 76`（`CURRENT_PROJECT_VERSION` 75 → 76，`MARKETING_VERSION` 仍 2.2.8） |

**后续变更**（2026-12-29，`ca0e33d8`）：本文件是 build 76 打包时点的快照，下方「LAN / TLS 实证」
中的 TLS + Bearer 成功读数也属于该历史状态。此后「TLS 上注册 Client Bearer 免 LOCALB 证明」的
豁免已删除：注册 Bearer 只用于校验凭证并确定 `client_id` 命名空间，TLS 上受保护路由仍须通过
对应权限的 LOCALB challenge/proof 校验（只带有效 Bearer、缺 proof 头 → 401
`LOCALB_CLIENT_PROOF_MISSING`；owner-only 路由先 403 `SIMGIO_ROUTE_REQUIRES_OWNER_IDENTITY`）。

## 已验证（本机）

- **清单 / 门**：`python3 tools/release_manifest.py check` → `PASS: release manifest complete --
  778 input(s), 7 exclusion record(s), 785 candidate(s) accounted`。
- **隔离测试（同源代码，a35af8cd）**：
  - `CrossPathSettlementIdentityHTTPTests` — 5 tests / 0 failures（隔离根 r31，`isolated_tests_r31.log`）
  - `InformationSpaceHostE2ETests` — 3 tests / 0 failures（隔离根 r31）
- **打包核对**：`tools/make_release_dmg.sh` 退出 0；`redact_binary_paths.py` 等长擦除
  `size 74,797,856 -> 74,797,856`，`leftover forbidden literals: none`，随后 adhoc 重签；
  `hdiutil verify` → `checksum of "…VeriCarry-v2.2.8-76-b82a324a.dmg" is VALID`；
  卷内 version/build `2.2.8` / `76`；卷内可执行 SHA-256 `b82a324a…0b7f39`（与文件名 8 位一致）；
  包内 `VeriCarry.app` 24 个文件，sqlite / jsonl / log 0 个。
- **装机**：`tools/install_dmg.sh VeriCarry-v2.2.8-76-b82a324a.dmg` → 读回
  `卷内: v2.2.8 (76) b82a324a`，`已装 v2.2.8 (76) b82a324a 并已启动；旧包留在
  /Applications/VeriCarry.app.bak-20261228-193346`。落位后：`CFBundleVersion` 76，
  可执行 SHA-256 前缀 `b82a324a41252a20`，PID 65870；
  trace `ℹ️ [READY] http://127.0.0.1:8000/v1 host=informationSpace`（19:33:47）；
  `GET /health` → 200，`GET /v1/models` → 200。
- **IS 读路径实证（装机件 76，loopback owner）**：
  - `POST /v1/vericarry/search {"query":"IS 消费协议","limit":2}` → 200 `settled`，命中
    `note:contract:B2AA6225-…`。
  - `GET /v1/vericarry/notes?kind=status@owner` → **400** `kind must be one of brief, contract, digest`；
    `?kind=brief` → 200（白名单生效）。
  - `GET /v1/vericarry/is/settlement?id=183F755F-…` → 200 `validity=valid`、`encoding=utf8`、
    `payload_size=3955`；其 `payload_object_id` 对应的
    `GET /v1/vericarry/is/object?id=object:88ef6048…` → 200 `verified=true`；
    不存在的 object id → 404 `OBJECT_NOT_FOUND`。
- **Claude Code（本机真流量）**：CLI 2.1.358（`ANTHROPIC_BASE_URL=http://127.0.0.1:8000`）
  `claude -p "只回复两个字：收到"` → 输出 `收到`；trace（session `a7194218-…`）：
  `[IS] contextInject … bytes=4491 candidateBytes=4491 replay=0`、
  `[DIGEST_PREFIX] … mode=is_only reason=no_anchorable_client_history`、
  `[CLOUD_OUTBOUND] wire=anthropic changed=1/3`、`[ADMIT] … endpoint=anthropic model=claude-sonnet-5`、
  `[SETTLE_SKIP] wire=anthropic reason=tool_leg`。
- **LAN / TLS 实证（装机件 76，隔离根 e2e4：`VERICARRY_HOST=0.0.0.0 VERICARRY_PORT=18000`）**：

  | 请求 | 结果 |
  | --- | --- |
  | `http://127.0.0.1:18000/health` | 200 |
  | `http://192.168.50.55:18000/health` | refused（明文只绑 loopback） |
  | `https://192.168.50.55:18001/health` | 200，头 `X-VeriCarry-Protection: localb-tls` |
  | `POST http://127.0.0.1:18000/v1/vericarry/clients` | 201，`client_id=ba02f8a2…` |
  | `POST https://…:18001/v1/vericarry/search` + Bearer | 200 `settled`（client 命名空间，`empty_reason=no_index`） |
  | `POST …/v1/vericarry/es/consume` + Bearer | 200 `status=miss`，`client_identity_id=ba02f8a2…` |
  | `POST …/v1/vericarry/es/settle` + Bearer | 200，`settlement_id=C9CB3F77-F9C3-49F3-9263-A309538D99B1`，`validity=valid` |
  | `POST …/v1/vericarry/chats/rounds` + Bearer | 200，`message_ids=[3,4]`，turn 1 |
  | `GET …/v1/vericarry/is/object` + Bearer | 403 `SIMGIO_ROUTE_REQUIRES_OWNER_IDENTITY` |
  | `POST …/v1/vericarry/search` 无凭证 | 401 |

## 未证 / 边界

- **未发版**：未打 tag、未建 GitHub Release、未产 win/linux 便携资产。
- CI：push run `52285630687`（head `a35af8cd`）在打包时仍 `queued`；本轮未等全绿。
- LAN 实证跑在从 e2e3 复制的隔离根上（`work/e2e4`），不是生产配置（生产为 localhost 模式，
  8000 只服务 loopback）；没有改生产 `APIListenMode`。
- 真模型实证走云端 `anthropic` 线（百炼 `deepseek-v4.1-flash-1214`，路由表 model `claude-sonnet-5`）；
  本机 MLX / GGUF 本轮未发真模型请求。
- ad-hoc 签名、未公证；未做全新机器零配置首启。
