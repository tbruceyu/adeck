#if os(macOS)
import AdeckCore
import Foundation

/// Contract implemented by each live subscription quota provider.
protocol QuotaProviderFetcher: Sendable {
    var id: QuotaProviderID { get }
    func fetch(now: Date) async -> QuotaProviderSnapshot
}

// MARK: - Shared HTTP / Parsing Helpers

private enum QuotaHTTP {
    static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 8
        config.timeoutIntervalForResource = 10
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.urlCache = nil
        return URLSession(configuration: config)
    }()

    static func doubleValue(_ value: Any?) -> Double? {
        if let d = value as? Double { return d }
        if let i = value as? Int { return Double(i) }
        if let i = value as? Int64 { return Double(i) }
        if let n = value as? NSNumber { return n.doubleValue }
        if let s = value as? String { return Double(s) }
        return nil
    }

    static func boolValue(_ value: Any?) -> Bool? {
        if let b = value as? Bool { return b }
        if let n = value as? NSNumber { return n.boolValue }
        return nil
    }

    static func dateFromTimestamp(_ value: Any?) -> Date? {
        if let s = value as? String {
            if let iso = AgentRFC3339Parser.parse(s) { return iso }
            if let numeric = Double(s) {
                return dateFromNumericTimestamp(numeric)
            }
            return nil
        }
        if let numeric = doubleValue(value) {
            return dateFromNumericTimestamp(numeric)
        }
        return nil
    }

    private static func dateFromNumericTimestamp(_ value: Double) -> Date? {
        guard value > 0 else { return nil }
        if value > 1_000_000_000_000 {
            return Date(timeIntervalSince1970: value / 1000.0)
        }
        return Date(timeIntervalSince1970: value)
    }

    static func normalizePlanName(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        switch trimmed.lowercased() {
        case "free": return "Free"
        case "pro": return "Pro"
        case "pro_plus", "pro+", "pro plus": return "Pro+"
        case "plus": return "Plus"
        case "max": return "Max"
        case "max_5x", "max 5x": return "Max 5x"
        case "max_20x", "max 20x": return "Max 20x"
        case "team", "teams": return "Team"
        case "business": return "Business"
        case "enterprise": return "Enterprise"
        case "ultra": return "Ultra"
        default:
            return trimmed
                .replacingOccurrences(of: "_", with: " ")
                .capitalized
        }
    }
}

// MARK: - Cursor Quota Provider

struct CursorQuotaProvider: QuotaProviderFetcher {
    let id: QuotaProviderID = .cursor
    let credentialReader: QuotaCredentialReader

    init(credentialReader: QuotaCredentialReader = .shared) {
        self.credentialReader = credentialReader
    }

    func fetch(now: Date) async -> QuotaProviderSnapshot {
        guard let token = await credentialReader.readCursorAccessToken() else {
            return QuotaProviderSnapshot(
                id: .cursor,
                planLabel: nil,
                state: .notConfigured,
                updatedAt: now,
                localFallback: nil
            )
        }

        if let subID = QuotaCredentialReader.extractJWTSubjectID(from: token) {
            let summaryResult = await fetchUsageSummary(subID: subID, token: token, now: now)
            switch summaryResult {
            case .snapshot(let snapshot):
                return snapshot
            case .unauthorized:
                return QuotaProviderSnapshot(
                    id: .cursor,
                    planLabel: nil,
                    state: .sessionExpired,
                    updatedAt: now,
                    localFallback: nil
                )
            case .fallbackNeeded:
                break
            }
        }

        if let connectSnapshot = await fetchConnectUsage(token: token, now: now) {
            return connectSnapshot
        }

        return QuotaProviderSnapshot(
            id: .cursor,
            planLabel: nil,
            state: .unavailable,
            updatedAt: now,
            localFallback: nil
        )
    }

    private enum SummaryFetchResult {
        case snapshot(QuotaProviderSnapshot)
        case unauthorized
        case fallbackNeeded
    }

