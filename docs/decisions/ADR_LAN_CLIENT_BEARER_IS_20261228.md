# ADR：LAN 注册 Client Bearer 授权 IS 消费路由（2026-12-28）

**状态：生效。** Owner 2026-12-28 指令：本机和局域网的 Claude Code 客户端必须可访问及复用 IS。

## 决定

1. **TLS listener 上，注册 Client Bearer 即授权。** `Authorization: Bearer <token>` 被
   ingress 解析成 `client_id` 之后，`informationRead`、`srsWrite`、`inference` 三个权限的
   protected 路由不再要求 LOCALB proof-v2。读写仍落在该 `client_id` 自己的命名空间。
2. **不放松的东西。** `.branchControl` 仍然只认 LOCALB 证明；TLS 上没有凭证的回环 peer
   仍解析为 owner 并要求证明；owner-only 路由（`is/object`、`is/file`、`is/status`、
   `env`、`roots`、branch 等）对 Client 继续 `SIMGIO_ROUTE_REQUIRES_OWNER_IDENTITY`；
   未注册、已撤销的 token 仍在身份解析处 fail closed；非 TLS 的 LAN 暴露仍不存在。
3. **明文回环 owner 面不变**（Owner 裁定 2026-10-26）。

## 为什么

文档里的「路径 3：LAN 外部 Client」写着 TLS + `Authorization: Bearer <token>`，但
TLS 的 protected 路由当时还要求 LOCALB proof-v2，而 `srsWrite`（search / es/settle /
chats/rounds）在 LOCALB registry 里是 host-exclusive（配对 LAN 客户端永远签不到）——
于是 LAN Client 连一次 search 都过不去（实测 401 `LOCALB_CLIENT_PROOF_MISSING`）。本轮
把「注册 Client Bearer 就是这一身份自己的授权」落成代码，路径 3 才真正可用。

## 实现锚点

- `VeriCarry/Protocol/Transport/HTTPServerLOCBAuthorization.swift`：
  `clientBearerPermissions`、`clientBearerSatisfies(permission:isTLS:clientIdentityID:)`。
- `VeriCarry/Protocol/Wire/HTTPServerMgmt.swift`：`route()` 的 protected 分支在
  `verifyLOCALBProtectedRequest` 之前查 `clientBearerSatisfies`。
- 测试：`HTTPServerLOCALBRoutePolicyTests.testClientBearerSatisfiesISContractPermissionsOnlyOverTLS`、
  `LOCALBRequestAuthWiringTests.testRegisteredClientBearerServesISContractRoutesOverTLSWithoutProof`。

## 关联

`docs/AGENT-ACCESS.md` §2.7、§3.1；`docs/decisions/TRUST_BOUNDARY_SINGLE_USER_VS_MULTI_USER_20261112.md`（前提未变：单机、单人、局域网可信）。
