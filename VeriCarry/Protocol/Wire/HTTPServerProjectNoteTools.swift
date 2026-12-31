import Foundation
import VeriCarryRuntimeContract
#if VERICARRY_CORE_PACKAGE
import VeriCarryInferenceHost
#endif
#if canImport(Dispatch)
import Dispatch
#endif

extension HTTPServer {
    // MARK: - Project brief, topic and note tools

    static func runProjectNoteTool(
        name: String, arguments: [String: Any],
        databaseURL: URL, clientIdentityID: String?
    ) throws -> [String: Any] {
        switch name {
        case "vericarry_project_brief":
            // Only listed types are readable: the underlying kind is a free string
            // (status, window, open-question); the session entry must not expose all.
            let kind = try strictOptionalString(arguments, "kind") ?? "brief"
            guard Self.readableProjectKinds.contains(kind) else {
                throw InformationToolError.invalidArguments(
                    "kind must be one of "
                        + Self.readableProjectKinds.sorted().joined(separator: ", "))
            }
            let requestedScope = try strictOptionalString(arguments, "scope")
            let requestedSessionID = try strictOptionalString(arguments, "session_id")
            // Paged read: section and query are valid only for brief and are mutually
            // exclusive; invalid combinations are rejected before the store opens.
            let sectionParam = try strictOptionalString(arguments, "section")
            let queryParam = try strictOptionalString(arguments, "query")
            if sectionParam != nil || queryParam != nil {
                guard kind == "brief" else {
                    throw InformationToolError.invalidArguments(
                        "section/query apply only to kind=brief")
                }
                guard sectionParam == nil || queryParam == nil else {
                    throw InformationToolError.invalidArguments(
                        "pass either section or query, not both")
                }
            }
            let db = try openESISDatabase(databaseURL)
            let scope: String
            if kind == "contract" {
                // The consumer protocol is one owner-managed rule shared by every Agent.
                // It must not silently resolve to contract@<remote-client-digest>.
                guard requestedScope == nil || requestedScope == ESISDatabase.ownerNamespace else {
                    throw InformationToolError.invalidArguments(
                        "MCP IS consumption contract scope is fixed to owner")
                }
                scope = ESISDatabase.ownerNamespace
            } else if let clientIdentityID {
                if let requestedScope, requestedScope != clientIdentityID {
                    throw InformationToolError.invalidArguments(
                        "MCP project-note scope is fixed to the authenticated client identity")
                }
                scope = clientIdentityID
            } else {
                var legacyScope = requestedScope?.lowercased() ?? ""
                if legacyScope.isEmpty, let session = requestedSessionID {
                    legacyScope = ESISDatabase.clientScope(ofSession: session) ?? ""
                }
                scope = legacyScope
            }
            if clientIdentityID == nil && scope == "all" {
                var notes = try db.currentProjectNotes(kindPrefix: kind)
                if kind == "brief" {
                    notes += try db.currentProjectNotes(kindPrefix: "digest")
                }
                return [
                    "kind": kind,
                    "scope": "all",
                    "notes": notes.map { Self.projectNoteView($0) },
                ]
            }
            let noteKind = ESISDatabase.scopedKind(kind, scope: scope)
            let note = try db.currentProjectNote(kind: noteKind)
            // Paged read returns the matched section's full text, note_id and record
            // time — never claim text: paging avoids a 200k-character round trip.
            if let note, sectionParam != nil || queryParam != nil {
                let sections = Self.parseBriefSections(note.claim)
                let selected = try sectionParam.map {
                    try Self.selectBriefSections($0, sections: sections)
                } ?? Self.briefSections(
                    matching: queryParam ?? "", in: note.claim, sections: sections)
                guard !selected.isEmpty else {
                    throw InformationToolError.invalidArguments(
                        "query matched no section; narrow the keyword")
                }
                let pagedSections: [[String: Any]] = selected.map { section in
                    [
                        "ordinal": section.ordinal,
                        "label": section.label,
                        "title": section.title,
                        "chars": note.claim[section.textRange].count,
                        "text": String(note.claim[section.textRange]),
                    ]
                }
                return [
                    "kind": kind,
                    "scope": scope.isEmpty ? ESISDatabase.ownerNamespace : scope,
                    "history": try db.projectNoteCount(kind: note.kind),
                    "note_id": note.noteID,
                    "recorded_at": note.recordedAt,
                    "recorded_at_iso": Self.isoProjectStamp(note.recordedAt),
                    "brief_chars": note.claim.count,
                    "sections": pagedSections,
                    "section_chars": pagedSections.reduce(0) {
                        $0 + (($1["chars"] as? Int) ?? 0)
                    },
                ]
            }
            var response: [String: Any] = [
                "kind": kind,
                "scope": scope.isEmpty ? ESISDatabase.ownerNamespace : scope,
                // Count the exact scope being read; an empty client brief reports its own
                // empty history and never falls back to shared or another client's notes.
                "history": try db.projectNoteCount(
                    kind: note?.kind ?? ESISDatabase.scopedKind(kind, scope: scope)),
            ]
            if let note {
                response["note_id"] = note.noteID
                response["claim"] = note.claim
                response["recorded_at"] = note.recordedAt
                response["recorded_at_iso"] = Self.isoProjectStamp(note.recordedAt)
                response["supersedes"] = note.supersedes ?? ""
            } else {
                response["claim"] = ""
                response["hint"] = kind == "contract"
                    ? "no extra appended at contract@owner; the built-in IS consumption "
                        + "protocol (\(ISConsumptionProtocol.version)) is delivered from code"
                    : "no \(kind) recorded; call vericarry_project_note with kind=\(kind)"
            }
            // Brief and digest use the active ES/IS namespace: owner for built-in
            // calls, bearer digest for external MCP. Client display names are not identity.
            // This read only reports newer material and does not rewrite the judgement.
            //
            // No kind filter: rolling digests are already dropped at the store layer.
            // stale and newer_counts are the same ledger: material not folded into a
            // verdict makes that verdict stale, and staleness must be visible — a new
            // window and a new adjudication differ; count per kind, never one boolean.
            if kind == "brief", let note {
                let newer: [ESISDatabase.ProjectNote]
                if let clientIdentityID {
                    newer = try db.projectNotesNewerThan(
                        than: note.recordedAt, scope: clientIdentityID)
                } else {
                    newer = try db.projectNotesNewerThan(than: note.recordedAt)
                }
                response.merge(Self.briefStaleness(newer)) { _, new in new }
            }
            // The consumer-contract addendum is app-local configuration, independent
            // of MCP client identity. Only the contract kind exposes this field.
            // The "custom append" settings field ships with the contract or is dead
            // weight; only contract has it, and no other kind takes free text there.
            if kind == "contract" {
                // The protocol body is a code constant (ISConsumptionProtocol); the
                // note and the append field are additions. Report both so a reader
                // sees what a turn actually gets.
                response["builtin_version"] = ISConsumptionProtocol.version
                response["builtin"] = ISConsumptionProtocol.base
                let extra = AppConfig.isContractAddendum
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !extra.isEmpty {
                    response["addendum"] = extra
                    response["claim"] = ((response["claim"] as? String) ?? "")
                        + "\n\n## 自定义追加（设置里手填，不属于 note 正文）\n" + extra
                }
            }
            return response

        case "vericarry_topic":
            let action = try requiredString(arguments, "action")
            let identity = clientIdentityID ?? ESISDatabase.ownerNamespace
            let db = try openESISDatabase(databaseURL)
            let sourceReferences = try topicSourceReferences(arguments)

            func visibleTopic(_ topicID: String) throws -> TopicChainSnapshot {
                guard let snapshot = try db.topicSnapshot(topicID: topicID) else {
                    throw InformationToolError.invalidArguments("unknown topic \(topicID)")
                }
                guard snapshot.genesis.clientIdentityID == identity,
                      snapshot.genesis.scope == identity else {
                    throw InformationToolError.invalidArguments("unknown topic \(topicID)")
                }
                return snapshot
            }

            switch action {
            case "begin":
                let result = try db.beginTopic(
                    scope: identity,
                    clientIdentityID: identity,
                    genesisKey: try requiredString(arguments, "genesis_key"),
                    topicID: try strictOptionalString(arguments, "topic_id")
                        ?? UUID().uuidString.lowercased(),
                    title: try requiredString(arguments, "title"),
                    definingParagraph: try requiredString(arguments, "defining_paragraph"),
                    initialQuestion: try strictOptionalString(arguments, "initial_question"),
                    reconstructed: try strictOptionalBoolean(arguments, "reconstructed") ?? false)
                return try mcpJSONObject(result)
            case "alias":
                let topicID = try requiredString(arguments, "topic_id")
                _ = try visibleTopic(topicID)
                let result = try db.appendTopicAlias(
                    topicID: topicID,
                    aliasKey: try requiredString(arguments, "alias_key"),
                    alias: try requiredString(arguments, "alias"))
                return try mcpJSONObject(result)
            case "leave":
                let topicID = try requiredString(arguments, "topic_id")
                _ = try visibleTopic(topicID)
                let result = try db.leaveTopic(
                    topicID: topicID, eventKey: try requiredString(arguments, "event_key"))
                return try mcpJSONObject(result)
            case "return":
                let topicID = try requiredString(arguments, "topic_id")
                _ = try visibleTopic(topicID)
                let result = try db.returnToTopic(
                    topicID: topicID,
                    openingEventKey: try requiredString(arguments, "opening_event_key"))
                return try mcpJSONObject(result)
            case "delta":
                let topicID = try requiredString(arguments, "topic_id")
                _ = try visibleTopic(topicID)
                let payload = try strictOptionalJSONObject(arguments, "payload") ?? [:]
                var stringPayload: [String: String] = [:]
                for (key, value) in payload {
                    guard let text = value as? String else {
                        throw InformationToolError.invalidArguments("payload.\(key) must be a string")
                    }
                    stringPayload[key] = text
                }
                let result = try db.appendTopicDelta(
                    topicID: topicID,
                    segmentID: try requiredString(arguments, "segment_id"),
                    deltaKey: try requiredString(arguments, "delta_key"),
                    kind: try strictOptionalString(arguments, "kind") ?? "progress",
                    payload: stringPayload,
                    sourceReferences: sourceReferences,
                    approximateSemantics: try strictOptionalString(arguments, "approximate_semantics"))
                return try mcpJSONObject(result)
            case "assign":
                let assignmentValue = try requiredString(arguments, "assignment")
                guard let assignment = TopicAssignmentKind(rawValue: assignmentValue) else {
                    throw InformationToolError.invalidArguments("unknown assignment \(assignmentValue)")
                }
                let topicID = try strictOptionalString(arguments, "topic_id")
                if let topicID { _ = try visibleTopic(topicID) }
                let result = try db.assignTurnToTopic(
                    topicID: topicID,
                    segmentID: try strictOptionalString(arguments, "segment_id"),
                    scope: identity,
                    clientIdentityID: identity,
                    assignmentKey: try requiredString(arguments, "assignment_key"),
                    // A session names a scope; it is not a credential. A caller
                    // that cannot name one is filed under the name it
                    // authenticated with instead of being refused.
                    sessionID: try strictOptionalString(arguments, "session_id")
                        ?? Self.derivedSessionID(clientIdentityID: identity),
                    requestID: try strictOptionalString(arguments, "request_id"),
                    stateID: try strictOptionalString(arguments, "state_id"),
                    settlementID: try strictOptionalString(arguments, "settlement_id"),
                    windowID: try strictOptionalString(arguments, "window_id"),
                    approximateSemantics: try requiredString(arguments, "approximate_semantics"),
                    assignment: assignment,
                    method: try requiredString(arguments, "method"),
                    sourceReferences: sourceReferences)
                return try mcpJSONObject(result)
            case "read":
                let snapshot = try visibleTopic(try requiredString(arguments, "topic_id"))
                var response = try mcpJSONObject(snapshot)
                response["brief"] = try db.renderTopicBrief(topicID: snapshot.genesis.topicID)
                return response
            default:
                throw InformationToolError.invalidArguments("unknown topic action \(action)")
            }

        case "vericarry_project_note":
            // In-process/built-in writes default to owner. Network MCP calls arrive
            // here with the digest of the validated bearer capability.
            let requestedScope = try strictOptionalString(arguments, "scope")
            let scope: String?
            if let clientIdentityID {
                if let requestedScope, requestedScope != clientIdentityID {
                    throw InformationToolError.invalidArguments(
                        "MCP project-note scope is fixed to the authenticated client identity")
                }
                scope = clientIdentityID
            } else {
                scope = requestedScope
            }
            let requestedKind = try requiredString(arguments, "kind")
            guard requestedKind != "contract" || clientIdentityID == ESISDatabase.ownerNamespace else {
                throw InformationToolError.invalidArguments(
                    "kind=contract is the owner-managed global Agent consumption rule; remote Agents may read it but cannot replace it")
            }
            let kind = ESISDatabase.scopedKind(requestedKind, scope: scope)
            let claim = try requiredString(arguments, "claim")
            // `append=1` says "claim is only the increment". It is a statement
            // about the text, not a gate: a full-text rewrite is accepted and
            // reported as one (share over one half), because the guardrail is
            // that the shape of a write is visible, not that it is forbidden.
            let append = (arguments["append"] as? Bool) ?? false
            let db = try openESISDatabase(databaseURL)
            let result = try db.recordProjectNote(kind: kind, claim: claim, append: append)
            var response: [String: Any] = [
                "note_id": result.note.noteID,
                "kind": kind,
                "supersedes": result.superseded ?? "",
                "created": result.created,
                "recorded_at": result.note.recordedAt,
                "recorded_at_iso": Self.isoProjectStamp(result.note.recordedAt),
                "current_is_this": try db.currentProjectNote(kind: kind)?.noteID
                    == result.note.noteID,
                "history": try db.projectNoteCount(kind: kind),
                "mode": append ? "append" : "base",
            ]
            if let composition = try db.projectNoteComposition(kind: kind) {
                response["base_chars"] = composition.baseChars
                response["appends"] = composition.appends
                response["assembled_chars"] = composition.assembledChars
                // A base write restates the whole judgement by definition; only an
                // append can be a real increment, and only when it is a minority of
                // the composed text.
                let increment = result.note.claim.count
                response["increment_chars"] = increment
                let share = composition.assembledChars > 0
                    ? Double(increment) / Double(composition.assembledChars) : 0
                response["increment_share"] = (share * 1000).rounded() / 1000
                response["verdict"] =
                    (append && share <= 0.5) ? "increment" : "rewrite"
            }
            return response

        default:
            throw InformationToolError.unknownTool(name)
        }
    }

