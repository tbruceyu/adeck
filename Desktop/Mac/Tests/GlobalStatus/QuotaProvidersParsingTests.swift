import AdeckHUD
import Foundation
import SwiftUI
import Testing
@testable import Adeck

@Suite("QuotaProvidersParsing")
struct QuotaProvidersParsingTests {
    @Test("Cursor usage-summary parses Enterprise overall pool and billing cycle end")
    func cursorEnterpriseUsageSummary() throws {
        let json = """
        {
          "billingCycleStart": "2026-12-01T00:00:00.000Z",
          "billingCycleEnd": "2027-01-01T00:00:00.000Z",
          "membershipType": "enterprise",
          "limitType": "team",
          "isUnlimited": false,
          "individualUsage": {
            "overall": {
              "enabled": true,
              "used": 55965,
              "limit": 150000,
              "remaining": 94035
            }
          },
          "teamUsage": {
            "onDemand": {
              "enabled": true,
              "used": 474256427,
              "limit": 1025865000,
              "remaining": 551608573
            }
          }
        }
        """
        let now = Date(timeIntervalSince1970: 1_796_900_000)
        let snapshot = try #require(
            CursorQuotaProvider.parseUsageSummary(Data(json.utf8), now: now)
        )

        #expect(snapshot.id == .cursor)
        #expect(snapshot.planLabel == "Enterprise")
        let primary = try #require(snapshot.primaryWindow)
        #expect(abs(primary.usedPercent - 37.31) < 0.05)
        #expect(primary.formattedPercent(for: .used) == "37%")
        #expect(primary.formattedPercent(for: .remaining) == "63%")
        #expect(primary.resetsAt != nil)
        #expect(snapshot.extraUsage?.isEnabled == true)
    }

    @Test("Cursor Connect RPC uses includedSpend rather than bonus-inflated totalSpend")
    func cursorConnectRPCExcludesBonusSpend() throws {
        let usageJSON = """
        {
          "billingCycleEnd": "1798761600000",
          "planUsage": {
            "totalSpend": 9500,
            "includedSpend": 3500,
            "bonusSpend": 6000,
            "limit": 7000,
            "autoPercentUsed": 20,
            "apiPercentUsed": 65
          }
        }
        """
        let planJSON = """
        {
          "planInfo": {
            "planName": "Pro+",
            "billingCycleEnd": "1798761600000"
          }
        }
        """
        let now = Date(timeIntervalSince1970: 1_796_900_000)
        let snapshot = try #require(
            CursorQuotaProvider.parseConnectUsage(
                Data(usageJSON.utf8),
                planData: Data(planJSON.utf8),
                now: now
            )
        )

        #expect(snapshot.planLabel == "Pro+")
        let primary = try #require(snapshot.primaryWindow)
        #expect(abs(primary.usedPercent - 50.0) < 0.01)
        #expect(snapshot.secondaryWindows.count == 2)
    }

    @Test("JWT subject decoder extracts user ID and strips Auth0 prefix")
    func jwtSubjectExtraction() {
        let payload = #"{"sub":"auth0|user_01TESTUSER","exp":1900000000}"#
        let encodedPayload = Data(payload.utf8)
            .base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        let token = "eyJhbGciOiJIUzI1NiJ9.\(encodedPayload).signature"

        #expect(QuotaCredentialReader.extractJWTSubjectID(from: token) == "user_01TESTUSER")
        #expect(QuotaCredentialReader.extractJWTSubjectID(from: "not-a-jwt") == nil)
    }

    @Test("Codex app-server rateLimits payload parses primary, secondary, and plan")
    func codexAppServerRateLimitsParsing() throws {
        let rateLimitsResult: [String: Any] = [
            "rateLimits": [
                "limitId": "codex",
                "planType": "plus",
                "primary": [
                    "usedPercent": 14,
                    "windowDurationMins": 300,
                    "resetsAt": 1_799_475_401,
                ],
                "secondary": [
                    "usedPercent": 42,
                    "windowDurationMins": 10_080,
                    "resetsAt": 1_799_900_000,
                ],
                "credits": [
                    "hasCredits": true,
                    "unlimited": false,
                    "balance": "$12.50",
                ],
            ],
        ]
        let now = Date(timeIntervalSince1970: 1_796_900_000)
        let snapshot = try #require(
            CodexQuotaProvider.parseAppServerRateLimits(
                rateLimitsResult: rateLimitsResult,
                accountResult: nil,
                now: now
            )
        )

        #expect(snapshot.id == .codex)
        #expect(snapshot.planLabel == "Plus")
        #expect(snapshot.primaryWindow?.usedPercent == 14)
        #expect(snapshot.secondaryWindows.first?.usedPercent == 42)
        #expect(snapshot.extraUsage?.summaryText == "$12.50")
    }

    @Test("Codex rollout JSONL fallback reads most recent token_count rate_limits")
    func codexRolloutFallbackParsing() throws {
        let jsonl = """
        {"timestamp":"2026-12-10T01:00:00Z","type":"event_msg","payload":{"type":"token_count","rate_limits":{"plan_type":"free","primary":{"used_percent":10,"window_minutes":43200,"resets_at":1799475401}}}}
        {"timestamp":"2026-12-10T02:00:00Z","type":"event_msg","payload":{"type":"token_count","rate_limits":{"plan_type":"free","primary":{"used_percent":25,"window_minutes":43200,"resets_at":1799475401}}}}
        """
        let now = Date(timeIntervalSince1970: 1_796_900_000)
        let snapshot = try #require(
            CodexQuotaProvider.parseRolloutJSONL(jsonl, fallbackDate: now, now: now)
        )

        #expect(snapshot.planLabel == "Free")
        #expect(snapshot.primaryWindow?.usedPercent == 25)
        if case .cached = snapshot.freshness {
            #expect(true)
        } else {
            Issue.record("Expected cached freshness for rollout fallback")
        }
    }

    @Test("Claude OAuth usage payload parses 5h, 7d, model windows, and extra usage")
    func claudeOAuthUsageParsing() throws {
        let json = """
        {
          "five_hour": { "utilization": 28.5, "resets_at": "2026-12-10T18:00:00Z" },
          "seven_day": { "utilization": 64.0, "resets_at": "2026-12-16T00:00:00Z" },
          "seven_day_sonnet": { "utilization": 40.0, "resets_at": "2026-12-16T00:00:00Z" },
          "seven_day_opus": null,
          "extra_usage": {
            "is_enabled": true,
            "monthly_limit": 5000,
            "used_credits": 1250,
            "utilization": 25.0
          }
        }
        """
        let now = Date(timeIntervalSince1970: 1_796_900_000)
        let snapshot = try #require(
            ClaudeQuotaProvider.parseOAuthUsage(Data(json.utf8), subscriptionType: "max", now: now)
        )

        #expect(snapshot.id == .claude)
        #expect(snapshot.planLabel == "Max")
        #expect(snapshot.primaryWindow?.usedPercent == 28.5)
        #expect(snapshot.secondaryWindows.count == 2)
        #expect(snapshot.extraUsage?.isEnabled == true)
        #expect(snapshot.extraUsage?.usedPercent == 25.0)
    }

    @Test("Claude credentials JSON normalizes millisecond expiresAt timestamps")
    func claudeCredentialsNormalization() throws {
        let json = """
        {
          "claudeAiOauth": {
            "accessToken": "sk-ant-test-token",
            "expiresAt": 1796900000000,
            "subscriptionType": "pro",
            "rateLimitTier": "default_claude_ai"
          }
        }
        """
        let cred = try #require(QuotaCredentialReader.parseClaudeCredentialsJSON(Data(json.utf8)))
        #expect(cred.accessToken == "sk-ant-test-token")
        #expect(cred.subscriptionType == "pro")
        #expect(cred.expiresAt == Date(timeIntervalSince1970: 1_796_900_000))
    }

    @Test("titlebar summary picks highest-utilization available provider")
    func titlebarSummarySelection() throws {
        let now = Date()
        let codex = QuotaProviderSnapshot(
            id: .codex,
            planLabel: "Free",
            state: .available(
                windows: [QuotaWindow(id: "p", label: "Monthly", usedPercent: 0, isPrimary: true)],
                extra: nil,
                freshness: .live
            ),
            updatedAt: now,
            localFallback: nil
        )
        let cursor = QuotaProviderSnapshot(
            id: .cursor,
            planLabel: "Enterprise",
            state: .available(
                windows: [QuotaWindow(id: "p", label: "Included", usedPercent: 37.3, isPrimary: true)],
                extra: nil,
                freshness: .live
            ),
            updatedAt: now,
            localFallback: nil
        )
        let claude = QuotaProviderSnapshot(
            id: .claude,
            planLabel: "Pro",
            state: .sessionExpired,
            updatedAt: now,
            localFallback: nil
        )

        let selected = try #require(QuotaFormatting.selectTitlebarSummary(from: [codex, cursor, claude]))
        #expect(selected.provider == .cursor)
        #expect(selected.window.formattedPercent(for: .used) == "37%")

        // When the focused terminal runs Codex, the titlebar capsule follows Codex
        // even though Cursor has higher utilization.
        let focusedCodex = try #require(
            QuotaFormatting.selectTitlebarSummary(from: [codex, cursor, claude], preferredProvider: .codex)
        )
        #expect(focusedCodex.provider == .codex)
        #expect(focusedCodex.window.formattedPercent(for: .used) == "14%")

        // When the focused provider is unavailable / sessionExpired, fall back to
        // the highest-utilization live provider instead of going blank.
        let fallback = try #require(
            QuotaFormatting.selectTitlebarSummary(from: [codex, cursor, claude], preferredProvider: .claude)
        )
        #expect(fallback.provider == .cursor)

        // Popover list places the focused available provider first.
        let sorted = QuotaFormatting.sortSnapshots(
            [codex, cursor, claude],
            metricMode: .used,
            preferredProvider: .codex
        )
        #expect(sorted.map(\.id) == [.codex, .cursor, .claude])
    }

    @Test("QuotaProviderID maps canonical and aliased agent sources")
    func agentSourceToQuotaProviderMapping() {
        #expect(QuotaProviderID.from(agentSource: "google-antigravity") == .agy)
        #expect(QuotaProviderID.from(agentSource: "agy") == .agy)
        #expect(QuotaProviderID.from(agentSource: "antigravity-cli") == .agy)
        #expect(QuotaProviderID.from(agentSource: "claude") == .claude)
        #expect(QuotaProviderID.from(agentSource: "claude-code") == .claude)
        #expect(QuotaProviderID.from(agentSource: "codex") == .codex)
        #expect(QuotaProviderID.from(agentSource: "cursor-agent") == .cursor)
        #expect(QuotaProviderID.from(agentSource: "gemini") == nil)
        #expect(QuotaProviderID.from(agentSource: nil) == nil)
    }

    @Test("Antigravity usage JSON parses 5h and weekly buckets")
    func agyUsageParsing() throws {
        let json = """
        {
          "status": "SUCCESS",
          "command": {
            "name": "usage",
            "data": {
              "groups": [
                {
                  "name": "Gemini Models",
                  "buckets": [
                    {
                      "id": "gemini-weekly",
                      "name": "Weekly Limit Remaining",
                      "window": "weekly",
                      "remaining_fraction": 0.85,
                      "reset_time": "2026-12-16T17:45:33Z"
                    },
                    {
                      "id": "gemini-5h",
                      "name": "Five Hour Limit Remaining",
                      "window": "5h",
                      "remaining_fraction": 0.70,
                      "reset_time": "2026-12-10T13:45:33Z"
                    }
                  ]
                }
              ]
            }
          }
        }
        """
        let snapshot = try #require(AgyQuotaProvider.parseUsageJSON(data: Data(json.utf8), now: Date()))
        #expect(snapshot.id == .agy)
        #expect(snapshot.primaryWindow?.id == "gemini-5h")
        #expect(Int((snapshot.primaryWindow?.usedPercent ?? 0).rounded()) == 30)
        #expect(snapshot.secondaryWindows.count == 1)
        #expect(snapshot.secondaryWindows.first?.id == "gemini-weekly")
        #expect(Int((snapshot.secondaryWindows.first?.usedPercent ?? 0).rounded()) == 15)
    }

    @Test("Quota progress bar uses AdeckHighlight accent below warning thresholds")
    func quotaProgressBarColorUsesBrandAccentBelowWarningThresholds() {
        #expect(GlobalStatusPopoverView.quotaBarColor(usedPercent: 0) == AdeckHighlight.accent)
        #expect(GlobalStatusPopoverView.quotaBarColor(usedPercent: 12) == AdeckHighlight.accent)
        #expect(GlobalStatusPopoverView.quotaBarColor(usedPercent: 74.9) == AdeckHighlight.accent)
        #expect(GlobalStatusPopoverView.quotaBarColor(usedPercent: 75) == .orange)
        #expect(GlobalStatusPopoverView.quotaBarColor(usedPercent: 89.9) == .orange)
        #expect(GlobalStatusPopoverView.quotaBarColor(usedPercent: 90) == .red)
        #expect(GlobalStatusPopoverView.quotaBarColor(usedPercent: 100) == .red)
    }
}
