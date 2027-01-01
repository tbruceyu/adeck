import Foundation
import os.log

struct WeChatAccount: Codable, Equatable, Sendable {
    let botToken: String
    let accountID: String
    let baseURL: String
    let userID: String
    let createdAt: Date
}

struct WeChatQRCode: Equatable, Sendable {
    let content: String
    let id: String
}

struct WeChatInboundMessage: Codable, Equatable, Sendable {
    let id: Int64?
    let fromUserID: String
    let contextToken: String
    let text: String
    let hasUnsupportedMedia: Bool
}

private struct WeChatQRResponse: Decodable {
    let ret: Int
    let qrcode: String?
    let qrcode_img_content: String?
}

private struct WeChatQRStatusResponse: Decodable {
    let ret: Int
    let status: String
    let retmsg: String?
    let bot_token: String?
    let ilink_bot_id: String?
    let baseurl: String?
    let ilink_user_id: String?
}

struct WeChatUpdatesResponse: Decodable {
    let ret: Int?
    let retmsg: String?
    let get_updates_buf: String?
    let msgs: [WeChatWireMessage]?
}

struct WeChatWireMessage: Decodable {
    let message_id: Int64?
    let from_user_id: String?
    let message_type: Int?
    let item_list: [WeChatWireItem]?
    let context_token: String?
}

struct WeChatWireItem: Decodable {
    let type: Int?
    let text_item: WeChatTextItem?
    let voice_item: WeChatVoiceItem?
}

struct WeChatTextItem: Decodable { let text: String? }
struct WeChatVoiceItem: Decodable { let text: String? }

private struct WeChatSendResponse: Decodable {
    let ret: Int?
    let errmsg: String?
}

private struct WeChatConfigResponse: Decodable {
    let ret: Int?
    let typing_ticket: String?
}

enum WeChatAPIError: LocalizedError {
    case invalidResponse
    case qrExpired
    case sessionExpired
    case rateLimited
    case staleContext
    case untrustedBaseURL
    case server(String)

    var errorDescription: String? {
        switch self {
        case .invalidResponse: return "Invalid WeChat response"
        case .qrExpired: return "QR code expired"
        case .sessionExpired: return "WeChat session expired"
        case .rateLimited: return "WeChat rate limit reached"
        case .staleContext: return "WeChat context expired"
        case .untrustedBaseURL: return "Untrusted WeChat server"
        case .server(let message): return message
        }
    }
}

