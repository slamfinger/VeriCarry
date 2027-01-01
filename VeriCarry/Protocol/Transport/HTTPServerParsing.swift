import Foundation
import LOCALBCore
import VeriCarryRuntimeContract
#if VERICARRY_CORE_PACKAGE
import VeriCarryInferenceHost
import VeriCarrySocketTransport
#endif
#if canImport(Dispatch)
import Dispatch
#endif

extension HTTPServer {
    // MARK: - JSON

    func decodeJSONObject(
        _ body: Data
    ) throws -> [String: Any] {

        guard
            !body.isEmpty,

            let json =
                try? JSONSerialization.jsonObject(
                    with: body
                ) as? [String: Any]
        else {
            throw HTTPServerError.badRequest(
                "Malformed JSON body"
            )
        }

        return json
    }

    // MARK: - HTTP Parsing

    /// Pure request-head parser — the single interpretation point between the
    /// raw request bytes and everything downstream (verification, routing,
    /// dispatch). LOCALB B3 parser-gate guarantees:
    ///
    /// - The request-line method token is preserved exactly: it must already
    ///   be canonical uppercase ASCII (letters/digits/hyphen, 1–16 bytes). A
    ///   lowercase method is rejected, never silently uppercased.
    /// - The exact origin-form request target (query included) is preserved
    ///   verbatim; the route path is derived exactly once from that validated
    ///   target and must never be re-derived after authorization.
    /// - Duplicate header names (case-insensitive) are rejected outright —
    ///   never resolved by dictionary overwrite.
    /// - Body framing is Content-Length only (plain decimal digits); any
    ///   Transfer-Encoding header is rejected.
    /// - HTTP/1.1 requires exactly one non-empty Host; the authority comes
    ///   from that single accepted value.
    enum HTTPRequestHeadParser {

        struct Head {
            let method: String
            let requestTarget: String
            let path: String
            let authority: String
            let headers: [String: String]
            let contentLength: Int
        }

        static let maxTargetBytes = 8_192
        static let maxMethodBytes = 16

        // RFC 9112 token characters. Field names are case-insensitive, so
        // both cases are valid raw tokens; the parser normalizes to
        // lower-case after validation.
        private static let tokenNameCharacters = Set(
            "abcdefghijklmnopqrstuvwxyz"
                + "ABCDEFGHIJKLMNOPQRSTUVWXYZ"
                + "0123456789!#$%&'*+-.^_`|~"
        )

