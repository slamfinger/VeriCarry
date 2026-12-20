import Foundation
import CSQLite
import XCTest
@testable import VeriCarryRuntimeContract

/// Retrieval commit and concurrency suite: one atomic claim, source-moved
/// refusal, cross-connection invalidation, concurrent resolve/source updates,
/// streaming scopes, cancellation, advancement fork replay and index-only root
/// adoption/proof semantics.
final class InformationLoopCommitConcurrencyTests: ESISDatabaseTestCase {

    // MARK: - The retrieval commit is one atomic claim

    /// A source that moves between the read and the write refuses the whole
    /// retrieval. The binding cannot be written afterwards: the invalidation
    /// pass that already ran would never see it, and the stale answer would be
    /// advertised as valid permanently.
    func testRetrievalRefusesSourceThatMovedBeforeTheCommit() throws {
        let (url, dbRead) = try open("atomic-refusal")
        let root = try makeWorkRoot()
        // A second connection to the same store: the interleaving under test is
        // between two writers, not between two calls on one handle.
        let dbWrite = try ESISDatabase(url: url)
        defer {
            dbRead.close(); dbWrite.close(); cleanup(url)
            try? FileManager.default.removeItem(at: root)
        }
        try write("omega revision one", to: root, name: "a.md")
        try dbRead.settleWorkRootContents(rootID: "work", rootURL: root, carryText: false)
        let readDigest = try XCTUnwrap(
            try dbRead.settledFileRows(rootID: "work").first?.digest)

        try write("omega revision two", to: root, name: "a.md")
        try dbWrite.settleWorkRootContents(rootID: "work", rootURL: root, carryText: false)
        XCTAssertNotEqual(
            try dbRead.settledFileRows(rootID: "work").first?.digest, readDigest,
            "the second connection must have committed a new revision")

        let demandID = "demand-atomic-refusal"
        let write = ESISDatabase.InformationRetrievalWrite(
            demandID: demandID, stateID: nil, sessionID: nil,
            requestIdentity: "refusal", query: "omega",
            rootIDs: [], includeChat: false, inputDigest: demandID,
            payload: Data("{}".utf8), hitCount: 1, itemIDs: ["file:work/a.md"],
            inputs: [],
            sourceBindings: [.init(
                rootID: "work", relativePath: "a.md",
                expectedDigest: readDigest)])
        XCTAssertThrowsError(try dbRead.recordInformationRetrieval(write)) { error in
            guard case .sourceRevisionChanged(
                let rootID, let relativePath, let expected, _)
                = error as? ESISDatabase.InformationDemandError
            else { return XCTFail("unexpected error: \(error)") }
            XCTAssertEqual(rootID, "work")
            XCTAssertEqual(relativePath, "a.md")
            XCTAssertEqual(expected, readDigest)
        }
        // Refused means rolled back, not partly recorded.
        XCTAssertEqual(try rawText(url, """
        SELECT COUNT(*) FROM settlements WHERE settlement_id='is-retrieval:\(demandID)';
        """), "0")
        XCTAssertEqual(try rawText(url, """
        SELECT COUNT(*) FROM settlement_bindings WHERE settlement_id='is-retrieval:\(demandID)';
        """), "0")
        XCTAssertEqual(try rawText(url, """
        SELECT COUNT(*) FROM information_demands WHERE demand_id='\(demandID)';
        """), "0")
    }

