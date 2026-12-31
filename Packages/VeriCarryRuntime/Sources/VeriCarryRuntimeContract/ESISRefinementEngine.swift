import Foundation

/// IS refinement engine — the orchestration around `applyRefinement`.
///
/// The split mirrors the contract: the model understands and proposes, the
/// guardrail inside `applyRefinement` verifies and writes, and this file only
/// hands the model its input, feeds defects back for a bounded retry, and
/// reports what happened. Nothing here is stored in the database.
extension ESISDatabase {

    // MARK: - Plan JSON

    public enum RefinementPlanCodec {
        public struct DecodeError: Error, CustomStringConvertible {
            public let description: String
            init(_ description: String) { self.description = description }
        }

        struct AnchorFile: Decodable { let ref: String; let quote: String }

        enum AnchorInput: Decodable {
            case text(String)
            case anchor(AnchorFile)

            init(from decoder: Decoder) throws {
                if let one = try? decoder.singleValueContainer(),
                   let text = try? one.decode(String.self) {
                    self = .text(text)
                } else {
                    self = .anchor(try AnchorFile(from: decoder))
                }
            }

            var value: ESISDatabase.RefinementAnchor {
                switch self {
                case .text(let ref): return .init(ref: ref, quote: "")
                case .anchor(let a): return .init(ref: a.ref, quote: a.quote)
                }
            }
        }

        struct PlanFile: Decodable {
            struct Room: Decodable { let id: String?; let title: String?; let axis: String? }
            struct Node: Decodable {
                let key: String
                let kind: String?
                let title: String
                let claim: String?
                let body: String?
                let sources: [AnchorInput]?
                let keywords: [String]?
                let conflict: Bool?
                let parent: String?
                let replaces: [String]?
            }
            struct Edge: Decodable {
                let from: String
                let to: String
                let kind: String
                let evidence: [AnchorInput]?
            }
            let room: Room?
            let roomID: String?
            let brief: String
            let briefKeywords: [String]?
            let nodes: [Node]?
            let edges: [Edge]?
            let retained: [String]?
            let retired: [String]?
            let dropped: [String]?
            let scopeTurns: [String]?
            let scopeNodes: [String]?
        }

        /// Decode a model's plan. `room` may be `{"id": …}` or absent when the
        /// caller supplies the room id (`roomID`).
        public static func decode(_ data: Data, roomID: String) throws -> ESISDatabase.RefinementPlan {
            let decoder = JSONDecoder()
            decoder.keyDecodingStrategy = .convertFromSnakeCase
            let file: PlanFile
            do {
                file = try decoder.decode(PlanFile.self, from: data)
            } catch {
                throw DecodeError("plan JSON does not decode: \(error)")
            }
            // The room is named by its title (Chinese/English, the room name); an id is still
            // accepted. applyRefinement resolves the selector to the space row.
            let id = file.room?.id ?? file.room?.title ?? file.roomID ?? roomID
            return ESISDatabase.RefinementPlan(
                roomID: id,
                brief: file.brief,
                briefKeywords: file.briefKeywords ?? [],
                nodes: (file.nodes ?? []).map {
                    .init(key: $0.key, kind: $0.kind ?? "", title: $0.title,
                          claim: $0.claim ?? $0.body ?? "",
                          sources: ($0.sources ?? []).map(\.value),
                          keywords: $0.keywords ?? [], conflict: $0.conflict ?? false,
                          parent: $0.parent, replaces: $0.replaces ?? [])
                },
                edges: (file.edges ?? []).map {
                    .init(from: $0.from, to: $0.to, kind: $0.kind,
                          evidence: ($0.evidence ?? []).map(\.value))
                },
                retained: file.retained ?? [],
                retired: file.retired ?? [],
                dropped: file.dropped ?? [],
                scopeTurns: file.scopeTurns,
                scopeNodes: file.scopeNodes)
        }
    }

    // MARK: - Input JSON