        static func parse(_ headerText: String) throws -> Head {
            let lines = headerText.components(separatedBy: "\r\n")

            guard let requestLine = lines.first else {
                throw HTTPServerError.badRequest("Missing request line")
            }

            guard requestLine.utf8.count <= HTTPServer.maxHeaderLineBytes else {
                throw HTTPServerError.payloadTooLarge
            }

            // Strict request-line parsing (RFC 9112): exactly three
            // SP-separated components. Empty subsequences are NOT omitted, so
            // leading, trailing, or doubled spaces yield a wrong part count
            // (or an empty method/version token) and are rejected — never
            // silently normalized.
            let requestParts = requestLine.split(
                separator: " ",
                omittingEmptySubsequences: false
            )

            guard requestParts.count == 3 else {
                throw HTTPServerError.badRequest("Malformed request line")
            }

            let method = String(requestParts[0])
            guard isCanonicalMethodToken(method) else {
                throw HTTPServerError.badRequest(
                    "Non-canonical HTTP method: \(method)"
                )
            }

            let target = String(requestParts[1])

            guard let version = validateVersion(String(requestParts[2])) else {
                throw HTTPServerError.badRequest("Unsupported HTTP version")
            }

            try validateTarget(target)

            // The route path is derived exactly once, here, from the same
            // validated target bytes that a request proof must sign.
            let path = String(
                target.split(
                    separator: "?",
                    maxSplits: 1,
                    omittingEmptySubsequences: false
                ).first ?? ""
            )

            guard !path.isEmpty else {
                throw HTTPServerError.badRequest("Empty request target")
            }

            var headers: [String: String] = [:]
            var seenNames = Set<String>()
            var headerCount = 0

            for line in lines.dropFirst() {
                if line.isEmpty { continue }
                headerCount += 1

                guard headerCount <= HTTPServer.maxHeaderCount else {
                    throw HTTPServerError.payloadTooLarge
                }

                guard line.utf8.count <= HTTPServer.maxHeaderLineBytes else {
                    throw HTTPServerError.payloadTooLarge
                }

                guard let colon = line.firstIndex(of: ":") else {
                    throw HTTPServerError.badRequest("Malformed header")
                }

                // RFC 9112: whitespace between a header field name and the
                // colon MUST be rejected. The RAW name is validated as a token
                // first (SP/HTAB are not token characters); only then is the
                // case normalized. Illegal whitespace is never trimmed into
                // acceptance.
                let rawName = String(line[..<colon])
                guard !rawName.isEmpty,
                      tokenNameCharacters.isSuperset(of: rawName)
                else {
                    throw HTTPServerError.badRequest("Malformed header name")
                }
                let name = rawName.lowercased()

                let value = String(line[line.index(after: colon)...])
                    .trimmingCharacters(in: .whitespaces)

                guard !value.utf8.contains(where: { $0 < 0x20 || $0 == 0x7F })
                else {
                    throw HTTPServerError.badRequest(
                        "Header value contains control characters"
                    )
                }

                // Duplicate names (including case variants) are rejected
                // instead of letting dictionary assignment pick a winner.
                guard seenNames.insert(name).inserted else {
                    throw HTTPServerError.badRequest(
                        "Duplicate header: \(name)"
                    )
                }

                headers[name] = value
            }

            // Framing: Content-Length only. Any Transfer-Encoding header —
            // even an empty one — is ambiguous with chunked framing and is
            // rejected.
            if let transferEncoding = headers["transfer-encoding"] {
                throw HTTPServerError.unsupportedTransferEncoding(
                    transferEncoding.isEmpty ? "(empty)" : transferEncoding
                )
            }

            let contentLength: Int
            if let rawLength = headers["content-length"] {
                guard let parsed = parseStrictContentLength(rawLength) else {
                    throw HTTPServerError.badRequest("Invalid Content-Length")
                }
                contentLength = parsed
            } else {
                contentLength = 0
            }

            guard contentLength <= HTTPServer.maxBodyBytes else {
                throw HTTPServerError.payloadTooLarge
            }

            // Authority comes from the single accepted Host value.
            let host = headers["host"]
            if version == "HTTP/1.1" {
                guard let host, !host.isEmpty else {
                    throw HTTPServerError.badRequest(
                        "HTTP/1.1 requires a non-empty Host header"
                    )
                }
            }

            return Head(
                method: method,
                requestTarget: target,
                path: path,
                authority: host ?? "",
                headers: headers,
                contentLength: contentLength
            )
        }

        static func isCanonicalMethodToken(_ token: String) -> Bool {
            let bytes = token.utf8
            guard (1...maxMethodBytes).contains(bytes.count) else {
                return false
            }
            return bytes.allSatisfy { byte in
                (UInt8(ascii: "A") ... UInt8(ascii: "Z")).contains(byte)
                    || (UInt8(ascii: "0") ... UInt8(ascii: "9")).contains(byte)
                    || byte == UInt8(ascii: "-")
            }
        }

        private static func validateVersion(_ raw: String) -> String? {
            let upper = raw.uppercased()
            return (upper == "HTTP/1.1" || upper == "HTTP/1.0") ? upper : nil
        }

        private static func validateTarget(_ target: String) throws {
            guard target.hasPrefix("/") else {
                throw HTTPServerError.badRequest(
                    "Request target must be origin-form"
                )
            }

            guard !target.contains("#") else {
                throw HTTPServerError.badRequest(
                    "Request target must not contain a fragment"
                )
            }

            guard target.utf8.allSatisfy({ $0 > 0x20 && $0 != 0x7F }) else {
                throw HTTPServerError.badRequest(
                    "Request target contains whitespace or control characters"
                )
            }

            guard target.utf8.count <= maxTargetBytes else {
                throw HTTPServerError.payloadTooLarge
            }
        }

        private static func parseStrictContentLength(_ raw: String) -> Int? {
            guard !raw.isEmpty else { return nil }
            var value = 0
            for byte in raw.utf8 {
                guard (UInt8(ascii: "0") ... UInt8(ascii: "9")).contains(byte)
                else {
                    return nil
                }
                let digit = Int(byte - UInt8(ascii: "0"))
                if value > (Int.max - digit) / 10 { return nil }
                value = value * 10 + digit
            }
            return value
        }
    }

