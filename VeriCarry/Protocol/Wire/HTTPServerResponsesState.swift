import Foundation
import VeriCarryRuntimeContract
#if VERICARRY_CORE_PACKAGE
import VeriCarryInferenceHost
#endif
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// MARK: - Responses State


struct StoredResponse: @unchecked Sendable {
    let responseId: String
    let agentId: String?
    let sessionId: String
    let logicalBranchId: String
    let preambleMessages: [JSONValue]
    let historyMessages: [JSONValue]
    let output: [[String: Any]]
    let response: [String: Any]
    let createdAt: Date
    let lastAccessAt: Date
}

final class ResponsesStateStore: @unchecked Sendable {
    private let lock = NSLock()
    private let maxCount: Int
    private let ttl: TimeInterval
    private var entries: [String: StoredResponse] = [:]

    init(
        maxCount: Int = RuntimeTuning.responsesStoreMaxCount,
        ttl: TimeInterval = RuntimeTuning.responsesStoreTTLSeconds
    ) {
        self.maxCount = max(1, maxCount)
        self.ttl = max(1, ttl)
    }

    func get(_ responseId: String) -> StoredResponse? {
        lock.withLock {
            purgeExpiredLocked()

            guard let current = entries[responseId] else {
                return nil
            }

            let refreshed = StoredResponse(
                responseId: current.responseId,
                agentId: current.agentId,
                sessionId: current.sessionId,
                logicalBranchId: current.logicalBranchId,
                preambleMessages: current.preambleMessages,
                historyMessages: current.historyMessages,
                output: current.output,
                response: current.response,
                createdAt: current.createdAt,
                lastAccessAt: Date()
            )

            entries[responseId] = refreshed
            return refreshed
        }
    }

    func put(_ response: StoredResponse) {
        lock.withLock {
            purgeExpiredLocked()
            entries[response.responseId] = response

            guard entries.count > maxCount else {
                return
            }

            let victims = entries.values.sorted {
                $0.lastAccessAt < $1.lastAccessAt
            }

            let removeCount = entries.count - maxCount

            for victim in victims.prefix(max(0, removeCount)) {
                entries.removeValue(forKey: victim.responseId)
            }
        }
    }

    func clear() {
        lock.withLock {
            entries.removeAll()
        }
    }

    func purgeExpiredLocked() {
        let deadline = Date().addingTimeInterval(-ttl)

        entries = entries.filter {
            $0.value.lastAccessAt >= deadline
        }
    }
}

// MARK: - Responses Streaming State

final class ResponsesStreamState: @unchecked Sendable {
    private let lock = NSLock()

    /// Flat tool name → the (group, member) pair the client registered. A call
    /// carried back keeps both halves: the client resolves the pair by exact key
    /// lookup, so a flat name alone falls through to the default namespace.
    private let toolAddresses: [String: IRToolAddress]

    /// Flat names the client declared freeform (`type: "custom"`). A chat engine
    /// answers them as ordinary function calls, so the reply has to be turned back
    /// into the item the client declared or the client cannot execute it.
    private let freeformNames: Set<String>

    private var sequenceNumber = 0
    private var outputItems: [[String: Any]] = []

    private var messageItemId: String?
    private var messageText = ""
    private var messageContentStarted = false

    init(toolAddresses: [String: IRToolAddress] = [:], freeformNames: Set<String> = []) {
        self.toolAddresses = toolAddresses
        self.freeformNames = freeformNames
    }

    func nextSequence() -> Int {
        lock.withLock {
            sequenceNumber += 1
            return sequenceNumber
        }
    }