actor WeChatAPI {
    private static let defaultBaseURL = "https://ilinkai.weixin.qq.com"
    private static let log = Logger(subsystem: "dev.adeck.mac", category: "wechat-channel")

    private let account: WeChatAccount?
    private let session: URLSession
    private var nextSendAt = Date.distantPast
    private var circuitUntil = Date.distantPast
    private var typingTickets: [String: (ticket: String, date: Date)] = [:]

    init(account: WeChatAccount? = nil, session: URLSession = .shared) {
        self.account = account
        self.session = session
    }

    func requestQRCode() async throws -> WeChatQRCode {
        let url = URL(string: Self.defaultBaseURL + "/ilink/bot/get_bot_qrcode?bot_type=3")!
        let response: WeChatQRResponse = try await get(url: url, timeout: 20)
        guard response.ret == 0, let content = response.qrcode_img_content,
              let id = response.qrcode, !content.isEmpty, !id.isEmpty else {
            throw WeChatAPIError.invalidResponse
        }
        return WeChatQRCode(content: content, id: id)
    }

    func waitForQRCode(_ id: String) async throws -> WeChatAccount {
        while !Task.isCancelled {
            var components = URLComponents(string: Self.defaultBaseURL + "/ilink/bot/get_qrcode_status")!
            components.queryItems = [URLQueryItem(name: "qrcode", value: id)]
            let response: WeChatQRStatusResponse = try await get(url: components.url!, timeout: 65)
            switch response.status {
            case "wait", "scaned":
                try await Task.sleep(for: .seconds(3))
            case "confirmed":
                guard let token = response.bot_token, let accountID = response.ilink_bot_id,
                      let userID = response.ilink_user_id else { throw WeChatAPIError.invalidResponse }
                let baseURL = try Self.validatedBaseURL(response.baseurl ?? Self.defaultBaseURL)
                return WeChatAccount(
                    botToken: token, accountID: accountID, baseURL: baseURL,
                    userID: userID, createdAt: Date())
            case "expired": throw WeChatAPIError.qrExpired
            default: throw WeChatAPIError.server(response.retmsg ?? response.status)
            }
        }
        throw CancellationError()
    }

    func updates(syncBuffer: String?) async throws -> (messages: [WeChatInboundMessage], syncBuffer: String?) {
        guard let account else { throw WeChatAPIError.invalidResponse }
        let response: WeChatUpdatesResponse = try await post(
            path: "ilink/bot/getupdates",
            body: syncBuffer.map { ["get_updates_buf": $0] } ?? [:],
            timeout: 40)
        if response.ret == -14 { throw WeChatAPIError.sessionExpired }
        let messages = Self.inboundMessages(response.msgs ?? [], allowedUserID: account.userID)
        return (messages, response.get_updates_buf)
    }

    static func inboundMessages(
        _ messages: [WeChatWireMessage],
        allowedUserID: String
    ) -> [WeChatInboundMessage] {
        messages.compactMap { wire -> WeChatInboundMessage? in
            guard wire.message_type == 1, let from = wire.from_user_id,
                  from == allowedUserID else { return nil }
            let items = wire.item_list ?? []
            let text = items.compactMap { $0.text_item?.text ?? $0.voice_item?.text }
                .filter { !$0.isEmpty }.joined(separator: "\n")
            let unsupported = items.contains { ![1, 3].contains($0.type ?? -1) }
            return WeChatInboundMessage(
                id: wire.message_id, fromUserID: from,
                contextToken: wire.context_token ?? "", text: text,
                hasUnsupportedMedia: unsupported)
        }
    }

    func sendText(to userID: String, contextToken: String, text: String) async throws {
        guard let account else { throw WeChatAPIError.invalidResponse }
        if Date() < circuitUntil { throw WeChatAPIError.rateLimited }
        let wait = nextSendAt.timeIntervalSinceNow
        if wait > 0 { try await Task.sleep(for: .seconds(wait)) }
        nextSendAt = Date().addingTimeInterval(2.5)

        let item: [String: Any] = ["type": 1, "text_item": ["text": text]]
        let message: [String: Any] = [
            "from_user_id": account.accountID, "to_user_id": userID,
            "client_id": "adeck-\(UUID().uuidString)",
            "message_type": 2, "message_state": 2,
            "context_token": contextToken, "item_list": [item],
        ]
        let response: WeChatSendResponse = try await post(
            path: "ilink/bot/sendmessage", body: ["msg": message], timeout: 20)
        if response.ret == -2 {
            if response.errmsg?.lowercased() == "unknown error" { throw WeChatAPIError.staleContext }
            circuitUntil = Date().addingTimeInterval(30)
            throw WeChatAPIError.rateLimited
        }
        if let ret = response.ret, ret != 0 {
            throw WeChatAPIError.server(response.errmsg ?? "WeChat error \(ret)")
        }
    }

    func setTyping(to userID: String, contextToken: String, active: Bool) async {
        guard account != nil else { return }
        let ticket: String
        if let cached = typingTickets[userID], Date().timeIntervalSince(cached.date) < 86_400 {
            ticket = cached.ticket
        } else {
            guard let response: WeChatConfigResponse = try? await post(
                path: "ilink/bot/getconfig",
                body: ["ilink_user_id": userID, "context_token": contextToken], timeout: 12),
                  response.ret == 0, let value = response.typing_ticket else { return }
            typingTickets[userID] = (value, Date())
            ticket = value
        }
        let _: [String: Int]? = try? await post(
            path: "ilink/bot/sendtyping",
            body: ["ilink_user_id": userID, "typing_ticket": ticket, "status": active ? 1 : 2],
            timeout: 12)
    }

    private func get<T: Decodable>(url: URL, timeout: TimeInterval) async throws -> T {
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = "GET"
        return try await decode(request)
    }

    private func post<T: Decodable>(path: String, body: [String: Any], timeout: TimeInterval) async throws -> T {
        guard let account else { throw WeChatAPIError.invalidResponse }
        let base = try Self.validatedBaseURL(account.baseURL)
        var request = URLRequest(url: URL(string: base + "/" + path)!, timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(account.botToken)", forHTTPHeaderField: "Authorization")
        request.setValue("ilink_bot_token", forHTTPHeaderField: "AuthorizationType")
        request.setValue(Data((0..<4).map { _ in UInt8.random(in: 0...255) }).base64EncodedString(),
                         forHTTPHeaderField: "X-WECHAT-UIN")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return try await decode(request)
    }

    private func decode<T: Decodable>(_ request: URLRequest) async throws -> T {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw WeChatAPIError.invalidResponse
        }
        do { return try JSONDecoder().decode(T.self, from: data) }
        catch {
            Self.log.error("WeChat response decode failed: \(error.localizedDescription, privacy: .public)")
            throw WeChatAPIError.invalidResponse
        }
    }

    static func validatedBaseURL(_ value: String) throws -> String {
        guard let url = URL(string: value), url.scheme == "https", let host = url.host?.lowercased(),
              host == "weixin.qq.com" || host.hasSuffix(".weixin.qq.com")
                || host == "wechat.com" || host.hasSuffix(".wechat.com") else {
            throw WeChatAPIError.untrustedBaseURL
        }
        return value.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }
}