    /// The input a model reads, as JSON (the same shape `is-refine snapshot`
    /// prints). `scope_turns` names the turns the plan must account for.
    /// `compactSources` is the prompt view: a node's sources are most of the
    /// prompt's fixed cost, so the quote is clipped to its first 120 chars (a
    /// prefix is still a verbatim substring) and `recorded_at` is dropped.
    /// The `is-refine snapshot` dump keeps the full shape.
    public static func refinementInputJSON(
        _ input: RefinementInput, compactSources: Bool = false
    ) -> [String: Any] {
        func source(_ s: RefinementInput.Source) -> [String: Any] {
            var out: [String: Any] = ["kind": s.kind, "ref": s.ref]
            if let q = s.quote {
                out["quote"] = compactSources && q.count > 120
                    ? String(q.prefix(120)) : q
            }
            if !compactSources, let r = s.recordedAt { out["recorded_at"] = r }
            return out
        }
        func edge(_ e: RefinementInput.Edge) -> [String: Any] {
            [
                "from": e.fromNode, "to": e.toNode, "kind": e.kind,
                "evidence": e.evidence.map { ["ref": $0.ref, "quote": $0.quote] },
            ]
        }
        func node(_ n: RefinementInput.Node) -> [String: Any] {
            var out: [String: Any] = [
                "node_id": n.nodeID, "revision": n.revision, "kind": n.kind,
                "title": n.title, "body": n.body, "keywords": n.keywords,
                "conflict": n.conflict, "sources": n.sources.map(source),
            ]
            if let parent = n.parent { out["parent"] = parent }
            return out
        }
        func turn(_ t: RefinementInput.Turn) -> [String: Any] {
            var out: [String: Any] = [
                "ref": t.ref, "session_id": t.sessionID, "turn_index": t.turnIndex,
                "digest": t.digest,
            ]
            if let r = t.recordedAt { out["recorded_at"] = r }
            if t.continuation { out["continuation"] = true }
            return out
        }
        return [
            "room": input.roomTitle,
            "brief": input.brief, "brief_keywords": input.briefKeywords,
            "nodes": input.nodes.map(node), "edges": input.edges.map(edge),
            "new_turns": input.newTurns.map(turn),
            "scope_turns": input.scopeTurns,
        ]
    }

    public static func refinementInputJSONString(
        _ input: RefinementInput, pretty: Bool = true
    ) -> String {
        let object = refinementInputJSON(input)
        let options: JSONSerialization.WritingOptions = pretty
            ? [.prettyPrinted, .sortedKeys] : [.sortedKeys]
        let data = (try? JSONSerialization.data(
            withJSONObject: object, options: options)) ?? Data("{}".utf8)
        return String(data: data, encoding: .utf8) ?? "{}"
    }

    // MARK: - Prompt

    /// CJK bigrams/trigrams + lower-cased identifier words, enough to match a
    /// new turn against the room's current knowledge without an embedding or
    /// an extra index.
    static func refinementTokens(_ text: String) -> Set<String> {
        let scalars = Array(text.lowercased().unicodeScalars)
        var out = Set<String>()
        var word = ""
        var cjk = ""

        func flushWord() {
            if word.count >= 2 { out.insert(word) }
            word = ""
        }
        func flushCJK() {
            let chars = Array(cjk)
            if chars.count == 1 { out.insert(cjk) }
            for n in 2...3 where chars.count >= n {
                for i in 0...(chars.count - n) {
                    out.insert(String(chars[i..<(i + n)]))
                }
            }
            cjk = ""
        }
        func isCJK(_ v: UInt32) -> Bool {
            (0x3400...0x4DBF).contains(v) || (0x4E00...0x9FFF).contains(v)
                || (0x20000...0x2A6DF).contains(v)
        }
        func isWord(_ v: UInt32) -> Bool {
            (48...57).contains(v) || (65...90).contains(v) || (97...122).contains(v)
                || v == 45 || v == 46 || v == 47 || v == 95
        }

        for s in scalars {
            let v = s.value
            if isCJK(v) {
                flushWord()
                cjk.append(Character(String(s)))
            } else if isWord(v) {
                flushCJK()
                word.append(Character(String(s)))
            } else {
                flushWord()
                flushCJK()
            }
        }
        flushWord()
        flushCJK()
        return out
    }

