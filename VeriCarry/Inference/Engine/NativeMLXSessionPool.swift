import Foundation
import Crypto
import LOCALBCore
import Synchronization
import MLX
import MLXLMCommon
import MLXLLM
import MLXHuggingFace
import MLXVLM
import Tokenizers
import VeriCarry2Experimental
import VeriCarryRuntimeContract

extension NativeMLX {
    /// Pre-gate snapshot of the stored session under this request's map key.
    /// Only these two fields are read after acquisition (diagnostics); the
    /// `ManagedSession` itself travels in `AcquiredGenerationSession.managed`.
    struct ExistingSessionSnapshot {
        let history: [Chat.Message]
        let kvFingerprint: String?
    }

    struct AcquiredGenerationSession {
        let mapKey: String
        let managed: ManagedSession
        let reusedSession: Bool
        let adoptedForeignShard: Bool
        let messages: [JSONValue]
        let incoming: [Chat.Message]
        let kvFingerprint: String?
        let existing: ExistingSessionSnapshot?
    }

    /// Stage: Session Acquisition.
    ///
    /// Resolves the map key and the stored session under the state lock,
    /// normalises a tool-echo continuation before the continuity gate, then
    /// picks the path: extend the stored session on a strict prefix hit, adopt
    /// a live shard from another request-scoped key (ownership transfer), or
    /// cold-build a new session and register it. Returns the acquired session
    /// and the messages/incoming that the rest of the turn must use.
    func acquireGenerationSession(
        container: ModelContainer,
        messages: [JSONValue],
        incoming: [Chat.Message],
        executionKey: AgentExecutionKey,
        requestId: String,
        kvSettings: KVCacheSettings?,
        thinkingDisabled: Bool,
        params: GenerateParameters,
        additionalContext: [String: any Sendable]?,
        toolSpecs: [ToolSpec]?
    ) -> AcquiredGenerationSession {
        var messages = messages
        var incoming = incoming
        // Ownership transfer completes inside adoptLiveSession's critical section; this key is not subsequently rewritten.
        let mapKey = Self.sessionMapKey(
            storageKey: executionKey.storageKey,
            firstMessage: incoming.first.map { (role: $0.role.rawValue, content: $0.content) }
        )
        let existing = state.withLock { state -> (
            managed: ManagedSession,
            history: [Chat.Message],
            historyJSON: [JSONValue],
            kvFingerprint: String?
        )? in
            guard let managed = state.sessions[mapKey] else { return nil }
            return (
                managed: managed,
                history: managed.history,
                historyJSON: managed.historyJSON,
                kvFingerprint: managed.kvFingerprint
            )
        }
        var managed: ManagedSession
        var reusedSession = false
        // Route B prefix pool hit round: this session's representation comes from the shared pool snapshot (already reconciled),
        // so roll-forward does not need to perform conditional restore on it.
        /// Ownership transfer: this round took over a live shard from another request-level identity key (transfer, not shared alias).
        /// On cancel, evict this round's shard together with same-origin aliases.
        var adoptedForeignShard = false

        let kvFingerprint = kvSettings.map { String(describing: $0) }

        // The client re-renders assistant tool turns, so its echo may arrive split
        // into text + call positions or with re-serialised parameters. That is the
        // same turn, not a fork: normalise it BEFORE the continuity gate, exactly
        // as the budget path above already does. Reading the raw echo as the gate
        // input forked a session the engine already held at index 40 and rebuilt
        // 87k tokens six times on 2026-12-08.
        var echoMerged: (json: [JSONValue], messages: [Chat.Message])?
        if let existing,
           incoming.count > existing.history.count,
           existing.kvFingerprint == kvFingerprint {
            let normalization = Self.normalizeToolEcho(
                messages, against: existing.historyJSON)
            if normalization.changed {
                echoMerged = (
                    normalization.messages,
                    Self.makeChatMessages(normalization.messages))
                traceLogger.trace(
                    "[MLX] toolEchoNormalize key=\(executionKey.traceKey)" +
                    " merged=\(normalization.mergedPairs)" +
                    " replaced=\(normalization.replacedCalls) gate=pre")
            }
        }
        let gateIncoming = echoMerged?.messages ?? incoming

        if let existing,
           gateIncoming.count > existing.history.count,
           existing.kvFingerprint == kvFingerprint,
           Self.isPrefix(existing.history, of: gateIncoming) {
            managed = existing.managed
            state.withLock { state in
                if let current = state.sessions[mapKey], current === existing.managed {
                    current.lastActivity = Date()
                }
            }
            reusedSession = true
            if let echoMerged {
                messages = echoMerged.json
                incoming = echoMerged.messages
            }
        } else {
            // Reuse failure criteria: when prefix=false, the prefixMismatch above provides details;
            // count or fingerprint failures would otherwise be silent, but retry cold prefill timing (~600s)
            // sits just above the client reconnect threshold and must be observable.
            if let existing {
                let countOk = gateIncoming.count > existing.history.count
                let fpOk = existing.kvFingerprint == kvFingerprint
                let prefixOk = Self.isPrefix(existing.history, of: gateIncoming)
                if !countOk || !fpOk || !prefixOk {
                    traceLogger.trace(
                        "[MLX] reuseMiss count=\(countOk) fp=\(fpOk) prefix=\(prefixOk)" +
                        " history=\(existing.history.count) incoming=\(gateIncoming.count)" +
                        " fpHistory=\(existing.kvFingerprint ?? "-") fpIncoming=\(kvFingerprint ?? "-")"
                    )
                    observation.noteReuseMiss()
                }
            }
            if let existing,
               gateIncoming.count > existing.history.count,
               let mismatch = Self.firstPrefixMismatch(existing.history, of: gateIncoming) {
                let historyMessage = existing.history[mismatch]
                let incomingMessage = gateIncoming[mismatch]
                traceLogger.trace(
                    "[MLX] prefixMismatch index=\(mismatch) role=\(incomingMessage.role.rawValue)" +
                    " historyTool=\(historyMessage.tool != nil) incomingTool=\(incomingMessage.tool != nil)" +
                    " history=\(existing.history.count) incoming=\(incoming.count)"
                )
                traceLogger.trace(
                    Self.prefixDiffLine(
                        index: mismatch,
                        stored: historyMessage,
                        incoming: incomingMessage
                    )
                )
                observation.notePrefixMismatch()
            }
            if existing == nil,
                      AgentExecutionKey.isRequestScopedSession(executionKey.storageKey),
                      let adopted = adoptLiveSession(
                        incoming: incoming,
                        kvFingerprint: kvFingerprint,
                        thinkingDisabled: thinkingDisabled,
                        owner: executionKey,
                        ownerKey: mapKey,
                        requestId: requestId) {
                // Cross-request live session continuation: when the client carries a new
                // request-level sessionId each round and the transcript appends
                // incrementally, a compatible shard from another request within the same
                // process can be adopted — this round pays only the delta instead of a
                // repeated cold prefill. Compatibility criteria live entirely in
                // SessionAdoption (same agent scope, strict prefix, kv fingerprint,
                // thinking config, not in-flight, request-level shard only); any failure
                // falls to the cold path below. Placed after the pool query: the pool is
                // off by default and never decides product behaviour, and when it is
                // enabled its precedence is preserved rather than shadowed here.
                //
                // Claim completes the ownership transfer (inside adoptLiveSession's lock):
                // the shard is detached from the original request key and registered under
                // this round's mapKey; the execution identity is rebound to this round's
                // request. Thereafter write-back, in-flight marking and cancel eviction all
                // hit this key. An original request replaying a shorter transcript fails
                // `historyCount < incomingCount`, so it is not adopted and falls to the
                // cold path — the branch advanced here never writes back into the original
                // request's mapping.
                managed = adopted.session
                reusedSession = true
                adoptedForeignShard = true
                let fromTail = adopted.fromKey.split(separator: "#").first?
                    .split(separator: "-").last.map { String($0.suffix(6)) }
                    ?? String(adopted.fromKey.suffix(6))
                traceLogger.trace(
                    "[MLX] sessionAdopt key=\(executionKey.traceKey)" +
                    " from=\(fromTail) own=transfer" +
                    " history=\(adopted.session.history.count)" +
                    " incoming=\(incoming.count)" +
                    " delta=\(incoming.count - adopted.session.history.count)"
                )
                observation.noteSessionAdopt()
            } else {
                let history = Array(incoming.dropLast())
                let session = ChatSession(
                    container,
                    history: history,
                    generateParameters: params,
                    additionalContext: additionalContext,
                    tools: toolSpecs
                )
                managed = ManagedSession(
                    session: session,
                    history: history,
                    historyJSON: Array(messages.dropLast()),
                    kvFingerprint: kvFingerprint,
                    thinkingDisabled: thinkingDisabled
                )
                managed.executionKey = executionKey
                managed.inFlightRequestId = requestId
                reusedSession = false
                observation.noteColdRebuild()
                state.withLock { $0.sessions[mapKey] = managed }
                let baseMapKey = Self.baseSessionMapKey(
                    storageKey: executionKey.storageKey)
                if mapKey != baseMapKey {
                    // Display only the shard marker/fingerprint, never the
                    // encoded internal map-key body or the full storage key.
                    traceLogger.trace(
                        "[MLX] sessionClientSplit key=\(executionKey.traceKey)" +
                        "\(String(mapKey.dropFirst(baseMapKey.count)))" +
                        " note=system-prompt client shard"
                    )
                }
            }
        }

        return AcquiredGenerationSession(
            mapKey: mapKey,
            managed: managed,
            reusedSession: reusedSession,
            adoptedForeignShard: adoptedForeignShard,
            messages: messages,
            incoming: incoming,
            kvFingerprint: kvFingerprint,
            existing: existing.map {
                ExistingSessionSnapshot(history: $0.history, kvFingerprint: $0.kvFingerprint)
            })
    }

