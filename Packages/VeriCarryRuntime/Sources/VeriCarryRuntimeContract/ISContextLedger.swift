import Foundation
#if canImport(Dispatch)
import Dispatch
#endif

/// Render-side memory of the Information-Space context this server has already
/// committed to an execution scope.
///
/// The engine reuses its KV prefix only while every message it previously
/// rendered stays byte-identical. An injected block mutates a message in the
/// MIDDLE of the client's chain: inside a tool loop the trailing user turn is the
/// same message on every request, and the assistant/tool lines after it are
/// already committed. Re-retrieving a fresh block therefore breaks the prefix
/// once per turn and pays a full cold prefill (measured 2026-10-27, installed
/// build 30, real agent traffic: 19/19 reuse misses, a 56 KB user turn diverging
/// at offset 52303 inside `[Information Space]`, 42–108 s per turn).
///
/// This ledger makes injection a deterministic function of the *occurrence*
/// (scope, message index, user text): the first render freezes that occurrence's
/// block, every later render of the SAME occurrence replays those exact bytes,
/// and a turn first rendered without context never gets one afterwards — that
/// is what the engine already committed. A repeat of the same text at a
/// different index, or different text at the same index (a client's side call
/// re-sending the question), is a different occurrence and keeps its own
/// snapshot; replaying one occurrence's block into another was the 2026-11-21
/// prefix break (`prefixMismatch index=6 stored=86B incoming=3972B`) that forced
/// 35k/62k prompts to cold-prefill. Retrieval still refreshes on every NEW question.
/// The frozen resolution travels into settlement too, so a settled turn always
/// declares the retrieval its prompt was actually built from, never a fresher
/// one it never saw.
///
/// Authoritative rows are untouched: the stored chat line keeps the un-augmented
/// user text. This ledger is process memory only; a process restart legitimately
/// costs one rebuild, and no persisted KV or rendered-block store is a
/// continuity requirement.