    private func fetchUsageSummary(
        subID: String,
        token: String,
        now: Date
    ) async -> SummaryFetchResult {
        guard let url = URL(string: "https://cursor.com/api/usage-summary") else {
            return .fallbackNeeded
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("WorkosCursorSessionToken=\(subID)%3A%3A\(token)", forHTTPHeaderField: "Cookie")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")

        do {
            let (data, response) = try await QuotaHTTP.session.data(for: request)
            guard let http = response as? HTTPURLResponse else { return .fallbackNeeded }
            if http.statusCode == 401 || http.statusCode == 403 {
                return .unauthorized
            }
            guard http.statusCode == 200,
                  let snapshot = Self.parseUsageSummary(data, now: now) else {
                return .fallbackNeeded
            }
            return .snapshot(snapshot)
        } catch {
            return .fallbackNeeded
        }
    }

    private func fetchConnectUsage(token: String, now: Date) async -> QuotaProviderSnapshot? {
        guard let usageURL = URL(string: "https://api2.cursor.sh/aiserver.v1.DashboardService/GetCurrentPeriodUsage"),
              let planURL = URL(string: "https://api2.cursor.sh/aiserver.v1.DashboardService/GetPlanInfo") else {
            return nil
        }

        func makeRequest(_ url: URL) -> URLRequest {
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.httpBody = Data("{}".utf8)
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("1", forHTTPHeaderField: "Connect-Protocol-Version")
            return request
        }

        do {
            async let usageCall = QuotaHTTP.session.data(for: makeRequest(usageURL))
            async let planCall = QuotaHTTP.session.data(for: makeRequest(planURL))
            let (usageData, usageResp) = try await usageCall
            guard let http = usageResp as? HTTPURLResponse else { return nil }
            if http.statusCode == 401 || http.statusCode == 403 {
                return QuotaProviderSnapshot(
                    id: .cursor,
                    planLabel: nil,
                    state: .sessionExpired,
                    updatedAt: now,
                    localFallback: nil
                )
            }
            guard http.statusCode == 200 else { return nil }
            let planData = try? await planCall.0
            return Self.parseConnectUsage(usageData, planData: planData, now: now)
        } catch {
            return nil
        }
    }

    // MARK: Pure Parsers

    static func parseUsageSummary(_ data: Data, now: Date) -> QuotaProviderSnapshot? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        let planLabel = QuotaHTTP.normalizePlanName(root["membershipType"] as? String)
        let resetsAt = QuotaHTTP.dateFromTimestamp(root["billingCycleEnd"])
        let individual = root["individualUsage"] as? [String: Any]
        let team = root["teamUsage"] as? [String: Any]

        var windows: [QuotaWindow] = []
        var extraUsage: QuotaExtraUsage?

        if let overall = individual?["overall"] as? [String: Any],
           QuotaHTTP.boolValue(overall["enabled"]) != false,
           let limit = QuotaHTTP.doubleValue(overall["limit"]),
           limit > 0 {
            let used = QuotaHTTP.doubleValue(overall["used"]) ?? 0
            let pct = (used / limit) * 100.0
            let detail = "\(QuotaFormatting.formatCentsUSD(used)) / \(QuotaFormatting.formatCentsUSD(limit))"
            windows.append(QuotaWindow(
                id: "cursor-overall",
                label: String(localized: "Included Usage"),
                usedPercent: pct,
                resetsAt: resetsAt,
                detailText: detail,
                isPrimary: true
            ))
        } else if let plan = individual?["plan"] as? [String: Any] {
            let used = QuotaHTTP.doubleValue(plan["used"])
            let limit = QuotaHTTP.doubleValue(plan["limit"])
            let totalPct: Double?
            if let explicit = QuotaHTTP.doubleValue(plan["totalPercentUsed"]) {
                totalPct = explicit
            } else if let used, let limit, limit > 0 {
                totalPct = (used / limit) * 100.0
            } else {
                totalPct = nil
            }

            if let totalPct {
                let detail: String? = if let used, let limit, limit > 0 {
                    "\(QuotaFormatting.formatCentsUSD(used)) / \(QuotaFormatting.formatCentsUSD(limit))"
                } else {
                    nil
                }
                windows.append(QuotaWindow(
                    id: "cursor-plan",
                    label: String(localized: "Included Usage"),
                    usedPercent: totalPct,
                    resetsAt: resetsAt,
                    detailText: detail,
                    isPrimary: true
                ))
            }

            if let autoPct = QuotaHTTP.doubleValue(plan["autoPercentUsed"]) {
                windows.append(QuotaWindow(
                    id: "cursor-auto",
                    label: String(localized: "Auto & Composer"),
                    usedPercent: autoPct,
                    resetsAt: resetsAt,
                    isPrimary: false
                ))
            }
            if let apiPct = QuotaHTTP.doubleValue(plan["apiPercentUsed"]) {
                windows.append(QuotaWindow(
                    id: "cursor-api",
                    label: String(localized: "API Pool"),
                    usedPercent: apiPct,
                    resetsAt: resetsAt,
                    isPrimary: false
                ))
            }
        }

        if let onDemand = individual?["onDemand"] as? [String: Any],
           QuotaHTTP.boolValue(onDemand["enabled"]) == true {
            let used = QuotaHTTP.doubleValue(onDemand["used"]) ?? 0
            let limit = QuotaHTTP.doubleValue(onDemand["limit"])
            if let limit, limit > 0 {
                let pct = min(100, max(0, (used / limit) * 100.0))
                extraUsage = QuotaExtraUsage(
                    label: String(localized: "On-Demand"),
                    isEnabled: true,
                    summaryText: "\(QuotaFormatting.formatCentsUSD(used)) / \(QuotaFormatting.formatCentsUSD(limit))",
                    usedPercent: pct
                )
            } else if used > 0 {
                extraUsage = QuotaExtraUsage(
                    label: String(localized: "On-Demand"),
                    isEnabled: true,
                    summaryText: QuotaFormatting.formatCentsUSD(used),
                    usedPercent: nil
                )
            }
        } else if let teamOnDemand = team?["onDemand"] as? [String: Any],
                  QuotaHTTP.boolValue(teamOnDemand["enabled"]) == true,
                  let limit = QuotaHTTP.doubleValue(teamOnDemand["limit"]),
                  limit > 0 {
            let used = QuotaHTTP.doubleValue(teamOnDemand["used"]) ?? 0
            let pct = min(100, max(0, (used / limit) * 100.0))
            extraUsage = QuotaExtraUsage(
                label: String(localized: "Team Pool"),
                isEnabled: true,
                summaryText: "\(Int(pct.rounded()))%",
                usedPercent: pct
            )
        }

        guard !windows.isEmpty else { return nil }
        return QuotaProviderSnapshot(
            id: .cursor,
            planLabel: planLabel,
            state: .available(windows: windows, extra: extraUsage, freshness: .live),
            updatedAt: now,
            localFallback: nil
        )
    }