    /// A large room cannot put every node into every batch: prompt size would
    /// grow quadratically with the room and eventually overflow the model.
    /// Pick the nodes most related to the new turns, then their parent topics
    /// and one-hop dependency neighbours. Omitted nodes stay retained.
    static func refinementFocusedInput(
        _ input: RefinementInput, limit: Int = 48
    ) -> RefinementInput {
        guard input.nodes.count > limit else { return input }
        let queryText = input.newTurns.map(\.digest).joined(separator: "\n").lowercased()
        let queryTokens = refinementTokens(queryText)
        func score(_ node: RefinementInput.Node) -> Int {
            var total = 0
            for keyword in node.keywords {
                let key = keyword.lowercased()
                if key.count >= 2, queryText.contains(key) { total += 8 }
                total += 5 * queryTokens.intersection(refinementTokens(key)).count
            }
            total += 3 * queryTokens.intersection(refinementTokens(node.title)).count
            total += queryTokens.intersection(refinementTokens(node.body)).count
            return total
        }
        let scoreByID = Dictionary(
            uniqueKeysWithValues: input.nodes.map { ($0.nodeID, score($0)) })
        let ranked = input.nodes.sorted {
            let a = scoreByID[$0.nodeID] ?? 0
            let b = scoreByID[$1.nodeID] ?? 0
            return a != b ? a > b : $0.nodeID < $1.nodeID
        }

        var selected = Set<String>()
        // Prefer content that matches the new turns, then orient with a few
        // existing topics so the model can attach to the room's structure.
        for node in ranked where (scoreByID[node.nodeID] ?? 0) > 0 {
            if selected.count >= 32 { break }
            selected.insert(node.nodeID)
        }
        if selected.isEmpty {
            for node in ranked where node.kind == "topic" {
                if selected.count >= 12 { break }
                selected.insert(node.nodeID)
            }
        }
        let byID = Dictionary(
            uniqueKeysWithValues: input.nodes.map { ($0.nodeID, $0) })
        func add(_ id: String) {
            if selected.count < limit, byID[id] != nil { selected.insert(id) }
        }
        for id in Array(selected) {
            if let parent = byID[id]?.parent { add(parent) }
        }
        // Keep dependency context of nodes that may be updated. Basis edges
        // are considered before loose same_topic/supplements links.
        var neighbours: [String: [String]] = [:]
        for edge in input.edges.sorted(by: {
            let a = ESISDatabase.refinementBasisEdgeKinds.contains($0.kind) ? 0 : 1
            let b = ESISDatabase.refinementBasisEdgeKinds.contains($1.kind) ? 0 : 1
            return a != b ? a < b : ($0.fromNode, $0.toNode, $0.kind) < ($1.fromNode, $1.toNode, $1.kind)
        }) {
            neighbours[edge.fromNode, default: []].append(edge.toNode)
            neighbours[edge.toNode, default: []].append(edge.fromNode)
        }
        for id in Array(selected) {
            for other in neighbours[id] ?? [] { add(other) }
        }
        for node in ranked where node.kind == "topic" {
            if selected.count >= limit { break }
            add(node.nodeID)
        }

        let nodes = input.nodes.filter { selected.contains($0.nodeID) }
        let edges = input.edges.filter {
            selected.contains($0.fromNode) && selected.contains($0.toNode)
        }
        return RefinementInput(
            roomID: input.roomID, roomTitle: input.roomTitle,
            brief: input.brief, briefKeywords: input.briefKeywords,
            nodes: nodes, edges: edges, newTurns: input.newTurns,
            scopeTurns: input.scopeTurns)
    }

