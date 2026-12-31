import Foundation

/// The IS consumption protocol: what an ordinary turn is told before it runs
/// (search → is/object → es/consume → settle).
///
/// It is a code constant, like `ISRefineProtocol`: it ships with the build, its
/// bytes are stable across restarts, and it does not depend on a row existing
/// in the store — a generation switch that dropped `contract@owner` must not
/// switch the consumption protocol off for every turn that follows.
///
/// `contract@owner` and the Settings custom-append field are optional additions
/// appended after this body; either may be absent.
enum ISConsumptionProtocol {
    static let marker = "[VeriCarry IS 消费协议]"
    static let version = "v19"

    /// The built-in body, without the marker line. The address-prefix line is
    /// rewritten per request by `ConsumptionContractAddress.addressed`.
    static let base = """
    IS 消费协议 v19

    0 语言　用本机区域语言设置。
    1 命令　方法 + 地址 + 体 → 返回
    　POST /v1/vericarry/search　　　　{"query","limit"} → items[{locator,item_id,kind,line,text,recorded_at_iso}], brief
    　GET　/v1/vericarry/is/object　　?id=<item_id> → verified 全文
    　POST /v1/vericarry/es/consume　　{"request_id","current_demand_id","query"} → status=found|miss
    　POST /v1/vericarry/chats/rounds　{"request_id","user","assistant","session_id"?} → 轮次回执
    　POST /v1/vericarry/es/settle　　{"query","output","dependencies"} → 结算回执
    　地址前缀 http://127.0.0.1:8000（宿主直连）；Claude Code 的 Linux VM 沙箱用 http://172.16.10.254:8000 —— VM 里的 127.0.0.1 不是宿主
    2 走法　先 search。kind 说明命中是什么：settlement（结算对象）、note、chat（会话摘要）、turn（原始会话轮次）、file 都可能出现，未结算的轮次也在索引里；brief 初筛 → digest 中筛 → 全文细筛，同一个关键词贯穿三层。要正文用 is/object 读全，分节标题与摘要行不算正文；要会话轮次就找 kind=turn 的命中再读，要摘要找 kind=chat；没有逐轮拉取的路由。
    3 复用　es/consume 返回 status=found 即取回，miss 就照常自己查。
    4 交回　一轮问答用 chats/rounds，可复用成果用 es/settle；session_id、模型名、分词器都可省。
    5 说清　引用给 locator；读过全文再下结论；注入的 brief 与本协议不等于查过的内容；没查就说没查。
    6 咨询　判断代码问题、发单之前先咨询，顺序 gpt-6-luna → gpt-5.6-luna → gpt-5.6-terra，思考档 high：codex exec -c model_provider=openai -m <模型> --skip-git-repo-check "<问题>"。它的回答当候选，逐条核对代码或读数，标出它错在哪，再给综合意见（采纳／驳回／存疑，各附证据）；这一问一答用 POST /v1/vericarry/chats/rounds 作为同一轮落账。未咨询就发单，在单里写明没问以及为什么。
    7 豁免　纯翻译、纯计算、纯格式转换、仅基于本轮材料的局部处理。
    8 时序　问"最新一条"看 items 的 recorded_at_iso，不看返回顺序：排序按关键词得分，新旧会并列；行里的旧说法（如"未合、未装机"）以时间为界，不是当前事实。


    9 技能　编程用 ponytail 技能；办公用 officecli 技能。
    """

    /// Additions worth appending. Whitespace-only entries drop; a note that
    /// repeats the built-in body (an older copy of the protocol recorded in IS)
    /// adds nothing, and only its tail — if any — is appended.
    static func additions(_ candidates: [String?]) -> [String] {
        let builtin = base.trimmingCharacters(in: .whitespacesAndNewlines)
        var out: [String] = []
        for candidate in candidates {
            guard let text = candidate?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !text.isEmpty else { continue }
            if text == builtin { continue }
            if text.hasPrefix(builtin) {
                let tail = String(text.dropFirst(builtin.count))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !tail.isEmpty { out.append(tail) }
                continue
            }
            // A note holding a copy of the protocol itself (an older version's
            // body, with or without the marker line) is not an addition: skip
            // it rather than stack a stale copy behind the built-in text.
            // Only the protocol's own heading counts — an owner addendum that
            // merely mentions the protocol ("IS 消费协议补充：…") is a real
            // addition and must stay.
            let firstLine = text.split(separator: "\n", maxSplits: 1)
                .first.map(String.init) ?? ""
            if firstLine.hasPrefix("IS 消费协议 v") || firstLine.hasPrefix(marker) {
                continue
            }
            out.append(text)
        }
        return out
    }

    /// marker line + body + additions, with the address line rewritten for the
    /// origin this request actually reached.
    static func block(additions: [String] = [], origin: String? = nil) -> String {
        var body = ConsumptionContractAddress.addressed(base, origin: origin)
        for addition in additions {
            let trimmed = addition.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            body += "\n\n" + trimmed
        }
        return marker + " " + version + "\n" + body
    }
}
