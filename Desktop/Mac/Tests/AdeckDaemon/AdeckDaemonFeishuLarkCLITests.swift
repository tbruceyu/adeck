import Darwin
import Foundation
import Testing
@testable import Adeck

@Suite("AdeckDaemonFeishuLarkCLI")
struct AdeckDaemonFeishuLarkCLITests {
    @Test("extracts QR verification URL and user code from lark-cli output")
    func extractsQRVerificationURLAndUserCode() {
        let output = """
        Initializing new Feishu bot...
        Open: https://open.feishu.cn/page/cli?user_code=ABCD-1234&lang=zh
        Waiting for confirmation...
        """
        let url = AdeckDaemonLarkCLI.extractSetupVerificationURL(from: output)
        #expect(url?.absoluteString == "https://open.feishu.cn/page/cli?user_code=ABCD-1234&lang=zh")
        #expect(url.flatMap(AdeckDaemonLarkCLI.extractUserCode(from:)) == "ABCD-1234")
    }

    @Test("parses lark-cli profile list JSON with non-JSON banner")
    func parsesProfileListWithBanner() {
        let raw = Data("""
        Loaded profiles:
        [
          {"name": "adeck-daemon-feishu", "appId": "cli_a1b2c3", "brand": "feishu", "active": true},
          {"name": "global-bot", "appId": "cli_x9y8z7", "brand": "lark", "active": false}
        ]
        """.utf8)
        let profiles = AdeckDaemonLarkCLI.parseProfiles(from: raw)
        #expect(profiles.count == 2)
        #expect(profiles[0].name == "adeck-daemon-feishu")
        #expect(profiles[0].appID == "cli_a1b2c3")
        #expect(profiles[0].brand == "feishu")
        #expect(profiles[0].active)
        #expect(profiles[1].brand == "lark")
    }