    /// The other order: the binding commits first, then the new revision lands
    /// on a different connection. The invalidation closure has to reach the
    /// result written by the first connection, and the demand-side row must
    /// flip with it.
    func testBindingCommittedFirstIsInvalidatedByAnotherConnection() throws {
        let (url, dbRead) = try open("atomic-invalidate")
        let root = try makeWorkRoot()
        let dbWrite = try ESISDatabase(url: url)
        defer {
            dbRead.close(); dbWrite.close(); cleanup(url)
            try? FileManager.default.removeItem(at: root)
        }
        try write("omega appears here", to: root, name: "a.md")
        try dbRead.settleWorkRootContents(rootID: "work", rootURL: root, carryText: false)

        let loop = InformationLoop(database: dbRead)
        let resolution = try loop.resolve(.init(
            requestIdentity: "binding-first", query: "omega", includeChat: false))
        XCTAssertEqual(resolution.hits.map(\.itemID), ["file:work/a.md"])
        XCTAssertNotNil(try dbRead.informationRetrievalPayload(demandID: resolution.demandID))

        try write("omega appears here, revised", to: root, name: "a.md")
        let report = try dbWrite.settleWorkRootContents(
            rootID: "work", rootURL: root, carryText: false)
        XCTAssertEqual(report.invalidatedSettlements, 0)
        XCTAssertNotNil(
            try dbRead.informationRetrievalPayload(demandID: resolution.demandID),
            "whole-file scan cannot guess the old item's new value")

        let reobserved = try InformationLoop(database: dbRead).resolve(.init(
            requestIdentity: "binding-second-observation",
            query: "omega", includeChat: false))
        XCTAssertEqual(reobserved.hits.first?.lineText, "omega appears here, revised")
        XCTAssertNil(
            try dbRead.informationRetrievalPayload(demandID: resolution.demandID),
            "the item re-observation invalidates the first connection's settlement")
        XCTAssertEqual(try rawText(url, """
        SELECT status FROM retrieval_settlements
        WHERE bridged_settlement_id='\(resolution.retrievalSettlementID)';
        """), "invalidated")
    }

    func testResolveRetriesWhenSourceChangesDuringRead() throws {
        let (url, dbRead) = try open("read-race-retry")
        let root = try makeWorkRoot()
        defer {
            dbRead.close(); cleanup(url)
            try? FileManager.default.removeItem(at: root)
        }
        try write("omega revision 0", to: root, name: "a.md")
        try dbRead.settleWorkRootContents(
            rootID: "work", rootURL: root, carryText: false)

        var didMutate = false
        var mutationError: Error?
        dbRead.beforeRootFileVerificationForTesting = {
            didMutate = true
            do {
                let file = root.appendingPathComponent("a.md")
                let writer = try FileHandle(forWritingTo: file)
                try writer.seek(toOffset: 0)
                try writer.write(contentsOf: Data("omega revision 1".utf8))
                try writer.close()
            } catch {
                mutationError = error
            }
        }

        let resolution = try InformationLoop(database: dbRead).resolve(.init(
            requestIdentity: "read-race-retry", query: "omega", includeChat: false))

        XCTAssertTrue(didMutate)
        XCTAssertNil(mutationError)
        XCTAssertNil(dbRead.beforeRootFileVerificationForTesting)
        XCTAssertTrue(resolution.hits.isEmpty)
        XCTAssertEqual(resolution.staleItemIDs, ["file:work/a.md"])
        XCTAssertEqual(try rawText(url, """
            SELECT COUNT(*) FROM settlement_bindings
            WHERE settlement_id='\(resolution.retrievalSettlementID)'
              AND source_root_id='work';
            """), "0", "the retry must not bind the stale source revision")
    }

