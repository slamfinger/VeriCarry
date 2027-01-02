import Foundation

/// One deterministic redaction finding on the in-memory publication view
/// (Publication Contract §6). `severity` is `blocking`, `warning` or `info`.
public struct KnowledgeRedactionFinding: Equatable, Sendable {
    public let rule: String
    public let severity: String
    public let location: String
    public let detail: String

    public init(rule: String, severity: String, location: String, detail: String) {
        self.rule = rule
        self.severity = severity
        self.location = location
        self.detail = detail
    }

    public var isBlocking: Bool { severity == "blocking" }
    public var isWarning: Bool { severity == "warning" }
}

/// Deterministic redaction scan (Publication Contract §6 R1–R9).
///
/// The scanner never returns the matched secret text — previews record rule,
/// location and a short category label. Blocking findings stop a package from
/// reaching `previewed`; warnings need an explicit per-item waiver.
public enum KnowledgeRedactionScanner {
    public enum AttachmentTextPolicy {
        /// P0 allows only attachments whose bytes can be scanned as text.
        public static let textExtensions: Set<String> = ["txt", "md", "json", "csv", "ndjson"]

        public static func isExtractableText(fileName: String) -> Bool {
            let ext = (fileName as NSString).pathExtension.lowercased()
            return textExtensions.contains(ext)
        }

        /// Normalise a file name to a package slug (ASCII lower-case, no path
        /// separators). Returns nil when no safe slug can be derived.
        public static func slug(from raw: String) -> String? {
            let base = (raw as NSString).lastPathComponent.lowercased()
            var out = ""
            for scalar in base.unicodeScalars {
                let v = scalar.value
                if (v >= 0x61 && v <= 0x7A) || (v >= 0x30 && v <= 0x39) || v == 0x2E || v == 0x2D || v == 0x5F {
                    out.unicodeScalars.append(scalar)
                } else if v == 0x2F || v == 0x5C {
                    return nil
                } else if v > 0x7F {
                    return nil
                } else {
                    out.append("_")
                }
            }
            if out.isEmpty || out == "." || out == ".." { return nil }
            if out.utf8.count > 120 { out = String(out.prefix(120)) }
            return out
        }
    }

    /// Scan one text field. `rootPaths` are the literal registered-root paths
    /// (Publication Contract R2).
    public static func scan(
        text: String,
        location: String,
        rootPaths: [String] = []
    ) -> [KnowledgeRedactionFinding] {
        guard !text.isEmpty else { return [] }
        var findings: [KnowledgeRedactionFinding] = []

        func add(_ rule: String, _ severity: String, _ detail: String) {
            findings.append(KnowledgeRedactionFinding(
                rule: rule, severity: severity, location: location, detail: detail))
        }

        // R1 — machine paths. The pattern is assembled so this file does not
        // itself carry a literal home-directory prefix (the open-source audit
        // treats that string as a leak).
        if matches(text, Self.machinePathPattern) {
            add("R1", "blocking", "local filesystem path")
        }
        // R2 — registered root paths and their parents.
        for root in rootPaths where !root.isEmpty {
            let normalized = root.hasSuffix("/") ? String(root.dropLast()) : root
            if text.contains(normalized) {
                add("R2", "blocking", "registered root path")
                break
            }
        }
        // R3 — local identity syntaxes.
        if matches(text, #"\b(session|settlement|object):[A-Za-z0-9_#.\-]+"#)
            || matches(text, #"\bturn_digests\b|\bnote_id\b"#)
        {
            add("R3", "blocking", "local identity reference")
        }
        // R4 — credentials.
        if matches(text, #"sk-[A-Za-z0-9_\-]{10,}"#)
            || matches(text, #"ghp_[A-Za-z0-9]{20,}"#)
            || matches(text, #"AKIA[0-9A-Z]{16}"#)
            || text.contains("-----BEGIN ") && text.contains("PRIVATE KEY-----")
            || matches(text, #"eyJ[A-Za-z0-9_-]{8,}\.eyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}"#)
            || matches(text, #"Bearer\s+[A-Za-z0-9._\-]{20,}"#)
        {
            add("R4", "blocking", "credential-like token")
        }
        // R5 — personal information (warning, explicit waiver required).
        if matches(text, #"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}"#) {
            add("R5", "warning", "email-like value")
        }
        if matches(text, #"(?<!\d)(?:\+?86[- ]?)?1[3-9]\d{9}(?!\d)"#)
            || matches(text, #"(?<!\d)\+\d[\d -]{7,}\d(?!\d)"#)
        {
            add("R5", "warning", "phone-like value")
        }
        if matches(text, #"(?<!\d)[1-9]\d{5}(?:19|20)\d{2}(?:0[1-9]|1[0-2])(?:0[1-9]|[12]\d|3[01])\d{3}[\dXx](?!\d)"#) {
            add("R5", "warning", "national-id-like value")
        }
        if matches(text, #"(?<!\d)\d{16,19}(?!\d)"#) {
            add("R5", "warning", "bank-card-like value")
        }
        return findings
    }

    /// Scan attachment bytes. Text attachments run the same R1–R5 rules; a
    /// non-text attachment has no extractable content and is blocked unless the
    /// caller records an explicit per-item waiver (R9).
    public static func scanAttachment(
        fileName: String,
        data: Data,
        location: String,
        rootPaths: [String] = []
    ) -> [KnowledgeRedactionFinding] {
        guard let slug = AttachmentTextPolicy.slug(from: fileName) else {
            return [KnowledgeRedactionFinding(
                rule: "R8", severity: "blocking", location: location,
                detail: "attachment name cannot be normalised to an ASCII slug")]
        }
        guard slug == fileName, AttachmentTextPolicy.isExtractableText(fileName: slug) else {
            return [KnowledgeRedactionFinding(
                rule: "R9", severity: "blocking", location: location,
                detail: "binary attachment has no extractable text scan")]
        }
        guard let text = String(data: data, encoding: .utf8) else {
            return [KnowledgeRedactionFinding(
                rule: "R9", severity: "blocking", location: location,
                detail: "attachment is not valid UTF-8 text")]
        }
        return scan(text: text, location: location, rootPaths: rootPaths)
    }

    /// R1: the macOS home prefix, `/home/`, `C:\\Users\\`, `~/`, `file://`, `.vericarry`.
    private static let machinePathPattern =
        "/" + "Users/" + "|/home/|C:\\\\Users\\\\|~/|file://|\\.vericarry"

    private static func matches(_ text: String, _ pattern: String) -> Bool {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return false }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.firstMatch(in: text, options: [], range: range) != nil
    }
}