nonisolated public final class ISContextLedger: @unchecked Sendable {

    public static let shared = ISContextLedger()

    /// FIFO bound. A snapshot that leaves the ledger stops being replayed, which
    /// costs that one turn a prefill; it never renders wrong content.
    static let capacity = 512

    /// A rendered turn: the exact bytes injected plus the retrieval they came
    /// from, so the settlement can claim the same sources the model saw.
    public struct Snapshot: Sendable {
        public let block: String
        public let resolution: InformationLoop.Resolution
        /// This render replayed a snapshot frozen by an earlier turn.
        public let isReplay: Bool
        /// Today's retrieval would have injected something different, so the
        /// rendered context is stale by design in order to keep the prefix.
        public let candidateChanged: Bool

        public init(
            block: String, resolution: InformationLoop.Resolution,
            isReplay: Bool, candidateChanged: Bool
        ) {
            self.block = block
            self.resolution = resolution
            self.isReplay = isReplay
            self.candidateChanged = candidateChanged
        }
    }

    private struct Frozen {
        let block: String
        let resolution: InformationLoop.Resolution
        /// The text this occurrence was rendered with. An index reused with a
        /// different text is a new occurrence, never a replay.
        let text: String
    }

    /// One occurrence: the same text at another index is a different turn, and
    /// different text at the same index is a different occurrence (a client's
    /// side call — title generation, suggestion — re-sends the question at the
    /// same index). The text is part of the key so the side call cannot evict
    /// the turn's frozen block: on real qoder traffic 2026-12-11 the two texts
    /// shared one slot, each re-freeze read the stale call's candidate, and the
    /// injected byte count changed mid-loop (`lcp=2`, 9 messages re-prefilled).
    private struct SlotKey: Hashable {
        let scope: String
        let index: Int
        let text: String
    }

    private let lock = NSLock()
    /// Serialises snapshot writes off the state lock; the enqueue order is the
    /// lock order, so the last state handed out is the last state on disk.
    private let persistQueue = DispatchQueue(label: "vericarry.is-refine-modes.persist")
    /// Insertion order, oldest first, keyed by occurrence.
    private var order: [SlotKey] = []
    private var frozen: [SlotKey: Frozen] = [:]

    public init() {
        loadRefineModes()
    }

    // MARK: - Session surface fingerprint (observation)

    /// Bounded like the digest chain: a session that leaves simply re-establishes
    /// its baseline on the next request.
    static let surfaceCapacity = 64
    private var surfaceOrder: [String] = []
    private var surfaceFingerprints: [String: String] = [:]

    /// The session's first-seen leading system/developer fingerprint, if one was
    /// established. Read-only on purpose: the caller reads a request against it
    /// and only a kept turn writes one back, so a side call never creates the
    /// occurrence it is measured against (minimax 2026-12-11 17:28:25: a
    /// suggestion call opened its own session, matched its own baseline, and
    /// was booked as a turn).
    public func surfaceBaseline(scope: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return surfaceFingerprints[scope]
    }

    /// A turn that was kept may move the session's surface: the client switched
    /// models or edited its system prompt, and the question it asks is new. The
    /// baseline follows that move, so a later side call is still measured
    /// against the conversation's current shape rather than its first one.
    public func adoptSurface(scope: String, fingerprint: String) {
        lock.lock()
        defer { lock.unlock() }
        if surfaceFingerprints[scope] != nil {
            surfaceFingerprints[scope] = fingerprint
            return
        }
        if surfaceOrder.count >= Self.surfaceCapacity, let oldest = surfaceOrder.first {
            surfaceFingerprints.removeValue(forKey: oldest)
            surfaceOrder.removeFirst()
        }
        surfaceFingerprints[scope] = fingerprint
        surfaceOrder.append(scope)
    }

    // MARK: - /is-refine session memory (render-side)

    /// A session that has seen the `/is-refine` command keeps rendering the IS
    /// refinement protocol — the command text itself may be dropped by the
    /// client's history compaction, or the next turn may be a bare "continue" that
    /// carries no command. Unlike the frozen blocks this mark is persisted
    /// (state/refine-modes.json): a refinement session runs for hours across
    /// an app replace/restart, and losing the mark there would drop it back
    /// onto the consumption contract mid-generation.
    static let refineCapacity = 64
    private var refineOrder: [String] = []
    private var refineModes: [String: String] = [:]

    private static var refineStoreURL: URL {
        ManagedPaths.managedRoot()
            .appendingPathComponent("state", isDirectory: true)
            .appendingPathComponent("refine-modes.json")
    }

    private func loadRefineModes() {
        guard let data = try? Data(contentsOf: Self.refineStoreURL) else { return }
        // Current shape: {"order": [scope…], "modes": {scope: mode}} — the order
        // is the eviction order (oldest first) and must survive a restart.
        if let stored = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let order = stored["order"] as? [String],
           let modes = stored["modes"] as? [String: String] {
            for scope in order {
                guard let mode = modes[scope], refineModes[scope] == nil else { continue }
                refineModes[scope] = mode
                refineOrder.append(scope)
            }
            for scope in modes.keys.sorted() where refineModes[scope] == nil {
                refineModes[scope] = modes[scope]
                refineOrder.append(scope)
            }
            return
        }
        // Legacy shape: a flat {scope: mode} object. Its order was never stored
        // (dictionary iteration is random per process); read it sorted so the
        // eviction order at least does not change between runs.
        if let stored = try? JSONSerialization.jsonObject(with: data) as? [String: String] {
            for scope in stored.keys.sorted() {
                refineModes[scope] = stored[scope]
                refineOrder.append(scope)
            }
        }
    }

    /// Writes one captured snapshot. Runs on `persistQueue`, never under `lock`.
    private func persistRefineModes(order: [String], modes: [String: String]) {
        let url = Self.refineStoreURL
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let payload: [String: Any] = ["order": order, "modes": modes]
        if let data = try? JSONSerialization.data(withJSONObject: payload) {
            try? data.write(to: url, options: .atomic)
        }
    }

    public func refineMode(scope: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return refineModes[scope]
    }

    /// Remember the mode the command named. A later command in the same
    /// session replaces it (e.g. incremental → full).
    public func rememberRefine(scope: String, mode: String) {
        lock.lock()
        if refineModes[scope] == nil {
            if refineOrder.count >= Self.refineCapacity, let oldest = refineOrder.first {
                refineModes.removeValue(forKey: oldest)
                refineOrder.removeFirst()
            }
            refineOrder.append(scope)
        }
        refineModes[scope] = mode
        let order = refineOrder
        let modes = refineModes
        lock.unlock()
        persistQueue.async { [weak self] in
            self?.persistRefineModes(order: order, modes: modes)
        }
    }

    /// End a session's refinement mode (`/is-refine off`, or a finish that the
    /// caller reports). The persisted mark goes with it, or the next process
    /// would read the session back as a refinement session.
    public func forgetRefine(scope: String) {
        lock.lock()
        guard refineModes.removeValue(forKey: scope) != nil else {
            lock.unlock()
            return
        }
        refineOrder.removeAll { $0 == scope }
        let order = refineOrder
        let modes = refineModes
        lock.unlock()
        persistQueue.async { [weak self] in
            self?.persistRefineModes(order: order, modes: modes)
        }
    }

    // MARK: - Digest index frozen on the question occurrence

    /// The rendered `[IS Digest tN …]` index that rides on the question. Its
    /// chain grows whenever a round settles, including an agent's own
    /// `chats/rounds` write in the middle of a tool loop; rebuilding it then
    /// rewrites the question message and re-prefills everything after it
    /// (qoder 2026-12-11 16:45:18: +203 chars, lcp=2, 70 of 72 messages). Same
    /// rule as the block: first render wins for the occurrence, the next
    /// question gets the new digest.
    static let indexCapacity = 512
    private var indexOrder: [SlotKey] = []
    private var indexTexts: [SlotKey: String] = [:]

    public func stabilizedIndexText(
        scope: String, userText: String, index: Int, candidate: String
    ) -> String {
        lock.lock()
        defer { lock.unlock() }
        let key = SlotKey(scope: scope, index: index, text: userText)
        if let held = indexTexts[key] { return held }
        if indexOrder.count >= Self.indexCapacity, let oldest = indexOrder.first {
            indexTexts.removeValue(forKey: oldest)
            indexOrder.removeFirst()
        }
        indexTexts[key] = candidate
        indexOrder.append(key)
        return candidate
    }

    /// Freeze this turn's retrieval on first sight, or return what was frozen
    /// then. The empty block is a legitimate snapshot: a question first rendered
    /// without context must keep being rendered without context.
    @discardableResult
    public func stabilize(
        scope: String,
        userText: String,
        index: Int,
        block: String,
        resolution: InformationLoop.Resolution
    ) -> Snapshot {
        lock.lock()
        defer { lock.unlock() }
        if let held = frozen[SlotKey(scope: scope, index: index, text: userText)] {
            return Snapshot(
                block: held.block, resolution: held.resolution,
                isReplay: true, candidateChanged: held.block != block)
        }
        let value = Frozen(block: block, resolution: resolution, text: userText)
        insert(value, scope: scope, index: index)
        return Snapshot(
            block: block, resolution: resolution, isReplay: false, candidateChanged: false)
    }

    /// Replace the frozen snapshot for this occurrence (scope, index, userText) with today's
    /// retrieval. Call this when `stabilize` reported `candidateChanged` and the
    /// turn must answer from current information: the rendered block, the
    /// settlement's declared retrieval and the reuse gate all read one fresh
    /// snapshot afterwards, so an exact repeat is served from the replacement
    /// answer instead of regenerating against the stale one forever.
    /// This re-pays one cold prefill for that turn — the bounded cost of
    /// answering from what is actually in the space, versus replaying bytes the
    /// space no longer backs.
    @discardableResult
    public func refresh(
        scope: String,
        userText: String,
        index: Int,
        block: String,
        resolution: InformationLoop.Resolution
    ) -> Snapshot {
        lock.lock()
        defer { lock.unlock() }
        let value = Frozen(block: block, resolution: resolution, text: userText)
        insert(value, scope: scope, index: index)
        return Snapshot(
            block: block, resolution: resolution, isReplay: false, candidateChanged: false)
    }

    /// The block committed for THIS occurrence, or nil when this exact
    /// (scope, index, text) was never rendered — then the message must be sent
    /// unmodified. Same text at another index is a different occurrence.
    public func frozenBlock(scope: String, userText: String, index: Int) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return held(scope: scope, userText: userText, index: index)?.block
    }

    /// The whole snapshot committed for THIS occurrence, or nil when it was
    /// never rendered. A caller about to render the occurrence again must read
    /// the frozen resolution, not only the block: the settlement declares the
    /// retrieval the prompt was built from, and re-resolving the occurrence
    /// writes a demand this request never rendered (measured on real zcode
    /// traffic 2026-12-02: the fresh write retired the rendered demand as
    /// SUPERSEDED, and the answer was refused at settlement).
    public func frozenSnapshot(
        scope: String, userText: String, index: Int
    ) -> Snapshot? {
        lock.lock()
        defer { lock.unlock() }
        guard let held = held(scope: scope, userText: userText, index: index)
        else { return nil }
        return Snapshot(
            block: held.block, resolution: held.resolution,
            isReplay: true, candidateChanged: false)
    }

    /// Caller holds `lock`. Same text at another index is a different
    /// occurrence.
    private func held(scope: String, userText: String, index: Int) -> Frozen? {
        frozen[SlotKey(scope: scope, index: index, text: userText)]
    }

    /// Test seam: how many occurrence snapshots are held.
    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return frozen.count
    }

    private func insert(
        _ value: Frozen, scope: String, index: Int
    ) {
        let key = SlotKey(scope: scope, index: index, text: value.text)
        if frozen[key] != nil {
            // Replacing one occurrence: move it to the newest position without
            // evicting an unrelated slot.
            order.removeAll { $0 == key }
        } else if order.count >= Self.capacity, let oldest = order.first {
            frozen.removeValue(forKey: oldest)
            order.removeFirst()
        }
        frozen[key] = value
        order.append(key)
    }

    // MARK: - Settled digest chain (render-side memory, fail-open to IS)

    /// FIFO bound on sessions held. A session that leaves stops being fed from
    /// memory and costs one IS read to rebuild; it never renders wrong content.
    /// ponytail: FIFO by session first-seen (same shape as the frozen-block
    /// ledger); per-session LRU if a long-lived session ever churns out.
    static let digestSessionCapacity = 64

    private var digestOrder: [String] = []
    private var digestChains: [String: [Int: String]] = [:]

    /// Remember a settled turn's digest. Last write wins, matching the durable
    /// overwrite semantics (a re-digest of the same turn replaces the row).
    /// Called by the formation funnel after the row lands, so memory is always
    /// a subset of the durable digest rows.
    public func rememberDigest(scope: String, turnIndex: Int, digest: String) {
        lock.lock()
        defer { lock.unlock() }
        if digestChains[scope] == nil {
            if digestOrder.count >= Self.digestSessionCapacity, let oldest = digestOrder.first {
                digestChains.removeValue(forKey: oldest)
                digestOrder.removeFirst()
            }
            digestOrder.append(scope)
        }
        digestChains[scope, default: [:]][turnIndex] = digest
    }

    /// The digests held for this scope (turnIndex → digest), empty when none.
    /// The caller validates coverage/contiguity against the durable ledger
    /// before substituting; a gap fails open to the IS read.
    public func digestChain(scope: String) -> [Int: String] {
        lock.lock()
        defer { lock.unlock() }
        return digestChains[scope] ?? [:]
    }

    /// Drop one remembered digest. The durable row is the authority; this keeps
    /// memory from outliving it when a digest is deleted or invalidated.
    public func forgetDigest(scope: String, turnIndex: Int) {
        lock.lock()
        defer { lock.unlock() }
        digestChains[scope]?.removeValue(forKey: turnIndex)
        if digestChains[scope]?.isEmpty == true {
            digestChains.removeValue(forKey: scope)
            digestOrder.removeAll { $0 == scope }
        }
    }
}