    /// Resolves and source updates racing on two connections. After a final
    /// revision, no retrieval that cited the file may still be valid — whatever
    /// the interleaving was, the outcome is the same.
    func testConcurrentResolveAndSourceUpdateLeavesNoStaleResultValid() throws {
        let (url, dbRead) = try open("atomic-race")
        let root = try makeWorkRoot()
        let dbWrite = try ESISDatabase(url: url)
        defer {
            dbRead.close(); dbWrite.close(); cleanup(url)
            try? FileManager.default.removeItem(at: root)
        }
        try write("omega revision 0", to: root, name: "a.md")
        try dbRead.settleWorkRootContents(rootID: "work", rootURL: root, carryText: false)

        let loop = InformationLoop(database: dbRead)
        let lock = NSLock()
        var failures: [String] = []
        func record(_ failure: String) {
            lock.lock(); failures.append(failure); lock.unlock()
        }
        for round in 1...12 {
            let group = DispatchGroup()
            group.enter()
            DispatchQueue.global().async {
                defer { group.leave() }
                do {
                    _ = try loop.resolve(.init(
                        requestIdentity: "race-\(round)", query: "omega",
                        includeChat: false))
                } catch {
                    record("resolve \(round): \(error)")
                }
            }
            group.enter()
            DispatchQueue.global().async {
                defer { group.leave() }
                do {
                    // Atomic replace: a reader sees the old or the new file,
                    // never a truncated one. The helper picks the platform
                    // primitive: Windows refuses MoveFileExW onto a file another
                    // thread holds open (Win32 5) and needs ReplaceFileW, so
                    // Data.write(.atomic) is not a safe stand-in there.
                    try TestFileSystem.replace(
                        root.appendingPathComponent("a.md"),
                        with: Data("omega revision \(round)".utf8))
                    _ = try dbWrite.settleWorkRootContents(
                        rootID: "work", rootURL: root, carryText: false)
                } catch {
                    record("settle \(round): \(error)")
                }
            }
            group.wait()
        }
        XCTAssertTrue(failures.isEmpty, "concurrent rounds failed: \(failures)")

        // One more revision after both lanes stopped: anything that cited the
        // file before this point must have been invalidated by it.
        try TestFileSystem.replace(
            root.appendingPathComponent("a.md"),
            with: Data("omega final revision".utf8))
        _ = try dbWrite.settleWorkRootContents(
            rootID: "work", rootURL: root, carryText: false)

        // Under item-scoped invalidation the stale chain flips at the next
        // re-observation, not at the file reconcile. One more resolve observes
        // the final revision and must retire every earlier citing retrieval.
        let final = try loop.resolve(.init(
            requestIdentity: "race-final", query: "omega", includeChat: false))
        XCTAssertEqual(try rawText(url, """
        SELECT COUNT(*) FROM retrieval_settlements r
        JOIN settlement_bindings b ON b.settlement_id=r.bridged_settlement_id
        WHERE r.status='valid' AND r.bridged_settlement_id <> '\(final.retrievalSettlementID)';
        """), "0", "the re-observation retired every earlier citing retrieval")
    }

    func testStreamingChatScopeIncludesRowsBeyondTopK() throws {
        let (url, db) = try open("streaming-chat-scope")
        defer { db.close(); cleanup(url) }
        let loop = InformationLoop(database: db)

        for index in 0..<220 {
            let userID = try db.appendChatMessage(
                sessionID: "source", role: "user",
                content: "needle in source row \(index)",
                model: nil, createdAt: Date())
            try db.commitChatTurn(
                sessionID: "source", userMessageID: userID,
                assistantText: "acknowledged \(index)", model: nil, createdAt: Date())
        }

        var scopeRows = 0
        try db.forEachChatScopeRow(sessionIDs: ["source"]) { _ in scopeRows += 1 }
        XCTAssertEqual(scopeRows, 440)
        var candidateRows = 0
        try db.forEachChatIndexRow(sessionIDs: ["source"], matchingAny: ["needle"]) {
            _ in candidateRows += 1
        }
        XCTAssertEqual(candidateRows, 220)

        let demand = InformationLoop.Demand(
            sessionID: "consumer", query: "needle", includeChat: true,
            chatSessionIDs: ["source"], limit: 1)
        let first = try loop.resolve(demand)
        XCTAssertEqual(first.hits.count, 1)

        let laterUserID = try db.appendChatMessage(
            sessionID: "source", role: "user",
            content: "needle appended after the first resolution",
            model: nil, createdAt: Date())
        try db.commitChatTurn(
            sessionID: "source", userMessageID: laterUserID,
            assistantText: "acknowledged later", model: nil, createdAt: Date())
        let second = try loop.resolve(demand)
        XCTAssertNotEqual(first.demandID, second.demandID,
                          "a matching row beyond top-K still changes the complete chat scope")
        XCTAssertEqual(second.hits.count, 1)
    }

