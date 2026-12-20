import Dispatch
import Foundation
import CSQLite
import XCTest
@testable import VeriCarryRuntimeContract

/// ES authoritative-graph suite: native settlement write authority, graph
/// round-trip and reconcile, namespace collisions, bearer-owned state protection,
/// legacy unowned claimability, state discard and strict read/upsert rules.
final class ESISGraphAuthorityTests: ESISDatabaseTestCase {
    func testRecordNativeSettlementAsWriteAuthority() throws {
        let url = tempURL("native-settle")
        let db = try ESISDatabase(url: url)
        defer { db.close(); cleanup(url) }
        try db.runMigrations()
        try db.recordExecutionState(id: "S-0001", parentID: nil, modelIdentity: "m", position: 1, continuationID: "C-1", anchor: "a1", lifecycle: "saved", createdAt: Date())
        let route = #"{"schema_version":"vericarry.result-contract/v1","fields":{"secret":{"pattern":"^SECRET=(.+)$","type":"string"}},"constraints":[{"kind":"digest_equals_binding","field":"secret","binding":"secret_commitment"}]}"#
        let settled = try SettlementAuthority.authorize(
            generatedText: "SECRET=NORTH>EAST", contractJSON: Data(route.utf8),
            verifiedBindings: ["secret_commitment": .string("2b1a5d9f0a1183c966ce8325a252424579a625c1b2314654dd6aaebaf9c334a8")]
        )
        let id = try db.recordNativeSettlement(settled, stateID: "S-0001")
        XCTAssertFalse(id.isEmpty)
        XCTAssertEqual(try db.count("settlements"), 1)
        XCTAssertEqual(try db.count("settlement_bindings"), 1)
        XCTAssertTrue(try db.integrityCheck())
    }

    /// Mirrors the app's `settleProducerResult` production sequence end to end in a
    /// runnable package test: the native gate authorizes a result that commits to an
    /// IS binding, the validated payload is recorded as the authoritative write, then
    /// read back. A non-committing producer text must refuse BEFORE any write, so the
    /// settlement count stays unchanged (fail-closed — no partially settled record).
    func testSettlementGateCommitsToAuthorityAndFailsClosedOnReadBack() throws {
        let url = tempURL("gate-authority")
        let db = try ESISDatabase(url: url)
        defer { db.close(); cleanup(url) }
        try db.runMigrations()
        try db.recordExecutionState(id: "S-GATE", parentID: nil, modelIdentity: "reference-model",
                                    position: 1, continuationID: "C-1", anchor: "a1",
                                    lifecycle: "active", createdAt: Date())

        // Same contract the production UI installs: a RESULT= field bound via
        // equals_binding to the state's IS next-input value.
        let contract = #"{"schema_version":"vericarry.result-contract/v1","fields":{"content":{"pattern":"^RESULT=(.+)$","capture_group":1,"type":"string","normalize":"trim","nonempty":true}},"constraints":[{"kind":"equals_binding","field":"content","binding":"next_input"}]}"#
        let isNextInput = "shared"
        let bindings: [String: NativeContractValue] = ["next_input": .string(isNextInput)]

        // Fail-closed first: a producer result that does NOT commit must refuse and
        // write nothing.
        XCTAssertThrowsError(try SettlementAuthority.authorize(
            generatedText: "RESULT=tampered", contractJSON: Data(contract.utf8), verifiedBindings: bindings
        )) { e in
            XCTAssertEqual((e as? NativeResultContractError)?.code, "PRODUCER_RESULT_BINDING_MISMATCH")
        }
        XCTAssertEqual(try db.count("settlements"), 0, "refusal must not write any settlement")

        // Authorized path: commit to the authoritative store, then read it back.
        let settled = try SettlementAuthority.authorize(
            generatedText: "RESULT=\(isNextInput)", contractJSON: Data(contract.utf8), verifiedBindings: bindings
        )
        XCTAssertEqual(settled.trace.validationStatus, "VALID")
        _ = try db.recordNativeSettlement(settled, stateID: "S-GATE")
        XCTAssertEqual(try db.count("settlements"), 1)

        let receipts = try db.readSettlementReceipts()
        XCTAssertEqual(receipts.count, 1)
        XCTAssertEqual(receipts.first?.stateID, "S-GATE")
        XCTAssertEqual(receipts.first?.payloadDigest, settled.payloadDigest)
        let decoded = try JSONDecoder().decode([String: NativeContractValue].self, from: receipts[0].payload)
        XCTAssertEqual(decoded["content"], .string(isNextInput))
        XCTAssertTrue(try db.integrityCheck())
    }