    /// Note types readable from the session entry. Before adding one, decide whether it
    /// belongs in every session's context: a whitelist, not a projection of all kinds.
    /// `digest` is included: it ships with every handshake, is stored per client, so
    /// reading it is what makes "mine / all" meaningful.
    static let readableProjectKinds: Set<String> = [
        "brief", "contract", "digest",
    ]

    /// One note's external view — the projection every reader of a project
    /// note gets, so the field set is decided here once instead of drifting
    /// across read sites (legacy direct callers may still request scope=all).
    static func projectNoteView(
        _ note: ESISDatabase.ProjectNote
    ) -> [String: Any] {
        [
            "kind": note.kind,
            "note_id": note.noteID,
            "chars": note.claim.count,
            "recorded_at_iso": isoProjectStamp(note.recordedAt),
            "claim": note.claim,
        ]
    }

    /// Stored timestamps are reference-date seconds (the same codec the
    /// settlement rows use). Show both: the raw value is what a caller compares
    /// against, the ISO form is what a reader reads.
    static func isoProjectStamp(_ stored: String) -> String {
        guard let seconds = Double(stored) else { return stored }
        return ISO8601DateFormatter().string(
            from: Date(timeIntervalSinceReferenceDate: seconds))
    }

    /// `newer_notes` / `stale` / `newer_counts` are one ledger: material not
    /// folded into a verdict makes that verdict stale, and staleness has to be
    /// visible. Counts stay per kind — a new window and a new adjudication are
    /// different material, so one boolean would hide which arrived.
    static func briefStaleness(
        _ newer: [ESISDatabase.ProjectNote]
    ) -> [String: Any] {
        [
            "newer_notes": newer.map { note in
                [
                    "kind": note.kind,
                    "note_id": note.noteID,
                    "recorded_at": note.recordedAt,
                    "recorded_at_iso": Self.isoProjectStamp(note.recordedAt),
                    "chars": note.claim.count,
                    "head": note.claim.split(separator: "\n").first.map(String.init) ?? "",
                ] as [String: Any]
            },
            "stale": !newer.isEmpty,
            "newer_counts": Dictionary(grouping: newer, by: { $0.kind })
                .mapValues { $0.count },
        ]
    }


