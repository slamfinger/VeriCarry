# VeriCarry v2.2.8 (build 78) 打包记录

**性质**：本轮打包与本机实机验证的读数，不是推断。每条写明已证/未证。

**状态**：`main` 上的发布构建记录。**打包时点** `main` 在 `667088e7`
（`chore(release): bump build to 78`），其父 `70ccc788`。本次同窗发版：tag `v2.2.8-78`，
GitHub Release 资产见 `RELEASE.md`。当前发布状态一律以 git 历史、远端与 `RELEASE.md` 为准。

## 产物

| 项 | 值 |
| --- | --- |
| DMG | `VeriCarry-v2.2.8-78-c03b8955.dmg` |
| 大小 | 23,647,237 bytes |
| DMG SHA-256 | `33b817bd1c1f7c1b5b3f4d23ff3674cb75e222f5b769adafddacc31906dd14f8` |
| 版本 | CFBundleShortVersionString 2.2.8 / CFBundleVersion 78 |
| DMG 内可执行文件 SHA-256 | `c03b895524d7c9b228c47dd75034965e054614fdb4c8482a7f0d7308696ca33e`（擦除路径并 adhoc 重签后，与文件名 8 位一致） |
| 签名 | adhoc（flags=0x2(adhoc)；TeamIdentifier 未设置），未公证 |
| 包内文件 | 24 个，不含 sqlite / jsonl / log |

## 源码身份

- 分支 `main`，打包基点 `667088e7`（build 77 的 tag `v2.2.8-77` 之后 2 个提交）：

  | commit | 内容 |
  | --- | --- |
  | `70ccc788` | 应用 build 77 的审核补丁（Claude Code 对 v2.2.8-75..77 的审核，`fix_v2.2.8-build77.patch`）并收紧消费契约的 Host 授权：`is/object` 单次读取 `objectRow` 并拿同一份字节做 byteSize + sha256 校验；读错误分级只把字节/地址失配、摘要失配判 409（`MIGRATED_LEGACY` 的 "not verifiable" 从 409 改 500 读失败）；`ConsumptionContractAddress` 先过 RFC 3986 authority 门（ASCII host、端口 1…65535、IPv6 字面量形状、拒绝空白/userinfo/路径/控制字符），非法 Host 不改写「地址前缀」；`cloudOutboundBody` 增加 `origin:`，`TurnLifecycle` 与 `prepareInfoTurn`（含 chat / responses 的流式、非流式调用点）传 `isTLS`；`lanListenerPort(65535)` fail-closed 为 0 而非回绕 65534；CI 的 core_files 派生清单与两处 P0/P1 `-only-testing` 加入 `ConsumptionContractRendererTests`；文档「只读一次」改「单次读取」 |
  | `667088e7` | `chore(release): bump build to 78`（`CURRENT_PROJECT_VERSION` 77 → 78，`MARKETING_VERSION` 仍 2.2.8） |

## 已验证（本机）

- **打包**：`tools/make_release_dmg.sh`（自建 Release，`ENABLE_CODE_COVERAGE=NO`）退出 0；
  `redact_binary_paths.py` 等长擦除 `size 74,800,352 -> 74,800,352`（家目录前缀与用户名各
  3,188 处），`leftover forbidden literals: none`，随后 adhoc 重签；`hdiutil verify` → `checksum of
  "…VeriCarry-v2.2.8-78-c03b8955.dmg" is VALID`；卷内 version/build `2.2.8` / `78`；卷内可执行
  SHA-256 `c03b8955…6ca33e`（与文件名 8 位一致）；包内 `VeriCarry.app` 24 个文件，
  sqlite / jsonl / log 0 个；签名 adhoc、TeamIdentifier 未设置。
- **装机**：`tools/install_dmg.sh VeriCarry-v2.2.8-78-c03b8955.dmg` → `卷内: v2.2.8 (78) c03b8955`，
  `已装 v2.2.8 (78) c03b8955 并已启动；旧包留在 /Applications/VeriCarry.app.bak-20261229-213453`。
  落位后：`CFBundleVersion` 78，可执行 SHA-256 前缀 `c03b895524d7c9b2`，PID 90706；
  trace `[READY] http://127.0.0.1:8000/v1 host=informationSpace`（21:34:54.953）；
  `GET /health` → 200，`GET /v1/models` → 200（28 个模型名）；`GET /v1/vericarry/is/status` → 200
  （schema_version 69、schema_match true、preflight.ok true、corrupt_objects 0、dangling_references 0）。
- **装机件 78 的 `is/object`**：`GET /v1/vericarry/is/object?id=object:6b8d727d…7384` → 200
  （`verified: true`）；不存在的 id → 404 `OBJECT_NOT_FOUND`。
- **单测（本机）**：VeriCarryRuntime contract 隔离源目标 781 tests / 0 failures（21:24:11）；
  `xcodebuild build-for-testing`（P0/P1 选择）`TEST BUILD SUCCEEDED`。应用内隔离套件 107 tests /
  0 failures（`build78-patch2`），但 runner 的 noninterference 审计因当时有装机实例存活（对真实根的
  3 处写入不能归因测试宿主）判 false——以 CI 的隔离车道为准。
- **CI**：push run [`52531517710`](https://github.com/slamfinger/VeriCarry/actions/runs/52531517710)
  （head `667088e7`）completed success（attempt 2：12 success + 1 skipped；attempt 1 的
  `LOCALB core package tests` 与 `Transcript collection package (macos-26)` 两条 hosted runner
  未获配 cancelled，`gh run rerun --failed` 后 attempt 2 全绿）。release 事件 run 与便携资产见 Release 页。

## 未证 / 边界

- Windows / Linux 便携资产由 `release: published` 车道上产，本记录不含它们的读数。
- 未在装机件 78 上发真模型请求；本轮改动由 CI 与隔离测试覆盖。
- ad-hoc 签名、未公证；首次打开需在「系统设置 → 隐私与安全性」放行。
- `is/object` 损坏行 409 与 `MIGRATED_LEGACY` 500 的回归测试只有单测/现有 E2E，无新加的端到端坏行用例。