    /// What a model is asked, rendered from the input alone (plus the defects
    /// of the previous attempt, if any). The rules are the guardrail restated
    /// for the model; the guardrail itself stays in `applyRefinement`.
    public func refinementPrompt(
        input: RefinementInput, feedback: [RefinementDefect] = []
    ) -> String {
        let focus = Self.refinementFocusedInput(input)
        var lines: [String] = []
        lines.append("你是 VeriCarry IS 的知识重构模型。对一个 room 做一次知识重构，返回一个 JSON 重构方案（plan），不要输出别的。")
        lines.append("只返回 plan JSON：不要生成脚本、不要输出要执行的命令或工具调用。")
        lines.append("规则块自足：直接按下面的输入产出 plan，不要读程序源码、不要查数据库表、不要另外去查原库 IS 的 turn/digest/全文（输入即全部素材）；被护栏拒绝时看末尾的 defects 改。")
        lines.append("")
        lines.append("原则：")
        lines.append("- room 是内容边界；不要跨 room 合并。时间不是主轴，只作属性。")
        lines.append("- 重构不是搬摘要：要从记录里提炼可判断真假的知识主张（question / fact / explanation / conclusion / condition）。")
        lines.append("- topic 只是结构（组织主张，正文留空 claim）；digest 是过程压缩（说明怎么走到这里）；brief 是房间「此刻」的核心自然段（是什么／现在的结论／还差什么）。")
        lines.append("- brief 是房间的长期核心概览，不是累计摘要，也不是本批日报：用几句话说清「房间是什么、当前结论/状态、主要变化、还差什么」。上一版仍成立的核心结论要保留，但过时细节、逐次 build/commit/CI 记录和已落到 fact/digest 的内容不要搬进 brief；允许压缩删减。brief_keywords 同样只留长期主题词。")
        lines.append("- 进度流水（已推送、已装机、某次 CI 通过等）只有状态增量，优先并入已有进度节点，或放进 digest / dropped；不要每一轮都新建一条 fact。")
        lines.append("- 新建 fact 前先看输入 nodes 里同主题的现有节点：同一事件或近义主张应更新旧节点（同名 key）或 replaces，不要制造近义标题的重复事实。digest 按一段过程合并，不要每个 turn 一条。")
        lines.append("- 整合优先：语义相近、同一条依据链上的旧节点应整合成一个节点（新节点 replaces 多个旧 node_id）：claim 写成依据→结论的连贯知识；被并旧节点的来源由护栏自动继承，sources 只需列你新增的引文，不必逐条复写旧 ref 与旧 quote；依据并进同一节点后可不写那条依据边。语义不相近、写不清差异的不并。")
        lines.append("- 把别的旧节点并进一个已有节点时，必须新起一个 key，并把被并的全部旧 node_id（包括那个已有节点）列进 replaces；沿用旧节点同名 key 的是 update，不能再写 replaces（护栏 G11 会拒）。也不要用已退役节点的 key：输入 retired_node_ids 列了本房间已退役的 node_id，复用旧身份会被 G11 拒（要表达新内容就换一个 key）。")
        lines.append("- 标识符口径：提交号、哈希、编号只在承担知识识别、事实验证或依据定位作用时才写进 claim；纯过程流水里的提交号可以省略（逐字引文仍在 sources）。")
        lines.append("- 每条主张的每个 source 必须是 {ref, quote}：quote 必须是该来源原文（turn 的 digest 文本）里的逐字子串，不能改写。")
        lines.append("- ref 必须逐字复制本批 new_turns 的 ref 或输入 nodes.sources 的 ref，不能自行拼写、缩写或替换相似的 session 名；同一 ref 的 quote 必须从该 ref 对应的那段原文里逐字截取。")
        if !input.newTurns.isEmpty {
            lines.append("- 本批 new_turns 的 ref（只可原样复制）：" + input.newTurns.map(\.ref).joined(separator: "；"))
        }
        lines.append("- 推理类节点（explanation / conclusion / condition）必须至少有一条依据边：derived_from（from 依据 to）、supports（from 支持 to）或 qualifies（from 限定 to）；若该节点 replaces 里已包含它原来的依据节点（依据已整合进同一节点），可以没有依据边。")
        lines.append("- 依据边必须带 evidence（{ref, quote}）；优先引用两端节点 sources 里的 ref，也可引用本 room 内真实存在的 turn/node 来源，但不能编造。conflicts_with 需要两端都有引文；conflict=true 的节点必须出现在 conflicts_with 边里。")
        lines.append("- 没变的旧节点直接省略（视为原样保留）；「输入 nodes」只给了与新 turn 相关的一批节点，没列出的旧节点不要动。合并/改写/退役时才在 nodes/replaces/retired 里点名；不要输出整份 retained 清单。")
        lines.append("- 改写旧节点时沿用输入里的 parent；省略 parent 会保留原 parent，要移到房间 brief 填 room_brief。新节点省略 parent 才挂 brief。")
        lines.append("- 改写旧节点时，仍成立的旧依据边要写回 edges；旧节点的 sources 可用来引用原文。")
        lines.append("- edges 的 from/to 可直接引用当前活动节点的 node_id 或裸 key；给已有节点补一条新关系不必改写节点正文，但证据仍须锚在两端之一的来源上。不要把已退役节点的 key 当成活动节点。")
        lines.append("- key 是短 slug（如 demandid-mismatch），不要填 node_id，不带 kn: 前缀、冒号或 @。")
        lines.append("- 结构不用写边：节点的 parent 填 topic 的 key 或 node_id（不填=挂 brief）；part_of 由护栏按 parent 生成，若仍写了 part_of 必须与 parent 指向同一个 topic。")
        lines.append("- scope_turns 里的每个 turn 必须被某节点引为来源，或放进 dropped（不值得留的交互流水）。scope 外的 turn 不要动。new_turns 里 continuation=true 的是人机交互「继续」轮：不得作来源或依据，只能放进 dropped（它的 digest 已并入上一轮的 digest 原文，要从那里引就在上一轮 ref 上引）。")
        lines.append("- 每个节点、brief 都要有 keywords。不要编造原文里没有的事实。")
        lines.append("")
        lines.append("输出 JSON 形状：")
        lines.append("""
        {
          "room": {"title": "<房名>"},
          "brief": "...", "brief_keywords": ["..."],
          "nodes": [
            {"key": "唯一短键", "kind": "topic|digest|question|fact|explanation|conclusion|condition",
             "title": "...", "claim": "主张正文（topic 留空）",
             "sources": [{"ref": "session:<id>#t<n>", "quote": "逐字引文"}],
             "keywords": ["..."], "conflict": false, "parent": "topic 的 key 或 node_id", "replaces": ["旧 node_id"]}
          ],
          "edges": [
            {"from": "节点 key 或 node_id", "to": "...", "kind": "derived_from|supports|qualifies|supersedes|conflicts_with|supplements|same_topic",
             "evidence": [{"ref": "...", "quote": "..."}]}
          ],
          "retained": ["旧 node_id"], "retired": ["旧 node_id"], "dropped": ["session:<id>#t<n>"],
          "scope_turns": ["session:<id>#t<n>"]
        }
        """)
        if !feedback.isEmpty {
            lines.append("")
            lines.append("上一次方案被护栏拒绝，缺陷如下；请逐条修正后给出完整的新方案：")
            for d in feedback { lines.append("- \(d.code): \(d.detail)") }
        }
        lines.append("")
        lines.append("输入：")
        var object = ESISDatabase.refinementInputJSON(focus, compactSources: true)
        if let retired = try? refinementRetiredNodeIDs(roomID: input.roomID), !retired.isEmpty {
            object["retired_node_ids"] = retired
        }
        let data = (try? JSONSerialization.data(
            withJSONObject: object, options: [.sortedKeys])) ?? Data("{}".utf8)
        lines.append(String(data: data, encoding: .utf8) ?? "{}")
        return lines.joined(separator: "\n")
    }