    @Test("parses bot identity and Application v6 bot name fallback")
    func parsesBotIdentityAndAppNameFallback() {
        let botInfo = Data(#"{"bot":{"open_id":"ou_123456","app_name":"AdeckDaemon 助理"}}"#.utf8)
        let identity = AdeckDaemonLarkCLI.parseBotIdentity(from: botInfo)
        #expect(identity?.openID == "ou_123456")
        #expect(identity?.appName == "AdeckDaemon 助理")

        let larkCLIBotInfo = Data(#"{"ok":true,"identity":"bot","data":{"activate_status":2,"open_id":"ou_55034469ee6e05265092b4baa8a4fcb5","app_name":"AI Avatar"}}"#.utf8)
        let cliIdentity = AdeckDaemonLarkCLI.parseBotIdentity(from: larkCLIBotInfo)
        #expect(cliIdentity?.openID == "ou_55034469ee6e05265092b4baa8a4fcb5")
        #expect(cliIdentity?.appName == "AI Avatar")

        let appV6 = Data(#"{"data":{"app":{"app_name":"Adeck Bot"}}}"#.utf8)
        #expect(AdeckDaemonLarkCLI.parseApplicationBotName(from: appV6) == "Adeck Bot")

        let appV6I18n = Data(#"{"data":{"app":{"i18n":[{"name":"飞书小助手"}]}}}"#.utf8)
        #expect(AdeckDaemonLarkCLI.parseApplicationBotName(from: appV6I18n) == "飞书小助手")
    }

    @Test("audits required tenant scopes and detects missing permissions")
    func auditsTenantScopes() {
        let raw = Data("""
        {
          "data": {
            "scopes": [
              {"scope_name": "im:message:send_as_bot", "scope_type": "tenant", "grant_status": 1},
              {"scope_name": "im:message.p2p_msg:readonly", "scope_type": "tenant", "grant_status": 1},
              {"scope_name": "im:message.group_at_msg:readonly", "scope_type": "tenant", "grant_status": 1},
              {"scope_name": "application:bot.basic_info:read", "scope_type": "tenant", "grant_status": 1},
              {"scope_name": "im:message.reactions:write_only", "scope_type": "tenant", "grant_status": 2},
              {"scope_name": "cardkit:card:write", "scope_type": "tenant", "grant_status": 1},
              {"scope_name": "application:app_slash_command:write", "scope_type": "tenant", "grant_status": 1}
            ]
          }
        }
        """.utf8)
        let audit = AdeckDaemonLarkCLI.parseScopeAudit(from: raw)
        #expect(audit != nil)
        #expect(audit?.grantedRequiredCount == 5)
        #expect(audit?.missingRequiredScopes == ["im:message.reactions:write_only"])
        #expect(audit?.canRegisterSlashCommands == true)
    }

    @Test("decodes daemon channel config with bot name and Feishu metadata")
    func decodesDaemonChannelConfig() throws {
        let json = Data("""
        {
          "id": "ch-1",
          "name": "Feishu Bot",
          "kind": "feishu_cli",
          "enabled": true,
          "status": "connected",
          "config": {
            "cli_path": "/opt/homebrew/bin/lark-cli",
            "profile": "adeck-daemon-feishu",
            "brand": "feishu",
            "app_id": "cli_12345",
            "bot_name": "My AdeckDaemon Bot",
            "bot_open_id": "ou_abc",
            "group_enabled": true,
            "group_mention_only": true
          }
        }
        """.utf8)
        let channel = try JSONDecoder().decode(AdeckDaemonChannel.self, from: json)
        #expect(channel.displayBotName == "My AdeckDaemon Bot")
        #expect(channel.config?.profile == "adeck-daemon-feishu")
        #expect(channel.config?.appID == "cli_12345")
        #expect(channel.config?.groupEnabled == true)
    }

    @Test("decodes HTTP headers and chunked transfer bodies for UDS transport")
    func parsesHTTPHeadersAndChunkedBody() throws {
        let headerRaw = Data("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nTransfer-Encoding: chunked".utf8)
        let parsed = try AdeckDaemonClient.parseHTTPHeaders(from: headerRaw)
        #expect(parsed.statusCode == 200)
        #expect(parsed.isChunked == true)
        #expect(parsed.contentLength == nil)

        let chunked = Data("7\r\n{\"ok\": \r\n5\r\ntrue}\r\n0\r\n\r\n".utf8)
        let decoded = try AdeckDaemonClient.decodeChunkedBody(chunked)
        #expect(String(data: decoded, encoding: .utf8) == #"{"ok": true}"#)
    }

    @Test("default AdeckDaemon workspace lives under ~/.adeck/daemon/workspace")
    func defaultWorkspaceLivesUnderAdeckAdeckDaemon() {
        let releaseURL = AdeckDaemonWorkspace.defaultDirectoryURL(bundleIdentifier: "dev.adeck.mac")
        #expect(releaseURL.path.hasSuffix("/.adeck/daemon/bot"))

        let debugURL = AdeckDaemonWorkspace.defaultDirectoryURL(bundleIdentifier: "dev.adeck.mac.debug")
        #expect(debugURL.path.hasSuffix("/.adeck/daemon-debug/bot"))
    }

    @Test("AdeckDaemonClient performs HTTP GET over a real Unix domain socket")
    func fetchesHealthOverRealUnixSocket() async throws {
        let sockPath = "/tmp/adeck-sa-test-\(UUID().uuidString.prefix(8)).sock"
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

        let serverQueue = DispatchQueue(label: "test.adeck-daemon.uds.server")
        serverQueue.async {
            let clientFD = accept(serverFD, nil, nil)
            guard clientFD >= 0 else { return }
            defer { close(clientFD) }
            var reqBuf = [UInt8](repeating: 0, count: 4096)
            _ = read(clientFD, &reqBuf, reqBuf.count)
            let body = #"{"ok":true,"service":"adeck-daemon","pid":4242,"permission_policy":"auto_allow_read"}"#
            let resp = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
            resp.withCString { cstr in
                _ = write(clientFD, cstr, strlen(cstr))
            }
        }

        let client = AdeckDaemonClient(socketPath: sockPath, timeout: 3)
        let health = try await client.fetchHealth()
        #expect(health.ok == true)
        #expect(health.service == "adeck-daemon")
        #expect(health.pid == 4242)
        #expect(health.permissionPolicy == "auto_allow_read")
    }
}