    /// Cross-request adoption of a live session shard. The criterion is a pure
    /// function (`SessionAdoption`, testably falsifiable); this function only takes a
    /// table snapshot, reconciles the prefix out of lock, and transfers atomically
    /// under lock.
    ///
    /// Adoption means ownership transfer, not a shared alias: within one critical
    /// section the shard is detached from the original request key, registered under
    /// `ownerKey`, and its execution identity rebound. At any moment only this turn
    /// holds the mutable session, and subsequent writes go only to this turn's
    /// mapping. The original key stops pointing at it, so a replay there (shorter
    /// history) misses the length criterion and goes cold.
    ///
    /// Adoption domain: one agent scope, request-scoped (`*-request:`) identities only.
    /// Two boundaries must not be crossed: requests from different agents must not
    /// borrow (isolation outranks the reuse benefit); real sessions with a stable
    /// sessionId must not borrow — that is cross-session sharing, which stays off.
    func adoptLiveSession(
        incoming: [Chat.Message],
        kvFingerprint: String?,
        thinkingDisabled: Bool,
        owner: AgentExecutionKey,
        ownerKey: String,
        requestId: String
    ) -> (session: ManagedSession, fromKey: String)? {
        let table: [(
            key: String,
            entry: ManagedSession,
            history: [Chat.Message],
            kvFingerprint: String?,
            thinkingDisabled: Bool?,
            inFlightRequestId: String?,
            agentId: String?,
            lastActivity: Date,
            traceKey: String?
        )] = state.withLock { state in
            state.sessions.compactMap { key, entry in
                guard key != ownerKey else { return nil }
                guard AgentExecutionKey.isRequestScopedSession(
                    entry.executionKey?.storageKey ?? key
                ) else { return nil }
                return (
                    key: key,
                    entry: entry,
                    history: entry.history,
                    kvFingerprint: entry.kvFingerprint,
                    thinkingDisabled: entry.thinkingDisabled,
                    inFlightRequestId: entry.inFlightRequestId,
                    agentId: entry.executionKey?.agentId,
                    lastActivity: entry.lastActivity,
                    traceKey: entry.executionKey?.traceKey
                )
            }
        }
        guard !table.isEmpty else { return nil }
        // Prefix reconciliation runs outside the lock to avoid keeping the lock during O(history) comparisons.
        // During adoption, identity, in-flight state, and length are rechecked under the lock.
        // When serializeGeneration is true, no concurrent writer exists; the recheck is a defensive backstop.
        let request = SessionAdoption.Request(
            incomingCount: incoming.count,
            kvFingerprint: kvFingerprint,
            thinkingDisabled: thinkingDisabled,
            agentId: owner.agentId
        )
        let candidates = table.map { item in
            // Run cheap metadata/length gates first. Only candidates whose first
            // rejection is .notStrictPrefix pay for the full transcript walk.
            let metadataCandidate = SessionAdoption.Candidate(
                key: item.key,
                historyCount: item.history.count,
                historyIsStrictPrefixOfIncoming: false,
                kvFingerprint: item.kvFingerprint,
                thinkingDisabled: item.thinkingDisabled,
                inFlightRequestId: item.inFlightRequestId,
                agentId: item.agentId,
                lastActivity: item.lastActivity
            )
            let isStrictPrefix = SessionAdoptionPrefixCheck.isStrictPrefixRequired(
                metadataCandidate, for: request
            ) {
                Self.isPrefix(item.history, of: incoming)
            }
            return SessionAdoption.Candidate(
                key: item.key,
                historyCount: item.history.count,
                historyIsStrictPrefixOfIncoming: isStrictPrefix,
                kvFingerprint: item.kvFingerprint,
                thinkingDisabled: item.thinkingDisabled,
                inFlightRequestId: item.inFlightRequestId,
                agentId: item.agentId,
                lastActivity: item.lastActivity
            )
        }
        // Diagnostic short names: candidate rejection reasons must match the session= label in the trace.
        let candidateLabels = Dictionary(
            uniqueKeysWithValues: table.map {
                ($0.key,
                 $0.traceKey ?? "shard-" + String($0.key.suffix(6)))
            })
        guard let chosen = SessionAdoption.choose(candidates, for: request),
              let record = table.first(where: { $0.key == chosen.key })
        else {
            // The verification must distinguish “not inspected” from “inspected but no qualified candidate”:
            // output candidate count and per-candidate rejection reasons (short tag and reason code only, no content).
            let eligible = SessionAdoption.eligibleCandidates(candidates, for: request).count
            let reasons = candidates.map { candidate in
                "\(candidateLabels[candidate.key] ?? "?"):"
                    + (SessionAdoption.eligibility(candidate, for: request).reason ?? "eligible")
            }.joined(separator: ",")
            traceLogger.trace(
                "[MLX] sessionAdoptMiss key=\(owner.traceKey)"
                    + " candidates=\(candidates.count) eligible=\(eligible)"
                    + " reasons=\(reasons)"
            )
            // A reason code says only WHICH candidate lost, never at which message
            // or in what way — and "notPrefix" is exactly the verdict that needs a
            // content-level diff (representation drift vs a genuinely different
            // transcript). Diagnostics only; nothing below changes a decision.
            if let divergence = table.lazy.compactMap({ item -> (Int, Chat.Message, Chat.Message)? in
                guard let index = Self.firstPrefixMismatch(item.history, of: incoming),
                      index < item.history.count, index < incoming.count
                else { return nil }
                return (index, item.history[index], incoming[index])
            }).first {
                traceLogger.trace(
                    Self.prefixDiffLine(
                        index: divergence.0, stored: divergence.1, incoming: divergence.2))
            }
            return nil
        }
        let claimed: ManagedSession? = state.withLock { state in
            guard let entry = state.sessions[chosen.key],
                  entry === record.entry,
                  entry.inFlightRequestId == nil,
                  entry.history.count < incoming.count,
                  // The owner key must be idle: this branch is taken when the key has no live session.
                  // This is a recheck under the lock after the table snapshot may have been altered by another writer that claimed the same key.
                  state.sessions[ownerKey] == nil else { return nil }
            // Ownership transfer: detach the original key, rebind the execution identity, register under the current key,
            // all within a single critical section. After this, the round is the sole owner and writer of the mutable session,
            // and it accepts in-flight marking and eviction cancellation under the round’s key.
            state.sessions.removeValue(forKey: chosen.key)
            entry.inFlightRequestId = requestId
            entry.executionKey = owner
            entry.lastActivity = Date()
            state.sessions[ownerKey] = entry
            return entry
        }
        guard let claimed else {
            traceLogger.trace(
                "[MLX] sessionAdoptClaimLost key=\(owner.traceKey)"
                    + " from=\(candidateLabels[chosen.key] ?? "?") note=state-changed"
            )
            return nil
        }
        return (claimed, chosen.key)
    }

