import Foundation
import Testing
@testable import AdeckCore

@Suite("AdeckDaemonSocketPath")
struct AdeckDaemonSocketPathTests {
    @Test("Release paths live under ~/.adeck/daemon")
    func releasePathsLiveUnderAdeckAdeckDaemon() {
        let home = "/Users/tester"
        let env: [String: String] = [:]

        #expect(
            SocketPath.adeckDaemonDataDirectoryPath(
                homeDirectory: home,
                bundleIdentifier: "dev.adeck.mac",
                environment: env
            ) == "/Users/tester/.adeck/daemon"
        )
        #expect(
            SocketPath.adeckDaemonControlSocketPath(
                homeDirectory: home,
                bundleIdentifier: "dev.adeck.mac",
                environment: env
            ) == "/Users/tester/.adeck/daemon/control.sock"
        )
        #expect(
            SocketPath.adeckDaemonBotRootPath(
                homeDirectory: home,
                bundleIdentifier: "dev.adeck.mac",
                environment: env
            ) == "/Users/tester/.adeck/daemon/bot"
        )
        #expect(
            SocketPath.adeckDaemonLogFilePath(
                homeDirectory: home,
                bundleIdentifier: "dev.adeck.mac",
                environment: env
            ) == "/Users/tester/.adeck/daemon/logs/daemon.log"
        )
        #expect(
            SocketPath.adeckDaemonHTTPEndpointFilePath(
                homeDirectory: home,
                bundleIdentifier: "dev.adeck.mac",
                environment: env
            ) == "/Users/tester/.adeck/daemon/http.endpoint"
        )
        #expect(
            SocketPath.adeckDaemonHTTPBindAddress(environment: env) == "127.0.0.1:0"
        )
        #expect(
            SocketPath.adeckDaemonHookSocketPath(
                bundleIdentifier: "dev.adeck.mac",
                uid: 501,
                environment: env
            ) == "/tmp/adeck-daemon-hook-501.sock"
        )
    }

    @Test("Debug bundle isolates AdeckDaemon state and sockets from Release")
    func debugBundleIsolatesFromRelease() {
        let home = "/Users/tester"
        let env: [String: String] = [:]

        #expect(
            SocketPath.adeckDaemonDataDirectoryPath(
                homeDirectory: home,
                bundleIdentifier: "dev.adeck.mac.debug",
                environment: env
            ) == "/Users/tester/.adeck/daemon-debug"
        )
        #expect(
            SocketPath.adeckDaemonControlSocketPath(
                homeDirectory: home,
                bundleIdentifier: "dev.adeck.mac.debug",
                environment: env
            ) == "/Users/tester/.adeck/daemon-debug/control.sock"
        )
        #expect(
            SocketPath.adeckDaemonBotRootPath(
                homeDirectory: home,
                bundleIdentifier: "dev.adeck.mac.debug",
                environment: env
            ) == "/Users/tester/.adeck/daemon-debug/bot"
        )
        #expect(
            SocketPath.adeckDaemonHookSocketPath(
                bundleIdentifier: "dev.adeck.mac.debug",
                uid: 501,
                environment: env
            ) == "/tmp/adeck-daemon-hook-501-debug.sock"
        )
        #expect(
            SocketPath.adeckDaemonHTTPEndpointFilePath(
                homeDirectory: home,
                bundleIdentifier: "dev.adeck.mac.debug",
                environment: env
            ) == "/Users/tester/.adeck/daemon-debug/http.endpoint"
        )
    }

    @Test("Environment overrides take precedence over default paths")
    func environmentOverridesTakePrecedence() {
        let env = [
            "ADECK_DAEMON_DATA_DIR": "/tmp/custom-sa",
            "ADECK_DAEMON_CONTROL_SOCKET": "/tmp/custom-control.sock",
            "ADECK_DAEMON_HOOK_SOCKET_PATH": "/tmp/custom-hook.sock",
            "ADECK_DAEMON_HTTP_BIND": "127.0.0.1:49152",
        ]

        #expect(
            SocketPath.adeckDaemonDataDirectoryPath(
                homeDirectory: "/Users/tester",
                bundleIdentifier: "dev.adeck.mac",
                environment: env
            ) == "/tmp/custom-sa"
        )
        #expect(
            SocketPath.adeckDaemonHTTPEndpointFilePath(
                homeDirectory: "/Users/tester",
                bundleIdentifier: "dev.adeck.mac",
                environment: env
            ) == "/tmp/custom-sa/http.endpoint"
        )
        #expect(
            SocketPath.adeckDaemonHTTPBindAddress(environment: env) == "127.0.0.1:49152"
        )
        #expect(
            SocketPath.adeckDaemonControlSocketPath(
                homeDirectory: "/Users/tester",
                bundleIdentifier: "dev.adeck.mac",
                environment: env
            ) == "/tmp/custom-control.sock"
        )
        #expect(
            SocketPath.adeckDaemonHookSocketPath(
                bundleIdentifier: "dev.adeck.mac",
                uid: 501,
                environment: env
            ) == "/tmp/custom-hook.sock"
        )
    }
}