    static func parseConnectUsage(
        _ usageData: Data,
        planData: Data?,
        now: Date
    ) -> QuotaProviderSnapshot? {
        guard let root = try? JSONSerialization.jsonObject(with: usageData) as? [String: Any] else {
            return nil
        }

        var planLabel: String?
        var planBillingEnd: Date?
        if let planData,
           let planRoot = try? JSONSerialization.jsonObject(with: planData) as? [String: Any],
           let planInfo = planRoot["planInfo"] as? [String: Any] {
            planLabel = QuotaHTTP.normalizePlanName(planInfo["planName"] as? String)
            planBillingEnd = QuotaHTTP.dateFromTimestamp(planInfo["billingCycleEnd"])
        }

        let resetsAt = planBillingEnd ?? QuotaHTTP.dateFromTimestamp(root["billingCycleEnd"])
        guard let planUsage = root["planUsage"] as? [String: Any] else {
            return nil
        }

        // Compare `includedSpend` (not `totalSpend`, which adds free `bonusSpend`) against `limit`.
        let includedSpend = QuotaHTTP.doubleValue(planUsage["includedSpend"])
        let limit = QuotaHTTP.doubleValue(planUsage["limit"])
        let totalPct: Double?
        if let explicit = QuotaHTTP.doubleValue(planUsage["totalPercentUsed"]) {
            totalPct = explicit
        } else if let includedSpend, let limit, limit > 0 {
            totalPct = (includedSpend / limit) * 100.0
        } else {
            totalPct = nil
        }
        guard let totalPct else { return nil }

        let detail: String? = if let includedSpend, let limit, limit > 0 {
            "\(QuotaFormatting.formatCentsUSD(includedSpend)) / \(QuotaFormatting.formatCentsUSD(limit))"
        } else {
            nil
        }

        var windows: [QuotaWindow] = [
            QuotaWindow(
                id: "cursor-plan",
                label: String(localized: "Included Usage"),
                usedPercent: totalPct,
                resetsAt: resetsAt,
                detailText: detail,
                isPrimary: true
            ),
        ]

        if let autoPct = QuotaHTTP.doubleValue(planUsage["autoPercentUsed"]) {
            windows.append(QuotaWindow(
                id: "cursor-auto",
                label: String(localized: "Auto & Composer"),
                usedPercent: autoPct,
                resetsAt: resetsAt,
                isPrimary: false
            ))
        }
        if let apiPct = QuotaHTTP.doubleValue(planUsage["apiPercentUsed"]) {
            windows.append(QuotaWindow(
                id: "cursor-api",
                label: String(localized: "API Pool"),
                usedPercent: apiPct,
                resetsAt: resetsAt,
                isPrimary: false
            ))
        }

        var extraUsage: QuotaExtraUsage?
        if let spendLimit = root["spendLimitUsage"] as? [String: Any],
           let individualLimit = QuotaHTTP.doubleValue(spendLimit["individualLimit"]),
           individualLimit > 0 {
            let remaining = QuotaHTTP.doubleValue(spendLimit["individualRemaining"]) ?? 0
            let used = max(0, individualLimit - remaining)
            let pct = min(100, max(0, (used / individualLimit) * 100.0))
            extraUsage = QuotaExtraUsage(
                label: String(localized: "On-Demand"),
                isEnabled: true,
                summaryText: "\(QuotaFormatting.formatCentsUSD(used)) / \(QuotaFormatting.formatCentsUSD(individualLimit))",
                usedPercent: pct
            )
        }

        return QuotaProviderSnapshot(
            id: .cursor,
            planLabel: planLabel,
            state: .available(windows: windows, extra: extraUsage, freshness: .live),
            updatedAt: now,
            localFallback: nil
        )
    }
}

// MARK: - Codex Quota Provider

