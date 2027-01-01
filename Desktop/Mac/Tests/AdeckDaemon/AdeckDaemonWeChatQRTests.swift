import Darwin
import Foundation
import Testing
@testable import Adeck

@Suite("AdeckDaemonWeChatQR")
struct AdeckDaemonWeChatQRTests {
    @Test("normalizes WeChat iLink scaned and scanned status variants")
    func normalizesScanedAndScannedStatuses() {
        #expect(AdeckDaemonWeChatQRPollStatus(rawStatus: "") == .wait)
        #expect(AdeckDaemonWeChatQRPollStatus(rawStatus: "wait") == .wait)
        #expect(AdeckDaemonWeChatQRPollStatus(rawStatus: "scaned") == .scanned)
        #expect(AdeckDaemonWeChatQRPollStatus(rawStatus: "SCANED") == .scanned)
        #expect(AdeckDaemonWeChatQRPollStatus(rawStatus: "scanned") == .scanned)
        #expect(AdeckDaemonWeChatQRPollStatus(rawStatus: "confirmed") == .confirmed)
        #expect(AdeckDaemonWeChatQRPollStatus(rawStatus: "expired") == .expired)
        #expect(AdeckDaemonWeChatQRPollStatus(rawStatus: "other") == .unknown("other"))
    }

    @Test("WeChat QR client timeouts exceed daemon upstream long-poll timeouts")
    func weChatQRClientTimeoutsExceedDaemonTimeouts() {
        #expect(AdeckDaemonClient.weChatQRRequestTimeout >= 20)
        #expect(AdeckDaemonClient.weChatQRPollTimeout >= 45)
    }

    @Test("pollWeChatQR uses long-poll timeout instead of default short client timeout")
    func pollWeChatQRUsesLongPollTimeoutOverRealUnixSocket() async throws {
        let sockPath = "/tmp/adeck-wx-poll-test-\(UUID().uuidString.prefix(8)).sock"
        unlink(sockPath)
        defer { unlink(sockPath) }

        let serverFD = socket(AF_UNIX, SOCK_STREAM, 0)
        #expect(serverFD >= 0)
        defer { close(serverFD) }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let utf8 = Array(sockPath.utf8)
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            for (idx, b) in utf8.enumerated() {
                raw[idx] = b
            }
        }
        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                bind(serverFD, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        #expect(bindResult == 0)
        #expect(listen(serverFD, 4) == 0)

        let serverQueue = DispatchQueue(label: "test.adeck-daemon.wechat-poll.uds")
        serverQueue.async {
            let clientFD = accept(serverFD, nil, nil)
            guard clientFD >= 0 else { return }
            defer { close(clientFD) }
            var reqBuf = [UInt8](repeating: 0, count: 4096)
            _ = read(clientFD, &reqBuf, reqBuf.count)
            // Delay longer than the client's default 0.35s timeout to prove pollWeChatQR
            // uses its dedicated long-poll timeout override.
            Thread.sleep(forTimeInterval: 1.0)
            let body = #"{"ok":true,"poll":{"status":"scaned"}}"#
            let resp = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
            resp.withCString { cstr in
                _ = write(clientFD, cstr, strlen(cstr))
            }
        }

        let client = AdeckDaemonClient(socketPath: sockPath, timeout: 0.35)
        let result = try await client.pollWeChatQR(
            channelID: "ch-wx-1",
            baseURL: "https://ilinkai.weixin.qq.com",
            qrcode: "qr-123"
        )
        #expect(AdeckDaemonWeChatQRPollStatus(rawStatus: result.status) == .scanned)
    }