    // MARK: - ES authoritative graph round-trip (v2 read/write authority)

    func testWriteGraphThenReadBackPreservesFullRepresentation() throws {
        let url = tempURL("roundtrip")
        let db = try ESISDatabase(url: url)
        defer { db.close(); cleanup(url) }
        try db.runMigrations()
        let cpID = UUID()
        let state = ESISDatabase.GraphState(
            id: "S-0001", parentID: nil, modelIdentity: "reference-model",
            createdAt: Date(timeIntervalSince1970: 700000000), position: 2,
            continuationID: "C-1", nextInput: "east", anchor: "a1",
            prefix: ["hello", "east"], lifecycle: "active", checkpointIDs: [cpID])
        let cp = ESISDatabase.GraphCheckpoint(
            id: cpID, stateID: "S-0001", modelIdentity: "reference-model", position: 1,
            continuationID: "C-1", nextInput: "hello", anchor: "a0",
            prefix: ["hello"], createdAt: Date(timeIntervalSince1970: 700000001), checksum: "sha-abc")
        try db.writeGraph(states: [state], checkpoints: [cp])

        let back = try db.readGraph()
        XCTAssertEqual(back.states.count, 1)
        let r = back.states[0]
        XCTAssertEqual(r.id, "S-0001")
        XCTAssertNil(r.parentID)
        XCTAssertEqual(r.position, 2)
        XCTAssertEqual(r.nextInput, "east")
        XCTAssertEqual(r.prefix, ["hello", "east"])   // representation preserved
        XCTAssertEqual(r.checkpointIDs, [cpID])
        XCTAssertEqual(r.lifecycle, "active")
        XCTAssertEqual(back.checkpoints.count, 1)
        XCTAssertEqual(back.checkpoints[0].prefix, ["hello"])
        XCTAssertEqual(back.checkpoints[0].checksum, "sha-abc")
        XCTAssertTrue(try db.hasExecutionStates())
    }

    func testWriteGraphIdempotentAndReconcilesRemovals() throws {
        let url = tempURL("reconcile")
        let db = try ESISDatabase(url: url)
        defer { db.close(); cleanup(url) }
        try db.runMigrations()
        func st(_ id: String) -> ESISDatabase.GraphState {
            ESISDatabase.GraphState(id: id, parentID: nil, modelIdentity: "m",
                createdAt: Date(timeIntervalSince1970: 700000000), position: 0,
                continuationID: "C", nextInput: "", anchor: "a", prefix: [], lifecycle: "active", checkpointIDs: [])
        }
        try db.writeGraph(states: [st("A"), st("B")], checkpoints: [])
        XCTAssertEqual(try db.count("execution_states"), 2)
        // Re-write same set: no duplication.
        try db.writeGraph(states: [st("A"), st("B")], checkpoints: [])
        XCTAssertEqual(try db.count("execution_states"), 2)
        // Now only A remains in the live graph → B is removed (nothing references it).
        try db.writeGraph(states: [st("A")], checkpoints: [])
        XCTAssertEqual(try db.count("execution_states"), 1)
        XCTAssertEqual(try db.readGraph().states.map { $0.id }, ["A"])
    }

    func testWriteGraphKeepsStatesReferencedBySettlements() throws {
        let url = tempURL("protect-is")
        let db = try ESISDatabase(url: url)
        defer { db.close(); cleanup(url) }
        try db.runMigrations()
        func st(_ id: String) -> ESISDatabase.GraphState {
            ESISDatabase.GraphState(id: id, parentID: nil, modelIdentity: "m",
                createdAt: Date(timeIntervalSince1970: 700000000), position: 0,
                continuationID: "C", nextInput: "", anchor: "a", prefix: [], lifecycle: "active", checkpointIDs: [])
        }
        try db.writeGraph(states: [st("A"), st("B")], checkpoints: [])
        // B has an authoritative settlement; removing it from the live graph must NOT
        // cascade-delete it, so the IS record stays resolvable.
        try db.recordExecutionState(id: "B", parentID: nil, modelIdentity: "m", position: 0,
                                    continuationID: "C", anchor: "a", lifecycle: "saved", createdAt: Date())
        let route = #"{"schema_version":"vericarry.result-contract/v1","fields":{"secret":{"pattern":"^SECRET=(.+)$","type":"string"}},"constraints":[{"kind":"digest_equals_binding","field":"secret","binding":"secret_commitment"}]}"#
        let settled = try SettlementAuthority.authorize(
            generatedText: "SECRET=NORTH>EAST", contractJSON: Data(route.utf8),
            verifiedBindings: ["secret_commitment": .string("2b1a5d9f0a1183c966ce8325a252424579a625c1b2314654dd6aaebaf9c334a8")])
        _ = try db.recordNativeSettlement(settled, stateID: "B")
        try db.writeGraph(states: [st("A")], checkpoints: [])   // drop B from live graph
        XCTAssertEqual(try db.count("settlements"), 1)          // settlement survives
        XCTAssertTrue(try db.readGraph().states.contains { $0.id == "B" })  // B kept (referenced)
    }