struct CodexQuotaProvider: QuotaProviderFetcher {
    let id: QuotaProviderID = .codex

    func fetch(now: Date) async -> QuotaProviderSnapshot {
        if let executable = Self.resolveCodexBinary(),
           let snapshot = await fetchViaAppServer(executablePath: executable, now: now) {
            return snapshot
        }

        if let cached = await Self.fetchLatestRolloutFallback(now: now) {
            return cached
        }

        let isInstalled = Self.resolveCodexBinary() != nil
        return QuotaProviderSnapshot(
            id: .codex,
            planLabel: nil,
            state: isInstalled ? .unavailable : .notConfigured,
            updatedAt: now,
            localFallback: nil
        )
    }

    static func resolveCodexBinary() -> String? {
        if let agent = ALAgentCatalog.all.first(where: { $0.kind == .codex }),
           let resolved = ALAgentCatalog.resolveBinary(agent) {
            return resolved
        }
        let candidates = [
            CodexAppServerClient.defaultExecutablePath,
            NSHomeDirectory() + "/Applications/Codex.app/Contents/Resources/codex",
        ]
        for candidate in candidates where FileManager.default.isExecutableFile(atPath: candidate) {
            return candidate
        }
        return nil
    }

    private func fetchViaAppServer(
        executablePath: String,
        now: Date
    ) async -> QuotaProviderSnapshot? {
        let processBox = ProcessHolder()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    let process = Process()
                    process.executableURL = URL(fileURLWithPath: executablePath)
                    process.arguments = ["app-server", "--listen", "stdio://"]
                    process.environment = ALAgentCatalog.childEnvironment()

                    let stdinPipe = Pipe()
                    let stdoutPipe = Pipe()
                    let stderrPipe = Pipe()
                    process.standardInput = stdinPipe
                    process.standardOutput = stdoutPipe
                    process.standardError = stderrPipe

                    let stateLock = NSLock()
                    var readBuffer = Data()
                    var accountResult: [String: Any]?
                    var accountDone = false
                    var rateLimitsResult: [String: Any]?
                    var rateLimitsDone = false
                    var resumed = false

                    let terminateProcess: () -> Void = {
                        try? stdinPipe.fileHandleForWriting.close()
                        stdoutPipe.fileHandleForReading.readabilityHandler = nil
                        stderrPipe.fileHandleForReading.readabilityHandler = nil
                        if process.isRunning {
                            let pid = process.processIdentifier
                            process.terminate()
                            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.3) {
                                if process.isRunning, pid > 0 {
                                    kill(pid, SIGKILL)
                                }
                            }
                        }
                    }

                    let finishOnce: (QuotaProviderSnapshot?) -> Void = { snapshot in
                        stateLock.lock()
                        if resumed {
                            stateLock.unlock()
                            return
                        }
                        resumed = true
                        stateLock.unlock()

                        terminateProcess()
                        processBox.clear()
                        continuation.resume(returning: snapshot)
                    }

                    let sendJSON: ([String: Any]) -> Void = { payload in
                        guard var data = try? JSONSerialization.data(withJSONObject: payload) else { return }
                        data.append(0x0A)
                        try? stdinPipe.fileHandleForWriting.write(contentsOf: data)
                    }

                    stdoutPipe.fileHandleForReading.readabilityHandler = { handle in
                        let chunk = handle.availableData
                        guard !chunk.isEmpty else {
                            handle.readabilityHandler = nil
                            return
                        }

                        var lines: [Data] = []
                        stateLock.lock()
                        readBuffer.append(chunk)
                        while let newlineIndex = readBuffer.firstIndex(of: 0x0A) {
                            let line = readBuffer.subdata(in: readBuffer.startIndex..<newlineIndex)
                            readBuffer.removeSubrange(readBuffer.startIndex...newlineIndex)
                            if !line.isEmpty {
                                lines.append(line)
                            }
                        }
                        stateLock.unlock()

                        for line in lines {
                            guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                                  let reqID = QuotaHTTP.doubleValue(obj["id"]).map(Int.init) else {
                                continue
                            }

                            if reqID == 1 {
                                sendJSON(["jsonrpc": "2.0", "method": "initialized", "params": [String: Any]()])
                                sendJSON(["jsonrpc": "2.0", "id": 2, "method": "account/read", "params": [String: Any]()])
                                sendJSON(["jsonrpc": "2.0", "id": 3, "method": "account/rateLimits/read", "params": [String: Any]()])
                            } else if reqID == 2 {
                                stateLock.lock()
                                accountResult = obj["result"] as? [String: Any]
                                accountDone = true
                                let ready = rateLimitsDone
                                let rl = rateLimitsResult
                                let acc = accountResult
                                stateLock.unlock()

                                if ready {
                                    let snap = rl.flatMap {
                                        Self.parseAppServerRateLimits(rateLimitsResult: $0, accountResult: acc, now: now)
                                    }
                                    finishOnce(snap)
                                    return
                                }
                            } else if reqID == 3 {
                                stateLock.lock()
                                rateLimitsResult = obj["result"] as? [String: Any]
                                rateLimitsDone = true
                                let ready = accountDone
                                let rl = rateLimitsResult
                                let acc = accountResult
                                stateLock.unlock()

                                if ready {
                                    let snap = rl.flatMap {
                                        Self.parseAppServerRateLimits(rateLimitsResult: $0, accountResult: acc, now: now)
                                    }
                                    finishOnce(snap)
                                    return
                                }
                            }
                        }
                    }