    func readRequest(
        from connection: any WireConnection
    ) async throws -> HTTPRequest {
        let clock = ContinuousClock()
        let headerDeadline = clock.now.advanced(by: requestLimits.headerTimeout)
        var buffer = Data()
        let delimiter = Data("\r\n\r\n".utf8)
        var headerRange: Range<Data.Index>?

        while headerRange == nil {
            // Look for the head's end BEFORE bounding anything: once the
            // delimiter is in the buffer, the bytes behind it are body and are
            // bounded by Content-Length / maxBodyBytes, not by the header cap.
            // Bounding the whole buffer first rejected a legal head whose length
            // is within the last 3 bytes of maxHeaderBytes (a delimiter cannot
            // fit without crossing the cap) and any head that a single read
            // carried past the cap together with its body.
            if let found = buffer.range(of: delimiter) {
                guard found.lowerBound <= Self.maxHeaderBytes else {
                    throw HTTPServerError.payloadTooLarge
                }
                headerRange = found
                break
            }
            // No delimiter yet, so the buffer is all head: bound it before
            // reading more.
            if buffer.count > Self.maxHeaderBytes {
                throw HTTPServerError.payloadTooLarge
            }

            guard
                let chunk = try await receiveBeforeDeadline(
                    from: connection,
                    min: 1,
                    max: Self.receiveChunkSize,
                    deadline: headerDeadline),
                !chunk.isEmpty
            else {
                throw HTTPServerError.clientDisconnected
            }

            buffer.append(chunk)
        }

        guard let headerRange else {
            throw HTTPServerError.badRequest("Malformed headers")
        }
        guard let headerText = String(
            data: buffer[..<headerRange.lowerBound], encoding: .utf8)
        else {
            throw HTTPServerError.badRequest("Headers are not valid UTF-8")
        }

        let head = try Self.HTTPRequestHeadParser.parse(headerText)

        if let expect = head.headers["expect"] {
            let normalizedExpect = expect
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            if normalizedExpect.isEmpty {
                // No Expect header.
            } else if normalizedExpect == "100-continue" {
                connection.send(
                    Data("HTTP/1.1 100 Continue\r\n\r\n".utf8),
                    isComplete: false,
                    completion: { _ in })
            } else {
                throw HTTPServerError.expectationFailed
            }
        }

        let bodyStart = headerRange.upperBound
        var body = buffer.subdata(in: bodyStart..<buffer.count)
        let contentLength = head.contentLength
        if contentLength > body.count {
            // Content-Length is already capped by maxBodyBytes; pre-sizing
            // avoids regrowth copies while the loop appends 32 KiB chunks.
            body.reserveCapacity(contentLength)
        }

        if contentLength == 0, !body.isEmpty {
            throw HTTPServerError.badRequest(
                "Request body requires Content-Length")
        }
        if body.count > contentLength {
            body = body.prefix(contentLength)
        }

        // One absolute body deadline. Receiving small chunks never extends it.
        let bodyDeadline = clock.now.advanced(by: requestLimits.bodyTimeout)
        while body.count < contentLength {
            guard
                let chunk = try await receiveBeforeDeadline(
                    from: connection,
                    min: 1,
                    max: min(
                        Self.receiveChunkSize,
                        contentLength - body.count),
                    deadline: bodyDeadline),
                !chunk.isEmpty
            else {
                throw HTTPServerError.clientDisconnected
            }

            let remaining = contentLength - body.count
            if chunk.count > remaining {
                body.append(chunk.prefix(remaining))
                break
            }
            body.append(chunk)
        }

        guard body.count == contentLength else {
            throw HTTPServerError.clientDisconnected
        }

        return HTTPRequest(
            method: head.method,
            path: head.path,
            requestTarget: head.requestTarget,
            authority: head.authority,
            headers: head.headers,
            body: body)
    }

    private func receiveBeforeDeadline(
        from connection: any WireConnection,
        min: Int,
        max: Int,
        deadline: ContinuousClock.Instant
    ) async throws -> Data? {
        let clock = ContinuousClock()
        let remaining = clock.now.duration(to: deadline)
        guard remaining > .zero else {
            connection.cancel()
            throw HTTPServerError.requestReadTimedOut
        }

        return try await withThrowingTaskGroup(of: Data?.self) { group in
            group.addTask {
                try await connection.receiveAsync(min: min, max: max)
            }
            group.addTask {
                try await Task.sleep(for: remaining)
                throw HTTPServerError.requestReadTimedOut
            }

            do {
                guard let result = try await group.next() else {
                    throw CancellationError()
                }
                group.cancelAll()
                return result
            } catch {
                group.cancelAll()
                // receiveAsync's cancellation handler cancels the connection,
                // forcing the outstanding receive callback to resume.
                connection.cancel()
                throw error
            }
        }
    }
}