    /// Cancel-round prefix evidence probe: read-only, no inference.
    ///
    /// `cachedTokenIds()` is the session ledger: upstream `ChatSession.record()` re-bases it to this prefix segment only
    /// when all conditions hold — cancelled + physical cache progress proven + that cache can be trimmed layer by layer
    /// + post-trim count equals retainedTokenCount; otherwise it is empty. `cacheStatus().processedTokenCount`
    /// is the physical cache’s real progress. When both are non-empty and equal, this representation has already
    /// been proven by upstream, and this layer must not erase it with `clear()`. A read failure records -1
    /// (which can never equal the ledger) ⇒ no evidence, proceed with existing eviction. On production models
    /// (30× GDN recursive layers), `isTrimmable` is false and the ledger has been cleared by upstream ⇒ returns 0,
    /// word-for-word identical to pre-change behavior.
    func cancelledPrefixRetention(
        _ session: ChatSession
    ) async -> (ledgerTokens: Int, processedTokens: Int) {
        let ledgerTokens = await session.cachedTokenIds().count
        let processedTokens = (try? await session.cacheStatus())?.processedTokenCount ?? -1
        return (ledgerTokens, processedTokens)
    }

    /// Evict an interrupted live execution: remove every entry pointing to the same ManagedSession
    /// or ChatSession from the pool (aliases), then release KV with the canonical `clear()`. Removals perform
    /// identity confirmation under the lock; only successfully removed entries proceed to the clear phase.
    func evictInterruptedExecution(
        managed: ManagedSession,
        marker: String,
        sessionLabel: String
    ) async {
        let removedKeys: [String] = state.withLock { state in
            let matches = state.sessions.filter { _, entry in
                entry === managed || entry.session === managed.session
            }.map { $0.key }
            for key in matches { state.sessions.removeValue(forKey: key) }
            return matches
        }
        guard !removedKeys.isEmpty else { return }
        await managed.session.clear()
        traceLogger.trace(
            "[MLX] \(marker) session=\(sessionLabel)" +
            " history=\(managed.history.count)" +
            " aliases=\(removedKeys.count)" +
            " keys=" + removedKeys.map { String($0.suffix(6)) }.joined(separator: ",")
        )
    }