                    stderrPipe.fileHandleForReading.readabilityHandler = { handle in
                        if handle.availableData.isEmpty {
                            handle.readabilityHandler = nil
                        }
                    }

                    process.terminationHandler = { _ in
                        stateLock.lock()
                        let rl = rateLimitsResult
                        let acc = accountResult
                        stateLock.unlock()
                        let snap = rl.flatMap {
                            Self.parseAppServerRateLimits(rateLimitsResult: $0, accountResult: acc, now: now)
                        }
                        finishOnce(snap)
                    }

                    processBox.store(terminate: terminateProcess)
                    do {
                        try process.run()
                    } catch {
                        finishOnce(nil)
                        return
                    }

                    sendJSON([
                        "jsonrpc": "2.0",
                        "id": 1,
                        "method": "initialize",
                        "params": [
                            "clientInfo": ["name": "adeck", "version": "1.0"],
                        ],
                    ])

                    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 6.0) {
                        stateLock.lock()
                        let rl = rateLimitsResult
                        let acc = accountResult
                        stateLock.unlock()
                        let snap = rl.flatMap {
                            Self.parseAppServerRateLimits(rateLimitsResult: $0, accountResult: acc, now: now)
                        }
                        finishOnce(snap)
                    }
                }
            }
        } onCancel: {
            processBox.cancel()
        }
    }

    // MARK: Pure Parsers

    static func parseAppServerRateLimits(
        rateLimitsResult: [String: Any],
        accountResult: [String: Any]?,
        now: Date
    ) -> QuotaProviderSnapshot? {
        guard let rateLimits = rateLimitsResult["rateLimits"] as? [String: Any] else {
            return nil
        }

        let accountDict = accountResult?["account"] as? [String: Any]
        let rawPlan = (rateLimits["planType"] as? String)
            ?? (accountDict?["planType"] as? String)
        let planLabel = QuotaHTTP.normalizePlanName(rawPlan)

        var windows: [QuotaWindow] = []
        if let primary = rateLimits["primary"] as? [String: Any],
           let usedPct = QuotaHTTP.doubleValue(primary["usedPercent"]) {
            let mins = QuotaHTTP.doubleValue(primary["windowDurationMins"]).map(Int.init)
            let resetsAt = QuotaHTTP.dateFromTimestamp(primary["resetsAt"])
            windows.append(QuotaWindow(
                id: "codex-primary",
                label: windowLabel(durationMinutes: mins, isPrimary: true),
                usedPercent: usedPct,
                resetsAt: resetsAt,
                isPrimary: true
            ))
        }

        if let secondary = rateLimits["secondary"] as? [String: Any],
           let usedPct = QuotaHTTP.doubleValue(secondary["usedPercent"]) {
            let mins = QuotaHTTP.doubleValue(secondary["windowDurationMins"]).map(Int.init)
            let resetsAt = QuotaHTTP.dateFromTimestamp(secondary["resetsAt"])
            windows.append(QuotaWindow(
                id: "codex-secondary",
                label: windowLabel(durationMinutes: mins, isPrimary: false),
                usedPercent: usedPct,
                resetsAt: resetsAt,
                isPrimary: windows.isEmpty
            ))
        }

        // Include distinct auxiliary model buckets (if any) in Detailed view.
        let primaryLimitID = rateLimits["limitId"] as? String
        if let byLimitID = rateLimitsResult["rateLimitsByLimitId"] as? [String: Any] {
            for (limitKey, rawBucket) in byLimitID.sorted(by: { $0.key < $1.key }) {
                guard limitKey != primaryLimitID,
                      let bucket = rawBucket as? [String: Any],
                      let primary = bucket["primary"] as? [String: Any],
                      let usedPct = QuotaHTTP.doubleValue(primary["usedPercent"]) else {
                    continue
                }
                let bucketLabel = (bucket["limitName"] as? String)
                    ?? (bucket["normalModelSlug"] as? String)
                    ?? limitKey
                let resetsAt = QuotaHTTP.dateFromTimestamp(primary["resetsAt"])
                windows.append(QuotaWindow(
                    id: "codex-bucket-\(limitKey)",
                    label: bucketLabel,
                    usedPercent: usedPct,
                    resetsAt: resetsAt,
                    isPrimary: false
                ))
            }
        }

        var extraUsage: QuotaExtraUsage?
        if let credits = rateLimits["credits"] as? [String: Any] {
            let hasCredits = QuotaHTTP.boolValue(credits["hasCredits"]) ?? false
            let unlimited = QuotaHTTP.boolValue(credits["unlimited"]) ?? false
            let balance = credits["balance"] as? String
                ?? QuotaHTTP.doubleValue(credits["balance"]).map { AgentModelPricing.formatUSD($0) }
            if unlimited {
                extraUsage = QuotaExtraUsage(
                    label: String(localized: "Credits"),
                    isEnabled: true,
                    summaryText: String(localized: "Unlimited"),
                    usedPercent: nil
                )
            } else if hasCredits, let balance, !balance.isEmpty {
                extraUsage = QuotaExtraUsage(
                    label: String(localized: "Credits"),
                    isEnabled: true,
                    summaryText: balance,
                    usedPercent: nil
                )
            }
        }

        guard !windows.isEmpty else { return nil }
        return QuotaProviderSnapshot(
            id: .codex,
            planLabel: planLabel,
            state: .available(windows: windows, extra: extraUsage, freshness: .live),
            updatedAt: now,
            localFallback: nil
        )
    }

    static func parseRolloutJSONL(
        _ text: String,
        fallbackDate: Date,
        now: Date
    ) -> QuotaProviderSnapshot? {
        guard let raw = AdeckDaemonAgentClient.parseCodexRolloutRateLimitsSync(
            jsonl: text,
            fallbackSecs: fallbackDate.timeIntervalSince1970
        ) else {
            return nil
        }
        return snapshot(fromRolloutRateLimits: raw, now: now)
    }

    private static func fetchLatestRolloutFallback(now: Date) async -> QuotaProviderSnapshot? {
        guard let raw = await AdeckDaemonAgentClient.loadLatestCodexRateLimits() else {
            return nil
        }
        return snapshot(fromRolloutRateLimits: raw, now: now)
    }

    private static func snapshot(
        fromRolloutRateLimits raw: AdeckDaemonAgentClient.RawCodexRolloutRateLimitsSnapshot,
        now: Date
    ) -> QuotaProviderSnapshot? {
        let planLabel = QuotaHTTP.normalizePlanName(raw.planType)
        let recordDate = Date(timeIntervalSince1970: raw.recordTimestampSecs)
        var windows: [QuotaWindow] = []
        if let primary = raw.primary {
            windows.append(QuotaWindow(
                id: "codex-primary",
                label: windowLabel(durationMinutes: primary.windowMinutes, isPrimary: true),
                usedPercent: primary.usedPercent,
                resetsAt: primary.resetsAtSecs.map { Date(timeIntervalSince1970: $0) },
                isPrimary: true
            ))
        }
        if let secondary = raw.secondary {
            windows.append(QuotaWindow(
                id: "codex-secondary",
                label: windowLabel(durationMinutes: secondary.windowMinutes, isPrimary: false),
                usedPercent: secondary.usedPercent,
                resetsAt: secondary.resetsAtSecs.map { Date(timeIntervalSince1970: $0) },
                isPrimary: windows.isEmpty
            ))
        }
        guard !windows.isEmpty else { return nil }
        return QuotaProviderSnapshot(
            id: .codex,
            planLabel: planLabel,
            state: .available(windows: windows, extra: nil, freshness: .cached(recordDate)),
            updatedAt: now,
            localFallback: nil
        )
    }

    private static func windowLabel(durationMinutes: Int?, isPrimary: Bool) -> String {
        guard let durationMinutes, durationMinutes > 0 else {
            return isPrimary ? String(localized: "Session") : String(localized: "Weekly")
        }
        if durationMinutes >= 28 * 24 * 60 {
            return String(localized: "Monthly")
        }
        if durationMinutes >= 6 * 24 * 60 {
            return String(localized: "Weekly")
        }
        if durationMinutes >= 60 {
            let hours = durationMinutes / 60
            return String(format: String(localized: "%lld-Hour"), Int64(hours))
        }
        return String(format: String(localized: "%lld-Min"), Int64(durationMinutes))
    }
}