    func appendAssistantText(_ text: String) -> [[String: Any]] {
        guard !text.isEmpty else {
            return []
        }

        return lock.withLock {
            var events: [[String: Any]] = []

            let itemId: String
            let outputIndex: Int

            if let existingId = messageItemId {
                itemId = existingId

                outputIndex =
                    outputItems.firstIndex {
                        ($0["id"] as? String) == existingId
                    }
                    ?? max(outputItems.count - 1, 0)

            } else {
                itemId = "msg-\(UUID().uuidString.lowercased())"
                outputIndex = outputItems.count

                messageItemId = itemId

                let item: [String: Any] = [
                    "id": itemId,
                    "type": "message",
                    "status": "in_progress",
                    "role": "assistant",
                    "content": []
                ]

                outputItems.append(item)

                events.append([
                    "type": "response.output_item.added",
                    "sequence_number": nextSequenceLocked(),
                    "output_index": outputIndex,
                    "item": item
                ])
            }

            if !messageContentStarted {
                messageContentStarted = true

                events.append([
                    "type": "response.content_part.added",
                    "sequence_number": nextSequenceLocked(),
                    "item_id": itemId,
                    "output_index": outputIndex,
                    "content_index": 0,
                    "part": [
                        "type": "output_text",
                        "text": "",
                        "annotations": []
                    ]
                ])
            }

            messageText += text

            events.append([
                "type": "response.output_text.delta",
                "sequence_number": nextSequenceLocked(),
                "item_id": itemId,
                "output_index": outputIndex,
                "content_index": 0,
                "delta": text,
                "logprobs": []
            ])

            return events
        }
    }

    func appendToolCall(_ call: ParsedToolCall) -> [[String: Any]] {
        return lock.withLock {
            var events: [[String: Any]] = []

            if let closed = closeAssistantMessageLocked() {
                events.append(contentsOf: closed.events)
            }

            let outputIndex = outputItems.count
            let itemId = "fc-\(UUID().uuidString.lowercased())"

            if freeformNames.contains(call.name), let input = call.arguments["input"]?.string {
                var inProgress: [String: Any] = [
                    "id": itemId,
                    "type": "custom_tool_call",
                    "status": "in_progress",
                    "call_id": call.id,
                    "name": call.name,
                    "input": "",
                ]
                if let address = toolAddresses[call.name] {
                    inProgress["name"] = address.name
                    inProgress["namespace"] = address.namespace
                }
                outputItems.append(inProgress)
                events.append([
                    "type": "response.output_item.added",
                    "sequence_number": nextSequenceLocked(),
                    "output_index": outputIndex,
                    "item": inProgress,
                ])
                events.append([
                    "type": "response.custom_tool_call_input.delta",
                    "sequence_number": nextSequenceLocked(),
                    "item_id": itemId,
                    "output_index": outputIndex,
                    "delta": input,
                ])
                events.append([
                    "type": "response.custom_tool_call_input.done",
                    "sequence_number": nextSequenceLocked(),
                    "item_id": itemId,
                    "output_index": outputIndex,
                    "input": input,
                ])
                var doneItem = inProgress
                doneItem["status"] = "completed"
                doneItem["input"] = input
                outputItems[outputIndex] = doneItem
                events.append([
                    "type": "response.output_item.done",
                    "sequence_number": nextSequenceLocked(),
                    "output_index": outputIndex,
                    "item": doneItem,
                ])
                return events
            }

            var inProgress: [String: Any] = [
                "id": itemId,
                "type": "function_call",
                "status": "in_progress",
                "call_id": call.id,
                "name": call.name,
                "arguments": ""
            ]
            if let address = toolAddresses[call.name] {
                inProgress["name"] = address.name
                inProgress["namespace"] = address.namespace
            }

            outputItems.append(inProgress)

            events.append([
                "type": "response.output_item.added",
                "sequence_number": nextSequenceLocked(),
                "output_index": outputIndex,
                "item": inProgress
            ])

            events.append([
                "type": "response.function_call_arguments.delta",
                "sequence_number": nextSequenceLocked(),
                "item_id": itemId,
                "output_index": outputIndex,
                "delta": call.argumentsJSON
            ])

            events.append([
                "type": "response.function_call_arguments.done",
                "sequence_number": nextSequenceLocked(),
                "item_id": itemId,
                "output_index": outputIndex,
                "arguments": call.argumentsJSON
            ])

            var doneItem: [String: Any] = [
                "id": itemId,
                "type": "function_call",
                "status": "completed",
                "call_id": call.id,
                "name": call.name,
                "arguments": call.argumentsJSON
            ]
            if let address = toolAddresses[call.name] {
                doneItem["name"] = address.name
                doneItem["namespace"] = address.namespace
            }

            outputItems[outputIndex] = doneItem

            events.append([
                "type": "response.output_item.done",
                "sequence_number": nextSequenceLocked(),
                "output_index": outputIndex,
                "item": doneItem
            ])

            return events
        }
    }

