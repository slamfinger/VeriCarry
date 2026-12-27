import Foundation
import VeriCarryRuntimeContract
#if VERICARRY_CORE_PACKAGE
import VeriCarryInferenceHost
#endif

// The production wiring of the managed-continuation contract: the source
// capture, the model call and the producer identity that
// `runNativeManagedCont` binds to `ManagedContinuation.run`.
// `ManagedContEntry.swift` keeps only the handler and the values the
// HTTP layer parses and reports.

/// What `lstat` would say about a path without following it. Windows has no
/// `lstat`, and every caller here needs the answer, not the `stat` struct.
private enum ManagedEntryKind {
    case symlink, directory, regularFile, other
}

private func managedEntryKind(atPath path: String) -> ManagedEntryKind? {
    #if os(Windows)
    // Foundation reports a reparse point without following it, which is the
    // question a `lstat` caller asks.
    guard let values = try? URL(fileURLWithPath: path).resourceValues(
        forKeys: [.isSymbolicLinkKey, .isDirectoryKey, .isRegularFileKey]) else { return nil }
    if values.isSymbolicLink == true { return .symlink }
    if values.isDirectory == true { return .directory }
    if values.isRegularFile == true { return .regularFile }
    return .other
    #else
    var info = stat()
    #if canImport(Darwin)
    guard path.withCString({ Darwin.lstat($0, &info) }) == 0 else { return nil }
    #else
    guard path.withCString({ Glibc.lstat($0, &info) }) == 0 else { return nil }
    #endif
    switch info.st_mode & S_IFMT {
    case S_IFLNK: return .symlink
    case S_IFDIR: return .directory
    case S_IFREG: return .regularFile
    default: return .other
    }
    #endif
}

// MARK: - Production adapter (NativeMLX wiring)

/// The one model call the managed pipeline needs. It receives the messages AFTER
/// the declared sources were injected, so the `used` evidence describes exactly
/// what the model saw.
typealias ManagedContinuationGenerate =
    @Sendable (
        _ request: ManagedContinuationRequest,
        _ messages: [JSONValue]
    ) async throws -> GenerationResult

func makeMLXManagedContHandler(
    modelPath: String,
    generate: @escaping ManagedContinuationGenerate
) -> ManagedContinuationHandler {
    { request in
        try await runNativeManagedCont(
            request: request, modelPath: modelPath, generate: generate)
    }
}

enum ManagedSourceCaptureError: Error {
    case unknownRoot(String)
    case unreadableRoot(String)
    case unsafeEntry(String)
    case enumerationFailed(String)
    case resourceLimit(String)
}

/// Reads the declared sources with the same scan policy the IS scanner applies to
/// a work root. Root identity, descendant type, enumeration completeness and
/// aggregate memory use are all checked before the snapshot can reach generation.
enum ManagedSourceCapture {
    struct Limits {
        let maxRoots: Int
        let maxDepth: Int
        let maxVisitedEntries: Int
        let maxFiles: Int
        let fileByteCap: Int
        let maxTotalBytesRead: Int

        init(
            maxRoots: Int = 16,
            maxDepth: Int = 4,
            maxVisitedEntries: Int = 16_384,
            maxFiles: Int = 4_096,
            fileByteCap: Int = 1 << 20,
            maxTotalBytesRead: Int = 64 << 20
        ) {
            self.maxRoots = maxRoots
            self.maxDepth = maxDepth
            self.maxVisitedEntries = maxVisitedEntries
            self.maxFiles = maxFiles
            self.fileByteCap = fileByteCap
            self.maxTotalBytesRead = maxTotalBytesRead
        }

        static let production = Limits()
    }

    static let fileByteCap = 1 << 20
    static let maxDepth = 4
    /// Per-turn prompt budget for injected sources. Declared entries that do not
    /// fit stay declared-only; they are never truncated into `used` evidence.
    static let injectionByteBudget = 64 * 1024