    /// A section is a `════════ ordinal, title ════════` header plus its body.
    /// textRange covers the header through the next header (or EOF); concatenating all
    /// textRanges in order equals the claim text, so paged reads match the full text.
    struct BriefSection {
        let ordinal: Int   // -1 = preamble before the first numbered section; >=0 = section number
        let label: String
        let title: String
        let firstLine: String
        let textRange: Range<String.Index>
    }

    /// Chinese numeral section ordinal → Int (e.g. "十" = 10, "九十六" = 96).
    /// Unparseable input returns nil; guessing would misaddress a section.
    static func chineseNumeralValue(_ raw: String) -> Int? {
        let digits: [Character: Int] = [
            "〇": 0, "零": 0, "一": 1, "二": 2, "三": 3, "四": 4,
            "五": 5, "六": 6, "七": 7, "八": 8, "九": 9,
        ]
        let chars = Array(raw.trimmingCharacters(in: .whitespaces))
        guard !chars.isEmpty else { return nil }
        func digitsValue(_ slice: ArraySlice<Character>) -> Int? {
            guard !slice.isEmpty else { return 0 }
            var value = 0
            for character in slice {
                guard let digit = digits[character] else { return nil }
                value = value * 10 + digit
            }
            return value
        }
        if let hundred = chars.firstIndex(of: "百") {
            let head = hundred == chars.startIndex
                ? 1 : (digitsValue(chars[..<hundred]) ?? -1)
            let rest = digitsValue(chars[(chars.index(after: hundred))...]) ?? -1
            guard head > 0, rest >= 0 else { return nil }
            return head * 100 + rest
        }
        if let ten = chars.firstIndex(of: "十") {
            let head = ten == chars.startIndex ? 1 : (digitsValue(chars[..<ten]) ?? -1)
            let rest = digitsValue(chars[(chars.index(after: ten))...]) ?? -1
            guard head > 0, rest >= 0 else { return nil }
            return head * 10 + rest
        }
        return digitsValue(chars[...])
    }

