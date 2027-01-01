# VeriCarry v2.2.8 (93) 打包与装机记录

**日期**：2027-01-01。**状态**：仅本机构建 / 装机，**未发 GitHub Release**（Latest 仍是 91）。

## 身份

| 项 | 值 |
|---|---|
| 代码基线 | `main` @ `3f3d7597`（bump build to 93；父 `5009e8ca`，ESISRefinement 拆分） |
| 版本字段 | `MARKETING_VERSION = 2.2.8`，`CURRENT_PROJECT_VERSION = 93` |
| 构建 | `tools/make_release_dmg.sh` 自建 Release（`ENABLE_CODE_COVERAGE=NO CLANG_COVERAGE_MAPPING=NO`），无覆盖率插桩；打包期 `redact_binary_paths.py` 擦除 3,222 处 `/Users/` 与 3,222 处 `mr.simi`（长度不变），adhoc 重签 |
| DMG | `VeriCarry-v2.2.8-93-303d436d.dmg`，23,943,094 bytes，sha256 `9253be8d28704506f57ffe36586f7e478292b69b71f7b0e4eda114e8d873bb39`（`hdiutil verify` VALID） |
| 可执行文件 | `303d436d63cb79ab273558726a48e666ce5b460e0cd53ac4f9d4adf51cf86034`（DMG 卷内与 `/Applications/VeriCarry.app` 落位后同一 hash） |
| 装机 | 旧 92 版退出并移走；DMG 卷内 `VeriCarry.app` 拷入 `/Applications`（`CFBundleVersion=93`） |

## 装机后核对（对回环 8000，live 根）

- 进程 `/Applications/VeriCarry.app/Contents/MacOS/VeriCarry` 运行中；`GET /v1/models` 200。
- `GET /v1/vericarry/env`：`localb=operational`、`schema_version=75`、数据库 `available=true`。
- `GET /v1/vericarry/is/status`：`objects=1238`、`settlement_summaries=8`、`turn_digests=11`、`corrupt_objects=0`、`dangling_references=0`、`declared_schema_version=75`、`schema_match=true`、`deep_verified=false`。

## 未证 / 边界

- **build 93 装机件未发真模型请求**（本记录只做健康检查；真机读数见三层统一实验的记录，届时另记）。
- 未发 Release、未做 Windows / Linux 便携资产（本轮不在范围内）。
- 93 只比 92 多：ESISRefinement 文件拆分（行为不变，合同测试 836/0）+ 构建号 + 证据桥文档；`previous_es_state_id` 等续接扩展字段仍为撤除状态。