    /// Decision stage of session eviction: snapshot the pool, measure warm
    /// tokens and the residency curve, and select victims along the count
    /// (P1 LRU), swap (P2 memory budget) and residency byte dimensions. No
    /// session is mutated here; the identity-confirmed removal happens in
    /// `evictSessionsIfNeeded` after the pressure purge below.
    private struct SessionEvictionPlan {
        let victims: [(key: String, session: ChatSession, tokens: Int)]
        let warmTokens: Int
        let warmBytes: Int
        let ceilingBytes: Int
        let remainingCount: Int
        let swap: UInt64?
        let swapPressure: Bool
        let residencyFired: Bool
    }

    /// Pre-removal decision stage (see `SessionEvictionPlan`). Only snapshots
    /// are taken inside the lock; token counting runs outside the lock.
    /// Between this snapshot and removal, the dictionary may be mutated by
    /// deleteSessionBranch (which does not go through the gate), so final
    /// removals still perform identity confirmation under the lock.
    private func planSessionEviction(keeping currentKey: String) async -> SessionEvictionPlan {
        let snapshot: [(key: String, session: ChatSession, inFlight: Bool, protected: Bool)] = state.withLock { state in
            // Active protection: see SessionEvictionSelection.activeProtectedKey. When over limit, first evict other
            // idle sessions; soft-tolerate when there is nothing else to evict, never self-evict.
            let activeKey = SessionEvictionSelection.activeProtectedKey(
                state.sessions.map { (key: $0.key, lastActivity: $0.value.lastActivity) },
                keeping: currentKey)
            return state.sessions
                .filter { $0.key != currentKey }
                .sorted { $0.value.lastActivity < $1.value.lastActivity }
                .map {
                    (key: $0.key, session: $0.value.session,
                     inFlight: $0.value.inFlightRequestId != nil,
                     protected: $0.key == activeKey)
                }
        }
        let totalCount = state.withLock { $0.sessions.count }
        let currentSession = state.withLock { $0.sessions[currentKey]?.session }
        let swap = RuntimeTuning.swapUsedBytes()
        let swapPressure = (swap ?? 0) > RuntimeTuning.swapPressureThresholdBytes

        let currentTokens = await sessionTokens(currentSession)
        var lru: [(key: String, session: ChatSession, tokens: Int, inFlight: Bool, protected: Bool)] = []
        lru.reserveCapacity(snapshot.count)
        for candidate in snapshot {
            lru.append((
                candidate.key, candidate.session,
                await sessionTokens(candidate.session), candidate.inFlight,
                candidate.protected
            ))
        }
        var warmTokens = currentTokens + lru.reduce(0) { $0 + $1.tokens }

        var victims: [(key: String, session: ChatSession, tokens: Int)] = []
        // Count dimension (P1 original semantics): the overflow beyond sessionLimit.
        var overflow = max(0, totalCount - RuntimeTuning.sessionLimit)
        while overflow > 0,
              let candidate = SessionEvictionSelection.takeNextUnprotected(
                &lru, isInFlight: { $0.inFlight || $0.protected }) {
            overflow -= 1
            warmTokens -= candidate.tokens
            victims.append((candidate.key, candidate.session, candidate.tokens))
        }
        // Memory dimension (P2): under swap pressure, push the sum of warm tokens back under the budget.
        if swapPressure {
            while warmTokens > RuntimeTuning.warmTokenBudget,
                  let candidate = SessionEvictionSelection.takeNextUnprotected(
                    &lru, isInFlight: { $0.inFlight || $0.protected }) {
                warmTokens -= candidate.tokens
                victims.append((candidate.key, candidate.session, candidate.tokens))
            }
            // Soft-tolerance trace: protected session remains in pool while budget is still exceeded — this is by design
            // (first-pass calculation does not evict), not an eviction failure. Capacity leverage belongs to KV quantization
            // (P3); do not adjust the budget.
            if warmTokens > RuntimeTuning.warmTokenBudget,
               let active = lru.first(where: { $0.protected }) {
                traceLogger.trace(
                    "[MLX] evictProtectActive key=\(String(active.key.suffix(6)))" +
                    " tokens=\(active.tokens)" +
                    " overBudget=\(warmTokens - RuntimeTuning.warmTokenBudget)" +
                    " note=most-recent-other-session soft-tolerated"
                )
            }
        }
        // Residency byte dimension, not gated by swap: when cross-request adoption makes live session reuse
        // the norm, warm sessions must have a physical upper bound. Bound = model geometry × the two existing budgets
        // (sessionLimit copies of fixed state + warmTokenBudget tokens), introducing no new constant. Selection of
        // in-flight isolation + LRU is determined by ResidencyGovernor (proven in tests); the current shard is protected
        // by keeping and not included in the residents input. When residency is nil (geometry unavailable),
        // the entire dimension is disabled: unknown must not masquerade as pressure.
        var warmBytes = 0
        var ceilingBytes = 0
        var residencyFired = false
        if let residency {
            ceilingBytes = LiveSessionResidency.byteBudget(residency: residency)
            let residents = lru.map {
                ResidencyGovernor.Resident(
                    key: $0.key,
                    bytes: residency.estimatedBytes(processedTokens: $0.tokens),
                    isInFlight: $0.inFlight || $0.protected
                )
            }
            let plan = ResidencyGovernor.evictionPlan(
                residents,
                protectedBytes: residency.estimatedBytes(processedTokens: currentTokens),
                ceiling: ceilingBytes
            )
            warmBytes = plan.warmBytesAfter
            residencyFired = plan.fired
            if plan.fired {
                let victimKeys = Set(plan.victims)
                var kept: [(key: String, session: ChatSession, tokens: Int, inFlight: Bool, protected: Bool)] = []
                kept.reserveCapacity(lru.count)
                for candidate in lru {
                    if victimKeys.contains(candidate.key) {
                        warmTokens -= candidate.tokens
                        victims.append((candidate.key, candidate.session, candidate.tokens))
                    } else {
                        kept.append(candidate)
                    }
                }
                lru = kept
            }
        }

        return SessionEvictionPlan(
            victims: victims,
            warmTokens: warmTokens,
            warmBytes: warmBytes,
            ceilingBytes: ceilingBytes,
            remainingCount: lru.count,
            swap: swap,
            swapPressure: swapPressure,
            residencyFired: residencyFired)
    }

