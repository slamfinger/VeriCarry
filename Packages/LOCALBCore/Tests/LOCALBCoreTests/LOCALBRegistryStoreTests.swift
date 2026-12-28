#if canImport(Darwin) || canImport(Glibc) || canImport(WinSDK)

import Crypto
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(WinSDK)
import WinSDK
#endif
import Foundation
import XCTest

@testable import LOCALBCore

final class LOCALBRegistryStoreTests: XCTestCase {
    private func makeRoot() -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("localb-registry-tests-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    /// A FIFO planted at the lock or journal name must be rejected via the
    /// post-open regular-file check — never blocked on, never read.
    #if !os(Windows)
    func testRegistryRejectsFIFOJournalAndLockWithoutBlocking() throws {
        let root = makeRoot()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let lock = root.appendingPathComponent(".localb-registry.lock")
        let lockResult = localbTestMakeFIFO(lock.path)
        XCTAssertEqual(lockResult, 0, "mkfifo lock failed: \(String(cString: strerror(errno)))")
        XCTAssertThrowsError(try LOCALBRegistryStore(rootURL: root).initializeNewLineage())

        try FileManager.default.removeItem(at: lock)
        let store = LOCALBRegistryStore(rootURL: root)
        let checkpoint = try store.initializeNewLineage()
        let journal = root.appendingPathComponent(".localb-registry.events")
        try FileManager.default.removeItem(at: journal)
        let journalResult = localbTestMakeFIFO(journal.path)
        XCTAssertEqual(journalResult, 0, "mkfifo journal failed: \(String(cString: strerror(errno)))")

        XCTAssertThrowsError(
            try store.loadVerified(checkpoint: checkpoint),
            "a FIFO journal must be rejected rather than read or blocked on")
    }
    #endif

    #if os(Windows)
    /// The Windows shape of the same fixture: a directory planted at the lock
    /// or journal name cannot be the regular file this store wrote, so every
    /// operation fails closed instead of acquiring a lock on something else.
    func testRegistryRejectsDirectoryPlantedAtLockOrJournalName() throws {
        let root = makeRoot()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent(".localb-registry.lock"),
            withIntermediateDirectories: false)
        XCTAssertThrowsError(try LOCALBRegistryStore(rootURL: root).initializeNewLineage())
        try FileManager.default.removeItem(
            at: root.appendingPathComponent(".localb-registry.lock"))

        let store = LOCALBRegistryStore(rootURL: root)
        let checkpoint = try store.initializeNewLineage()
        let journal = root.appendingPathComponent(".localb-registry.events")
        try FileManager.default.removeItem(at: journal)
        try FileManager.default.createDirectory(
            at: journal, withIntermediateDirectories: false)
        XCTAssertThrowsError(try store.loadVerified(checkpoint: checkpoint))
    }
    #endif

    private func keyEntryKeyID(_ key: Curve25519.Signing.PrivateKey) throws -> String {
        try LOCALBSigningInputV1.keyID(publicKeyRaw: Array(key.publicKey.rawRepresentation))
    }

