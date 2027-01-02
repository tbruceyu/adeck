import AdeckCore
import Foundation
import OSLog

/// Wire request payload for `POST /v1/agent-core/side-chat/ask`.
struct SideChatHistoryTurnWire: Encodable, Sendable, Equatable {
    let role: String
    let text: String
    let quotedSelection: String?

    enum CodingKeys: String, CodingKey {
        case role, text
        case quotedSelection = "quoted_selection"
    }
}

struct SideChatAskWireRequest: Encodable, Sendable {
    let requestID: String
    let agentID: String
    let fallbackAgentID: String?
    let parentSessionID: String?
    let parentTranscriptPath: String?
    let cwd: String?
    let model: String?
    let reasoningEffort: String?
    let permissionMode: String
    let parentIsBusy: Bool
    let parentHasSettledTurn: Bool
    let parentLiveStatus: String?
    let question: String
    let selectedQuote: String?
    let sideHistory: [SideChatHistoryTurnWire]

    enum CodingKeys: String, CodingKey {
        case requestID = "request_id"
        case agentID = "agent_id"
        case fallbackAgentID = "fallback_agent_id"
        case parentSessionID = "parent_session_id"
        case parentTranscriptPath = "parent_transcript_path"
        case cwd, model
        case reasoningEffort = "reasoning_effort"
        case permissionMode = "permission_mode"
        case parentIsBusy = "parent_is_busy"
        case parentHasSettledTurn = "parent_has_settled_turn"
        case parentLiveStatus = "parent_live_status"
        case question
        case selectedQuote = "selected_quote"
        case sideHistory = "side_history"
    }
}

/// Typed SSE events streamed from `POST /v1/agent-core/side-chat/ask`.
struct SideChatStreamEvent: Decodable, Sendable {
    let type: String
    let requestID: String?
    let effectiveAgentID: String?
    let route: String?
    let permissionMode: String?
    let hardReadOnly: Bool?
    let cacheReuseExpected: Bool?
    let usedFallbackAgent: Bool?
    let commandPreview: String?
    let id: String?
    let name: String?
    let detail: String?
    let status: String?
    let text: String?
    let fullText: String?
    let durationMs: UInt64?
    let inputTokens: UInt64?
    let cachedInputTokens: UInt64?
    let outputTokens: UInt64?
    let message: String?
    let retryable: Bool?

    enum CodingKeys: String, CodingKey {
        case type, id, name, detail, status, text, route, message, retryable
        case requestID = "request_id"
        case effectiveAgentID = "effective_agent_id"
        case permissionMode = "permission_mode"
        case hardReadOnly = "hard_read_only"
        case cacheReuseExpected = "cache_reuse_expected"
        case usedFallbackAgent = "used_fallback_agent"
        case commandPreview = "command_preview"
        case fullText = "full_text"
        case durationMs = "duration_ms"
        case inputTokens = "input_tokens"
        case cachedInputTokens = "cached_input_tokens"
        case outputTokens = "output_tokens"
    }
}

extension AdeckDaemonAgentClient {
    /// Streams an ephemeral side-chat turn from `AdeckDaemon` over loopback
    /// `POST /v1/agent-core/side-chat/ask` without blocking the main thread.
    nonisolated func streamSideChatAsk(
        _ request: SideChatAskWireRequest
    ) -> AsyncThrowingStream<SideChatStreamEvent, Error> {
        final class StreamBox: @unchecked Sendable {
            let continuation: AsyncThrowingStream<SideChatStreamEvent, Error>.Continuation
            init(_ continuation: AsyncThrowingStream<SideChatStreamEvent, Error>.Continuation) {
                self.continuation = continuation
            }
        }
        final class CancelBox: @unchecked Sendable {
            let ptr: OpaquePointer?
            init() { self.ptr = adeck_desk_cancel_token_new() }
            func cancel() {
                if let ptr { adeck_desk_cancel_token_cancel(ptr) }
            }
            deinit {
                if let ptr { adeck_desk_cancel_token_free(ptr) }
            }
        }

        return AsyncThrowingStream { continuation in
            let cancelBox = CancelBox()
            let task = Task {
                do {
                    let endpoint = try await self.resolveEndpoint()
                    let bodyData = try JSONEncoder().encode(request)
                    guard let endpointJSON = DeskCoreFFIJSON.encode(endpoint) else {
                        throw URLError(.badURL)
                    }

                    Self.ioQueue.async {
                        let box = StreamBox(continuation)
                        let boxCtx = Unmanaged.passRetained(box).toOpaque()
                        defer { Unmanaged<StreamBox>.fromOpaque(boxCtx).release() }

                        let cb: adeck_desk_sse_event_cb_fn = { _, _, rawJSONPtr, ctx in
                            guard let ctx, let rawJSONPtr else { return }
                            let holder = Unmanaged<StreamBox>.fromOpaque(ctx).takeUnretainedValue()
                            let payload = String(cString: rawJSONPtr)
                            if let data = payload.data(using: .utf8),
                               let event = try? JSONDecoder().decode(SideChatStreamEvent.self, from: data) {
                                holder.continuation.yield(event)
                            }
                        }

                        var httpStatus: Int32 = 0
                        var outErr: UnsafeMutablePointer<CChar>?
                        let status = AdeckDaemonLoopbackTransport.withSharedRustClient { clientPtr -> Int32 in
                            guard let clientPtr else {
                                return Int32(ADECK_DESK_ERR_UNAVAILABLE.rawValue)
                            }
                            return "POST".withCString { methodPtr in
                                "/v1/agent-core/side-chat/ask".withCString { pathPtr in
                                    endpointJSON.withCString { epPtr in
                                        bodyData.withUnsafeBytes { rawBuf in
                                            let bytesPtr = rawBuf.baseAddress?.assumingMemoryBound(to: UInt8.self)
                                            return adeck_desk_daemon_client_stream_sse(
                                                clientPtr,
                                                methodPtr,
                                                pathPtr,
                                                bytesPtr,
                                                bodyData.count,
                                                0,
                                                15_000,
                                                cancelBox.ptr,
                                                epPtr,
                                                cb,
                                                boxCtx,
                                                &httpStatus,
                                                &outErr
                                            )
                                        }
                                    }
                                }
                            }
                        }
                        let errMsg = DeskCoreFFIJSON.takeString(outErr)
                        switch status {
                        case Int32(ADECK_DESK_OK.rawValue), Int32(ADECK_DESK_ERR_CANCELLED.rawValue):
                            continuation.finish()
                        default:
                            continuation.finish(throwing: NSError(
                                domain: "AdeckDaemonAgentClient",
                                code: httpStatus > 0 ? Int(httpStatus) : Int(status),
                                userInfo: [
                                    NSLocalizedDescriptionKey: errMsg
                                        ?? String(localized: "Side chat stream failed.")
                                ]
                            ))
                        }
                    }
                } catch is CancellationError {
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in
                cancelBox.cancel()
                task.cancel()
            }
        }
    }

    /// Explicitly cancels an active side-chat subprocess inside `AdeckDaemon`.
    func cancelSideChat(requestID: String) async {
        let trimmed = requestID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        struct CancelPayload: Encodable {
            let request_id: String
        }
        guard let body = try? JSONEncoder().encode(CancelPayload(request_id: trimmed)) else {
            return
        }
        _ = try? await performBoundedRequest(
            path: "/v1/agent-core/side-chat/cancel",
            method: "POST",
            bodyData: body,
            extraHeaders: [("Content-Type", "application/json")],
            timeout: 5
        )
    }
}