    /// Outcome of the atomic removal stage: only removed entries may proceed to
    /// clear(); skipped entries keep their KV because the snapshot went stale.
    private struct SessionEvictionRemoval {
        let removed: [(key: String, session: ChatSession, tokens: Int)]
        let skippedReplaced: Int
        let skippedInFlight: Int
        let skippedInFlightTokens: Int
    }

    /// Atomic removal: under the lock, confirm identity for each entry
    /// (?.session === victim.session) before removing from the pool; only
    /// successfully removed entries are allowed to proceed to the clear()
    /// phase. Between the snapshot and removal, the dictionary may be mutated
    /// by deleteSessionBranch — clearing without removal would leave a session
    /// with emptied KV in the pool for reuse, and the count dimension would
    /// repeatedly select the same victims on every request, causing
    /// clear-thrashing. Snapshot eligibility is advisory: a request may claim
    /// this session while token counts / residency are being planned, so the
    /// live marker is re-checked in the same critical section as removal.
    private func removeEvictedSessions(
        _ victims: [(key: String, session: ChatSession, tokens: Int)]
    ) -> SessionEvictionRemoval {
        var removed: [(key: String, session: ChatSession, tokens: Int)] = []
        var skippedReplaced = 0
        var skippedInFlight = 0
        var skippedInFlightTokens = 0
        state.withLock { state in
            for victim in victims {
                guard let live = state.sessions[victim.key], live.session === victim.session else {
                    skippedReplaced += 1
                    continue
                }
                guard SessionEvictionSelection.isEvictable(
                    inFlightRequestId: live.inFlightRequestId) else {
                    skippedInFlight += 1
                    skippedInFlightTokens += victim.tokens
                    continue
                }
                state.sessions.removeValue(forKey: victim.key)
                removed.append(victim)
            }
        }
        return SessionEvictionRemoval(
            removed: removed,
            skippedReplaced: skippedReplaced,
            skippedInFlight: skippedInFlight,
            skippedInFlightTokens: skippedInFlightTokens)
    }