    /// Header parse: a rule-bracketed numbered heading becomes (ordinal, title).
    /// The title drops the trailing provenance parenthesis; the timestamp comes
    /// with the full text.
    static func parseBriefHeader(_ line: String) -> (label: String, title: String)? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        let bar = "════════"
        guard trimmed.hasPrefix(bar), trimmed.hasSuffix(bar),
              trimmed.count > bar.count * 2 else { return nil }
        var inner = trimmed
        inner.removeFirst(bar.count)
        inner.removeLast(bar.count)
        let text = inner.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty, let divider = text.firstIndex(of: "、") else { return nil }
        let label = String(text[text.startIndex..<divider])
        var title = String(text[text.index(after: divider)...])
        if let metadata = title.range(of: "（主窗 ") {
            title = String(title[title.startIndex..<metadata.lowerBound])
                .trimmingCharacters(in: .whitespaces)
        }
        return (label, title)
    }

    static func firstLine(of text: String, limit: Int) -> String {
        let line = text.split(separator: "\n", omittingEmptySubsequences: true)
            .first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
        guard line.count > limit else { return line }
        return String(line.prefix(limit)) + "…"
    }

    /// Split into sections; no header makes the whole claim one preamble section.
    static func parseBriefSections(_ claim: String) -> [BriefSection] {
        var headers: [(label: String, title: String, start: String.Index, bodyStart: String.Index)] = []
        var cursor = claim.startIndex
        while cursor < claim.endIndex {
            let lineEnd = claim[cursor...].firstIndex(of: "\n") ?? claim.endIndex
            if let head = parseBriefHeader(String(claim[cursor..<lineEnd])) {
                let bodyStart = lineEnd == claim.endIndex
                    ? claim.endIndex : claim.index(after: lineEnd)
                headers.append((head.label, head.title, cursor, bodyStart))
            }
            cursor = lineEnd == claim.endIndex ? claim.endIndex : claim.index(after: lineEnd)
        }
        if headers.isEmpty {
            return [BriefSection(
                ordinal: -1, label: "序", title: "全文（无节标题）",
                firstLine: firstLine(of: claim, limit: 60),
                textRange: claim.startIndex..<claim.endIndex)]
        }
        var sections: [BriefSection] = []
        if let first = headers.first, first.start > claim.startIndex {
            let preamble = claim[claim.startIndex..<first.start]
            sections.append(BriefSection(
                ordinal: -1, label: "序", title: "简报开头（未编节）",
                firstLine: firstLine(of: String(preamble), limit: 60),
                textRange: claim.startIndex..<first.start))
        }
        for (index, header) in headers.enumerated() {
            let end = index + 1 < headers.count
                ? headers[index + 1].start : claim.endIndex
            sections.append(BriefSection(
                ordinal: Int(header.label)
                    ?? chineseNumeralValue(header.label) ?? index,
                label: header.label, title: header.title,
                firstLine: firstLine(of: String(claim[header.bodyStart..<end]), limit: 60),
                textRange: header.start..<end))
        }
        return sections
    }


    /// Section selector: "96" or its Chinese numeral = one section; "94-96" (any
    /// dash) = closed
    /// range; "-1" = preamble; else substring match on ordinal + title (may hit many).
    static func selectBriefSections(
        _ token: String, sections: [BriefSection]
    ) throws -> [BriefSection] {
        func ordinal(_ part: String) -> Int? {
            let trimmed = part.trimmingCharacters(in: .whitespaces)
            return Int(trimmed) ?? chineseNumeralValue(trimmed)
        }
        let parts = ["-", "–", "至"]
            .compactMap { separator -> [String]? in
                var split = token.components(separatedBy: separator)
                // A leading minus ("-1-999") yields an empty head; keep the next two.
                if split.count == 3, split[0].isEmpty {
                    split = [separator + split[1], split[2]]
                }
                return split.count > 1 ? split : nil
            }
            .first ?? [token]
        if parts.count == 2, let low = ordinal(parts[0]), let high = ordinal(parts[1]) {
            let span = min(low, high)...max(low, high)
            let hits = sections.filter { span.contains($0.ordinal) }
            guard !hits.isEmpty else {
                throw InformationToolError.invalidArguments("no section in \(token)")
            }
            return hits
        }
        if let target = ordinal(token) {
            let hits = sections.filter { $0.ordinal == target }
            guard !hits.isEmpty else {
                throw InformationToolError.invalidArguments(
                    "no section \(token); use the 节号 from the handshake 章节目录")
            }
            return hits
        }
        let hits = sections.filter {
            $0.label.contains(token) || $0.title.contains(token)
        }
        guard !hits.isEmpty else {
            throw InformationToolError.invalidArguments(
                "no section matches \(token); use the 节号 from the handshake 章节目录")
        }
        return hits
    }

    static func briefSections(
        matching query: String, in claim: String, sections: [BriefSection]
    ) -> [BriefSection] {
        guard !query.isEmpty else { return [] }
        return sections.filter { claim[$0.textRange].contains(query) }
    }
}