enum WeChatChannelStore {
    struct OutboxItem: Codable, Equatable, Sendable {
        let id: UUID
        let text: String
        let createdAt: Date
    }

    private static var directory: URL {
        let base = (try? FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask,
            appropriateFor: nil, create: true))
            ?? FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent(Bundle.main.bundleIdentifier ?? "dev.adeck.mac", isDirectory: true)
            .appendingPathComponent("channels/wechat", isDirectory: true)
    }

    private static var accountURL: URL { directory.appendingPathComponent("account.json") }
    private static var syncURL: URL { directory.appendingPathComponent("sync-buffer.txt") }
    private static var outboxURL: URL { directory.appendingPathComponent("outbox.json") }
    private static var inboxURL: URL { directory.appendingPathComponent("inbox.json") }
    private static var messageIDsURL: URL { directory.appendingPathComponent("message-ids.json") }

    static func loadAccount() -> WeChatAccount? { read(WeChatAccount.self, from: accountURL) }
    static func saveAccount(_ value: WeChatAccount) throws { try write(value, to: accountURL) }
    static func removeAccount() { try? FileManager.default.removeItem(at: accountURL) }
    static func clearAll() { try? FileManager.default.removeItem(at: directory) }

    static func loadSyncBuffer() -> String? {
        try? String(contentsOf: syncURL, encoding: .utf8)
    }
    static func saveSyncBuffer(_ value: String) { try? writeData(Data(value.utf8), to: syncURL) }

    static func loadOutbox() -> [OutboxItem] { read([OutboxItem].self, from: outboxURL) ?? [] }
    static func saveOutbox(_ value: [OutboxItem]) { try? write(value, to: outboxURL) }
    static func loadInbox() -> [WeChatInboundMessage] {
        read([WeChatInboundMessage].self, from: inboxURL) ?? []
    }
    static func saveInbox(_ value: [WeChatInboundMessage]) { try? write(value, to: inboxURL) }
    static func loadMessageIDs() -> [Int64] { read([Int64].self, from: messageIDsURL) ?? [] }
    static func saveMessageIDs(_ value: [Int64]) { try? write(Array(value.suffix(1_000)), to: messageIDsURL) }

    private static func read<T: Decodable>(_ type: T.Type, from url: URL) -> T? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(type, from: data)
    }

    private static func write<T: Encodable>(_ value: T, to url: URL) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try writeData(encoder.encode(value), to: url)
    }

    private static func writeData(_ data: Data, to url: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}
