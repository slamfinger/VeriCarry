# ADR：消费契约的归属与技能条款（2026-12-12）

**状态：生效。** 本文只记录**归属**：契约正文存在哪里、产品侧怎么读、什么不在产品侧。契约正本在 IS 的 `contract@owner`，本文不复制其正文。

> **2027-01-01 修订（正文改为代码常量）**：消费协议正文改由代码常量
> `ISConsumptionProtocol`（`VeriCarry/Protocol/Wire/ISConsumptionProtocol.swift`，
> 与 `ISRefineProtocol` 同形）随包发布，每轮进前缀，**不再依赖库里是否有 note**。
> `contract@owner` 与设置里的「自定义追加」变为**可选追加**：有就接在正文之后，
> 没有就只用内置正文；note 里若只是协议旧版正文（`IS 消费协议 v…`）不追加。
> 起因：知识重构换代只带知识节点，`contract@owner` 不是知识节点，换代后整条丢失，
> 之后每一轮的前缀都没有消费协议（日志上 `[CONTRACT]` 停在上一次换代前）。
> 第 1、2 条因此改读「唯一副本在代码」；第 4 条（缺失不是错误）继续成立——
> 现在缺失的只是可选追加。

## 决定

1. **全局消费契约的唯一副本是 IS 的 `contract@owner` note。** 产品侧只读：不硬编码、不复制、**不按客户端适配**。
2. **契约可以改写，改写不是发版。** 改契约 = 重录 note。契约字节变化时每个会话一次性重填，之后恢复追加。
3. **技能条款随契约进系统块。** 契约 v16 增第 9 条「技能」：编程用 ponytail 技能，办公用 officecli 技能。对所有 Agent 是**同一份**，产品侧不改写它，也不判断某个 Agent 会不会用。
4. **契约缺失不是错误。** 读不到或读坏时，本轮照常进行，只是不带契约块——不能因为一个 note 让检索失败。
5. **旧 V0 实验路径已删除（2026-12-15）。** 产品只保留 `contract@owner` 这一条；研究阶段的 V0 契约留在研究仓，不再以环境变量重新启用。

## 为什么它成立

契约是 owner 的政策，不是产品的能力清单。按客户端适配会让同一份政策在不同 Agent 下含义不同，于是「Agent 收到的是不是同一份契约」这个问题就不可判定。

## 实现锚点

- `VeriCarry/Protocol/Wire/HTTPServerChat.swift` 的 `ownerConsumptionContract(_:)`：读 `contract@owner` 的 note，返回 `(claim, noteID)`；缺失返回 `nil`，不抛错。
- `VeriCarry/App/Settings.swift`：设置页显示该 note，并标出它是唯一副本。

## 边界

- 本文不复制契约正文，也不宣称任何 Agent 的分类准确率。
- **本仓不含技能实现**：技能由契约点名、由 Agent 侧提供；产品侧不内置、不分发、不按客户端选择。

## 关联

研究仓裁定 R-38（`ES-IS-research:docs/decisions/RULINGS.md`）；落点登记见 [裁定落点表](../knowledge/ruling-landings.tsv)。
