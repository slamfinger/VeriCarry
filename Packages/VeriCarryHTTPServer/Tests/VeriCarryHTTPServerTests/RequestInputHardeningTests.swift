import Foundation
import XCTest
import CSQLite
import VeriCarryRuntimeContract
import VeriCarryInferenceHost
@testable import VeriCarryHTTPServer

/// Regression pins for the 2027-01-01 review findings that turned out real:
/// hand-edited `config.json` preconditions, client sampling domains, identifier
/// control characters, and cancellation racing a grant in the admission queue.
final class RequestInputHardeningTests: XCTestCase {

    // MARK: - tuning decode (HTTPServer.RequestLimits preconditions)

    func testTuningDecodeClampsNonPositiveConnectionAndTimeoutValues() throws {
        let decoded = try JSONDecoder().decode(
            Tuning.self,
            from: Data(
                #"{"maxConnections": 0, "requestHeaderTimeoutSeconds": -3, "requestBodyTimeoutSeconds": 0}"#
                    .utf8))
        XCTAssertEqual(decoded.maxConnections, 1)
        XCTAssertEqual(decoded.requestHeaderTimeoutSeconds, 10)
        XCTAssertEqual(decoded.requestBodyTimeoutSeconds, 60)

        // These reach RequestLimits.init's preconditions; building must not trap.
        let limits = HTTPServer.RequestLimits(
            maxConnections: decoded.maxConnections,
            headerTimeout: .seconds(decoded.requestHeaderTimeoutSeconds),
            bodyTimeout: .seconds(decoded.requestBodyTimeoutSeconds))
        XCTAssertEqual(limits.maxConnections, 1)

        let valid = try JSONDecoder().decode(
            Tuning.self,
            from: Data(
                #"{"maxConnections": 8, "requestHeaderTimeoutSeconds": 4, "requestBodyTimeoutSeconds": 30}"#
                    .utf8))
        XCTAssertEqual(valid.maxConnections, 8)
        XCTAssertEqual(valid.requestHeaderTimeoutSeconds, 4)
        XCTAssertEqual(valid.requestBodyTimeoutSeconds, 30)
    }

    // MARK: - identifier echoed into response headers / logs

    func testNormalizeIdentifierDropsControlCharacters() {
        XCTAssertEqual(
            RequestIdentityRules.normalizeIdentifier("abc\r\nX-Injected: 1"),
            "abcX-Injected: 1")
        XCTAssertEqual(
            RequestIdentityRules.normalizeIdentifier("id\u{0000}\u{000B}7"),
            "id7")
        XCTAssertNil(
            RequestIdentityRules.normalizeIdentifier("\r\n\t"))
    }

    // MARK: - client sampling values

    private func makeServer() -> HTTPServer {
        HTTPServer(
            port: 0,
            modelId: "hardening-test-model",
            bonjourEnabled: false,
            generateHandler: { _, _, _, _, _, _, _, _, _, _ in
                GenerationResult(text: "", usage: nil, completion: .complete)
            },
            forkBranchHandler: { _, _, _, _ in
                throw ServiceError.backendNotAvailable("no branch storage")
            },
            deleteBranchHandler: { _, _, _, _ in
                throw ServiceError.backendNotAvailable("no branch storage")
            },
            listBranchesHandler: { _, _ in [] },
            checkHealthHandler: { true })
    }

    func testExtractConfigClampsSamplingValuesToTheirDomains() {
        let server = makeServer()

        let outOfRange = server.extractConfig(from: [
            "temperature": -1.0,
            "top_p": 2.0,
            "top_k": -5,
            "min_p": -0.5,
            "repeat_penalty": -2.0,
            "presence_penalty": 9.0,
        ])
        XCTAssertEqual(outOfRange.temperature, 0)
        XCTAssertEqual(outOfRange.topP, 1)
        XCTAssertEqual(outOfRange.topK, 0)
        XCTAssertEqual(outOfRange.minP, 0)
        XCTAssertEqual(outOfRange.repeatPenalty, 0)
        XCTAssertEqual(outOfRange.presencePenalty, 2)

        let inRange = server.extractConfig(from: [
            "temperature": 0.7,
            "top_p": 0.9,
            "top_k": 20,
            "min_p": 0.05,
            "repeat_penalty": 1.05,
            "presence_penalty": 0.5,
        ])
        XCTAssertEqual(inRange.temperature, 0.7)
        XCTAssertEqual(inRange.topP, 0.9)
        XCTAssertEqual(inRange.topK, 20)
        XCTAssertEqual(inRange.minP, 0.05)
        XCTAssertEqual(inRange.repeatPenalty, 1.05)
        XCTAssertEqual(inRange.presencePenalty, 0.5)

        // JSON booleans bridge through NSNumber; `true` is not the number 1.
        let booleans = server.extractConfig(from: ["min_p": true, "presence_penalty": true])
        XCTAssertEqual(booleans.minP, 0.05)
        XCTAssertEqual(booleans.presencePenalty, 0.0)
    }