    static func capture(
        _ request: SnapshotContract.Request,
        database: ESISDatabase,
        limits: Limits = .production
    ) throws -> ManagedContinuation.Captured {
        guard limits.maxRoots >= 0, limits.maxDepth >= 0,
              limits.maxVisitedEntries >= 0, limits.maxFiles >= 0,
              limits.fileByteCap >= 0, limits.maxTotalBytesRead >= 0 else {
            throw ManagedSourceCaptureError.resourceLimit("negative capture limit")
        }
        guard request.rootIDs.count <= limits.maxRoots,
              Set(request.rootIDs).count == request.rootIDs.count else {
            throw ManagedSourceCaptureError.resourceLimit("root count or duplicate root ID")
        }

        try Task.checkCancellation()
        let fm = FileManager.default
        var entries: [SnapshotContract.DeclaredEntry] = []
        var totalVisited = 0
        var totalFiles = 0
        var totalBytesRead = 0

        for rootID in request.rootIDs.sorted() {
            try Task.checkCancellation()
            // Reject a symlink at the registered root itself before the locator
            // helper canonicalizes it. Otherwise moving the original directory
            // elsewhere and replacing its old path with a symlink back to that
            // inode would silently turn the registered root into an alias.
            let registeredPath: String
            do {
                guard let row = try database.listRoots().first(where: { $0.rootID == rootID }),
                      row.locatorType == "path",
                      let path = row.displayName, !path.isEmpty else {
                    throw ManagedSourceCaptureError.unknownRoot(rootID)
                }
                registeredPath = path
            } catch let error as ManagedSourceCaptureError {
                throw error
            } catch {
                throw ManagedSourceCaptureError.unreadableRoot(rootID)
            }
            guard managedEntryKind(atPath: registeredPath) == .directory else {
                throw ManagedSourceCaptureError.unsafeEntry(registeredPath)
            }

            let identity: ESISDatabase.RootLocatorSnapshot
            do {
                identity = try database.rootLocatorSnapshot(rootID: rootID)
            } catch {
                throw ManagedSourceCaptureError.unreadableRoot(rootID)
            }
            let root = URL(fileURLWithPath: identity.path, isDirectory: true)
            var enumerationFailure: String?
            guard let enumerator = fm.enumerator(
                at: root,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles, .skipsPackageDescendants],
                errorHandler: { url, error in
                    enumerationFailure = "\(url.path): \(error.localizedDescription)"
                    return false
                }) else {
                throw ManagedSourceCaptureError.unreadableRoot(rootID)
            }

            let filesBeforeRoot = totalFiles
            var relativePaths: [String] = []
            while let object = enumerator.nextObject() {
                try Task.checkCancellation()
                guard let url = object as? URL else {
                    throw ManagedSourceCaptureError.enumerationFailed(rootID)
                }
                totalVisited += 1
                guard totalVisited <= limits.maxVisitedEntries else {
                    throw ManagedSourceCaptureError.resourceLimit("visited entry limit exceeded")
                }

                guard let kind = managedEntryKind(atPath: url.path) else {
                    throw ManagedSourceCaptureError.enumerationFailed(url.path)
                }
                switch kind {
                case .symlink:
                    enumerator.skipDescendants()
                    throw ManagedSourceCaptureError.unsafeEntry(url.path)
                case .directory:
                    continue
                case .regularFile:
                    break
                case .other:
                    throw ManagedSourceCaptureError.unsafeEntry(url.path)
                }

                let relative = relativePath(of: url, under: root)
                guard !relative.isEmpty else {
                    throw ManagedSourceCaptureError.unsafeEntry(url.path)
                }
                guard relative.split(separator: "/").count <= limits.maxDepth else {
                    continue
                }
                relativePaths.append(relative)
                totalFiles += 1
                guard totalFiles <= limits.maxFiles else {
                    throw ManagedSourceCaptureError.resourceLimit("file count limit exceeded")
                }
            }
            if let enumerationFailure {
                throw ManagedSourceCaptureError.enumerationFailed(enumerationFailure)
            }

            try Task.checkCancellation()
            let captured: [ESISDatabase.RootFileSnapshot]
            do {
                captured = try database.captureRootFiles(
                    rootID: rootID, expected: identity, relativePaths: relativePaths,
                    maximumFiles: limits.maxFiles - filesBeforeRoot,
                    maximumBytesPerFile: limits.fileByteCap,
                    maximumTotalBytesRead: limits.maxTotalBytesRead - totalBytesRead)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw ManagedSourceCaptureError.unreadableRoot(rootID)
            }
            for file in captured {
                try Task.checkCancellation()
                totalBytesRead += file.data.count
                guard totalBytesRead <= limits.maxTotalBytesRead else {
                    throw ManagedSourceCaptureError.resourceLimit("aggregate byte limit exceeded")
                }
                guard String(data: file.data, encoding: .utf8) != nil else { continue }
                entries.append(
                    try SnapshotContract.DeclaredEntry(
                        fileRootID: rootID,
                        relativePath: file.relativePath,
                        sha256: SnapshotContract.sha256Hex(file.data),
                        byteSource: .embedded(file.data),
                        size: file.data.count,
                        statIdentity: file.statIdentity))
            }
        }
        return .init(entries: entries)
    }

    /// Injects the captured versions and reports exactly the ones that went in.
    /// The block is appended to the trailing user turn: the leading prefix stays
    /// byte-stable so a managed run cannot destroy cross-ES KV bindings.
    static func inject(
        declared: SnapshotContract.Declared,
        messages: [JSONValue]
    ) -> (messages: [JSONValue], used: [SnapshotContract.UsedItem]) {
        var used: [SnapshotContract.UsedItem] = []
        var blocks: [String] = []
        var spent = 0
        let ordered = declared.entries.sorted {
            $0.identity.identifier < $1.identity.identifier
        }
        for entry in ordered {
            guard case .embedded(let data) = entry.byteSource,
                let text = String(data: data, encoding: .utf8)
            else { continue }
            let block = """
                <source root_id="\(entry.rootID ?? "")" path="\(entry.relativePath ?? "")" sha256="\(entry.digest)">
                \(text)
                </source>
                """
            guard spent + block.utf8.count <= injectionByteBudget else { continue }
            spent += block.utf8.count
            blocks.append(block)
            used.append(
                .from(declared: entry, injectedAs: "context[\(used.count)]"))
        }
        guard !blocks.isEmpty else { return (messages, []) }

        let context = blocks.joined(separator: "\n\n")
        var augmented = messages
        if let lastUser = augmented.lastIndex(where: {
            $0.object?["role"]?.string == "user"
        }), var object = augmented[lastUser].object,
            let content = object["content"]
        {
            // A content-part array stays an array: the context becomes one more
            // text part with the same "\n\n" separator, so the flattened text the
            // engine reads (messageText) is byte-identical while images and other
            // non-text parts stay where the client put them.
            if case .array(var parts) = content {
                parts.append(
                    .object([
                        "type": .string("text"),
                        "text": .string("\n\n" + context),
                    ]))
                object["content"] = .array(parts)
            } else {
                object["content"] = .string(content.messageText + "\n\n" + context)
            }
            augmented[lastUser] = .object(object)
        } else {
            augmented.append(
                .object(["role": .string("user"), "content": .string(context)]))
        }
        return (augmented, used)
    }

    static func relativePath(of url: URL, under root: URL) -> String {
        let rootParts = Array(root.standardizedFileURL.pathComponents.dropFirst())
        let fileParts = Array(url.standardizedFileURL.pathComponents.dropFirst())
        guard fileParts.count >= rootParts.count,
              Array(fileParts.prefix(rootParts.count)) == rootParts else { return "" }
        return fileParts.dropFirst(rootParts.count).joined(separator: "/")
    }
}

