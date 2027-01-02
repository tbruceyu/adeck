import Foundation
import os
import SwiftUI
import Testing
import UIKit
@testable import Adeck

/// Repeatable performance benchmarks and regression tests covering the iOS Agent
/// & Bot chat UI hot paths: wire envelope slicing, fast ISO-8601 formatting,
/// streaming Markdown splitting, incremental timeline reconciliation, O(1) diff
/// lookup equality, archived-session caching, native TextKit unified diffs,
/// debounced draft persistence, Nuke disk-cache key alignment, and SQLite
/// snapshot deduplication.
@Suite("Agent UI Performance & Regressions")
struct AgentUIPerformanceTests {
    private static let perfLog = Logger(subsystem: "dev.adeck.ios.tests", category: "AgentUIPerf")

    // MARK: - 1. Wire Envelope Slicing vs JSONSerialization Round-Trip

    @Test func rawJSONEnvelopeExtractorParsesAndOutperformsJSONSerialization() throws {
        // Verify exact parsing across pong, rpc_response, and event envelopes.
        let pong = try #require(RawJSONEnvelopeExtractor.extract(from: Data(#"{"type":"pong"}"#.utf8)))
        #expect(pong.type == "pong")
        #expect(pong.dataSlice == nil)

        let rpcRaw = Data(#"{"type":"rpc_response","id":"req-42","ok":true,"data":{"session_id":"s1","note":"escaped \"quote\" and {braces}"}}"#.utf8)
        let rpc = try #require(RawJSONEnvelopeExtractor.extract(from: rpcRaw))
        #expect(rpc.type == "rpc_response")
        #expect(rpc.id == "req-42")
        #expect(rpc.ok == true)
        let rpcSlice = try #require(rpc.dataSlice)
        let rpcObj = try #require(try JSONSerialization.jsonObject(with: rpcSlice) as? [String: Any])
        #expect(rpcObj["session_id"] as? String == "s1")
        #expect(rpcObj["note"] as? String == #"escaped "quote" and {braces}"#)

        let errRaw = Data(#"{"type":"rpc_response","id":"req-99","ok":false,"error":"not_found"}"#.utf8)
        let errEnv = try #require(RawJSONEnvelopeExtractor.extract(from: errRaw))
        #expect(errEnv.ok == false)
        #expect(errEnv.error == "not_found")

        // Build a realistic ~64 KiB "agents" event envelope.
        var agentsJSON: [String] = []
        agentsJSON.reserveCapacity(40)
        for i in 0..<40 {
            let body = String(repeating: "streaming token output line \(i) ", count: 40)
            agentsJSON.append("""
                {"id":"a-\(i)","session_id":"s-\(i)","device_id":"mac-1","source":"claude","display_name":"Claude","title":"Task \(i)","cwd":"/Users/dev/project","status":"running","foreground_pid":100,"agent_pid":101,"last_assistant_message":"\(body)","last_activity":"2026-08-01T12:00:00Z","interrupted":false}
                """)
        }
        let payloadJSON = #"{"device_id":"mac-1","revision":77,"agents":["# + agentsJSON.joined(separator: ",") + "]}"
        let eventPacket = Data((#"{"type":"event","topic":"agents","data":"# + payloadJSON + "}").utf8)

        let extractedEvent = try #require(RawJSONEnvelopeExtractor.extract(from: eventPacket))
        #expect(extractedEvent.type == "event")
        #expect(extractedEvent.topic == "agents")
        #expect(extractedEvent.dataSlice == Data(payloadJSON.utf8))

        let iterations = 250
        let clock = ContinuousClock()

        let legacyDuration = clock.measure {
            for _ in 0..<iterations {
                if let obj = try? JSONSerialization.jsonObject(with: eventPacket) as? [String: Any],
                   let dataObj = obj["data"],
                   JSONSerialization.isValidJSONObject(dataObj) {
                    _ = try? JSONSerialization.data(withJSONObject: dataObj)
                }
            }
        }

        let fastDuration = clock.measure {
            for _ in 0..<iterations {
                _ = RawJSONEnvelopeExtractor.extract(from: eventPacket)
            }
        }

        let legacyMs = durationMillis(legacyDuration)
        let fastMs = max(0.001, durationMillis(fastDuration))
        let speedup = legacyMs / fastMs
        Self.perfLog.notice("Wire envelope extract (\(iterations)x ~64KB): legacy=\(legacyMs, format: .fixed(precision: 2))ms fast=\(fastMs, format: .fixed(precision: 2))ms speedup=\(speedup, format: .fixed(precision: 1))x")
        #expect(speedup > 5.0)
    }

    // MARK: - 2. Pure-Integer ISO-8601 Formatting

    @Test func fastISO8601MatchesFoundationAndOutperformsFormatter() {
        let testTimestamps: [Int64] = [
            0,
            946_684_800,     // 2000-01-01T00:00:00Z
            1_709_164_800,   // 2024-02-29T00:00:00Z (leap day)
            1_709_251_199,   // 2024-02-29T23:59:59Z
            1_772_323_200,   // 2026-03-01T00:00:00Z
            4_107_542_400,   // 2100-03-01T00:00:00Z (non-leap century)
        ]
        for ts in testTimestamps {
            let expected = Date(timeIntervalSince1970: TimeInterval(ts)).ISO8601Format()
            let actual = RemoteAgent.fastISO8601String(unixSeconds: ts)
            #expect(actual == expected)
        }

        let clock = ContinuousClock()
        let count = 3_000
        let base: Int64 = 1_770_000_000

        let foundationDuration = clock.measure {
            for i in 0..<count {
                _ = Date(timeIntervalSince1970: TimeInterval(base + Int64(i * 37))).ISO8601Format()
            }
        }
        let fastDuration = clock.measure {
            for i in 0..<count {
                _ = RemoteAgent.fastISO8601String(unixSeconds: base + Int64(i * 37))
            }
        }

        let foundationMs = durationMillis(foundationDuration)
        let fastMs = max(0.001, durationMillis(fastDuration))
        let speedup = foundationMs / fastMs
        Self.perfLog.notice("ISO-8601 (\(count)x): foundation=\(foundationMs, format: .fixed(precision: 2))ms fast=\(fastMs, format: .fixed(precision: 2))ms speedup=\(speedup, format: .fixed(precision: 1))x")
        // Even under -Onone Debug, pure-integer formatting stays sub-millisecond per 1,500 records.
        #expect(fastMs < 10.0)
    }

    // MARK: - 3. Streaming Markdown Splitting & Incremental Tail Parsing

    @Test func streamingMarkdownSplitterPreservesFencesAndAcceleratesStreaming() {
        // Unclosed code fence must stay inside activeTail (never split mid-fence).
        let openFence = """
        # Intro paragraph

        Completed paragraph with **bold** and `code` tokens so this exceeds the small split threshold comfortably.

        ```swift
        func partial() {
            let x = 1
        """
        let openSplit = StreamingMarkdownSplitter.split(openFence)
        #expect(openSplit.committedPrefix.contains("Completed paragraph"))
        #expect(!openSplit.committedPrefix.contains("func partial"))
        #expect(openSplit.activeTail.contains("```swift"))

        // Closed code fence advances committedPrefix past the closing fence.
        let closedFence = openFence + "\n}\n```\n\nTrailing live sentence being streamed now"
        let closedSplit = StreamingMarkdownSplitter.split(closedFence)
        #expect(closedSplit.committedPrefix.contains("```swift"))
        #expect(closedSplit.committedPrefix.contains("```"))
        #expect(closedSplit.activeTail == "Trailing live sentence being streamed now")

        // Build a ~14 KB rich Markdown response and simulate 80 streaming ticks on its tail.
        var paragraphs: [String] = []
        for i in 0..<35 {
            paragraphs.append("""
            ## Section \(i)

            Here is a detailed explanation of step **\(i)** referencing `Sources/Module\(i)/File.swift` with *inline emphasis* and [documentation](https://example.com/\(i)).

            ```swift
            struct Worker\(i) {
                let id = \(i)
                func run() -> Int { id * 2 }
            }
            ```
            """)
        }
        let settledBody = paragraphs.joined(separator: "\n\n") + "\n\n"
        let streamingTailWords = (0..<80).map { "token\($0)" }

        MarkdownRenderCache.shared.removeAll()
        let clock = ContinuousClock()

        // Legacy unsplit streaming: re-parses entire document on every reveal tick.
        let fullReparseDuration = clock.measure {
            var tail = ""
            for word in streamingTailWords {
                tail += (tail.isEmpty ? "" : " ") + word
                let full = settledBody + tail
                let blocks = MarkdownDocumentParser.parse(full)
                for block in blocks {
                    if case .paragraph(let text) = block {
                        _ = MarkdownRenderCache.parseInlineAttributedUncached(text, size: 15)
                    }
                }
            }
        }

        MarkdownRenderCache.shared.removeAll()

        // Incremental streaming: split prefix hits StreamingCommittedMarkdownBlocksView's
        // Equatable skip whenever `committedPrefix` is unchanged; only `activeTail` parses.
        var lastCommittedPrefix = ""
        let incrementalDuration = clock.measure {
            var tail = ""
            for word in streamingTailWords {
                tail += (tail.isEmpty ? "" : " ") + word
                let full = settledBody + tail
                let split = StreamingMarkdownSplitter.split(full)
                if !split.committedPrefix.isEmpty && split.committedPrefix != lastCommittedPrefix {
                    lastCommittedPrefix = split.committedPrefix
                    let cachedBlocks = MarkdownRenderCache.shared.blocks(for: split.committedPrefix)
                    for block in cachedBlocks {
                        if case .paragraph(let text) = block {
                            _ = MarkdownRenderCache.shared.inlineAttributed(text, size: 15)
                        }
                    }
                }
                let tailBlocks = MarkdownDocumentParser.parse(split.activeTail)
                for block in tailBlocks {
                    if case .paragraph(let text) = block,
                       MarkdownRenderCache.mayContainInlineMarkdown(text) {
                        _ = MarkdownRenderCache.parseInlineAttributedUncached(text, size: 15)
                    }
                }
            }
        }

        let fullMs = durationMillis(fullReparseDuration)
        let incMs = max(0.001, durationMillis(incrementalDuration))
        let speedup = fullMs / incMs
        Self.perfLog.notice("Streaming Markdown (80 ticks on ~14KB): full=\(fullMs, format: .fixed(precision: 2))ms incremental=\(incMs, format: .fixed(precision: 2))ms speedup=\(speedup, format: .fixed(precision: 1))x")
        #expect(speedup > 8.0)
    }

    // MARK: - 4. Incremental 100-Turn Timeline Reconcile & O(1) Diff Lookup

    @Test func timelineReconcilerIncremental100TurnsAndO1DiffLookup() {
        var turns: [RemoteAgentTurn] = []
        turns.reserveCapacity(100)
        for i in 0..<100 {
            let diff = RemoteAgentCodeDiff(
                id: "diff-\(i)",
                file_path: "Sources/File\(i % 12).swift",
                patch: "@@ -1,3 +1,5 @@\n-let old\(i) = 1\n+let new\(i) = 2\n",
                additions: 12,
                deletions: 4
            )
            let tool = RemoteAgentToolStep(
                id: "tool-\(i)",
                name: "Edit",
                category: "edit",
                title: "Edit File\(i % 12).swift",
                subtitle: "Sources/File\(i % 12).swift",
                input: "patch \(i)",
                output: "ok",
                status: "completed"
            )
            turns.append(RemoteAgentTurn(
                id: "turn-\(i)",
                prompt: "Implement feature \(i)",
                responses: ["Completed implementation details for turn \(i)."],
                tools: [tool],
                diffs: [diff],
                duration: 2.4
            ))
        }

        let detail = RemoteAgentExecutionDetail(
            session_id: "sess-bench",
            working_directory: "/Users/dev/project",
            total_turns: 100,
            turns: turns,
            token_usage: nil,
            content_signature: 1_000,
            start_turn_index: 0,
            has_more: false
        )

        var state = AgentThreadTimelineState(initialDetail: detail, liveAgent: nil, isDisconnected: false)
        let initialEntryCount = state.entries.count
        #expect(initialEntryCount > 200)

        // O(1) RemoteAgentDiffLookup equality checks full patch fingerprint, not just count.
        let diffA = RemoteAgentCodeDiff(id: "d1", file_path: "a.swift", patch: "+foo\n-bar", additions: 1, deletions: 1)
        let diffB = RemoteAgentCodeDiff(id: "d1", file_path: "a.swift", patch: "+baz\n-bar", additions: 1, deletions: 1)
        let turnA = RemoteAgentTurn(id: "t1", prompt: nil, responses: [], tools: [], diffs: [diffA], duration: nil)
        let turnB = RemoteAgentTurn(id: "t1", prompt: nil, responses: [], tools: [], diffs: [diffB], duration: nil)
        let lookupA = RemoteAgentDiffLookup.build(turns: [turnA], workingDirectory: "/tmp")
        let lookupA2 = RemoteAgentDiffLookup.build(turns: [turnA], workingDirectory: "/tmp")
        let lookupB = RemoteAgentDiffLookup.build(turns: [turnB], workingDirectory: "/tmp")
        #expect(lookupA == lookupA2)
        #expect(lookupA != lookupB)

        // Simulate 100 rapid live streaming updates to the tail turn.
        let clock = ContinuousClock()
        let reconcileDuration = clock.measure {
            for tick in 0..<100 {
                let live = makeAgent(
                    id: "a-bench",
                    sessionID: "sess-bench",
                    status: .running,
                    lastPrompt: "Implement feature 99",
                    lastAssistant: "Completed implementation details for turn 99. Streaming chunk \(tick)...",
                    lastActivity: RemoteAgent.fastISO8601String(unixSeconds: 1_770_000_000 + Int64(tick))
                )
                state.reconcile(liveAgent: live, isDisconnected: false)
            }
        }

        let totalMs = durationMillis(reconcileDuration)
        let perTickMs = totalMs / 100.0
        Self.perfLog.notice("Timeline reconcile (100 turns x 100 streaming ticks): total=\(totalMs, format: .fixed(precision: 2))ms perTick=\(perTickMs, format: .fixed(precision: 3))ms")
        #expect(perTickMs < 20.0)
    }

    // MARK: - 5. Archived Sessions Cache Survives Streaming Ticks

    @Test @MainActor func archivedSessionsCacheSurvivesLiveStreamingTicks() async throws {
        let observer = MobileAgentObserver()
        let deviceID = "mac-perf"

        // Seed 1,500 synced history items via snapshot + history summaries.
        var summaries: [RemoteHistorySessionSummary] = []
        summaries.reserveCapacity(1_500)
        for i in 0..<1_500 {
            summaries.append(RemoteHistorySessionSummary(
                session_id: "hist-\(i)",
                source: i.isMultiple(of: 2) ? "claude" : "codex",
                display_name: i.isMultiple(of: 2) ? "Claude Code" : "Codex",
                title: "Historical task \(i)",
                cwd: "/Users/dev/repo-\(i % 20)",
                last_modified_secs: 1_770_000_000 - Int64(i * 60),
                transcript_path: "/Users/dev/.claude/projects/hist-\(i).jsonl",
                supports_resume: true
            ))
        }
        observer.ingestHistorySummariesForTesting(summaries, deviceID: deviceID)

        let liveTick1 = RemoteAgentDeviceSnapshot(
            device_id: deviceID,
            revision: 1,
            agents: [makeAgent(id: "live-1", sessionID: "live-sess-1", deviceID: deviceID, status: .running, lastAssistant: "Chunk 1")],
            prompts: [],
            catalog: nil
        )
        observer.ingest(liveTick1)
        try await Task.sleep(for: .milliseconds(160))

        let clock = ContinuousClock()
        var coldCount = 0
        let coldDuration = clock.measure {
            coldCount = observer.archivedSessions(for: deviceID).count
        }
        #expect(coldCount == 1_500)

        // Stream 10 live ticks with the SAME session_id (only prose / activity changes).
        for rev in 2...11 {
            observer.ingest(RemoteAgentDeviceSnapshot(
                device_id: deviceID,
                revision: rev,
                agents: [makeAgent(
                    id: "live-1",
                    sessionID: "live-sess-1",
                    deviceID: deviceID,
                    status: .running,
                    lastAssistant: "Chunk \(rev)",
                    lastActivity: RemoteAgent.fastISO8601String(unixSeconds: 1_770_000_000 + Int64(rev))
                )],
                prompts: [],
                catalog: nil
            ))
        }
        try await Task.sleep(for: .milliseconds(160))

        // Cache must still be warm because live session identities did not change.
        var warmCount = 0
        let warmDuration = clock.measure {
            for _ in 0..<20 {
                warmCount = observer.archivedSessions(for: deviceID).count
            }
        }
        #expect(warmCount == 1_500)

        let coldMs = durationMillis(coldDuration)
        let warmPerCallMs = durationMillis(warmDuration) / 20.0
        Self.perfLog.notice("archivedSessions(1500): cold=\(coldMs, format: .fixed(precision: 2))ms warm=\(warmPerCallMs, format: .fixed(precision: 4))ms")
        #expect(warmPerCallMs < coldMs * 0.25)
    }

    // MARK: - 6. Native TextKit Unified Diff Builder, Chunking & Cache

    @Test func unifiedDiffAttributedBuilderCachesAndChunksLargePatches() {
        var lines: [String] = [
            "diff --git a/Sources/BigFile.swift b/Sources/BigFile.swift",
            "--- a/Sources/BigFile.swift",
            "+++ b/Sources/BigFile.swift",
            "@@ -1,500 +1,500 @@",
        ]
        lines.reserveCapacity(1_000)
        for i in 4..<1_000 {
            switch i % 4 {
            case 0: lines.append("+    let addedValue\(i) = computeOptimizedPath(\(i))")
            case 1: lines.append("-    let legacyValue\(i) = computeSlowPath(\(i))")
            default: lines.append("     // context line \(i) keeping layout aligned")
            }
        }
        let patch = lines.joined(separator: "\n")

        let chunked = UnifiedDiffAttributedBuilder.chunks(for: patch, linesPerChunk: 80)
        #expect(chunked.totalLines == 1_000)
        #expect(chunked.chunks.count == 13)
        #expect(chunked.maxColumns >= 50)

        MarkdownRenderCache.shared.removeAll()
        let clock = ContinuousClock()

        var coldPayload: UnifiedDiffRenderPayload?
        let coldDuration = clock.measure {
            coldPayload = MarkdownRenderCache.shared.diffPayload(for: patch, isDark: true)
        }
        #expect(coldPayload?.lineCount == 1_000)
        #expect(coldPayload?.lineKinds[0] == UnifiedDiffRenderPayload.lineKindMeta)
        #expect(coldPayload?.lineKinds[3] == UnifiedDiffRenderPayload.lineKindHunk)
        #expect(coldPayload?.lineKinds[4] == UnifiedDiffRenderPayload.lineKindAdded)
        #expect(coldPayload?.lineKinds[5] == UnifiedDiffRenderPayload.lineKindRemoved)

        var warmHitSameObject = false
        let warmDuration = clock.measure {
            for _ in 0..<100 {
                let hit = MarkdownRenderCache.shared.diffPayload(for: patch, isDark: true)
                warmHitSameObject = (hit === coldPayload)
            }
        }
        #expect(warmHitSameObject)

        let coldMs = durationMillis(coldDuration)
        let warmPerCallMs = durationMillis(warmDuration) / 100.0
        Self.perfLog.notice("UnifiedDiff 1000 lines: cold=\(coldMs, format: .fixed(precision: 2))ms warm=\(warmPerCallMs, format: .fixed(precision: 4))ms")
        #expect(warmPerCallMs < 1.0)
    }

    // MARK: - 7. Debounced Draft Store & Trigger Coalescing

    @Test @MainActor func composerDraftStoreDebouncesWritesAndCoalescesTriggers() async throws {
        let suiteName = "dev.adeck.tests.drafts.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = MobileDraftStore(
            accountID: "acct-perf",
            defaults: defaults,
            persistDebounce: .milliseconds(120)
        )

        // Rapid typing updates memory synchronously without touching UserDefaults immediately.
        for i in 1...40 {
            store.setDebounced("typing \(i)", for: "k1")
        }
        #expect(store.value(for: "k1") == "typing 40")
        let storageKey = "mobile.drafts.v1.acct-perf"
        #expect(defaults.dictionary(forKey: storageKey) == nil)

        // Wait past debounce window -> flushed once to UserDefaults.
        try await Task.sleep(for: .milliseconds(220))
        let persisted = defaults.dictionary(forKey: storageKey) as? [String: String]
        #expect(persisted?["k1"] == "typing 40")

        // Clearing flushes immediately.
        store.remove(for: "k1")
        let afterRemove = defaults.dictionary(forKey: storageKey) as? [String: String]
        #expect(afterRemove?["k1"] == nil)

        // Draft controller trigger coalescing & cached completions.
        let controller = CodexComposerDraftController()
        let first = controller.syncTriggerIfNeeded(text: "check @App", caret: 10, skillPrefix: "$")
        #expect(first.changed == true)
        let duplicate = controller.syncTriggerIfNeeded(text: "check @App", caret: 10, skillPrefix: "$")
        #expect(duplicate.changed == false)

        var computeCount = 0
        let _ = controller.cachedCompletions(sourceSignature: "sig-1") { _ in
            computeCount += 1
            return ("Files", [])
        }
        let _ = controller.cachedCompletions(sourceSignature: "sig-1") { _ in
            computeCount += 1
            return ("Files", [])
        }
        #expect(computeCount == 1)
    }

    // MARK: - 8. Nuke DataCache Original-URL Key Alignment Regression Test

    @Test @MainActor func mobileImagePipelineDiskCacheHitsWithThumbnailRequests() async throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("adeck-img-key-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            func inc() { lock.lock(); value += 1; lock.unlock() }
            var count: Int { lock.lock(); defer { lock.unlock() }; return value }
        }
        let remoteCounter = Counter()
        let pipeline = MobileImagePipeline(
            diskCacheDirectory: tmpDir.appendingPathComponent("disk", isDirectory: true),
            versionIndexURL: tmpDir.appendingPathComponent("index.json"),
            remoteStreamer: { _, _, _ in
                remoteCounter.inc()
                throw URLError(.notConnectedToInternet)
            },
            observeAppLifecycle: false
        )

        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 64, height: 48))
        let image = renderer.image { ctx in
            UIColor.systemCyan.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 64, height: 48))
        }
        let jpegData = try #require(image.jpegData(compressionQuality: 0.9))

        let store = MobileStore()
        let accountID = store.activeAccountID ?? "default"
        let remotePath = "/Users/dev/.adeck/attachments/remote/2026-12/22222222-3333-4444-5555-666666666666.jpg"

        pipeline.seedUploadedImage(
            accountID: accountID,
            deviceID: "mac-1",
            path: remotePath,
            image: image,
            data: jpegData,
            mimeType: "image/jpeg"
        )
        // Flush Nuke's async disk write and purge RAM to force a pure DataCache disk hit.
        pipeline.dataCache?.flush()
        pipeline.imageCache.removeAll()

        #expect(pipeline.isImmutableCachedImage(
            accountID: accountID,
            deviceID: "mac-1",
            path: remotePath,
            maxPixelSize: MobileImagePipeline.fullDisplayMaxPixelSize
        ))

        let fullLoaded = try await pipeline.loadRemoteImage(
            store: store,
            deviceID: "mac-1",
            path: remotePath,
            maxPixelSize: MobileImagePipeline.fullDisplayMaxPixelSize
        )
        #expect(fullLoaded.fromCache == true)
        #expect(remoteCounter.count == 0)

        // Thumbnail request (180px) must also hit the same original disk entry cleanly.
        pipeline.imageCache.removeAll()
        let thumb = await pipeline.loadRemoteThumbnail(
            store: store,
            deviceID: "mac-1",
            path: remotePath,
            maxPixelSize: MobileImagePipeline.filmstripThumbnailMaxPixelSize
        )
        #expect(thumb != nil)
        #expect(remoteCounter.count == 0)
    }

    // MARK: - 9. MobileSessionCache Skips Unchanged Snapshots

    @Test func mobileSessionCacheSkipsUnchangedSnapshotRewrites() async {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("adeck-sql-perf-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let cache = MobileSessionCache(accountID: "acct-sql-perf", baseDirectoryURL: tmpDir)
        let agents = (0..<20).map { i in
            makeAgent(
                id: "agent-\(i)",
                sessionID: "sess-\(i)",
                deviceID: "mac-1",
                status: .running,
                lastAssistant: "Steady state \(i)"
            )
        }
        let snap1 = RemoteAgentDeviceSnapshot(
            device_id: "mac-1",
            revision: 1,
            agents: agents,
            prompts: [],
            catalog: nil
        )

        let firstChanged = await cache.saveAgentSnapshot(snap1, deviceName: "MacBook")
        #expect(firstChanged == true)

        // Identical agents at a newer revision must skip saved_agent_sessions rewrites.
        let snap2 = RemoteAgentDeviceSnapshot(
            device_id: "mac-1",
            revision: 2,
            agents: agents,
            prompts: [],
            catalog: nil
        )
        let secondChanged = await cache.saveAgentSnapshot(snap2, deviceName: "MacBook")
        #expect(secondChanged == false)

        // Adding a brand-new session triggers an archive change.
        let snap3 = RemoteAgentDeviceSnapshot(
            device_id: "mac-1",
            revision: 3,
            agents: agents + [makeAgent(id: "agent-new", sessionID: "sess-new", deviceID: "mac-1", status: .idle)],
            prompts: [],
            catalog: nil
        )
        let thirdChanged = await cache.saveAgentSnapshot(snap3, deviceName: "MacBook")
        #expect(thirdChanged == true)

        let saved = await cache.loadSavedAgentSessions(deviceID: "mac-1")
        #expect(saved.count == 21)
    }

    // MARK: - 10. User Prompt Attachment Extractor Fast Path & Caching

    @Test func userPromptImageExtractorFastPathAndCache() {
        let plain = "Please refactor the authentication middleware and add unit tests."
        let plainResult = CodexUserPromptImageExtractor.extract(from: plain)
        #expect(plainResult.cleanedText == plain)
        #expect(plainResult.attachments.isEmpty)

        let withAttachments = """
        Check this screenshot and spec
        Attached image: /Users/dev/shot.png
        附加文件: /Users/dev/spec.pdf
        """
        let first = CodexUserPromptImageExtractor.extract(from: withAttachments)
        let second = CodexUserPromptImageExtractor.extract(from: withAttachments)
        #expect(first == second)
        #expect(first.cleanedText == "Check this screenshot and spec")
        #expect(first.imagePaths == ["/Users/dev/shot.png"])
        #expect(first.attachments.count == 2)
    }

    // MARK: - Helpers

    private func durationMillis(_ duration: Duration) -> Double {
        let comps = duration.components
        return Double(comps.seconds) * 1_000.0 + Double(comps.attoseconds) / 1e15
    }

    private func makeAgent(
        id: String,
        sessionID: String,
        deviceID: String = "mac-1",
        status: RemoteAgentStatus = .idle,
        lastPrompt: String? = nil,
        lastAssistant: String? = nil,
        lastActivity: String = "2026-08-01T12:00:00Z"
    ) -> RemoteAgent {
        RemoteAgent(
            id: id,
            session_id: sessionID,
            device_id: deviceID,
            source: "claude",
            display_name: "Claude Code",
            title: "Session \(sessionID)",
            cwd: "/Users/dev/project",
            status: status,
            terminal_id: "term-1",
            foreground_pid: 10,
            agent_pid: 11,
            current_tool: status == .running ? "Edit" : nil,
            tool_description: nil,
            last_user_prompt: lastPrompt,
            last_assistant_message: lastAssistant,
            messages: nil,
            last_activity: lastActivity,
            interrupted: false
        )
    }
}