    /// A state ID is unique only inside its owner namespace. The conflict guard
    /// must skip the whole update, not just the identity column, so a foreign
    /// client cannot refresh another client's position/anchor/lifecycle.
    func testExecutionStateUpsertRefusesCrossNamespaceCollision() throws {
        let url = tempURL("es-namespace-collision")
        let db = try ESISDatabase(url: url)
        defer { db.close(); cleanup(url) }
        try db.runMigrations()
        let clientA = String(repeating: "a", count: 64)
        let clientB = String(repeating: "b", count: 64)
        try db.recordExecutionState(
            id: "shared-es", parentID: nil, modelIdentity: "m",
            position: 0, continuationID: "C-1", anchor: "a1",
            lifecycle: "active", createdAt: Date(), clientIdentityID: clientA)

        let foreignNamespaces: [String?] = [clientB, ESISDatabase.ownerNamespace, nil]
        for foreign in foreignNamespaces {
            XCTAssertThrowsError(
                try db.recordExecutionState(
                    id: "shared-es", parentID: nil, modelIdentity: "m",
                    position: 9, continuationID: "C-2", anchor: "a2",
                    lifecycle: "saved", createdAt: Date(), clientIdentityID: foreign)
            ) { error in
                XCTAssertTrue(
                    "\(error)".contains("refusing cross-namespace upsert"),
                    "expected a namespace refusal, got \(error)")
                XCTAssertTrue(
                    "\(error)".contains(clientA),
                    "the refusal must name the namespace that already owns the state")
            }
            XCTAssertEqual(try db.count("execution_states"), 1)
            XCTAssertEqual(try db.executionStateClientIdentityID("shared-es"), clientA)
            XCTAssertEqual(
                try db.executionStatePosition("shared-es"), 0,
                "a refused upsert must not refresh non-identity fields either")
            XCTAssertEqual(
                try rawText(url, "SELECT anchor FROM execution_states WHERE state_id='shared-es';"),
                "a1")
            XCTAssertEqual(
                try rawText(url, "SELECT lifecycle FROM execution_states WHERE state_id='shared-es';"),
                "active")
        }

        // Positive control: the same namespace still upserts, so the guard is
        // not a blanket refusal of every conflict.
        try db.recordExecutionState(
            id: "shared-es", parentID: nil, modelIdentity: "m",
            position: 4, continuationID: "C-3", anchor: "a3",
            lifecycle: "saved", createdAt: Date(), clientIdentityID: clientA)
        XCTAssertEqual(try db.executionStatePosition("shared-es"), 4)
        XCTAssertEqual(try db.executionStateClientIdentityID("shared-es"), clientA)
        XCTAssertEqual(try db.count("execution_states"), 1)
    }

    /// writeGraph is the owner's whole-graph mirror. A bearer-owned ID inside it
    /// must abort the entire transaction, leaving the prior owner graph intact
    /// and the foreign row untouched rather than half-applied.
    func testWriteGraphRefusesBearerOwnedStateAndRollsBackTheWholeGraph() throws {
        let url = tempURL("graph-namespace-collision")
        let db = try ESISDatabase(url: url)
        defer { db.close(); cleanup(url) }
        try db.runMigrations()
        let bearer = String(repeating: "c", count: 64)
        func st(_ id: String) -> ESISDatabase.GraphState {
            ESISDatabase.GraphState(id: id, parentID: nil, modelIdentity: "m",
                createdAt: Date(timeIntervalSince1970: 700000000), position: 0,
                continuationID: "C", nextInput: "", anchor: "a", prefix: [], lifecycle: "active", checkpointIDs: [])
        }
        try db.writeGraph(states: [st("owner-a")], checkpoints: [])
        try db.recordExecutionState(
            id: "foreign-es", parentID: nil, modelIdentity: "m",
            position: 3, continuationID: "C-f", anchor: "af",
            lifecycle: "active", createdAt: Date(), clientIdentityID: bearer)

        XCTAssertThrowsError(
            try db.writeGraph(states: [st("owner-b"), st("foreign-es")], checkpoints: [])
        ) { error in
            XCTAssertTrue(
                "\(error)".contains("refusing cross-namespace upsert"),
                "expected a namespace refusal, got \(error)")
            XCTAssertTrue("\(error)".contains(bearer))
        }
        XCTAssertEqual(
            try db.count("execution_states"), 2,
            "owner-b was written before the refusal and must be rolled back with it")
        XCTAssertEqual(try db.readGraph().states.map { $0.id }, ["owner-a"])
        XCTAssertEqual(try db.executionStateClientIdentityID("foreign-es"), bearer)
        XCTAssertEqual(try db.executionStatePosition("foreign-es"), 3)

        // The store is still writable after the abort: owner graph growth works
        // and the bearer row is neither claimed nor reconciled away.
        try db.writeGraph(states: [st("owner-a"), st("owner-c")], checkpoints: [])
        XCTAssertEqual(try db.count("execution_states"), 3)
        XCTAssertEqual(try db.readGraph().states.map { $0.id }, ["owner-a", "owner-c"])
        XCTAssertEqual(try db.executionStateClientIdentityID("foreign-es"), bearer)
    }