/// Thread-safe holder ensuring a cancelled async task terminates its child process.
private final class ProcessHolder: @unchecked Sendable {
    private let lock = NSLock()
    private var terminateAction: (() -> Void)?

    func store(terminate: @escaping () -> Void) {
        lock.lock()
        terminateAction = terminate
        lock.unlock()
    }

    func clear() {
        lock.lock()
        terminateAction = nil
        lock.unlock()
    }

    func cancel() {
        let action: (() -> Void)? = lock.withLock {
            let current = terminateAction
            terminateAction = nil
            return current
        }
        action?()
    }
}

// MARK: - Claude Code Quota Provider

final class ClaudeQuotaProvider: QuotaProviderFetcher, @unchecked Sendable {
    let id: QuotaProviderID = .claude
    private let credentialReader: QuotaCredentialReader
    private let lock = NSLock()
    private var rateLimitBackoffUntil: Date?

    init(credentialReader: QuotaCredentialReader = .shared) {
        self.credentialReader = credentialReader
    }

    func fetch(now: Date) async -> QuotaProviderSnapshot {
        guard let cred = await credentialReader.readClaudeCredential() else {
            return QuotaProviderSnapshot(
                id: .claude,
                planLabel: nil,
                state: .notConfigured,
                updatedAt: now,
                localFallback: nil
            )
        }

        let planLabel = QuotaHTTP.normalizePlanName(cred.subscriptionType)

        // Never attempt OAuth token refresh — rotating refresh tokens would
        // invalidate Claude Code's own active CLI session.
        if let expiresAt = cred.expiresAt, expiresAt <= now {
            return QuotaProviderSnapshot(
                id: .claude,
                planLabel: planLabel,
                state: .sessionExpired,
                updatedAt: now,
                localFallback: nil
            )
        }

        let inBackoff: Bool = lock.withLock {
            guard let until = rateLimitBackoffUntil else { return false }
            return until > now
        }
        if inBackoff {
            return QuotaProviderSnapshot(
                id: .claude,
                planLabel: planLabel,
                state: .unavailable,
                updatedAt: now,
                localFallback: nil
            )
        }

        guard let url = URL(string: "https://api.anthropic.com/api/oauth/usage") else {
            return QuotaProviderSnapshot(
                id: .claude,
                planLabel: planLabel,
                state: .unavailable,
                updatedAt: now,
                localFallback: nil
            )
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("Bearer \(cred.accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("claude-code/2.1.0", forHTTPHeaderField: "User-Agent")

        do {
            let (data, response) = try await QuotaHTTP.session.data(for: request)
            guard let http = response as? HTTPURLResponse else {
                return QuotaProviderSnapshot(
                    id: .claude,
                    planLabel: planLabel,
                    state: .unavailable,
                    updatedAt: now,
                    localFallback: nil
                )
            }
            if http.statusCode == 401 || http.statusCode == 403 {
                return QuotaProviderSnapshot(
                    id: .claude,
                    planLabel: planLabel,
                    state: .sessionExpired,
                    updatedAt: now,
                    localFallback: nil
                )
            }
            if http.statusCode == 429 {
                let retryHeader = http.value(forHTTPHeaderField: "Retry-After")
                let retrySeconds = min(900, max(60, Double(retryHeader ?? "") ?? 180))
                lock.withLock {
                    rateLimitBackoffUntil = now.addingTimeInterval(retrySeconds)
                }
                return QuotaProviderSnapshot(
                    id: .claude,
                    planLabel: planLabel,
                    state: .unavailable,
                    updatedAt: now,
                    localFallback: nil
                )
            }
            guard http.statusCode == 200,
                  let snapshot = Self.parseOAuthUsage(
                      data,
                      subscriptionType: cred.subscriptionType,
                      now: now
                  ) else {
                return QuotaProviderSnapshot(
                    id: .claude,
                    planLabel: planLabel,
                    state: .unavailable,
                    updatedAt: now,
                    localFallback: nil
                )
            }
            return snapshot
        } catch {
            return QuotaProviderSnapshot(
                id: .claude,
                planLabel: planLabel,
                state: .unavailable,
                updatedAt: now,
                localFallback: nil
            )
        }
    }

    // MARK: Pure Parser

    static func parseOAuthUsage(
        _ data: Data,
        subscriptionType: String?,
        now: Date
    ) -> QuotaProviderSnapshot? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }

        let planLabel = QuotaHTTP.normalizePlanName(subscriptionType)
        var windows: [QuotaWindow] = []

        func appendWindow(key: String, id: String, label: String, isPrimary: Bool) {
            guard let dict = root[key] as? [String: Any],
                  let utilization = QuotaHTTP.doubleValue(dict["utilization"]) else {
                return
            }
            let resetsAt = QuotaHTTP.dateFromTimestamp(dict["resets_at"])
            windows.append(QuotaWindow(
                id: id,
                label: label,
                usedPercent: utilization,
                resetsAt: resetsAt,
                isPrimary: isPrimary
            ))
        }

        appendWindow(key: "five_hour", id: "claude-5h", label: String(localized: "5-Hour Session"), isPrimary: true)
        appendWindow(key: "seven_day", id: "claude-7d", label: String(localized: "7-Day Weekly"), isPrimary: windows.isEmpty)
        appendWindow(key: "seven_day_sonnet", id: "claude-7d-sonnet", label: String(localized: "7-Day Sonnet"), isPrimary: false)
        appendWindow(key: "seven_day_opus", id: "claude-7d-opus", label: String(localized: "7-Day Opus"), isPrimary: false)

        var extraUsage: QuotaExtraUsage?
        if let extra = root["extra_usage"] as? [String: Any],
           QuotaHTTP.boolValue(extra["is_enabled"]) == true {
            let usedCredits = QuotaHTTP.doubleValue(extra["used_credits"]) ?? 0
            let monthlyLimit = QuotaHTTP.doubleValue(extra["monthly_limit"])
            let utilization = QuotaHTTP.doubleValue(extra["utilization"])
            let summary: String
            if let monthlyLimit, monthlyLimit > 0 {
                summary = "\(QuotaFormatting.formatCentsUSD(usedCredits)) / \(QuotaFormatting.formatCentsUSD(monthlyLimit))"
            } else {
                summary = QuotaFormatting.formatCentsUSD(usedCredits)
            }
            extraUsage = QuotaExtraUsage(
                label: String(localized: "Extra Usage"),
                isEnabled: true,
                summaryText: summary,
                usedPercent: utilization
            )
        }

        guard !windows.isEmpty else { return nil }
        return QuotaProviderSnapshot(
            id: .claude,
            planLabel: planLabel,
            state: .available(windows: windows, extra: extraUsage, freshness: .live),
            updatedAt: now,
            localFallback: nil
        )
    }
}