    func testInformationLoopStreamsOlderCitableSummariesBeyondSnapshotLimit() throws {
        let (url, db) = try open("summary-stream-window")
        defer { db.close(); cleanup(url) }
        let loop = InformationLoop(database: db)
        var oldestSettlementID = ""

        for index in 0..<201 {
            let content = index == 0
                ? "The oldestmarker conclusion remains useful to later execution states."
                : "Recent conclusion number \(index) contains no matching marker."
            let turn = try loop.settleTurn(
                generatedText: content, resolution: nil,
                stateID: "S-summary-window-\(index)", parentStateID: nil,
                position: 0, modelIdentity: "model-a",
                identity: .init(model: "m", tokenizer: "t"),
                sessionID: "producer", summaryQuery: "summary \(index)",
                actions: ["chat.completion"],
                settledAt: Date(timeIntervalSince1970: Double(index + 1)))
            if index == 0 { oldestSettlementID = turn.settlementID }
        }

        let boundedSnapshot = try db.citableSettlementSummaries(sessionID: "consumer")
        XCTAssertEqual(boundedSnapshot.count, 200)
        XCTAssertFalse(boundedSnapshot.contains { $0.settlementID == oldestSettlementID },
                       "the legacy snapshot is intentionally bounded newest-first")

        let resolution = try loop.resolve(.init(
            sessionID: "consumer", query: "oldestmarker", includeChat: false))
        XCTAssertTrue(
            resolution.hits.contains { $0.itemID == "settlement:\(oldestSettlementID)" },
            "InformationLoop must not hide a valid older summary behind the snapshot cap")
    }

    func testCancelledResolveStopsDuringSQLiteScanWithoutPublishingRetrieval() async throws {
        let (url, db) = try open("cancelled-scan")
        let root = try makeWorkRoot()
        defer {
            db.close()
            cleanup(url)
            try? FileManager.default.removeItem(at: root)
        }
        try write("needle in a settled file", to: root, name: "a.md")
        _ = try db.settleWorkRootContents(
            rootID: "work", rootURL: root, carryText: false)

        db.beforeInformationScanRowForTesting = {
            withUnsafeCurrentTask(body: { task in task?.cancel() })
        }
        let loop = InformationLoop(database: db)
        let task = Task {
            try loop.resolve(.init(
                sessionID: "cancelled", requestIdentity: "cancelled-scan",
                query: "needle", rootIDs: ["work"], includeChat: false))
        }

        do {
            _ = try await task.value
            XCTFail("a cancelled retrieval scan must not complete")
        } catch is CancellationError {
            // Expected: cancellation escapes without publishing a partial result.
        }
        XCTAssertEqual(try db.count("information_demands"), 0)
        XCTAssertEqual(try db.count("retrieval_settlements"), 0)
    }

    /// A second child under one demand and parent (retrieval settlement) is not a replacement;
    /// it forks tool continuation inside ES: append one advancement; readers take the latest.
    /// A byte-identical replay stays idempotent and adds no row.
    func testInformationAdvancementReplayIsIdempotentAndForkAppendsChild() throws {
        let (url, db) = try open("demand-advance-idempotent")
        defer { db.close(); cleanup(url) }
        let loop = InformationLoop(database: db)
        let resolution = try loop.resolve(.init(
            sessionID: "s-idempotent", requestIdentity: "request-idempotent",
            query: "a question", includeChat: false))
        let first = try loop.settleTurn(
            generatedText: "answer one", resolution: nil,
            stateID: "S-answer-one", parentStateID: nil, position: 0,
            modelIdentity: "model-a", identity: .init(model: "m", tokenizer: "t"),
            sessionID: nil)
        let write = ESISDatabase.InformationAdvancementWrite(
            demandID: resolution.demandID, stateID: "S-answer-one",
            settlementID: first.settlementID,
            retrievalSettlementID: resolution.retrievalSettlementID,
            actions: ["chat.completion"], result: Data("answer one".utf8))
        let advancementID = try db.recordInformationAdvancement(write)
        let replayID = try db.recordInformationAdvancement(write)
        XCTAssertEqual(replayID, advancementID)
        XCTAssertEqual(try db.count("information_advancements"), 1)

        let second = try loop.settleTurn(
            generatedText: "answer two", resolution: nil,
            stateID: "S-answer-two", parentStateID: nil, position: 0,
            modelIdentity: "model-a", identity: .init(model: "m", tokenizer: "t"),
            sessionID: nil)
        let replacement = ESISDatabase.InformationAdvancementWrite(
            demandID: resolution.demandID, stateID: "S-answer-two",
            settlementID: second.settlementID,
            retrievalSettlementID: resolution.retrievalSettlementID,
            actions: ["chat.completion"], result: Data("answer two".utf8))
        let forkID = try db.recordInformationAdvancement(replacement)
        XCTAssertNotEqual(forkID, advancementID)
        XCTAssertEqual(try db.count("information_advancements"), 2)
        XCTAssertEqual(try db.informationDemand(demandID: resolution.demandID)?.state, "ADVANCED")
        XCTAssertEqual(
            try db.answeredDemand(
                sessionID: "s-idempotent", query: "a question")?.answerSettlementID,
            second.settlementID,
            "分叉后最新一条才是当前答案")
    }