/// Carries the model output from G back to the caller. `run` returns only the
/// committed receipt, so the produced text is handed over through this box
/// instead of being re-read from storage (a replay has no fresh output).
final class ManagedProduced: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: (text: String, usage: GenerationUsageReport?)?

    var value: (text: String, usage: GenerationUsageReport?)? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return stored
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            stored = newValue
        }
    }
}

/// The product's single managed pipeline: P1 → S → G → P2 through the core, with
/// the runtime's real source capture, model call and settlement gate.
func runNativeManagedCont(
    request: ManagedContinuationRequest,
    modelPath: String,
    generate: @escaping ManagedContinuationGenerate
) async throws -> ManagedContinuationResult {
    let db = try ESISDatabase(
        url: ManagedPaths.databaseURL, createIfNeeded: true)
    try db.runMigrations()
    let producer = ProducerIdentity.identity(fromPath: modelPath)
    // One contract for the declared snapshot and the settlement gate, so the
    // fingerprint's `contract` dimension and the settled payload cannot drift.
    let contract = InformationLoop.chatResultContractJSON

    let snapshotRequest = SnapshotContract.Request(
        kind: "managed_continuation",
        rootIDs: request.rootIDs,
        contractJSON: contract,
        recomputePolicy: request.policy.rawValue,
        idempotencyKey: request.idempotencyKey)

    let childStateID =
        request.consumerESStateID ?? "es-\(UUID().uuidString.lowercased())"
    guard let anchorPosition = try db.executionStatePosition(request.anchorESStateID) else {
        throw ManagedRefusal.Refusal(
            cause: .invalidAnchor, origin: .admission, phase: .p1,
            evidence: ["state_id": request.anchorESStateID, "reason": "unknown_state"])
    }

    let config = ManagedContinuation.Config(
        executionID: "mc-\(UUID().uuidString.lowercased())",
        anchorStateID: request.anchorESStateID,
        policy: request.policy,
        snapshotRequest: snapshotRequest,
        childStateID: childStateID,
        childModelIdentity: producer.model,
        childPosition: anchorPosition + 1,
        identity: producer,
        idempotencyKey: request.idempotencyKey)

    let produced = ManagedProduced()

    let outcome: ManagedContinuation.Outcome
    do {
        outcome = try await ManagedContinuation.run(
            db: db,
            config: config,
            capture: { try ManagedSourceCapture.capture($0, database: db) },
            generate: { declared in
                let injection = ManagedSourceCapture.inject(
                    declared: declared, messages: request.messages)
                let result = try await generate(request, injection.messages)
                // T-1: an output the generator cannot attest as complete is not a
                // settled record. Throwing here is the only safe place — G runs
                // before P2, so nothing has been written and nothing can be reused.
                guard result.completion.isSettleable else {
                    throw ManagedRefusal.Refusal(
                        cause: .generationIncomplete, origin: .admission, phase: .g,
                        evidence: ["completion": result.completion.wireName])
                }
                produced.value = (result.text, result.usage)
                let settled = try SettlementAuthority.authorize(
                    generatedText: result.text, contractJSON: contract,
                    verifiedBindings: [:])
                return ManagedContinuation.Generated(
                    used: injection.used, settled: settled, nextInput: result.text)
            })
    } catch let refusal as ManagedRefusal.Refusal {
        // A refusal raised inside G reaches the entry as its own typed failure;
        // the core only returns refusals it decided itself.
        throw ManagedContinuationFailure.refused(refusal)
    }

    switch outcome {
    case .refused(let refusal, _):
        throw ManagedContinuationFailure.refused(refusal)
    case .committed(let committed):
        let fresh = produced.value
        let content: String
        if committed.reusedExecution {
            content = try replayContent(
                db: db, settlementID: committed.settlementID,
                expectedStateID: committed.childStateID)
        } else {
            guard let fresh else {
                throw ESISDatabase.DatabaseError.sql(
                    "Managed continuation committed without a generated result")
            }
            content = fresh.text
        }
        return ManagedContinuationResult(
            content: content,
            toolCalls: [],
            usage: committed.reusedExecution ? nil : fresh?.usage,
            executionID: committed.executionID,
            childESStateID: committed.childStateID,
            settlementID: committed.settlementID,
            declaredSnapshotID: committed.declaredSnapshotID,
            finalSnapshotID: committed.finalSnapshotID,
            fingerprint: committed.fingerprint,
            modelCalls: committed.modelCalls,
            settlementsWritten: committed.settlementsWritten,
            replayable: committed.replayable,
            recomputed: committed.recomputed,
            reusedExecution: committed.reusedExecution)
    }
}

/// A replay serves the value the prior attempt settled, never a regenerated one.
/// The chat result contract seals the whole message under `content`.
func replayContent(
    db: ESISDatabase, settlementID: String, expectedStateID: String
) throws -> String {
    guard let receipt = try db.settlementReceipt(settlementID) else {
        throw ESISDatabase.DatabaseError.sql(
            "Managed continuation replay: settlement receipt is missing")
    }
    guard receipt.validity == "valid", receipt.stateID == expectedStateID else {
        throw ESISDatabase.DatabaseError.sql(
            "Managed continuation replay: settlement is invalid or bound to another state")
    }
    let value = try JSONSerialization.jsonObject(with: receipt.payload)
    guard let object = value as? [String: Any],
          let content = object["content"] as? String, !content.isEmpty else {
        throw ESISDatabase.DatabaseError.sql(
            "Managed continuation replay: settlement receipt has no non-empty content")
    }
    return content
}