    func closeAssistantMessage() -> [[String: Any]] {
        lock.withLock {
            closeAssistantMessageLocked()?.events ?? []
        }
    }

    func snapshotOutputItems() -> [[String: Any]] {
        lock.withLock {
            outputItems
        }
    }

    func closeAssistantMessageLocked() -> (
        itemId: String,
        outputIndex: Int,
        doneItem: [String: Any],
        events: [[String: Any]]
    )? {
        guard let itemId = messageItemId else {
            return nil
        }

        let outputIndex =
            outputItems.firstIndex {
                ($0["id"] as? String) == itemId
            }
            ?? max(outputItems.count - 1, 0)

        var events: [[String: Any]] = []

        if messageContentStarted {
            // Official event hierarchy: text finalized must precede part finalized;
            // output_text.done must not be replaced by response.completed.
            events.append([
                "type": "response.output_text.done",
                "sequence_number": nextSequenceLocked(),
                "item_id": itemId,
                "output_index": outputIndex,
                "content_index": 0,
                "text": messageText
            ])

            events.append([
                "type": "response.content_part.done",
                "sequence_number": nextSequenceLocked(),
                "item_id": itemId,
                "output_index": outputIndex,
                "content_index": 0,
                "part": [
                    "type": "output_text",
                    "text": messageText,
                    "annotations": []
                ]
            ])
        }

        let doneMessage: [String: Any] = [
            "id": itemId,
            "type": "message",
            "status": "completed",
            "role": "assistant",
            "content": [[
                "type": "output_text",
                "text": messageText,
                "annotations": []
            ]]
        ]

        if outputIndex < outputItems.count {
            outputItems[outputIndex] = doneMessage
        }

        events.append([
            "type": "response.output_item.done",
            "sequence_number": nextSequenceLocked(),
            "output_index": outputIndex,
            "item": doneMessage
        ])

        messageItemId = nil
        messageText = ""
        messageContentStarted = false

        return (
            itemId,
            outputIndex,
            doneMessage,
            events
        )
    }

    func nextSequenceLocked() -> Int {
        sequenceNumber += 1
        return sequenceNumber
    }
}

// MARK: - Responses State Types

struct ResponsesIdentity: Sendable {
    let agentId: String?
    let sessionId: String
    let logicalBranchId: String
    let source: String
    let parentResponseId: String?
}

struct ResponsesParsedRequest: @unchecked Sendable {
    let agentId: String?
    let sessionId: String
    let logicalBranchId: String

    let currentInputMessages: [JSONValue]
    let canonicalMessages: [JSONValue]

    /// Semantic surface of this turn's input (chat-form) after normalization via the
    /// shared entry; shapes outside the IR minimum set are rejected, not sent to wire.
    let ingress: IRNormalization?

    let tools: [JSONValue]?
    let config: ModelConfig

    /// Flat tool name → the (group, member) pair the client registered, read from
    /// the same IR table the engine was handed.
    var toolAddresses: [String: IRToolAddress] {
        ingress?.conversation.toolAddresses ?? [:]
    }

    var freeformToolNames: Set<String> {
        Set((ingress?.conversation.tools ?? []).filter(\.isFreeform).map(\.flatName))
    }

    let responseId: String

    let preambleMessages: [JSONValue]
    let currentHistoryMessages: [JSONValue]

    let parent: StoredResponse?
}

