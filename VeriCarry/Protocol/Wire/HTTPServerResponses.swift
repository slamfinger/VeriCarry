import Foundation
import VeriCarryRuntimeContract
#if VERICARRY_CORE_PACKAGE
import VeriCarryInferenceHost
#endif
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// VeriCarry local / LAN-shared OpenAI-compatible HTTP server
///
/// Design boundaries:
/// - Owns HTTP/TCP, OpenAI JSON, SSE, conn lifecycle, Responses state, cancellation.
/// - Does not own the generation queue / KV cache / prefix cache / tool execution.
/// - NativeMLX.generate(...) is the only inference entry point.
/// - NativeMLX.SessionGenerationGate enforces concurrency consistency in one Session.
///
/// Session / KV layering principles:
///
/// 1. HTTPServer only determines which logical Session a request belongs to.
/// 2. HTTPServer does not infer Session from messages.
/// 3. HTTPServer never compresses SessionId across requests to reuse KV.
/// 4. NativeMLX / KV Runtime decides physical KV reuse from the real token prefix,
///    tool fingerprint, runtime lineage, and other conditions.
///
/// OpenAI Chat / Completions:
///
///     explicit session
///             ↓
///     preserve client identity
///             ↓
///     no explicit session
///             ↓
///     request-scoped session
///
/// Forbidden:
///
///     messages
///        ↓
///     deriveStableSessionId()
///        ↓
///     forced Session merging
///
/// Responses:
///
/// previous_response_id
///         ↓
/// StoredResponse
///         ↓
/// parent.agentId / parent.sessionId / parent.logicalBranchId
///         ↓
/// canonicalMessages
///         ↓
/// NativeMLX.generate(...)
///         ↓
/// StoredResponse(newResponseId)
///
/// StoredResponse stores only protocol-level logical history, never Physical KV.
/// NativeMLX decides physical KV reuse from the real token prefix,
/// tool fingerprint, and runtime lineage.
extension HTTPServer {

    // MARK: - Responses Helpers

    func buildResponsesOutput(
        content: String,
        calls: [ParsedToolCall],
        toolAddresses: [String: IRToolAddress] = [:]
    ) -> [[String: Any]] {
        ResponsesOutput.buildOutput(
            content: content,
            calls: calls,
            toolAddresses: toolAddresses)
    }

    func makeInProgressResponse(
        responseId: String,
        created: Int,
        json: [String: Any]
    ) -> [String: Any] {
        ResponsesOutput.makeInProgressResponse(
            responseId: responseId,
            created: created,
            json: json,
            model: reportedModelID(requestedModelID(from: json)))
    }

    /// Build the Responses body for a finished turn. `completion` is the
    /// engine's own termination verdict and decides the reported status: a
    /// turn that did not finish is `incomplete` with its reason, never
    /// `completed`. Text that was READ from a settlement (answer reuse,
    /// consumption, managed replay) carries `.complete` because the gate that
    /// served it only ever admits settled, complete conclusions.
    func makeResponseObject(
        responseId: String,
        created: Int,
        json: [String: Any],
        output: [[String: Any]],
        usage: GenerationUsageReport? = nil,
        completion: GenerationCompletion
    ) -> [String: Any] {
        ResponsesOutput.makeResponseObject(
            responseId: responseId,
            created: created,
            json: json,
            output: output,
            usage: usage,
            completion: completion,
            model: reportedModelID(requestedModelID(from: json)))
    }

    func extractAssistantText(
        from outputItems: [[String: Any]]
    ) -> String {
        ResponsesOutput.extractAssistantText(from: outputItems)
    }

    func enqueueResponsesEvents(
        context: ConnectionContext,
        events: [[String: Any]],
        close: Bool
    ) {

        guard !events.isEmpty else {

            if close {
                terminate(
                    context,
                    cancelGeneration: false
                )
            }

            return
        }

        context.sendQueue.async {
            [weak self, weak context] in

            guard
                let self,
                let context,
                !context.closed
            else {
                return
            }

            context.touchOutboundActivity()

            for (index, event)
                in events.enumerated() {

                let data: Data
                do {
                    data = try JSONSerialization.data(withJSONObject: event)
                } catch {
                    RuntimeTraceLogger.shared.trace(
                        "[RESPONSES_EVENT_ENCODE_FAILED] \(error)")
                    continue
                }

                var payload =
                    Data("data: ".utf8)

                payload.append(data)
                payload.append(
                    contentsOf:
                        "\n\n".utf8
                )

                let isLast =
                    close &&
                    index ==
                    events.count - 1

                context.sendWireChunk(
                    payload, isComplete: isLast
                ) { [weak self, weak context] error in
                    guard let self, let context else { return }
                    if error != nil {
                        self.terminateForClientGone(context)
                    } else if isLast {
                        self.finish(context)
                        context.cancelWireConnection()
                    }
                }
            }
        }
    }

}