    @Test("poll loop recovers from transient timeouts and 5xx errors before confirming")
    func pollLoopRecoversFromTransientErrorsAndNotifiesScanned() async {
        enum Step {
            case timeout
            case serverError
            case status(String)
        }
        let steps: [Step] = [
            .timeout,
            .serverError,
            .status("scaned"),
            .timeout,
            .status("confirmed"),
        ]
        final class Counter: @unchecked Sendable {
            var index = 0
            var sleepDelays: [TimeInterval] = []
            var observedStatuses: [AdeckDaemonWeChatQRPollStatus] = []
        }
        let counter = Counter()

        let outcome = await AdeckDaemonWeChatQRBindingPolicy.runPollLoop(
            totalTimeout: 60,
            maxConsecutiveFailures: 3,
            poll: {
                let idx = counter.index
                counter.index += 1
                switch steps[idx] {
                case .timeout:
                    throw URLError(.timedOut)
                case .serverError:
                    throw NSError(
                        domain: "AdeckDaemon",
                        code: 500,
                        userInfo: [NSLocalizedDescriptionKey: "upstream timeout"]
                    )
                case .status(let s):
                    let json = Data(#"{"status":"\#(s)"}"#.utf8)
                    return try JSONDecoder().decode(AdeckDaemonClient.WeChatQRPollResult.self, from: json)
                }
            },
            onStatusChange: { status in
                counter.observedStatuses.append(status)
            },
            sleep: { delay in
                counter.sleepDelays.append(delay)
            }
        )

        #expect(outcome == .confirmed)
        #expect(counter.index == steps.count)
        #expect(counter.observedStatuses == [.scanned, .confirmed])
        #expect(counter.sleepDelays.contains(AdeckDaemonWeChatQRBindingPolicy.transientErrorBackoffSeconds))
        #expect(counter.sleepDelays.contains(AdeckDaemonWeChatQRBindingPolicy.scannedRepollDelaySeconds))
    }

    @Test("poll loop fails immediately on HTTP 404 and aborts after max consecutive timeouts")
    func pollLoopFailsOn404AndMaxConsecutiveTimeouts() async {
        final class CallBox: @unchecked Sendable { var calls = 0 }

        let box404 = CallBox()
        let outcome404 = await AdeckDaemonWeChatQRBindingPolicy.runPollLoop(
            totalTimeout: 60,
            maxConsecutiveFailures: 5,
            poll: {
                box404.calls += 1
                throw NSError(
                    domain: "AdeckDaemon",
                    code: 404,
                    userInfo: [NSLocalizedDescriptionKey: "channel not found"]
                )
            },
            onStatusChange: { _ in },
            sleep: { _ in }
        )
        #expect(outcome404 == .failed("channel not found"))
        #expect(box404.calls == 1)

        let boxTimeout = CallBox()
        let outcomeTimeout = await AdeckDaemonWeChatQRBindingPolicy.runPollLoop(
            totalTimeout: 60,
            maxConsecutiveFailures: 3,
            poll: {
                boxTimeout.calls += 1
                throw URLError(.timedOut)
            },
            onStatusChange: { _ in },
            sleep: { _ in }
        )
        if case .failed = outcomeTimeout {
            // Expected after hitting maxConsecutiveFailures.
        } else {
            Issue.record("expected .failed after max consecutive timeouts, got \(outcomeTimeout)")
        }
        #expect(boxTimeout.calls == 3)
    }

    @Test("poll loop handles expired status and cancellation cleanly")
    func pollLoopHandlesExpiredAndCancellation() async {
        let expiredOutcome = await AdeckDaemonWeChatQRBindingPolicy.runPollLoop(
            totalTimeout: 60,
            poll: {
                let json = Data(#"{"status":"expired"}"#.utf8)
                return try JSONDecoder().decode(AdeckDaemonClient.WeChatQRPollResult.self, from: json)
            },
            onStatusChange: { _ in },
            sleep: { _ in }
        )
        #expect(expiredOutcome == .expired)

        let cancelOutcome = await AdeckDaemonWeChatQRBindingPolicy.runPollLoop(
            totalTimeout: 60,
            poll: {
                throw CancellationError()
            },
            onStatusChange: { _ in },
            sleep: { _ in }
        )
        #expect(cancelOutcome == .cancelled)
    }
}