    func testExtractConfigClampsMaxTokensToAtLeastOne() {
        let server = makeServer()

        let negative = server.extractConfig(from: ["max_tokens": -5])
        XCTAssertEqual(negative.maxTokens, 1)
        XCTAssertEqual(negative.requestedMaxTokens, 1)

        let zero = server.extractConfig(from: ["max_completion_tokens": 0])
        XCTAssertEqual(zero.maxTokens, 1)
        XCTAssertEqual(zero.requestedMaxTokens, 1)

        let positive = server.extractConfig(from: ["max_output_tokens": 64])
        XCTAssertEqual(positive.maxTokens, 64)
        XCTAssertEqual(positive.requestedMaxTokens, 64)

        let absent = server.extractConfig(from: [:])
        XCTAssertNil(absent.requestedMaxTokens)
    }

    // `openESISDatabase` remembers a migrated store by path + inode: the same
    // file is trusted, a file replaced at the same path is migrated again.
    func testOpenESISDatabaseRerunsMigrationsWhenTheFileIsReplaced() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vericarry-tools-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("is.sqlite3")

        let first = try HTTPServer.openESISDatabase(url)
        XCTAssertEqual(try first.schemaVersion(), ESISDatabase.currentSchemaVersion)
        first.close()

        let second = try HTTPServer.openESISDatabase(url)
        XCTAssertEqual(try second.schemaVersion(), ESISDatabase.currentSchemaVersion)
        second.close()