    // MARK: - Recompose prompt

    /// The prompt for a recompose pass: rebuild one topic subtree as a whole
    /// — split what is narrative, merge what is the same claim, drop what
    /// carries no knowledge — instead of appending more nodes to the room.
    public func recompositionPrompt(
        _ rec: RefinementRecomposition, feedback: [RefinementDefect] = []
    ) -> String {
        let input = rec.input
        var lines: [String] = []
        lines.append("你是 VeriCarry IS 的知识重构模型。这次不是增量补充，而是一次「知识重构」（recompose）：按语义把 room 里这个 topic 子树的旧知识重新整合、重组、丢弃，产出一份新的知识图。")
        lines.append("规则块自足：直接按下面的输入产出 plan，不要读程序源码、不要查数据库表、不要另外去查原库 IS 的 turn/digest/全文（输入即全部素材）；被护栏拒绝时看末尾的 defects 改。")
        lines.append("")
        lines.append("输入给了：scope_nodes（这次要重组的旧节点，含 node_id / kind / title / claim / keywords / parent / sources 引文）、scope_turns（这些旧节点名下的 turn ref；输入 JSON 里的 new_turns 就是这些 turn 的 digest 原文，不是新 turn）、edges（涉及这些节点的当前关系边）、brief（房间当前 brief，本次不改，原样抄回）、other_topics（房间里其它 topic，只是边界，不要动）。")
        lines.append("")
        if rec.isSlice {
            lines.append("注意：这次是该 topic 的一个切片（子树太大，一次只给其中一部分节点）。scope_nodes 只是切片内的节点；同 topic 下未列出的其它节点本次不在 scope，不要处置、不要改写、不要 retired，也不要把它们写进 plan 的 edges。scope_turns 也只是切片节点名下的 turn。切片内该并的照并，并出来的新节点留在同一个 topic 下。")
            lines.append("")
        }
        lines.append("必须做到：")
        lines.append("1. 整合优先（并）：按语义（不是按时间）归组。语义相近、有依赖、可锚定（同一条依据链上：依据 → 条件 → 结论；或 digest → 结论）的旧节点，要整合成一条知识 = 一个节点：新节点用 replaces 列出被整合的全部旧 node_id。一条知识可以同时含 依据（fact）+ 条件（condition）+ 结论（conclusion），写在同一节点的 claim 里；不要为了「原子化」把依据和结论拆成多个节点。整合后旧节点之间的依据边成为节点内部推理，不必再写；仍在节点之间的依赖才写边。kind 按这条知识的主性质选 question / fact / explanation / conclusion / condition。")
        lines.append("2. 依据边的 is 全文和 digest 都可整合：旧依据节点（fact / condition 等）的正文、digest 都可以作为素材并入新节点；digest 也可以和它支撑的结论整合进同一节点，不必单独留一个 digest 节点。只有「怎么走到这里」的过程信息才用 digest。")
        lines.append("3. 并的边界：可并 = 语义相近、互有差异、有依赖、可锚定；并后必须把「不同」（条件、时间、限定、不确定性）写进新节点。语义不相近、或并起来会抹掉差异／冲突的，不要生硬合并：分开保留，用 supplements / same_topic / conflicts_with 连。写不清就不并。冲突的两方不得并成一个结论（护栏 G19 会拒）。")
        lines.append("4. 并的写法：整合节点的 claim 是重写后的连贯知识（依据→结论的推理链写清楚，不得只留结论），不是拼接旧文。被并旧节点的来源由护栏自动继承（同一 ref 取覆盖更长的引文，否则整段 digest 原文），sources 只需列新增的引文，不必逐条复写旧 ref 与旧 quote；新增引文的 quote 仍须逐字。注意：自动继承只用于「一个旧节点只有一个继承者」（并 / 改写）；拆分（一个旧节点拆成多个新节点）时，每个新节点必须自己列出它对应的 ref 与逐字引文，否则每个碎片都会背上旧节点的全部来源。")
        lines.append("5. 打散只是重新归组的起点：旧节点若把几件不同的事按时间流水写在一起（出现 t41…；t43…；t44… 这类流水）或一整段概述，先按语义拆成几条独立知识（各自 replaces 该旧节点），再各自与其他节点整合。")
        lines.append("6. 丢弃：没有知识增量的旧节点（重复表述、进度流水、一次性操作、纯指路的空壳）列入 retired；它们名下的 turn 若不值得保留，列入 dropped。丢弃必须点名，不许沉默略过。")
        lines.append("7. 处置齐全：scope_nodes 里的每一个 node_id 都必须出现在 nodes（同 key 重写，或原样复述）、某个新节点的 replaces、或 retired 中；漏一个都会被护栏拒绝。")
        lines.append("8. 引文：sources 的 quote 必须是该来源原文（turn 的 digest）里的逐字子串，可以直接复制 scope_nodes 里现成的 quote；ref 直接复制输入里给出的 ref。")
        lines.append("9. scope_turns 里的每一个 turn 必须被某个节点引为来源，或放进 dropped。new_turns 里 continuation=true 的是人机交互「继续」轮：不得作来源或依据，只能放进 dropped（它的 digest 已并入上一轮的 digest 原文，要从那里引就在上一轮 ref 上引）。")
        lines.append("10. 不要照抄旧 body 当新 claim：用主张的口吻重写；不要把「t45」这类 turn 编号写进 claim。")
        lines.append("11. key 是短 slug（如 demandid-mismatch），不要填 node_id，不带 kn: 前缀、冒号或 @；kind 只能是 topic|digest|question|fact|explanation|conclusion|condition，topic 的 claim 留空。")
        lines.append("12. 依据边必须带 evidence（{ref, quote}）；conflicts_with 两端都要有引文，conflict=true 的节点必须出现在 conflicts_with 边里；推理类节点（explanation / conclusion / condition）至少要落在一条依据边上 —— 若该节点 replaces 里已包含它原来的依据节点（依据已整合进同一节点），可以没有依据边。")
        if input.briefKeywords.isEmpty {
            lines.append("13. brief 正文照抄输入（本次不动 brief）；输入的 brief_keywords 为空（旧库遗留）——请按房间内容补上 3–8 个检索关键词写进 brief_keywords（护栏要求非空）；other_topics 里的节点不要改、不要连。")
        } else {
            lines.append("13. brief 和 brief_keywords 照抄输入（本次不动 brief）；other_topics 里的节点不要改、不要连。")
        }
        lines.append("14. 身份稳定：整合后的节点用新 key；没有被整合、也没有实质变化的节点保持原样（同 key 复述会折回 retained，不产生新版本）。只有真的整合（多条→一条）、拆分（一条→多条）或改变 kind，才用新 key 写 replaces。换 key 不是重构。同 key 命中的是 update，update 不能同时写 replaces（要并多条旧节点就换一个新 key 并把它们列进 replaces，护栏 G11 会拒）；也不要用已退役节点的 key（输入 retired_node_ids 列了本房间已退役的 node_id）。")
        lines.append("15. 只为「整理」而改名不算重构：title / claim 没有实质变化就保持原样；丢弃优先于留壳 —— 只剩流水（某次提交、某次 CI、某次 build 读数）的旧节点直接 retired，不必搬进 digest。")
        lines.append("16. 扔 = 只有「记录本身证明是错的」才 retired：理解错／算错，后文有明确更正或复算推翻 —— 可扔，错算不留（不进 brief / digest，不写「曾经错了」的更正叙事，其名下 turn 放 dropped）。「某时点成立、后来因前提或数据更新而重算」不算错，不能扔：保留旧节点并加 supersedes 边指向新结论（旧版本可追溯，失效但可复用）。未证实的推测也不是错，保留其未证实状态。看起来不重要不算理由。")
        lines.append("17. 有后续依赖的中间过程不能直接 retired：把它并进新节点（replaces —— 依赖它的边会自动重锚到新节点），或保留它并加 supersedes 边（失效但可复用），或把依赖它的节点一起改写 —— 否则护栏 G17 会拒。")
        lines.append("18. 标识符口径：提交号、哈希、编号只在承担知识识别、事实验证或依据定位作用时才写进 claim；纯过程流水里的提交号可以省略（逐字引文仍在 sources）。")
        lines.append("")
        lines.append("输出 JSON 形状：")
        lines.append("""
        {
          "room": {"title": "<房名>"},
          "brief": "<照抄输入 brief>", "brief_keywords": ["<照抄输入 brief_keywords>"],
          "nodes": [
            {"key": "唯一短键", "kind": "topic|digest|question|fact|explanation|conclusion|condition",
             "title": "...", "claim": "主张正文（topic 留空）",
             "sources": [{"ref": "session:<id>#t<n>", "quote": "逐字引文"}],
             "keywords": ["..."], "conflict": false, "parent": "topic 的 key 或 node_id", "replaces": ["旧 node_id"]}
          ],
          "edges": [
            {"from": "节点 key 或 node_id", "to": "...", "kind": "derived_from|supports|qualifies|supersedes|conflicts_with|supplements|same_topic",
             "evidence": [{"ref": "...", "quote": "..."}]}
          ],
          "retained": ["旧 node_id"], "retired": ["旧 node_id"], "dropped": ["session:<id>#t<n>"]
        }
        """)
        if !feedback.isEmpty {
            lines.append("")
            lines.append("上一次方案被护栏拒绝，缺陷如下；请逐条修正后给出完整的新方案（只改被点名的缺陷，不要因此推翻其余已整合好的节点）：")
            for d in feedback { lines.append("- \(d.code): \(d.detail)") }
        }
        lines.append("")
        lines.append("输入：")
        var object = ESISDatabase.refinementInputJSON(input, compactSources: true)
        object["scope_nodes"] = rec.scopeNodeIDs
        object["topic"] = rec.topicID ?? "brief"
        object["topic_title"] = rec.topicTitle
        object["other_topics"] = rec.otherTopics.map {
            ["node_id": $0.nodeID, "title": $0.title]
        }
        if let retired = try? refinementRetiredNodeIDs(roomID: rec.roomID), !retired.isEmpty {
            object["retired_node_ids"] = retired
        }
        let data = (try? JSONSerialization.data(
            withJSONObject: object, options: [.sortedKeys])) ?? Data("{}".utf8)
        lines.append(String(data: data, encoding: .utf8) ?? "{}")
        return lines.joined(separator: "\n")
    }
}