// MARK: - Antigravity (`agy`) Quota Provider

struct AgyQuotaProvider: QuotaProviderFetcher {
    let id: QuotaProviderID = .agy

    func fetch(now: Date) async -> QuotaProviderSnapshot {
        guard let binary = ALAgentCatalog.resolveBinary(ALAgentCatalog.agy) else {
            return QuotaProviderSnapshot(
                id: .agy,
                planLabel: nil,
                state: .notConfigured,
                updatedAt: now,
                localFallback: nil
            )
        }

        let outputData: Data? = await Task.detached(priority: .utility) {
            Self.runUsageCommand(binary: binary, timeoutSeconds: 8)
        }.value

        if let outputData, let snapshot = Self.parseUsageJSON(data: outputData, now: now) {
            return snapshot
        }

        return QuotaProviderSnapshot(
            id: .agy,
            planLabel: nil,
            state: .unavailable,
            updatedAt: now,
            localFallback: nil
        )
    }

    private static func runUsageCommand(binary: String, timeoutSeconds: TimeInterval) -> Data? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: binary)
        process.arguments = ["usage", "--json"]
        process.environment = ALAgentCatalog.childEnvironment()
        process.standardInput = FileHandle.nullDevice

        let stdout = Pipe()
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice

        do {
            try process.run()
        } catch {
            return nil
        }

        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        timer.schedule(deadline: .now() + timeoutSeconds)
        timer.setEventHandler {
            if process.isRunning { process.terminate() }
        }
        timer.resume()
        defer { timer.cancel() }

        let data = stdout.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0, !data.isEmpty else { return nil }
        return data
    }

    static func parseUsageJSON(data: Data, now: Date) -> QuotaProviderSnapshot? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let command = root["command"] as? [String: Any],
              let payload = command["data"] as? [String: Any],
              let groups = payload["groups"] as? [[String: Any]] else {
            return nil
        }

        var windows: [QuotaWindow] = []
        for (groupIndex, group) in groups.enumerated() {
            let groupName = (group["name"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard let rawBuckets = group["buckets"] as? [[String: Any]] else { continue }
            // Order 5h window before weekly within each model group.
            let sortedBuckets = rawBuckets.sorted { lhs, rhs in
                let lhsWindow = (lhs["window"] as? String ?? "").lowercased()
                let rhsWindow = (rhs["window"] as? String ?? "").lowercased()
                if lhsWindow == rhsWindow { return false }
                return lhsWindow == "5h"
            }

            for bucket in sortedBuckets {
                guard let remainingFraction = QuotaHTTP.doubleValue(bucket["remaining_fraction"]) else {
                    continue
                }
                let usedPercent = min(100, max(0, (1.0 - remainingFraction) * 100.0))
                let bucketID = (bucket["id"] as? String) ?? "agy-\(groupIndex)-\(windows.count)"
                let windowKind = (bucket["window"] as? String ?? "").lowercased()
                let windowLabel: String
                switch windowKind {
                case "5h":
                    windowLabel = String(localized: "5-Hour Session")
                case "weekly":
                    windowLabel = String(localized: "7-Day Weekly")
                default:
                    windowLabel = (bucket["name"] as? String) ?? windowKind
                }
                let label = groupName.isEmpty ? windowLabel : "\(groupName) · \(windowLabel)"
                let resetsAt = QuotaHTTP.dateFromTimestamp(bucket["reset_time"])
                windows.append(QuotaWindow(
                    id: bucketID,
                    label: label,
                    usedPercent: usedPercent,
                    resetsAt: resetsAt,
                    isPrimary: windows.isEmpty
                ))
            }
        }

        guard !windows.isEmpty else { return nil }
        return QuotaProviderSnapshot(
            id: .agy,
            planLabel: nil,
            state: .available(windows: windows, extra: nil, freshness: .live),
            updatedAt: now,
            localFallback: nil
        )
    }
}
#endif
