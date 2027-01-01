#if os(macOS)
import AdeckHUD
import SwiftUI

/// Pure, compact timestamp & elapsed-duration formatting for sidebar Bot rows.
@MainActor
enum AdeckDaemonRailTimestampFormatter {
    private static let isoFractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    private static let isoStandard: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    private static let time24Formatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "HH:mm"
        return f
    }()

    private static let monthDayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "MM/dd"
        return f
    }()

    private static let yearMonthFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yy/MM"
        return f
    }()

    private static let fullTooltipFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f
    }()

    static func parseDate(_ raw: String?) -> Date? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        return isoFractional.date(from: raw) ?? isoStandard.date(from: raw)
    }

    /// Formats a session execution timestamp into a compact, fixed-column label:
    /// - Today: `HH:mm` (e.g. `09:00`)
    /// - Yesterday: localized short label (`昨天` / `Yest.`)
    /// - Within 180 days (or same year): `MM/dd` (e.g. `12/26`)
    /// - Older: `yy/MM` (e.g. `25/06`)
    static func compactTimestamp(
        for raw: String?,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> String? {
        guard let date = parseDate(raw) else { return nil }
        return compactTimestamp(for: date, now: now, calendar: calendar)
    }

    static func compactTimestamp(
        for date: Date,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> String {
        if calendar.isDate(date, inSameDayAs: now) {
            time24Formatter.timeZone = calendar.timeZone
            return time24Formatter.string(from: date)
        }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now),
           calendar.isDate(date, inSameDayAs: yesterday) {
            return String(localized: "Yest.")
        }
        let ageSeconds = now.timeIntervalSince(date)
        let sameYear = calendar.component(.year, from: date) == calendar.component(.year, from: now)
        if sameYear || (ageSeconds >= 0 && ageSeconds < 180 * 86_400) {
            monthDayFormatter.timeZone = calendar.timeZone
            return monthDayFormatter.string(from: date)
        }
        yearMonthFormatter.timeZone = calendar.timeZone
        return yearMonthFormatter.string(from: date)
    }

    static func fullTooltipTimestamp(
        for raw: String?,
        timeZone: TimeZone = .current
    ) -> String? {
        guard let date = parseDate(raw) else { return nil }
        fullTooltipFormatter.timeZone = timeZone
        return fullTooltipFormatter.string(from: date)
    }

    /// Formats a live running session's elapsed time (`mm:ss` under 1 hour, `Xh XXm` under 24 hours).
    /// Returns `nil` when the timestamp is older than 24 hours so callers fall back to `compactTimestamp`.
    static func elapsedDuration(
        since startDate: Date,
        now: Date = Date()
    ) -> String? {
        let delta = max(0, Int(now.timeIntervalSince(startDate)))
        guard delta < 86_400 else { return nil }
        if delta < 3600 {
            let minutes = delta / 60
            let seconds = delta % 60
            return String(format: "%02d:%02d", minutes, seconds)
        }
        let hours = delta / 3600
        let minutes = (delta % 3600) / 60
        return String(format: "%dh %02dm", hours, minutes)
    }
}

/// Restrained channel glyph shown inline beside a Bot title in the expanded rail
/// without capsule clutter. Only displays an alert dot when the channel reports an error.
struct RailChannelMiniIcon: View {
    let channel: AdeckDaemonChannel

    private var tint: Color {
        AdeckDaemonBotVisualStyle.channelColor(for: channel.kind)
    }

    private var hasError: Bool {
        let lowered = channel.status.lowercased()
        return channel.enabled && (lowered.hasPrefix("error:") || lowered.contains("error"))
    }

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Image(systemName: AdeckDaemonBotVisualStyle.channelIcon(for: channel.kind))
                .font(.system(size: 9.5, weight: .medium))
                .foregroundStyle(channel.enabled ? tint.opacity(0.84) : Color.secondary.opacity(0.42))

            if hasError {
                Circle()
                    .fill(TabRailAdaptiveColor.waitingOrangeColor)
                    .frame(width: 4, height: 4)
                    .offset(x: 1.5, y: -1.5)
            }
        }
        .help("\(AdeckDaemonBotVisualStyle.channelShortTitle(for: channel.kind)): \(channel.displayBotName) (\(channel.status))")
    }
}

/// Subtle footer link at the bottom of an expanded Bot's visible sessions list
/// that drills into the Level-2 Session History page scoped to that Bot.
struct RailMoreSessionsButton: View {
    let totalCount: Int
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 3) {
                Text(String(format: String(localized: "All %lld sessions"), Int64(totalCount)))
                    .font(.system(size: 10.5))
                    .monospacedDigit()
                Image(systemName: "chevron.right")
                    .font(.system(size: 8, weight: .semibold))
            }
            .foregroundStyle(isHovered ? Color.primary.opacity(0.85) : Color.secondary.opacity(0.75))
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 5.5, style: .continuous)
                    .fill(isHovered ? Color.primary.opacity(0.05) : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }
}

/// Live 1Hz elapsed clock mounted only for actively running Bot session rows.
struct RailRunningElapsedLabel: View {
    let startDate: Date
    let fallbackText: String?

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1.0)) { context in
            if let text = AdeckDaemonRailTimestampFormatter.elapsedDuration(
                since: startDate,
                now: context.date
            ) ?? fallbackText {
                Text(text)
                    .font(.system(size: 10, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(TabRailAdaptiveColor.runningGreenColor)
                    .fixedSize(horizontal: true, vertical: false)
            }
        }
    }
}

/// Pure-SwiftUI spinning arc indicator used in frequently toggled rail rows.
///
/// Avoids AppKit `NSProgressIndicator` (`ProgressView`), whose repeated
/// mount/unmount cycles leak `NSKeyValueDependency` entries on macOS 26/27,
/// and drives rotation from a stateless `TimelineView` phase instead of
/// `withAnimation(.repeatForever)` so repeated appear/disappear or hover
/// cycles can never stack additive rotation animations and accelerate.
struct RailActivitySpinnerView: View {
    static let spinCycleSeconds: TimeInterval = 0.85

    static func angleDegrees(at time: TimeInterval) -> Double {
        let phase = time.truncatingRemainder(dividingBy: spinCycleSeconds)
        let normalized = (phase >= 0 ? phase : phase + spinCycleSeconds) / spinCycleSeconds
        return normalized * 360.0
    }

    let diameter: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 60.0, paused: reduceMotion)) { context in
            let degrees = reduceMotion ? 0 : Self.angleDegrees(at: context.date.timeIntervalSinceReferenceDate)
            Circle()
                .trim(from: 0.08, to: 0.78)
                .stroke(
                    Color.secondary.opacity(0.8),
                    style: StrokeStyle(lineWidth: 1.5, lineCap: .round)
                )
                .frame(width: diameter, height: diameter)
                .rotationEffect(.degrees(degrees), anchor: .center)
                .transaction { $0.animation = nil }
        }
        .accessibilityHidden(true)
    }
}

#endif