    func testRegistryLockSymlinkIsRejectedWithoutTouchingTarget() throws {
        let root = makeRoot()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let target = root.deletingLastPathComponent().appendingPathComponent("lock-target-\(UUID().uuidString)")
        let sentinel = Data("do-not-modify".utf8)
        try sentinel.write(to: target)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent(".localb-registry.lock"), withDestinationURL: target)
        XCTAssertThrowsError(try LOCALBRegistryStore(rootURL: root).initializeNewLineage())
        XCTAssertEqual(try Data(contentsOf: target), sentinel)
    }

    func testRegistryRejectsSymlinkedRootDirectory() throws {
        let outside = makeRoot()
        try FileManager.default.createDirectory(
            at: outside, withIntermediateDirectories: true)
        let link = outside.deletingLastPathComponent()
            .appendingPathComponent("registry-root-link-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
        defer { try? FileManager.default.removeItem(at: link) }
        let externalJournal = outside.appendingPathComponent(".localb-registry.events")
        let externalLock = outside.appendingPathComponent(".localb-registry.lock")

        XCTAssertThrowsError(try LOCALBRegistryStore(rootURL: link).initializeNewLineage())
        XCTAssertFalse(FileManager.default.fileExists(atPath: externalJournal.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: externalLock.path))
    }

    func testJournalSymlinkIsRejectedWithoutAppendingToTarget() throws {
        let root = makeRoot()
        let store = LOCALBRegistryStore(rootURL: root)
        let checkpoint = try store.initializeNewLineage()
        let journal = root.appendingPathComponent(".localb-registry.events")
        try FileManager.default.removeItem(at: journal)
        let target = root.deletingLastPathComponent().appendingPathComponent("journal-target-\(UUID().uuidString)")
        let sentinel = Data("do-not-append".utf8)
        try sentinel.write(to: target)
        try FileManager.default.createSymbolicLink(at: journal, withDestinationURL: target)
        XCTAssertThrowsError(try store.appendKeyRegistration(publicKeyRaw: Array(Curve25519.Signing.PrivateKey().publicKey.rawRepresentation), generation: 1, checkpoint: checkpoint))
        XCTAssertEqual(try Data(contentsOf: target), sentinel)
    }

    #if !os(Windows)
    func testRegistryRejectsGroupOrWorldWritableRootDirectory() throws {
        let root = makeRoot()
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: true)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o777], ofItemAtPath: root.path)

        XCTAssertThrowsError(
            try LOCALBRegistryStore(rootURL: root).initializeNewLineage())
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: root.appendingPathComponent(".localb-registry.events").path))
    }
    #endif

    #if !os(Windows)
    func testRegistryRejectsGroupOrWorldWritableLockFile() throws {
        let root = makeRoot()
        let store = LOCALBRegistryStore(rootURL: root)
        let checkpoint = try store.initializeNewLineage()
        let lock = root.appendingPathComponent(".localb-registry.lock")
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o666], ofItemAtPath: lock.path)

        XCTAssertThrowsError(try store.loadVerified(checkpoint: checkpoint))
    }
    #endif

    #if !os(Windows)
    func testRegistryRejectsGroupOrWorldWritableJournal() throws {
        let root = makeRoot()
        let store = LOCALBRegistryStore(rootURL: root)
        let checkpoint = try store.initializeNewLineage()
        let journal = root.appendingPathComponent(".localb-registry.events")
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o666], ofItemAtPath: journal.path)

        XCTAssertThrowsError(try store.loadVerified(checkpoint: checkpoint))
    }
    #endif

    func testRegistryRejectsHardLinkedJournal() throws {
        let root = makeRoot()
        let store = LOCALBRegistryStore(rootURL: root)
        let checkpoint = try store.initializeNewLineage()
        let journal = root.appendingPathComponent(".localb-registry.events")
        let externalLink = root.deletingLastPathComponent()
            .appendingPathComponent("registry-journal-hardlink-\(UUID().uuidString)")
        #if os(Windows)
        // Foundation's `linkItem` hands the kernel two URLs; the Windows call
        // takes two paths, and a copy would pass this test while proving
        // nothing about the link count.
        XCTAssertTrue(
            localbTestHardLink(existing: journal.path, link: externalLink.path),
            "CreateHardLinkW failed: \(GetLastError())")
        #else
        try FileManager.default.linkItem(at: journal, to: externalLink)
        #endif
        defer { try? FileManager.default.removeItem(at: externalLink) }
        let original = try Data(contentsOf: journal)

        XCTAssertThrowsError(try store.loadVerified(checkpoint: checkpoint))
        XCTAssertEqual(try Data(contentsOf: externalLink), original)
    }

    func testFirstRunProducesOfflineCheckpointAndMissingCheckpointFailsClosed() throws {
        let store = LOCALBRegistryStore(rootURL: makeRoot())
        let checkpoint = try store.initializeNewLineage()
        XCTAssertEqual(checkpoint.sequence, 1)
        XCTAssertEqual(checkpoint.headHash.count, 32)

        let roundTrip = try LOCALBRegistryCheckpoint.parseOfflineRecord(checkpoint.offlineRecord)
        XCTAssertEqual(roundTrip, checkpoint)

        XCTAssertThrowsError(try store.loadVerified(checkpoint: nil)) { error in
            XCTAssertEqual(error as? LOCALBStatus, .registryCheckpointUnavailable)
        }
        let snapshot = try store.loadVerified(checkpoint: checkpoint)
        XCTAssertEqual(snapshot.currentLineageID, checkpoint.lineageID)
    }

    func testVerifiedCheckpointMayBeExtendedByLaterEvents() throws {
        let store = LOCALBRegistryStore(rootURL: makeRoot())
        let firstHead = try store.initializeNewLineage()
        let signingKey = Curve25519.Signing.PrivateKey()
        let publicKey = Array(signingKey.publicKey.rawRepresentation)

        let secondHead = try store.appendKeyRegistration(
            publicKeyRaw: publicKey, generation: 1, checkpoint: firstHead
        )
        XCTAssertEqual(secondHead.sequence, firstHead.sequence + 1)

        // A trusted older checkpoint is valid if it is an exact prefix of the
        // verified local chain; current head equality is not required.
        let snapshotAtOlderCheckpoint = try store.loadVerified(checkpoint: firstHead)
        let keyID = try keyEntryKeyID(signingKey)
        XCTAssertEqual(snapshotAtOlderCheckpoint.entry(for: keyID)?.status, .active)
        XCTAssertEqual(snapshotAtOlderCheckpoint.entry(for: keyID)?.generation, 1)

        let snapshotAtCurrentHead = try store.loadVerified(checkpoint: secondHead)
        XCTAssertEqual(snapshotAtCurrentHead.entry(for: keyID)?.publicKeyRaw, publicKey)
    }

    func testCheckpointMismatchAndFutureCheckpointFailClosed() throws {
        let store = LOCALBRegistryStore(rootURL: makeRoot())
        let checkpoint = try store.initializeNewLineage()

        let forgedSameSequence = try LOCALBRegistryCheckpoint(
            lineageID: checkpoint.lineageID,
            sequence: checkpoint.sequence,
            headHash: [UInt8](repeating: 0xA5, count: 32)
        )
        XCTAssertThrowsError(try store.loadVerified(checkpoint: forgedSameSequence)) { error in
            XCTAssertEqual(error as? LOCALBStatus, .registryCheckpointMismatch)
        }

        let future = try LOCALBRegistryCheckpoint(
            lineageID: checkpoint.lineageID,
            sequence: checkpoint.sequence + 10,
            headHash: checkpoint.headHash
        )
        XCTAssertThrowsError(try store.loadVerified(checkpoint: future)) { error in
            XCTAssertEqual(error as? LOCALBStatus, .registryCheckpointMismatch)
        }
    }

    func testActiveKeyMustBeRetiredBeforeNextGenerationIsRegistered() throws {
        let store = LOCALBRegistryStore(rootURL: makeRoot())
        var checkpoint = try store.initializeNewLineage()
        let firstKey = Curve25519.Signing.PrivateKey()
        let firstPublic = Array(firstKey.publicKey.rawRepresentation)

        checkpoint = try store.appendKeyRegistration(
            publicKeyRaw: firstPublic, generation: 1, checkpoint: checkpoint
        )
        let secondKey = Curve25519.Signing.PrivateKey()
        XCTAssertThrowsError(try store.appendKeyRegistration(
            publicKeyRaw: Array(secondKey.publicKey.rawRepresentation),
            generation: 2, checkpoint: checkpoint
        )) { error in
            XCTAssertEqual(error as? LOCALBStatus, .registryInvalidTransition)
        }

        checkpoint = try store.appendKeyStatusChange(
            keyID: keyEntryKeyID(firstKey), to: .retired, reason: "routine rotation", checkpoint: checkpoint
        )
        checkpoint = try store.appendKeyRegistration(
            publicKeyRaw: Array(secondKey.publicKey.rawRepresentation),
            generation: 2, checkpoint: checkpoint
        )
        let snapshot = try store.loadVerified(checkpoint: checkpoint)
        XCTAssertEqual(snapshot.entry(for: try keyEntryKeyID(firstKey))?.status, .retired)
        XCTAssertEqual(snapshot.entry(for: try keyEntryKeyID(secondKey))?.status, .active)
        XCTAssertEqual(snapshot.entry(for: try keyEntryKeyID(secondKey))?.generation, 2)
    }

    func testRevokedStatusIsTerminalAndJournalRemainsAppendOnly() throws {
        let store = LOCALBRegistryStore(rootURL: makeRoot())
        var checkpoint = try store.initializeNewLineage()
        let key = Curve25519.Signing.PrivateKey()
        checkpoint = try store.appendKeyRegistration(
            publicKeyRaw: Array(key.publicKey.rawRepresentation),
            generation: 1, checkpoint: checkpoint
        )
        checkpoint = try store.appendKeyStatusChange(
            keyID: keyEntryKeyID(key), to: .revoked, reason: "suspected compromise", checkpoint: checkpoint
        )
        XCTAssertThrowsError(try store.appendKeyStatusChange(
            keyID: keyEntryKeyID(key), to: .retired, reason: "post-revoke forbidden", checkpoint: checkpoint
        )) { error in
            XCTAssertEqual(error as? LOCALBStatus, .registryInvalidTransition)
        }
        let snapshot = try store.loadVerified(checkpoint: checkpoint)
        XCTAssertEqual(snapshot.entry(for: try keyEntryKeyID(key))?.status, .revoked)
    }

    func testRegistryRejectsSymlinkedRootWithoutWritingThroughIt() throws {
        let external = makeRoot().appendingPathComponent("external", isDirectory: true)
        try FileManager.default.createDirectory(at: external, withIntermediateDirectories: true)
        let linked = external.deletingLastPathComponent().appendingPathComponent(
            "linked-root", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: linked, withDestinationURL: external)
        let store = LOCALBRegistryStore(rootURL: linked)
        XCTAssertThrowsError(try store.initializeNewLineage())
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: external.appendingPathComponent(".localb-registry.events").path))
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: external.appendingPathComponent(".localb-registry.lock").path))
    }

    func testRegistryRejectsSymlinkedLockAndJournalWithoutChangingTargets() throws {
        let root = makeRoot()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let marker = root.deletingLastPathComponent().appendingPathComponent(
            "registry-external-marker-\(UUID().uuidString)")
        let original = Data("untouched".utf8)
        try original.write(to: marker)
        let store = LOCALBRegistryStore(rootURL: root)
        try FileManager.default.createSymbolicLink(
            at: root.appendingPathComponent(".localb-registry.lock"),
            withDestinationURL: marker)
        XCTAssertThrowsError(try store.initializeNewLineage())
        try FileManager.default.removeItem(at: root.appendingPathComponent(".localb-registry.lock"))

        // A valid lock but a journal symlink must also be rejected.
        let checkpoint = try store.initializeNewLineage()
        try FileManager.default.removeItem(at: root.appendingPathComponent(".localb-registry.events"))
        try FileManager.default.createSymbolicLink(
            at: root.appendingPathComponent(".localb-registry.events"),
            withDestinationURL: marker)
        XCTAssertThrowsError(try store.loadVerified(checkpoint: checkpoint))
        XCTAssertEqual(try Data(contentsOf: marker), original)
    }

    func testCorruptTailIsNotSilentlyRepaired() throws {
        let root = makeRoot()
        let store = LOCALBRegistryStore(rootURL: root)
        let checkpoint = try store.initializeNewLineage()
        let journal = root.appendingPathComponent(".localb-registry.events")
        let handle = try FileHandle(forWritingTo: journal)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data([0xAA]))
        try handle.synchronize()
        try handle.close()

        XCTAssertThrowsError(try store.loadVerified(checkpoint: checkpoint)) { error in
            XCTAssertEqual(error as? LOCALBStatus, .registryCorrupt)
        }
        let dataAfterFailure = try Data(contentsOf: journal)
        XCTAssertEqual(dataAfterFailure.last, 0xAA)
    }

    /// A journal written before the SimiGo → VeriCarry rename hashes each
    /// event under the old domain string. Replay accepts that hash for that
    /// record, the chain keeps extending from the legacy head, and a hash
    /// matching no known domain is still corrupt.
    func testReplayAcceptsLegacySimigoDomainHash() throws {
        let root = makeRoot()
        let store = LOCALBRegistryStore(rootURL: root)
        let checkpoint = try store.initializeNewLineage()
        let journal = root.appendingPathComponent(".localb-registry.events")

        var bytes = Array(try Data(contentsOf: journal))
        let bodyEnd = bytes.count - 32
        let body = Array(bytes[4..<bodyEnd])
        var legacyInput = Array("SIMIGO_PERSISTENT_SRS_LOCALB_REGISTRY_EVENT_V1".utf8)
        legacyInput.append(0x00)
        legacyInput.append(contentsOf: body)
        let legacyHash = LOCALBBinary.sha256(legacyInput)
        bytes.replaceSubrange(bodyEnd..<bytes.count, with: legacyHash)
        let handle = try FileHandle(forWritingTo: journal)
        try handle.seek(toOffset: 0)
        try handle.write(contentsOf: Data(bytes))
        try handle.close()

        let legacyCheckpoint = try LOCALBRegistryCheckpoint(
            lineageID: checkpoint.lineageID, sequence: 1, headHash: legacyHash)
        XCTAssertEqual(
            try store.loadVerified(checkpoint: legacyCheckpoint).currentLineageID,
            checkpoint.lineageID)

        let key = Curve25519.Signing.PrivateKey()
        let second = try store.appendKeyRegistration(
            publicKeyRaw: Array(key.publicKey.rawRepresentation),
            generation: 1, checkpoint: legacyCheckpoint)
        XCTAssertEqual(second.sequence, 2)
        XCTAssertEqual(
            try store.loadVerified(checkpoint: second).currentLineageID,
            checkpoint.lineageID)

        // A hash under no accepted domain is still rejected.
        let tampered = try FileHandle(forWritingTo: journal)
        try tampered.seek(toOffset: UInt64(bodyEnd))
        try tampered.write(contentsOf: Data([legacyHash[0] ^ 0xff]))
        try tampered.close()
        XCTAssertThrowsError(try store.loadVerified(checkpoint: second))
    }
}

#if canImport(Darwin)
private func localbTestMakeFIFO(_ path: String) -> Int32 {
    path.withCString { Darwin.mkfifo($0, mode_t(0o600)) }
}
#elseif canImport(Glibc)
private func localbTestMakeFIFO(_ path: String) -> Int32 {
    path.withCString { Glibc.mkfifo($0, mode_t(0o600)) }
}
#endif

#if os(Windows)
private func localbTestHardLink(existing: String, link: String) -> Bool {
    var wideExisting = Array(existing.utf16)
    wideExisting.append(0)
    var wideLink = Array(link.utf16)
    wideLink.append(0)
    return wideExisting.withUnsafeBufferPointer { existingBuffer in
        wideLink.withUnsafeBufferPointer { linkBuffer in
            CreateHardLinkW(linkBuffer.baseAddress, existingBuffer.baseAddress, nil)
        }
    }
}
#endif

#endif