    /// Removal reconciliation selects only owner rows, so an owner graph that
    /// no longer lists a bearer's state must not delete it.
    func testWriteGraphRemovalReconcileKeepsBearerOwnedStates() throws {
        let url = tempURL("graph-reconcile-namespace")
        let db = try ESISDatabase(url: url)
        defer { db.close(); cleanup(url) }
        try db.runMigrations()
        let bearer = String(repeating: "d", count: 64)
        func st(_ id: String) -> ESISDatabase.GraphState {
            ESISDatabase.GraphState(id: id, parentID: nil, modelIdentity: "m",
                createdAt: Date(timeIntervalSince1970: 700000000), position: 0,
                continuationID: "C", nextInput: "", anchor: "a", prefix: [], lifecycle: "active", checkpointIDs: [])
        }
        try db.writeGraph(states: [st("owner-a"), st("owner-b")], checkpoints: [])
        try db.recordExecutionState(
            id: "foreign-es", parentID: nil, modelIdentity: "m",
            position: 0, continuationID: "C-f", anchor: "af",
            lifecycle: "active", createdAt: Date(), clientIdentityID: bearer)

        try db.writeGraph(states: [st("owner-a")], checkpoints: [])
        XCTAssertEqual(try db.readGraph().states.map { $0.id }, ["owner-a"])
        XCTAssertNil(
            try db.executionStateClientIdentityID("owner-b"),
            "the dropped owner state is still reconciled away")
        XCTAssertEqual(
            try db.executionStateClientIdentityID("foreign-es"), bearer,
            "a bearer-owned state absent from the owner graph must survive")
        XCTAssertEqual(try db.count("execution_states"), 2)
    }

    /// The guard's `IS NULL` branch is the pre-v48 legacy shape: an unowned row
    /// must stay claimable, otherwise historical states become unwritable.
    func testLegacyUnownedExecutionStateRemainsClaimableByUpsert() throws {
        let url = tempURL("es-legacy-unowned")
        let db = try ESISDatabase(url: url)
        defer { db.close(); cleanup(url) }
        try db.runMigrations()
        let bearer = String(repeating: "e", count: 64)
        try db.recordExecutionState(
            id: "legacy-es", parentID: nil, modelIdentity: "m",
            position: 0, continuationID: "C-1", anchor: "a1",
            lifecycle: "active", createdAt: Date())
        try rawExec(
            url, "UPDATE execution_states SET client_identity_id=NULL WHERE state_id='legacy-es';")
        XCTAssertEqual(
            try rawText(url, "SELECT typeof(client_identity_id) FROM execution_states WHERE state_id='legacy-es';"),
            "null")

        try db.recordExecutionState(
            id: "legacy-es", parentID: nil, modelIdentity: "m",
            position: 5, continuationID: "C-2", anchor: "a2",
            lifecycle: "saved", createdAt: Date(), clientIdentityID: bearer)
        XCTAssertEqual(try db.executionStateClientIdentityID("legacy-es"), bearer)
        XCTAssertEqual(try db.executionStatePosition("legacy-es"), 5)
        XCTAssertEqual(try db.count("execution_states"), 1)
    }