    /// R-17②: after a volume swap device+inode change but the settled bytes stay in place.
    /// The flag has a reason (cannot assume the same directory), but "only a human can clear it"
    /// has none — content testifies for itself: adopt automatically, log an audit row, carry on.
    ///
    /// Replaces the old `testIndexOnlyRetrievalRefusesReplacementRootBeforePublishing`:
    /// it asserted "a byte-identical replacement root must not bypass adoption", now overturned.
    func testIndexOnlyRetrievalAutoAdoptsRootWhoseSettledContentProvesSame() throws {
        let (url, db) = try open("index-only-root-autoadopt")
        let root = try makeWorkRoot()
        defer {
            db.close()
            cleanup(url)
            try? FileManager.default.removeItem(at: root)
        }
        try write("needle in the indexed source", to: root, name: "a.md")
        // A volume swap's real shape is "DB records the old, the file system reports the new". So
        // at settle a probe records the previous volume's pair, then is removed: from then on the
        // DB pair is stale while lstat and fstat report the same real object. Letting the probe
        // keep lying makes "probe says A, fstat says B" — post-adoption reads unverifiable.
        let actual = try ESISDatabase.directoryIdentity(atPath: root.path)
        db.rootDirectoryIdentityProbeForTesting = { _ in
            ESISDatabase.RootDirectoryIdentity(
                device: actual.device - 1, inode: actual.inode)
        }
        _ = try db.settleWorkRootContents(
            rootID: "work", rootURL: root, carryText: false)
        db.rootDirectoryIdentityProbeForTesting = nil

        // The pin stays fail-closed: no quiet bypass because "a retrieval is due".
        XCTAssertThrowsError(try db.rootLocatorSnapshot(rootID: "work"))
        XCTAssertThrowsError(try db.carriedFileContent(
            rootID: "work", relativePath: "a.md"))

        let loop = InformationLoop(database: db)
        let demand = InformationLoop.Demand(
            sessionID: "consumer",
            requestIdentity: "index-only-auto-adopt",
            query: "needle",
            rootIDs: ["work"],
            includeChat: false)
        let resolved = try loop.resolve(demand)
        XCTAssertEqual(resolved.hits.map(\.itemID), ["file:work/a.md"])
        XCTAssertEqual(resolved.staleItemIDs, [])

        // Adoption is explicit and logged: clear the flag and append an audit row, one txn.
        XCTAssertNoThrow(try db.rootLocatorSnapshot(rootID: "work"))
        let audit = try XCTUnwrap(db.resolveIndexIdentity(
            ESISDatabase.rootIdentityAdoptionIdentity(rootID: "work"), policy: .first))
        let payload = try XCTUnwrap(try JSONSerialization.jsonObject(
            with: try db.readObject(audit.objectID)) as? [String: Any])
        XCTAssertEqual(
            payload["schema_version"] as? String,
            ESISDatabase.rootIdentityAdoptionSchema)
        XCTAssertEqual(payload["root_id"] as? String, "work")
        XCTAssertEqual(payload["proved_index_only_files"] as? Int, 1)

        // After adoption targeted reads work: the flag itself was cleared, no side exemption.
        let carried = try XCTUnwrap(try db.carriedFileContent(
            rootID: "work", relativePath: "a.md"))
        XCTAssertEqual(carried.content, Data("needle in the indexed source".utf8))
    }

