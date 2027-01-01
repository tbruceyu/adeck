import Foundation

/// Unit, date, currency, radix/base, Unix timestamp, timezone, and color
/// evaluation layered on top of `ALCalculator`. All regexes and formatters are
/// compiled once so keystroke evaluation stays allocation-light.
enum QPCalcPlus {
    static func evaluate(_ raw: String) -> ALCalculator.Result? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if let base = evaluateBaseConversion(text) { return base }
        if let color = evaluateColor(text) { return color }
        if let ts = evaluateUnixTimestamp(text) { return ts }
        if let tz = evaluateTimezone(text) { return tz }
        if let unit = evaluateUnit(text) { return unit }
        if let date = evaluateDate(text) { return date }
        if let money = evaluateCurrency(text) { return money }
        return nil
    }

    // MARK: - Cached regexes & formatters

    private static let unitRegex = try? NSRegularExpression(
        pattern: #"^\s*([+-]?\d+(?:\.\d+)?)\s*([A-Za-z°]+)\s*(?:to|in|as|->|→)\s*([A-Za-z°]+)\s*$"#,
        options: [.caseInsensitive]
    )
    private static let inDurationRegex = try? NSRegularExpression(
        pattern: #"^in\s+(\d+(?:\.\d+)?)\s+(day|days|hour|hours|minute|minutes|week|weeks)$"#,
        options: [.caseInsensitive]
    )
    private static let suffixCurrencyRegex = try? NSRegularExpression(
        pattern: #"^\s*([+-]?\d+(?:\.\d+)?)\s*([A-Za-z$€£¥]+)\s*(?:to|in|->|→)\s*([A-Za-z$€£¥]+)\s*$"#,
        options: [.caseInsensitive]
    )
    private static let prefixCurrencyRegex = try? NSRegularExpression(
        pattern: #"^\s*([$€£¥])\s*([+-]?\d+(?:\.\d+)?)\s*(?:to|in|->|→)\s*([A-Za-z$€£¥]+)\s*$"#,
        options: [.caseInsensitive]
    )
    private static let baseRegex = try? NSRegularExpression(
        pattern: #"^\s*(0x[0-9a-f]+|0b[01]+|0o[0-7]+|\d+)\s*(?:to|in|->|→)\s*(hex|dec|decimal|bin|binary|oct|octal)\s*$"#,
        options: [.caseInsensitive]
    )
    private static let unixTimestampRegex = try? NSRegularExpression(
        pattern: #"^\s*(\d{10}|\d{13})\s*$"#
    )
    private static let hexColorRegex = try? NSRegularExpression(
        pattern: #"^\s*#([0-9a-f]{6}|[0-9a-f]{3})\s*(?:(?:to|in|->|→)\s*(rgb|hsl))?\s*$"#,
        options: [.caseInsensitive]
    )
    private static let rgbColorRegex = try? NSRegularExpression(
        pattern: #"^\s*rgb\(\s*(\d{1,3})\s*,\s*(\d{1,3})\s*,\s*(\d{1,3})\s*\)\s*(?:(?:to|in|->|→)\s*(hex|hsl))?\s*$"#,
        options: [.caseInsensitive]
    )
    private static let hslColorRegex = try? NSRegularExpression(
        pattern: #"^\s*hsl\(\s*(\d{1,3}(?:\.\d+)?)\s*,\s*(\d{1,3}(?:\.\d+)?)%\s*,\s*(\d{1,3}(?:\.\d+)?)%\s*\)\s*(?:(?:to|in|->|→)\s*(hex|rgb))?\s*$"#,
        options: [.caseInsensitive]
    )
    private static let tzNowRegex = try? NSRegularExpression(
        pattern: #"^\s*(?:now|time)\s+in\s+([A-Za-z_ /]+)\s*$"#,
        options: [.caseInsensitive]
    )
    private static let tzConvertRegex = try? NSRegularExpression(
        pattern: #"^\s*(\d{1,2})(?::(\d{2}))?\s*(am|pm)?\s+([A-Za-z_]+)\s*(?:to|in|->|→)\s*([A-Za-z_ /]+)\s*$"#,
        options: [.caseInsensitive]
    )
    private static let isoDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()
    private static let looseDateFormatters: [DateFormatter] = {
        ["d MMM", "d MMMM", "MMM d", "MMMM d", "M/d", "M-d"].map { format in
            let f = DateFormatter()
            f.locale = Locale.current
            f.dateFormat = format
            return f
        }
    }()

    // MARK: - Base / Radix Conversion

    private static func evaluateBaseConversion(_ text: String) -> ALCalculator.Result? {
        let ns = text as NSString
        guard let m = baseRegex?.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)),
              m.numberOfRanges == 3
        else { return nil }
        let rawNum = ns.substring(with: m.range(at: 1)).lowercased()
        let target = ns.substring(with: m.range(at: 2)).lowercased()
        let parsed: Int64?
        if rawNum.hasPrefix("0x") {
            parsed = Int64(rawNum.dropFirst(2), radix: 16)
        } else if rawNum.hasPrefix("0b") {
            parsed = Int64(rawNum.dropFirst(2), radix: 2)
        } else if rawNum.hasPrefix("0o") {
            parsed = Int64(rawNum.dropFirst(2), radix: 8)
        } else {
            parsed = Int64(rawNum, radix: 10)
        }
        guard let value = parsed else { return nil }
        let display: String
        switch target {
        case "hex": display = "0x" + String(value, radix: 16, uppercase: true)
        case "bin", "binary": display = "0b" + String(value, radix: 2)
        case "oct", "octal": display = "0o" + String(value, radix: 8)
        default: display = String(value)
        }
        return ALCalculator.Result(
            expression: text,
            value: Double(value),
            display: display,
            operationLabel: String(localized: "Base Conversion")
        )
    }

    // MARK: - Unix Timestamp

    private static func evaluateUnixTimestamp(_ text: String) -> ALCalculator.Result? {
        let ns = text as NSString
        guard let m = unixTimestampRegex?.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)),
              let raw = Double(ns.substring(with: m.range(at: 1)))
        else { return nil }
        let seconds = ns.substring(with: m.range(at: 1)).count == 13 ? raw / 1000.0 : raw
        // Plausible modern Unix epoch range: 2001-09-09 through 2038-05-18.
        guard seconds >= 1_000_000_000, seconds <= 2_200_000_000 else { return nil }
        let date = Date(timeIntervalSince1970: seconds)
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = .current
        f.dateFormat = "yyyy-MM-dd HH:mm:ss zzz"
        return ALCalculator.Result(
            expression: text,
            value: seconds,
            display: f.string(from: date),
            operationLabel: String(localized: "Timestamp")
        )
    }

    // MARK: - Color Conversion

    private static func evaluateColor(_ text: String) -> ALCalculator.Result? {
        let ns = text as NSString
        let range = NSRange(location: 0, length: ns.length)
        if let m = hexColorRegex?.firstMatch(in: text, range: range),
           m.numberOfRanges == 3 {
            let rawHex = ns.substring(with: m.range(at: 1))
            let hex = rawHex.count == 3
                ? rawHex.map { "\($0)\($0)" }.joined()
                : rawHex
            guard let rgb = Int(hex, radix: 16) else { return nil }
            let r = (rgb >> 16) & 0xFF
            let g = (rgb >> 8) & 0xFF
            let b = rgb & 0xFF
            let target = m.range(at: 2).location != NSNotFound
                ? ns.substring(with: m.range(at: 2)).lowercased()
                : "rgb"
            let display = target == "hsl" ? formatHSL(r: r, g: g, b: b) : "rgb(\(r), \(g), \(b))"
            return ALCalculator.Result(
                expression: text,
                value: Double(rgb),
                display: display,
                operationLabel: String(localized: "Color")
            )
        }
        if let m = rgbColorRegex?.firstMatch(in: text, range: range),
           m.numberOfRanges == 5,
           let r = Int(ns.substring(with: m.range(at: 1))),
           let g = Int(ns.substring(with: m.range(at: 2))),
           let b = Int(ns.substring(with: m.range(at: 3))),
           (0...255).contains(r), (0...255).contains(g), (0...255).contains(b) {
            let target = m.range(at: 4).location != NSNotFound
                ? ns.substring(with: m.range(at: 4)).lowercased()
                : "hex"
            let display = target == "hsl"
                ? formatHSL(r: r, g: g, b: b)
                : String(format: "#%02X%02X%02X", r, g, b)
            return ALCalculator.Result(
                expression: text,
                value: Double((r << 16) | (g << 8) | b),
                display: display,
                operationLabel: String(localized: "Color")
            )
        }
        if let m = hslColorRegex?.firstMatch(in: text, range: range),
           m.numberOfRanges == 5,
           let h = Double(ns.substring(with: m.range(at: 1))),
           let s = Double(ns.substring(with: m.range(at: 2))),
           let l = Double(ns.substring(with: m.range(at: 3))),
           (0...360).contains(h), (0...100).contains(s), (0...100).contains(l) {
            let (r, g, b) = hslToRGB(h: h, s: s / 100.0, l: l / 100.0)
            let target = m.range(at: 4).location != NSNotFound
                ? ns.substring(with: m.range(at: 4)).lowercased()
                : "hex"
            let display = target == "rgb"
                ? "rgb(\(r), \(g), \(b))"
                : String(format: "#%02X%02X%02X", r, g, b)
            return ALCalculator.Result(
                expression: text,
                value: Double((r << 16) | (g << 8) | b),
                display: display,
                operationLabel: String(localized: "Color")
            )
        }
        return nil
    }

    private static func hslToRGB(h: Double, s: Double, l: Double) -> (Int, Int, Int) {
        let c = (1.0 - abs(2.0 * l - 1.0)) * s
        let hPrime = (h.truncatingRemainder(dividingBy: 360.0)) / 60.0
        let x = c * (1.0 - abs(hPrime.truncatingRemainder(dividingBy: 2.0) - 1.0))
        let (r1, g1, b1): (Double, Double, Double)
        switch hPrime {
        case 0..<1: (r1, g1, b1) = (c, x, 0)
        case 1..<2: (r1, g1, b1) = (x, c, 0)
        case 2..<3: (r1, g1, b1) = (0, c, x)
        case 3..<4: (r1, g1, b1) = (0, x, c)
        case 4..<5: (r1, g1, b1) = (x, 0, c)
        default: (r1, g1, b1) = (c, 0, x)
        }
        let m = l - c / 2.0
        let clamp: (Double) -> Int = { Int(max(0, min(255, ($0 * 255.0).rounded()))) }
        return (clamp(r1 + m), clamp(g1 + m), clamp(b1 + m))
    }

    private static func formatHSL(r: Int, g: Int, b: Int) -> String {
        let rf = Double(r) / 255.0
        let gf = Double(g) / 255.0
        let bf = Double(b) / 255.0
        let maxV = max(rf, gf, bf)
        let minV = min(rf, gf, bf)
        let delta = maxV - minV
        let l = (maxV + minV) / 2.0
        var h = 0.0
        let s = delta == 0 ? 0.0 : delta / (1.0 - abs(2.0 * l - 1.0))
        if delta != 0 {
            if maxV == rf {
                h = 60.0 * (((gf - bf) / delta).truncatingRemainder(dividingBy: 6.0))
            } else if maxV == gf {
                h = 60.0 * (((bf - rf) / delta) + 2.0)
            } else {
                h = 60.0 * (((rf - gf) / delta) + 4.0)
            }
            if h < 0 { h += 360.0 }
        }
        return "hsl(\(Int(h.rounded())), \(Int((s * 100).rounded()))%, \(Int((l * 100).rounded()))%)"
    }

    // MARK: - Timezone Conversion

    private static let cityTimeZones: [String: String] = [
        "utc": "UTC", "gmt": "GMT",
        "pst": "America/Los_Angeles", "pdt": "America/Los_Angeles", "pt": "America/Los_Angeles",
        "sf": "America/Los_Angeles", "la": "America/Los_Angeles", "seattle": "America/Los_Angeles",
        "est": "America/New_York", "edt": "America/New_York", "et": "America/New_York",
        "nyc": "America/New_York", "new york": "America/New_York",
        "cst": "Asia/Shanghai", "beijing": "Asia/Shanghai", "shanghai": "Asia/Shanghai",
        "china": "Asia/Shanghai", "hk": "Asia/Hong_Kong", "hong kong": "Asia/Hong_Kong",
        "taipei": "Asia/Taipei", "singapore": "Asia/Singapore", "sg": "Asia/Singapore",
        "tokyo": "Asia/Tokyo", "jst": "Asia/Tokyo", "seoul": "Asia/Seoul", "kst": "Asia/Seoul",
        "london": "Europe/London", "bst": "Europe/London", "paris": "Europe/Paris",
        "berlin": "Europe/Berlin", "cet": "Europe/Berlin", "sydney": "Australia/Sydney",
    ]

    private static func resolveTimeZone(_ raw: String) -> TimeZone? {
        let key = raw.trimmingCharacters(in: .whitespaces).lowercased()
        if let id = cityTimeZones[key], let tz = TimeZone(identifier: id) { return tz }
        if let tz = TimeZone(abbreviation: key.uppercased()) { return tz }
        return TimeZone(identifier: raw.trimmingCharacters(in: .whitespaces))
    }

    private static func evaluateTimezone(_ text: String) -> ALCalculator.Result? {
        let ns = text as NSString
        let range = NSRange(location: 0, length: ns.length)
        if let m = tzNowRegex?.firstMatch(in: text, range: range),
           m.numberOfRanges == 2,
           let targetTZ = resolveTimeZone(ns.substring(with: m.range(at: 1))) {
            let f = DateFormatter()
            f.timeZone = targetTZ
            f.dateStyle = .medium
            f.timeStyle = .short
            let now = Date()
            return ALCalculator.Result(
                expression: text,
                value: now.timeIntervalSince1970,
                display: f.string(from: now),
                operationLabel: String(localized: "Timezone")
            )
        }
        if let m = tzConvertRegex?.firstMatch(in: text, range: range),
           m.numberOfRanges == 6,
           var hour = Int(ns.substring(with: m.range(at: 1))),
           let fromTZ = resolveTimeZone(ns.substring(with: m.range(at: 4))),
           let toTZ = resolveTimeZone(ns.substring(with: m.range(at: 5))) {
            let minute = m.range(at: 2).location != NSNotFound
                ? (Int(ns.substring(with: m.range(at: 2))) ?? 0)
                : 0
            if m.range(at: 3).location != NSNotFound {
                let ampm = ns.substring(with: m.range(at: 3)).lowercased()
                if ampm == "pm" && hour < 12 { hour += 12 }
                if ampm == "am" && hour == 12 { hour = 0 }
            }
            guard (0...23).contains(hour), (0...59).contains(minute) else { return nil }
            var cal = Calendar(identifier: .gregorian)
            cal.timeZone = fromTZ
            var comps = cal.dateComponents([.year, .month, .day], from: Date())
            comps.hour = hour
            comps.minute = minute
            comps.second = 0
            guard let date = cal.date(from: comps) else { return nil }
            let f = DateFormatter()
            f.timeZone = toTZ
            f.dateFormat = "HH:mm zzz (MMM d)"
            return ALCalculator.Result(
                expression: text,
                value: date.timeIntervalSince1970,
                display: f.string(from: date),
                operationLabel: String(localized: "Timezone")
            )
        }
        return nil
    }

    // MARK: - Units

    private struct Unit {
        let name: String
        let dimension: String
        let toBase: Double
    }

    private static let units: [Unit] = {
        func u(_ names: [String], _ dim: String, _ toBase: Double) -> [Unit] {
            names.map { Unit(name: $0, dimension: dim, toBase: toBase) }
        }
        var all: [Unit] = []
        all += u(["m", "meter", "meters", "metre", "metres"], "length", 1)
        all += u(["km", "kilometer", "kilometers"], "length", 1000)
        all += u(["cm", "centimeter", "centimeters"], "length", 0.01)
        all += u(["mm", "millimeter", "millimeters"], "length", 0.001)
        all += u(["mi", "mile", "miles"], "length", 1609.344)
        all += u(["yd", "yard", "yards"], "length", 0.9144)
        all += u(["ft", "foot", "feet"], "length", 0.3048)
        all += u(["in", "inch", "inches"], "length", 0.0254)
        all += u(["kg", "kilogram", "kilograms"], "mass", 1)
        all += u(["g", "gram", "grams"], "mass", 0.001)
        all += u(["lb", "lbs", "pound", "pounds"], "mass", 0.45359237)
        all += u(["oz", "ounce", "ounces"], "mass", 0.028349523125)
        all += u(["l", "liter", "liters", "litre", "litres"], "volume", 1)
        all += u(["ml", "milliliter", "milliliters"], "volume", 0.001)
        all += u(["gal", "gallon", "gallons"], "volume", 3.785411784)
        all += u(["cup", "cups"], "volume", 0.2365882365)
        all += u(["c", "celsius", "centigrade"], "temp", 0)
        all += u(["f", "fahrenheit"], "temp", 0)
        all += u(["k", "kelvin"], "temp", 0)
        all += u(["s", "sec", "second", "seconds"], "time", 1)
        all += u(["min", "minute", "minutes"], "time", 60)
        all += u(["h", "hr", "hour", "hours"], "time", 3600)
        all += u(["d", "day", "days"], "time", 86400)
        all += u(["b", "byte", "bytes"], "data", 1)
        all += u(["kb", "kib"], "data", 1024)
        all += u(["mb", "mib"], "data", 1024 * 1024)
        all += u(["gb", "gib"], "data", 1024 * 1024 * 1024)
        all += u(["tb", "tib"], "data", 1024 * 1024 * 1024 * 1024)
        return all
    }()

    private static func evaluateUnit(_ text: String) -> ALCalculator.Result? {
        let ns = text as NSString
        guard let m = unitRegex?.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)),
              m.numberOfRanges == 4,
              let value = Double(ns.substring(with: m.range(at: 1)))
        else { return nil }
        let fromName = ns.substring(with: m.range(at: 2)).lowercased()
            .replacingOccurrences(of: "°", with: "")
        let toName = ns.substring(with: m.range(at: 3)).lowercased()
            .replacingOccurrences(of: "°", with: "")
        guard let from = units.first(where: { $0.name == fromName }),
              let to = units.first(where: { $0.name == toName }),
              from.dimension == to.dimension
        else { return nil }

        let converted: Double
        if from.dimension == "temp" {
            converted = convertTemp(value, from: fromName, to: toName)
        } else {
            converted = value * from.toBase / to.toBase
        }
        guard converted.isFinite else { return nil }
        let display = format(converted) + " " + toName
        return ALCalculator.Result(
            expression: text,
            value: converted,
            display: display,
            operationLabel: String(localized: "Unit Conversion")
        )
    }

    private static func convertTemp(_ value: Double, from: String, to: String) -> Double {
        let celsius: Double
        switch from {
        case "f", "fahrenheit": celsius = (value - 32) * 5 / 9
        case "k", "kelvin": celsius = value - 273.15
        default: celsius = value
        }
        switch to {
        case "f", "fahrenheit": return celsius * 9 / 5 + 32
        case "k", "kelvin": return celsius + 273.15
        default: return celsius
        }
    }

    // MARK: - Dates

    private static func evaluateDate(_ text: String) -> ALCalculator.Result? {
        let lower = text.lowercased()
        let now = Date()

        if let days = parseDaysUntil(lower) {
            let display = String(format: String(localized: "%d days"), days)
            return ALCalculator.Result(
                expression: text,
                value: Double(days),
                display: display,
                operationLabel: String(localized: "Date")
            )
        }

        let ns = lower as NSString
        if let m = inDurationRegex?.firstMatch(in: lower, range: NSRange(location: 0, length: ns.length)),
           m.numberOfRanges == 3,
           let amount = Double(ns.substring(with: m.range(at: 1))) {
            let unit = ns.substring(with: m.range(at: 2))
            let secondsPerUnit: TimeInterval
            switch unit {
            case "minute", "minutes": secondsPerUnit = 60
            case "hour", "hours": secondsPerUnit = 3_600
            case "day", "days": secondsPerUnit = 86_400
            case "week", "weeks": secondsPerUnit = 7 * 86_400
            default: return nil
            }
            let date = now.addingTimeInterval(amount * secondsPerUnit)
            let formatted = DateFormatter.localizedString(from: date, dateStyle: .medium, timeStyle: .short)
            return ALCalculator.Result(
                expression: text,
                value: date.timeIntervalSince1970,
                display: formatted,
                operationLabel: String(localized: "Date")
            )
        }
        return nil
    }

    private static func parseDaysUntil(_ lower: String) -> Int? {
        let prefixes = ["days till ", "days until ", "days to ", "day till ", "day until "]
        guard let prefix = prefixes.first(where: { lower.hasPrefix($0) }) else { return nil }
        let rest = String(lower.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
        guard let date = parseLooseDate(rest) else { return nil }
        let start = Calendar.current.startOfDay(for: Date())
        let end = Calendar.current.startOfDay(for: date)
        return Calendar.current.dateComponents([.day], from: start, to: end).day
    }

    private static func parseLooseDate(_ text: String) -> Date? {
        if let d = isoDateFormatter.date(from: text) { return d }
        let year = Calendar.current.component(.year, from: Date())
        for f in looseDateFormatters {
            if let partial = f.date(from: text) {
                var comps = Calendar.current.dateComponents([.month, .day], from: partial)
                comps.year = year
                if let date = Calendar.current.date(from: comps) {
                    if date < Calendar.current.startOfDay(for: Date()) {
                        comps.year = year + 1
                        return Calendar.current.date(from: comps)
                    }
                    return date
                }
            }
        }
        return nil
    }

    // MARK: - Currency

    private static let currencyAliases: [String: String] = [
        "usd": "USD", "$": "USD", "dollar": "USD", "dollars": "USD",
        "eur": "EUR", "€": "EUR", "euro": "EUR", "euros": "EUR",
        "gbp": "GBP", "£": "GBP", "pound": "GBP", "pounds": "GBP",
        "jpy": "JPY", "¥": "JPY", "yen": "JPY",
        "cny": "CNY", "rmb": "CNY", "yuan": "CNY", "cnh": "CNY",
        "hkd": "HKD", "twd": "TWD", "krw": "KRW",
        "aud": "AUD", "cad": "CAD", "chf": "CHF", "sgd": "SGD",
    ]

    private static let fallbackRatesUSD: [String: Double] = [
        "USD": 1, "EUR": 0.92, "GBP": 0.78, "JPY": 150,
        "CNY": 7.2, "HKD": 7.8, "TWD": 32, "KRW": 1350,
        "AUD": 1.52, "CAD": 1.37, "CHF": 0.88, "SGD": 1.34,
    ]

    private static func evaluateCurrency(_ text: String) -> ALCalculator.Result? {
        let ns = text as NSString
        let range = NSRange(location: 0, length: ns.length)
        let amount: Double
        let fromRaw: String
        let toRaw: String

        if let m = prefixCurrencyRegex?.firstMatch(in: text, range: range),
           m.numberOfRanges == 4,
           let parsed = Double(ns.substring(with: m.range(at: 2))) {
            amount = parsed
            fromRaw = ns.substring(with: m.range(at: 1)).lowercased()
            toRaw = ns.substring(with: m.range(at: 3)).lowercased()
        } else if let m = suffixCurrencyRegex?.firstMatch(in: text, range: range),
                  m.numberOfRanges == 4,
                  let parsed = Double(ns.substring(with: m.range(at: 1))) {
            amount = parsed
            fromRaw = ns.substring(with: m.range(at: 2)).lowercased()
            toRaw = ns.substring(with: m.range(at: 3)).lowercased()
        } else {
            return nil
        }

        guard let from = currencyAliases[fromRaw] ?? (fromRaw.count == 3 ? fromRaw.uppercased() : nil),
              let to = currencyAliases[toRaw] ?? (toRaw.count == 3 ? toRaw.uppercased() : nil)
        else { return nil }
        let rates = currentRates()
        guard let fromRate = rates[from], let toRate = rates[to], fromRate > 0 else { return nil }
        let usd = amount / fromRate
        let converted = usd * toRate
        guard converted.isFinite else { return nil }
        let display = format(converted) + " " + to
        return ALCalculator.Result(
            expression: text,
            value: converted,
            display: display,
            operationLabel: String(localized: "Currency")
        )
    }

    private static func currentRates() -> [String: Double] {
        if let stored = UserDefaults.standard.dictionary(forKey: QPKeys.currencyRates) as? [String: Double],
           !stored.isEmpty {
            return stored
        }
        return fallbackRatesUSD
    }

    static func refreshRatesIfNeeded() {
        let last = UserDefaults.standard.object(forKey: QPKeys.currencyRatesAt) as? Date
        if let last, Date().timeIntervalSince(last) < 6 * 60 * 60 { return }
        guard let url = URL(string: "https://open.er-api.com/v6/latest/USD") else { return }
        Task.detached(priority: .utility) {
            guard let (data, _) = try? await URLSession.shared.data(from: url),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let rates = json["rates"] as? [String: Double]
            else { return }
            var merged = fallbackRatesUSD
            for (k, v) in rates { merged[k] = v }
            let snapshot = merged
            await MainActor.run {
                UserDefaults.standard.set(snapshot, forKey: QPKeys.currencyRates)
                UserDefaults.standard.set(Date(), forKey: QPKeys.currencyRatesAt)
            }
        }
    }

    private static func format(_ value: Double) -> String {
        if value == value.rounded(), abs(value) < 1_000_000_000 {
            return String(Int(value.rounded()))
        }
        let f = NumberFormatter()
        f.numberStyle = .decimal
        f.maximumFractionDigits = 6
        f.minimumFractionDigits = 0
        return f.string(from: NSNumber(value: value)) ?? String(value)
    }
}