    func testDiscardRetiresOnlyActiveUnsettledStates() throws {
        let url = tempURL("discard-state")
        let db = try ESISDatabase(url: url)
        defer { db.close(); cleanup(url) }
        try db.runMigrations()
        try db.recordExecutionState(
            id: "discard-active", parentID: nil, modelIdentity: "m",
            tokenizerIdentity: "t", position: 0,
            continuationID: "C-1", anchor: "a1",
            lifecycle: "active", createdAt: Date())
        XCTAssertTrue(try db.discardExecutionState("discard-active"))
        XCTAssertEqual(try db.executionStateLifecycle("discard-active"), "discarded")
        XCTAssertFalse(
            try db.discardExecutionState("discard-active"),
            "discarding is idempotent and retires nothing twice")
        XCTAssertFalse(
            try db.discardExecutionState("never-begun"),
            "a state that was never begun has nothing to discard")

        try db.recordExecutionState(
            id: "saved-state", parentID: nil, modelIdentity: "m",
            tokenizerIdentity: "t", position: 0,
            continuationID: "C-2", anchor: "a2",
            lifecycle: "saved", createdAt: Date())
        XCTAssertFalse(
            try db.discardExecutionState("saved-state"),
            "a saved continuation is history, not a failed begin")
        XCTAssertEqual(try db.executionStateLifecycle("saved-state"), "saved")
    }

    func testReadGraphRejectsMalformedAuthoritativePrefixJSON() throws {
        let url = tempURL("malformed-graph")
        let db = try ESISDatabase(url: url)
        defer { db.close(); cleanup(url) }
        try db.runMigrations()

        let state = ESISDatabase.GraphState(
            id: "malformed-state", parentID: nil, modelIdentity: "test-model",
            createdAt: Date(timeIntervalSince1970: 700000000), position: 1,
            continuationID: "C-1", nextInput: "continue", anchor: "a1",
            prefix: ["complete-prefix"], lifecycle: "active", checkpointIDs: [])
        try db.writeGraph(states: [state], checkpoints: [])

        var writer: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &writer), SQLITE_OK)
        guard let writer else {
            XCTFail("could not open SQLite corruption-test connection")
            return
        }
        defer { sqlite3_close(writer) }
        XCTAssertEqual(
            sqlite3_exec(
                writer,
                "UPDATE execution_states SET prefix_json='not-json' WHERE state_id='malformed-state';",
                nil, nil, nil),
            SQLITE_OK)

        XCTAssertThrowsError(try db.readGraph())
    }


    func testReadGraphRejectsEmptyAuthoritativeGraphJSON() throws {
        let url = tempURL("empty-graph-json")
        let db = try ESISDatabase(url: url)
        defer { db.close(); cleanup(url) }
        try db.runMigrations()

        let state = ESISDatabase.GraphState(
            id: "empty-json-state", parentID: nil, modelIdentity: "test-model",
            createdAt: Date(timeIntervalSince1970: 700000000), position: 1,
            continuationID: "C-1", nextInput: "continue", anchor: "a1",
            prefix: ["complete-prefix"], lifecycle: "active", checkpointIDs: [])
        try db.writeGraph(states: [state], checkpoints: [])

        // Empty TEXT is not a valid serialized empty collection. Treating it
        // as [] would silently turn corrupt authoritative state into a graph.
        try rawExec(url, "UPDATE execution_states SET prefix_json='' WHERE state_id='empty-json-state';")
        XCTAssertThrowsError(try db.readGraph(), "empty prefix_json must be corruption")

        try rawExec(url, "UPDATE execution_states SET prefix_json='[\"complete-prefix\"]', checkpoint_ids_json='' WHERE state_id='empty-json-state';")
        XCTAssertThrowsError(try db.readGraph(), "empty checkpoint_ids_json must be corruption")
    }

    /// A prefix-less upsert of an existing state must not reset the stored
    /// prefix to `[]`: the prefix is authoritative state that this API cannot
    /// supply. It applies the fields it was given and leaves the prefix alone.
    func testUpsertWithoutPrefixKeepsTheStoredPrefix() throws {
        let (url, db) = try open("prefix-kept")
        defer { db.close(); cleanup(url) }
        try db.recordExecutionState(
            id: "resumed-state", parentID: nil, modelIdentity: "test-model",
            position: 1, continuationID: "C-1", anchor: "a1",
            lifecycle: "active", createdAt: Date())
        try rawExec(url, #"UPDATE execution_states SET prefix_json='["p"]' WHERE state_id='resumed-state';"#)
        try db.recordExecutionState(
            id: "resumed-state", parentID: nil, modelIdentity: "test-model",
            position: 2, continuationID: "C-2", anchor: "a2",
            lifecycle: "active", createdAt: Date())
        XCTAssertEqual(
            try rawText(url, "SELECT position FROM execution_states WHERE state_id='resumed-state';"),
            "2", "the upsert still applies the fields it was given")
        XCTAssertEqual(
            try rawText(url, "SELECT prefix_json FROM execution_states WHERE state_id='resumed-state';"),
            #"["p"]"#)
    }
}