    /// R-17①: if it cannot be proven, degrade only that root, not the whole DB. Two roots: one has
    /// an identity gap and mismatched content (degrade, flag kept, no audit row), the other is
    /// healthy (hits as usual). Degrading is not silent — the demand logs it in `staleItemIDs`.
    func testUnprovableRootDegradesAloneAndLeavesOtherRootsSearchable() throws {
        let (url, db) = try open("index-only-root-degrade")
        let rootA = try makeWorkRoot()
        let rootB = try makeWorkRoot()
        defer {
            db.close()
            cleanup(url)
            try? FileManager.default.removeItem(at: rootA)
            try? FileManager.default.removeItem(at: rootB)
        }
        try write("needle replaced after settling", to: rootA, name: "a.md")
        try write("needle in the healthy source", to: rootB, name: "b.md")
        // Same: only work-a's DB record stays at the previous volume; work-b holds the real one.
        db.rootDirectoryIdentityProbeForTesting = { path in
            let identity = try ESISDatabase.directoryIdentity(atPath: path)
            guard path == rootA.path else { return identity }
            return ESISDatabase.RootDirectoryIdentity(
                device: identity.device - 1, inode: identity.inode)
        }
        _ = try db.settleWorkRootContents(
            rootID: "work-a", rootURL: rootA, carryText: false)
        _ = try db.settleWorkRootContents(
            rootID: "work-b", rootURL: rootB, carryText: false)
        db.rootDirectoryIdentityProbeForTesting = nil
        // Bytes change only after settle: identity gap + mismatched content, self-proof must fail.
        try write("needle rewritten behind the settled digest", to: rootA, name: "a.md")

        let hits = try db.searchSettledContent(query: "needle")
        XCTAssertEqual(hits.map(\.rootID), ["work-b"])

        // Degrade is not adopt: the flag is still there and there is no audit row.
        XCTAssertThrowsError(try db.rootLocatorSnapshot(rootID: "work-a"))
        XCTAssertNil(try db.resolveIndexIdentity(
            ESISDatabase.rootIdentityAdoptionIdentity(rootID: "work-a")))

        let loop = InformationLoop(database: db)
        let resolved = try loop.resolve(InformationLoop.Demand(
            sessionID: "consumer",
            requestIdentity: "index-only-degrade",
            query: "needle",
            rootIDs: ["work-a", "work-b"],
            includeChat: false))
        XCTAssertEqual(resolved.hits.map(\.itemID), ["file:work-b/b.md"])
        XCTAssertEqual(resolved.staleItemIDs, ["file:work-a/a.md"])
    }

    /// Engineering bound for C (fileScan speedup): multi-file degraded roots prove once per scan.
    /// Measured shape (2026-11-22, real DB copy): after a volume swap device drifts, and 543 stale
    /// files each re-trigger a multi-MB prefix proof, one resolve reading 2.46GB. Memo saves only
    /// repeat proofs, not marks: each file's stale mark is still emitted (fail-closed unchanged),
    /// and the memo does not cross scans — the next scan re-proves, and adopts if it can.
    ///
    /// The probe is one-shot: the first file's proof is interrupted, the bytes themselves are fine.
    /// Without a memo the second file proves again (probe consumed) → succeeds → adopt → hit; this
    /// case's degradation assertion is exactly the one that goes red when the memo breaks.
    func testUnprovableRootProofsOncePerScanAndRetriesNextScan() throws {
        let (url, db) = try open("index-only-proof-once-per-scan")
        let rootA = try makeWorkRoot()
        let rootB = try makeWorkRoot()
        defer {
            db.close()
            cleanup(url)
            try? FileManager.default.removeItem(at: rootA)
            try? FileManager.default.removeItem(at: rootB)
        }
        try write("needle alpha settled", to: rootA, name: "a.md")
        try write("needle beta settled", to: rootA, name: "b.md")
        try write("needle in the healthy source", to: rootB, name: "c.md")
        let actualA = try ESISDatabase.directoryIdentity(atPath: rootA.path)
        db.rootDirectoryIdentityProbeForTesting = { path in
            let identity = try ESISDatabase.directoryIdentity(atPath: path)
            guard path == rootA.path else { return identity }
            return ESISDatabase.RootDirectoryIdentity(
                device: actualA.device - 1, inode: identity.inode)
        }
        _ = try db.settleWorkRootContents(
            rootID: "work-a", rootURL: rootA, carryText: false)
        _ = try db.settleWorkRootContents(
            rootID: "work-b", rootURL: rootB, carryText: false)
        db.rootDirectoryIdentityProbeForTesting = nil
        // One-shot proof fails: the whole root degrades in this scan, flag kept, no audit row.
        db.beforeRootIdentityProofForTesting = {
            throw ESISDatabase.DatabaseError.sourceGone(path: "a.md")
        }

        let loop = InformationLoop(database: db)
        let resolved = try loop.resolve(InformationLoop.Demand(
            sessionID: "consumer",
            requestIdentity: "proof-once-scan-1",
            query: "needle",
            rootIDs: ["work-a", "work-b"],
            includeChat: false))
        XCTAssertEqual(resolved.hits.map(\.itemID), ["file:work-b/c.md"])
        // Marks stay per file: the second file is not dropped because its proof was memoised.
        XCTAssertEqual(resolved.staleItemIDs,
                       ["file:work-a/a.md", "file:work-a/b.md"])
        // Degrade is not adopt: the flag is still there and there is no audit row.
        XCTAssertThrowsError(try db.rootLocatorSnapshot(rootID: "work-a"))
        XCTAssertNil(try db.resolveIndexIdentity(
            ESISDatabase.rootIdentityAdoptionIdentity(rootID: "work-a")))

        // Memo is per scan: probe used up, bytes fine; next scan re-proves, adopts, logs.
        let recovered = try loop.resolve(InformationLoop.Demand(
            sessionID: "consumer",
            requestIdentity: "proof-once-scan-2",
            query: "needle",
            rootIDs: ["work-a", "work-b"],
            includeChat: false))
        XCTAssertEqual(recovered.staleItemIDs, [])
        XCTAssertEqual(recovered.hits.map(\.itemID), [
            "file:work-a/a.md", "file:work-a/b.md", "file:work-b/c.md"])
        XCTAssertNoThrow(try db.rootLocatorSnapshot(rootID: "work-a"))
        XCTAssertNotNil(try db.resolveIndexIdentity(
            ESISDatabase.rootIdentityAdoptionIdentity(rootID: "work-a")))
    }