        for suffix in ["", "-wal", "-shm"] {
            try? FileManager.default.removeItem(atPath: url.path + suffix)
        }
        let third = try HTTPServer.openESISDatabase(url)
        XCTAssertEqual(try third.schemaVersion(), ESISDatabase.currentSchemaVersion)
        third.close()
    }

    // The confirmed store is trusted inside the recheck window, so the hit
    // path runs no probe query per request. Only once the window has passed
    // (or the file is replaced) do the probes run again — and then a store
    // changed out of band is noticed and refused by runMigrations.
    func testCachedStoreSkipsProbeQueriesUntilTheRecheckWindowPasses() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vericarry-tools-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("is.sqlite3")

        let first = try HTTPServer.openESISDatabase(url)
        XCTAssertEqual(try first.schemaVersion(), ESISDatabase.currentSchemaVersion)
        first.close()

        // Behind our back: the store now reports a pre-baseline version, which
        // runMigrations refuses.
        var handle: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &handle), SQLITE_OK)
        guard let handle else { return XCTFail("could not open the test store") }
        defer { sqlite3_close(handle) }
        XCTAssertEqual(
            sqlite3_exec(
                handle, "DELETE FROM schema_migrations WHERE version > 68;",
                nil, nil, nil),
            SQLITE_OK)

        let cached = try HTTPServer.openESISDatabase(url)
        XCTAssertEqual(
            try cached.schemaVersion(), 68,
            "inside the window the cached confirmation stands and no probe ran")
        cached.close()

        let previous = HTTPServer.migratedStoreRecheckInterval
        HTTPServer.migratedStoreRecheckInterval = 0
        defer { HTTPServer.migratedStoreRecheckInterval = previous }
        XCTAssertThrowsError(
            try HTTPServer.openESISDatabase(url),
            "after the window the probe runs and refuses the pre-baseline store")
    }

    // The Anthropic stream's error frame is the one frame a client must see
    // even when a normal frame could not be encoded; normal frames never set
    // the encoder's failure flag.
    func testAnthropicStreamEncoderErrorFrameAndFailureFlag() {
        let error = AnthropicStreamEncoder.errorEvent("api_error", "boom")
        let text = String(decoding: error, as: UTF8.self)
        XCTAssertTrue(text.hasPrefix("event: error\ndata: "))
        XCTAssertTrue(text.hasSuffix("\n\n"))
        XCTAssertTrue(text.contains("\"type\":\"error\""))

        var encoder = AnthropicStreamEncoder(modelID: "m", messageID: "msg_test")
        _ = encoder.start()
        _ = encoder.text("hello")
        _ = encoder.finish(stopReason: "end_turn", outputTokens: 1)
        XCTAssertFalse(encoder.encodeFailed)
    }

    // A frame that cannot be encoded emits the Anthropic error event, refuses
    // to write anything after it, and flags the encoder so the streaming caller
    // fails the turn instead of settling it as a success.
    // Debug builds only: `failNextFrameForTesting()` is compiled under #if DEBUG.
    func testAnthropicStreamEncoderStopsAfterAnEncodeFailure() {
        var encoder = AnthropicStreamEncoder(modelID: "m", messageID: "msg_test")
        encoder.failNextFrameForTesting()
        let first = String(decoding: encoder.start(), as: UTF8.self)
        XCTAssertTrue(first.hasPrefix("event: error\ndata: "))
        XCTAssertTrue(encoder.encodeFailed)

        // Nothing else is written once the encoder has failed.
        XCTAssertTrue(encoder.text("more text").isEmpty)
        XCTAssertTrue(encoder.finish(stopReason: "end_turn", outputTokens: 1).isEmpty)
    }

    // MARK: - admission scheduler: cancel racing a grant

    func testCancelAfterGrantLeavesNoQueuedWaiterAndFreesTheSlot() async throws {
        let scheduler = RequestAdmissionScheduler(limit: 1, queueCapacity: 4)
        guard case .admitted(let first) = await scheduler.acquire(requestId: "first") else {
            return XCTFail("expected the first acquire to be admitted")
        }

        let waiting = Task { await scheduler.acquire(requestId: "second") }
        let deadline = Date().addingTimeInterval(2)
        while await scheduler.debugSnapshot().waiting != 1, Date() < deadline {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        let queued = await scheduler.debugSnapshot()
        XCTAssertEqual(queued.waiting, 1)

        // Grant and cancel race: either the cancel removes the waiter, or the
        // grant wins and the caller returns its ticket. Both end with no slot
        // held and no waiter left in the queue.
        scheduler.release(first)
        waiting.cancel()
        let result = await waiting.value
        if case .admitted(let ticket) = result {
            // The grant can win before the cancellation is observed; the
            // ticket is then the caller's to release, exactly like any other
            // admitted acquire.
            scheduler.release(ticket)
        }

        let after = await scheduler.debugSnapshot()
        XCTAssertEqual(after.active, 0)
        XCTAssertEqual(after.waiting, 0)

        // The slot is usable again.
        guard case .admitted(let next) = await scheduler.acquire(requestId: "next") else {
            return XCTFail("slot leaked after cancel/grant race")
        }
        scheduler.release(next)
    }

    // Cancellation observed while the waiter is still queued: the waiter
    // leaves the queue and the slot passes to the next request only.
    func testCancelWhileQueuedRemovesWaiterAndFreesTheSlot() async throws {
        let scheduler = RequestAdmissionScheduler(limit: 1, queueCapacity: 4)
        guard case .admitted(let first) = await scheduler.acquire(requestId: "first") else {
            return XCTFail("expected the first acquire to be admitted")
        }

        let waiting = Task { await scheduler.acquire(requestId: "second") }
        let deadline = Date().addingTimeInterval(2)
        while await scheduler.debugSnapshot().waiting != 1, Date() < deadline {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        let queuedBefore = await scheduler.debugSnapshot()
        XCTAssertEqual(queuedBefore.waiting, 1)

        waiting.cancel()
        let result = await waiting.value
        guard case .cancelled = result else {
            return XCTFail("a queued acquire cancelled before grant must report cancelled")
        }
        let queued = await scheduler.debugSnapshot()
        XCTAssertEqual(queued.waiting, 0)
        XCTAssertEqual(queued.active, 1)

        scheduler.release(first)
        let after = await scheduler.debugSnapshot()
        XCTAssertEqual(after.active, 0)
        XCTAssertEqual(after.waiting, 0)

        guard case .admitted(let next) = await scheduler.acquire(requestId: "next") else {
            return XCTFail("slot leaked after queued cancellation")
        }
        scheduler.release(next)
    }
}