    /// P1 session LRU (count dimension) + P2 Admission (memory dimension): when
    /// count is over limit or under swap pressure, the least recently used
    /// sessions first have their KV released by the canonical `clear()`
    /// (outside the lock), then their buffers are reclaimed. The memory
    /// dimension pushes the sum of warm session KV tokens back under
    /// warmTokenBudget — parallel sessions pushing prefill into the swap ramp
    /// is a direct multiplier for the “rebuild × timeout” loop. A swap read of
    /// nil (unknown) does not trigger the memory dimension: unknown must not
    /// masquerade as pressure.
    @discardableResult
    func evictSessionsIfNeeded(keeping currentKey: String) async -> SessionEvictionReport {
        let plan = await planSessionEviction(keeping: currentKey)
        let victims = plan.victims
        let warmTokens = plan.warmTokens
        let warmBytes = plan.warmBytes
        let ceilingBytes = plan.ceilingBytes
        let swap = plan.swap

        // Memory-pool prefixes are optional cancelled-turn accelerators, not live
        // session state. Release them as soon as measured memory pressure is
        // present, before deciding whether any live session can be evicted.
        // This keeps the two independent residency pools from competing for
        // memory while preserving ordinary no-pressure cache reuse.
        let pressureReason = SessionEvictionCacheReclaim.pressureReason(
            swapPressure: plan.swapPressure,
            residencyPressure: plan.residencyFired
        )
        if let pressureReason {
            _ = PrefixMemoryPool.shared.purge(reason: pressureReason)
        }
        let purgeGlobalCache = pressureReason != nil

        var report = SessionEvictionReport()
        report.warmSessions = 1 + plan.remainingCount
        report.warmTokens = warmTokens
        report.warmBytes = warmBytes
        report.byteBudget = ceilingBytes
        // Residency curve: one line of pure telemetry per round, with no behaviour change. The metric is
        // geometry-estimated bytes; physical footprint lives elsewhere ([MEM] line and test-side footprint sampling) —
        // budget estimation precision does not imply an RSS/MLX hard limit at the same byte count. When geometry
        // cannot be parsed, record -1 (NOT_INSTRUMENTED); do not pass 0 as a fake metric.
        traceLogger.traceVerbose(
            "[MLX] residencyLedger sessions=\(report.warmSessions)"
                + " warmTokens=\(report.warmTokens)"
                + " ledgerBytes=\(residency == nil ? -1 : report.warmBytes)"
                + " ceilingBytes=\(residency == nil ? -1 : report.byteBudget)"
                + " plannedEvictions=\(victims.count)"
        )
        guard !victims.isEmpty else {
            if purgeGlobalCache {
                Memory.clearCache()
                malloc_zone_pressure_relief(nil, 0)
            }
            return report
        }

        let removal = removeEvictedSessions(victims)
        let removed = removal.removed
        let skippedReplaced = removal.skippedReplaced
        let skippedInFlight = removal.skippedInFlight
        let skippedInFlightTokens = removal.skippedInFlightTokens
        if skippedReplaced > 0 {
            traceLogger.trace(
                "[MLX] evictSkipReplaced n=\(skippedReplaced)" +
                " (session replaced concurrently)"
            )
        }
        if skippedInFlight > 0 {
            traceLogger.trace(
                "[MLX] evictSkipInFlight n=\(skippedInFlight)" +
                " tokens=\(skippedInFlightTokens) note=claimed-after-snapshot"
            )
        }
        guard !removed.isEmpty else {
            report.warmSessions = state.withLock { $0.sessions.count }
            report.warmTokens = warmTokens + skippedInFlightTokens
            if purgeGlobalCache {
                Memory.clearCache()
                malloc_zone_pressure_relief(nil, 0)
            }
            return report
        }

        let freedTokens = removed.reduce(0) { $0 + $1.tokens }
        for (_, session, _) in removed { await session.clear() }

        // Clearing the individual victim sessions is always required. The
        // global MLX buffer cache is different: flushing it after count-only
        // eviction discards reusable allocations needed by every surviving
        // session and can turn an ordinary LRU event into a cold allocation
        // penalty. Reclaim the global cache only when swap or the residency
        // budget says the process is actually under memory pressure.
        if purgeGlobalCache {
            Memory.clearCache()
            malloc_zone_pressure_relief(nil, 0)
        } else {
            traceLogger.trace(
                "[MLX] evictionCacheRetained reason=count_only evicted=\(removed.count)"
            )
        }
        report.evicted = removed.count
        report.evictedTokens = freedTokens
        report.warmSessions = state.withLock { $0.sessions.count }
        // Token sum is a governance estimate, not a bound: sessions that fail
        // identity confirmation (already replaced) are not counted, and their
        // replacements' tokens were not in the snapshot.
        // warmTokens already subtracts every planned victim. Add back only same-object
        // victims retained because a request claimed them after the snapshot; do not
        // subtract actually freed tokens a second time.
        report.warmTokens = warmTokens + skippedInFlightTokens
        if let residency {
            // Victims that failed identity confirmation remain in the pool; their bytes must be added back to the residency total.
            let removedKeys = Set(removed.map { $0.key })
            let stillResident = victims
                .filter { !removedKeys.contains($0.key) }
                .reduce(0) { $0 + residency.estimatedBytes(processedTokens: $1.tokens) }
            report.warmBytes = warmBytes + stillResident
            report.evictedBytes = removed.reduce(0) {
                $0 + residency.estimatedBytes(processedTokens: $1.tokens)
            }
        }
        if plan.residencyFired, let residency {
            traceLogger.trace(
                "[MLX] residencyCeiling evicted=\(removed.count)" +
                " freedBytes=\(report.evictedBytes)" +
                " warmBytesNow=\(report.warmBytes)" +
                " ceilingBytes=\(report.byteBudget)" +
                " overCeiling=\(max(0, report.warmBytes - report.byteBudget))" +
                " bytesPerToken=\(residency.bytesPerToken)" +
                " fixedPerSession=\(residency.fixedBytesPerSession)"
            )
            observation.noteResidencyEviction(removed.count)
        }
        traceLogger.trace(
            "[MEM] session LRU evicted=\(removed.count)" +
            " keys=" + removed.map { String($0.key.suffix(6)) }.joined(separator: ",") +
            " limit=\(RuntimeTuning.sessionLimit) budget=\(RuntimeTuning.warmTokenBudget)" +
            " freedTokens=\(freedTokens) warmTokensNow=\(report.warmTokens)" +
            " overBudget=\(max(0, report.warmTokens - RuntimeTuning.warmTokenBudget))" +
            " warmBytesNow=\(report.warmBytes) ceilingBytes=\(report.byteBudget)" +
            " freedBytes=\(report.evictedBytes)" +
            " swap=" + (swap.map { String(format: "%.1fGB", Double($0) / Double(RuntimeTuning.gibibyte)) } ?? "n/a")
        )
        logMemory("afterEvict")
        return report
    }

    /// Canonical session ledger token count; when there is no session or the read fails, record 0 — the budget
    /// is a governance estimate; do not abandon an entire eviction round due to a single read failure.
    func sessionTokens(_ session: ChatSession?) async -> Int {
        guard let session else { return 0 }
        return await session.cacheProgress()?.main ?? 0
    }

    /// P1 Unified Memory telemetry: MLX counters + footprint + swap.
    nonisolated func logMemory(_ phase: String) {
        let active = max(0, Memory.activeMemory)
        let cache = max(0, Memory.cacheMemory)
        let peak = max(0, Memory.peakMemory)
        let line = RuntimeTuning.memorySnapshotLine(
            activeBytes: active,
            cacheBytes: cache,
            peakBytes: peak
        )
        traceLogger.trace("[MEM] \(phase) " + line)
    }

}