    /// The inverse of the existing digest-mismatch regression: a row that did
    /// not match at first is rewritten to contain the query while its stored
    /// digest stays unchanged. It must not be silently dropped and let the old
    /// empty retrieval be reused.
    func testCachedEmptyRetrievalRefusesChatRowThatBecomesMatchWithStaleDigest() throws {
        let (url, db) = try open("chat-cache-new-match-stale-digest")
        defer { db.close(); cleanup(url) }
        let messageID = try db.appendChatMessage(
            sessionID: "source-chat", role: "assistant",
            content: "ordinary text without the target",
            model: nil, createdAt: Date())
        let loop = InformationLoop(database: db)
        let demand = InformationLoop.Demand(
            sessionID: "consumer",
            requestIdentity: "request-chat-cache-new-match",
            query: "needle",
            includeChat: true,
            chatSessionIDs: ["source-chat"])
        let first = try loop.resolve(demand)
        XCTAssertTrue(first.hits.isEmpty)
        XCTAssertFalse(first.reused)
        let originalPayload = try XCTUnwrap(
            try db.informationRetrievalPayload(demandID: first.demandID))

        // Keep identity and content_sha256 fixed while making the current bytes
        // a SQL candidate. The chat-scope watermark therefore stays unchanged.
        var raw: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &raw), SQLITE_OK)
        defer { sqlite3_close(raw) }
        let mutation = "UPDATE chat_messages SET content_object_id=NULL, "
            + "content='needle appears in rewritten bytes' WHERE id=\(messageID);"
        XCTAssertEqual(sqlite3_exec(raw, mutation, nil, nil, nil), SQLITE_OK)

        XCTAssertThrowsError(try loop.resolve(demand)) { error in
            guard let databaseError = error as? ESISDatabase.DatabaseError,
                  case .sourceChangedWhileBeingRead(let path) = databaseError else {
                return XCTFail("expected bounded source-change refusal, got: \(error)")
            }
            XCTAssertEqual(path, "chat:source-chat/\(messageID)")
        }
        XCTAssertEqual(
            try db.informationRetrievalPayload(demandID: first.demandID),
            originalPayload,
            "a corrupt candidate must not revive or rewrite the old empty retrieval")
    }
}
