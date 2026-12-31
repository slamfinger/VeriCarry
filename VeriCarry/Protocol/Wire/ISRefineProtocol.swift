import Foundation
#if VERICARRY_CORE_PACKAGE
import VeriCarryInferenceHost
#endif

/// The prefix a `/is-refine` turn gets in place of the IS consumption contract.
///
/// The consumption contract exists so an ordinary turn reuses what the IS has
/// already settled (`search` → `is/object` → `es/consume` → settle). A
/// refinement turn is not a consume-the-old-store turn: its material comes
/// from `isrefine prompt` and it must not be told to search the old store.
/// What it needs instead is the refinement protocol — which commands, in which
/// order, from which material, with which boundaries.
///
/// The block is a code constant (not a DB note like the contract): it is part
/// of the program's guardrail, not knowledge in the store being refined.
enum ISRefineProtocol {
    static let marker = "[VeriCarry IS 重构协议]"
    static let command = "/is-refine"
    /// The heading a client's prompt expansion opens with
    /// (`~/.codex/prompts/is-refine.md` → `# is-refine <arguments>`).
    static let heading = "# is-refine"
    /// Bare command = incremental. "full store" = whole-store generation. Any other word is
    /// the target itself (a room or topic name) — no fixed vocabulary.
    static let defaultMode = "增量"

    /// `/is-refine off` (or 退出/停止/结束) ends the refinement session: the
    /// ledger mark is cleared and later turns get the consumption contract again.
    /// Without an exit the mark is sticky for the life of the machine.
    static let stopArguments: Set<String> = ["off", "exit", "stop", "退出", "停止", "结束"]

    static func isStopCommand(_ mode: String) -> Bool {
        stopArguments.contains(
            mode.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
    }

    /// The mode word that follows `/is-refine`, if the text is the command.
    /// Nil when the text is not a `/is-refine` command.
    ///
    /// Two shapes carry it: the raw command a client sends (`/is-refine <mode>`)
    /// and the client's own prompt expansion, whose first line is
    /// `# is-refine <arguments>`.
    static func modeArgument(from text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let argument = argument(after: command, in: trimmed) {
            return argument.isEmpty ? defaultMode : argument
        }
        let firstLine = trimmed.split(separator: "\n", maxSplits: 1)
            .first.map(String.init) ?? ""
        guard let argument = argument(after: heading, in: firstLine) else { return nil }
        return argument.isEmpty ? defaultMode : argument
    }

    /// The first line after `token` when `text` opens with it and the next
    /// character is a separator (or the text ends). Nil otherwise.
    private static func argument(after token: String, in text: String) -> String? {
        guard text.hasPrefix(token) else { return nil }
        let rest = text.dropFirst(token.count)
        if let first = rest.first, first != " " && first != "\t" && first != "\n" {
            return nil
        }
        let line = rest.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? ""
        return line.trimmingCharacters(in: .whitespaces)
    }

    /// The block written into the wire's system slot / leading block.
    static func block(mode: String) -> String {
        """
        \(marker) mode=\(mode)

        0 身份　本会话是 IS 知识重构（is-refine），不是 IS 消费：不用 IS 消费协议及其命令（search / object / es consume / settle / chats rounds）。
        1 命令（写全，按原样执行）
          isrefine begin                                 拷贝旧库→工作副本、建新库（只跑一次）
          isrefine rooms                                 列房间：room=房名（中文/英文）| turns | inbox | due | topics
          isrefine prompt [房名] [--topic [主题]] [--turns N]  打印该房间的规则块；房名照抄 rooms 的 room，不写 space-… 标识符
          isrefine apply /tmp/isrefine-plan.json         按护栏校验 plan 并写入工作副本
          isrefine finish                                校验本轮已重构的房间并替换旧库
        2 顺序　begin → rooms →（prompt → 写 plan → apply）×N → finish；按序、不跳步，begin 只跑一次。
        3 素材　isrefine prompt 的规则块（new_turns / scope_nodes）是唯一依据：不读原库 IS、不翻 sqlite、不读 VeriCarry 源码。
        4 产出　只做语义：按规则块写 plan JSON 到 /tmp/isrefine-plan.json → isrefine apply；defects 照改重试（有界）；defects=[] 且 recheck=[] 后 isrefine finish。
        5 边界　护栏不可绕过：不直接写数据库；不许 python / curl / shell 脚本驱动；模型调用走本会话自身出站。
        6 范围　增量＝只做各 room 的 inbox（新增/变化 turn）；全库＝全部 room 的 inbox 与 topic 子树；别的词＝rooms 里同名的那个 room（房名）的切片。
        """
    }

    // MARK: - Detection

    /// `/is-refine` in any user text of a `[JSONValue]` message array.
    static func command(in messages: [JSONValue]) -> String? {
        // Only the newest user message counts: a stale `/is-refine` quoted in
        // history (a compaction summary, an older turn) must not latch the
        // session into refine mode. After the command turn the ledger carries it.
        guard let last = messages.last(where: { $0.object?["role"]?.string == "user" })
        else { return nil }
        let text = last.object?["content"]?.questionText ?? ""
        return modeArgument(from: text)
    }

    /// `/is-refine` in the user text of a raw wire request body.
    static func command(in json: [String: Any], wire: ConsumptionContractWire) -> String? {
        guard let last = userTexts(in: json, wire: wire).last else { return nil }
        return modeArgument(from: last)
    }

    static func userTexts(in json: [String: Any], wire: ConsumptionContractWire) -> [String] {
        switch wire {
        case .responses:
            if let text = json["input"] as? String { return [text] }
            let items = json["input"] as? [Any] ?? []
            return items.compactMap { item in
                guard let object = item as? [String: Any] else { return nil }
                let role = object["role"] as? String ?? "user"
                guard role == "user" else { return nil }
                return contentText(object["content"])
            }
        case .chat, .anthropic:
            let messages = json["messages"] as? [Any] ?? []
            return messages.compactMap { item in
                guard let object = item as? [String: Any],
                      (object["role"] as? String) == "user"
                else { return nil }
                return contentText(object["content"])
            }
        }
    }

    private static func contentText(_ value: Any?) -> String? {
        if let text = value as? String { return text }
        guard let parts = value as? [Any] else { return nil }
        let joined = parts.compactMap { part -> String? in
            if let text = part as? String { return text }
            guard let object = part as? [String: Any] else { return nil }
            if let type = object["type"] as? String,
               type != "text", type != "input_text", type != "output_text" { return nil }
            return object["text"] as? String
        }.joined()
        return joined.isEmpty ? nil : joined
    }
}
