import Foundation

/// Lightweight arithmetic evaluator using tokenize -> shunting-yard -> RPN.
/// Avoids `NSExpression` (which throws uncatchable ObjC exceptions on malformed
/// input) and returns nil cleanly for non-math text. Supports arithmetic,
/// percentage syntax (`200 + 15%`, `15% of 200`), constants (`pi`, `e`), and
/// common math functions (`sqrt`, `abs`, `sin`, `cos`, `tan`, `log`, `ln`,
/// `exp`, `round`, `floor`, `ceil`).
enum ALCalculator {
    struct Result: Hashable {
        let expression: String
        let value: Double
        let display: String
        let operationLabel: String
    }

    private static let percentOfRegex = try? NSRegularExpression(
        pattern: #"^\s*([+-]?\d+(?:\.\d+)?)\s*%\s+of\s+([+-]?\d+(?:\.\d+)?)\s*$"#,
        options: [.caseInsensitive]
    )
    private static let addSubPercentRegex = try? NSRegularExpression(
        pattern: #"^\s*([+-]?\d+(?:\.\d+)?)\s*([+-])\s*(\d+(?:\.\d+)?)\s*%\s*$"#
    )

    // MARK: - Public

    static func evaluate(_ raw: String) -> Result? {
        let expression = raw.trimmingCharacters(in: .whitespaces)
        guard !expression.isEmpty else { return nil }

        let normalized = expression
            .replacingOccurrences(of: "×", with: "*")
            .replacingOccurrences(of: "÷", with: "/")
            .replacingOccurrences(of: "−", with: "-")
            .replacingOccurrences(of: ",", with: "")

        if let pct = evaluatePercentPhrase(normalized, original: expression) {
            return pct
        }

        guard let tokens = tokenize(normalized) else { return nil }
        let hasOperatorOrFunc = tokens.contains {
            switch $0 {
            case .op, .function: return true
            default: return false
            }
        }
        let hasNumber = tokens.contains { if case .number = $0 { return true } else { return false } }
        guard hasOperatorOrFunc, hasNumber else { return nil }

        guard let rpn = toRPN(tokens), let value = evalRPN(rpn), value.isFinite else { return nil }
        return Result(
            expression: expression,
            value: value,
            display: format(value),
            operationLabel: operationLabel(tokens)
        )
    }

    private static func evaluatePercentPhrase(_ normalized: String, original: String) -> Result? {
        let ns = normalized as NSString
        let fullRange = NSRange(location: 0, length: ns.length)
        if let m = percentOfRegex?.firstMatch(in: normalized, range: fullRange),
           m.numberOfRanges == 3,
           let pct = Double(ns.substring(with: m.range(at: 1))),
           let base = Double(ns.substring(with: m.range(at: 2))) {
            let value = base * pct / 100.0
            guard value.isFinite else { return nil }
            return Result(
                expression: original,
                value: value,
                display: format(value),
                operationLabel: String(localized: "Percentage")
            )
        }
        if let m = addSubPercentRegex?.firstMatch(in: normalized, range: fullRange),
           m.numberOfRanges == 4,
           let base = Double(ns.substring(with: m.range(at: 1))),
           let pct = Double(ns.substring(with: m.range(at: 3))) {
            let op = ns.substring(with: m.range(at: 2))
            let delta = base * pct / 100.0
            let value = op == "+" ? (base + delta) : (base - delta)
            guard value.isFinite else { return nil }
            return Result(
                expression: original,
                value: value,
                display: format(value),
                operationLabel: String(localized: "Percentage")
            )
        }
        return nil
    }

    // MARK: - Tokenizer

    private enum Token: Hashable {
        case number(Double)
        case op(Character)       // + - * / % ^, unary '-', and postfix percent 'p'
        case function(String)    // sqrt, abs, sin, cos, tan, log, ln, exp, round, floor, ceil
        case lparen
        case rparen
    }

    private static let supportedFunctions: Set<String> = [
        "sqrt", "abs", "sin", "cos", "tan", "log", "ln", "exp", "round", "floor", "ceil",
    ]

    private static func tokenize(_ s: String) -> [Token]? {
        var tokens: [Token] = []
        let chars = Array(s)
        var i = 0
        while i < chars.count {
            let c = chars[i]
            if c == " " { i += 1; continue }
            if c.isNumber || c == "." {
                var num = ""
                var dotSeen = false
                while i < chars.count, chars[i].isNumber || chars[i] == "." {
                    if chars[i] == "." {
                        if dotSeen { return nil }
                        dotSeen = true
                    }
                    num.append(chars[i])
                    i += 1
                }
                guard let value = Double(num) else { return nil }
                tokens.append(.number(value))
                continue
            }
            if c.isLetter {
                var ident = ""
                while i < chars.count, chars[i].isLetter {
                    ident.append(chars[i])
                    i += 1
                }
                let lower = ident.lowercased()
                if lower == "pi" {
                    tokens.append(.number(Double.pi))
                } else if lower == "e" {
                    tokens.append(.number(M_E))
                } else if supportedFunctions.contains(lower) {
                    tokens.append(.function(lower))
                } else {
                    return nil
                }
                continue
            }
            switch c {
            case "+", "-":
                let prev = tokens.last
                let isUnary: Bool
                switch prev {
                case .none, .op, .lparen, .function: isUnary = true
                default: isUnary = false
                }
                if c == "-" && isUnary {
                    tokens.append(.op("u"))
                } else if c == "+" && isUnary {
                    break
                } else {
                    tokens.append(.op(c))
                }
            case "%":
                // Treat `%` as postfix percentage (/ 100) when not followed by a
                // number, constant, function, or `(`, otherwise modulo.
                var nextIdx = i + 1
                while nextIdx < chars.count, chars[nextIdx] == " " { nextIdx += 1 }
                let hasRightOperand = nextIdx < chars.count
                    && (chars[nextIdx].isNumber || chars[nextIdx] == "." || chars[nextIdx] == "(" || chars[nextIdx].isLetter)
                tokens.append(hasRightOperand ? .op("%") : .op("p"))
            case "*", "/", "^":
                tokens.append(.op(c))
            case "(":
                tokens.append(.lparen)
            case ")":
                tokens.append(.rparen)
            default:
                return nil
            }
            i += 1
        }
        return tokens.isEmpty ? nil : tokens
    }

    // MARK: - Shunting-yard

    private static func precedence(_ op: Character) -> Int {
        switch op {
        case "p": return 5
        case "u": return 4
        case "^": return 3
        case "*", "/", "%": return 2
        case "+", "-": return 1
        default: return 0
        }
    }

    private static func isRightAssociative(_ op: Character) -> Bool {
        op == "u" || op == "^"
    }

    private static func toRPN(_ tokens: [Token]) -> [Token]? {
        var output: [Token] = []
        var ops: [Token] = []
        for token in tokens {
            switch token {
            case .number:
                output.append(token)
            case .function:
                ops.append(token)
            case .op(let o):
                while let last = ops.last {
                    switch last {
                    case .function:
                        output.append(ops.removeLast())
                    case .op(let top):
                        let higher = precedence(top) > precedence(o)
                        let equalLeft = precedence(top) == precedence(o) && !isRightAssociative(o)
                        if higher || equalLeft {
                            output.append(ops.removeLast())
                        } else {
                            break
                        }
                        continue
                    default:
                        break
                    }
                    break
                }
                ops.append(token)
            case .lparen:
                ops.append(token)
            case .rparen:
                var matched = false
                while let top = ops.last {
                    if case .lparen = top {
                        ops.removeLast()
                        matched = true
                        break
                    }
                    output.append(ops.removeLast())
                }
                if !matched { return nil }
                if case .function? = ops.last {
                    output.append(ops.removeLast())
                }
            }
        }
        while let top = ops.popLast() {
            if case .lparen = top { return nil }
            output.append(top)
        }
        return output
    }

    private static func evalRPN(_ rpn: [Token]) -> Double? {
        var stack: [Double] = []
        for token in rpn {
            switch token {
            case .number(let v):
                stack.append(v)
            case .op("u"):
                guard let a = stack.popLast() else { return nil }
                stack.append(-a)
            case .op("p"):
                guard let a = stack.popLast() else { return nil }
                stack.append(a / 100.0)
            case .function(let fn):
                guard let a = stack.popLast() else { return nil }
                switch fn {
                case "sqrt": guard a >= 0 else { return nil }; stack.append(sqrt(a))
                case "abs": stack.append(abs(a))
                case "sin": stack.append(sin(a))
                case "cos": stack.append(cos(a))
                case "tan": stack.append(tan(a))
                case "log": guard a > 0 else { return nil }; stack.append(log10(a))
                case "ln": guard a > 0 else { return nil }; stack.append(log(a))
                case "exp": stack.append(exp(a))
                case "round": stack.append(a.rounded())
                case "floor": stack.append(floor(a))
                case "ceil": stack.append(ceil(a))
                default: return nil
                }
            case .op(let o):
                guard let b = stack.popLast(), let a = stack.popLast() else { return nil }
                switch o {
                case "+": stack.append(a + b)
                case "-": stack.append(a - b)
                case "*": stack.append(a * b)
                case "/": guard b != 0 else { return nil }; stack.append(a / b)
                case "%": guard b != 0 else { return nil }; stack.append(a.truncatingRemainder(dividingBy: b))
                case "^": stack.append(pow(a, b))
                default: return nil
                }
            default:
                return nil
            }
        }
        return stack.count == 1 ? stack.first : nil
    }

    // MARK: - Presentation

    private static func format(_ v: Double) -> String {
        if v.rounded() == v, abs(v) < 1e15 {
            return String(Int64(v))
        }
        let f = NumberFormatter()
        f.numberStyle = .decimal
        f.usesGroupingSeparator = false
        f.maximumFractionDigits = 10
        f.minimumFractionDigits = 0
        return f.string(from: NSNumber(value: v)) ?? String(v)
    }

    /// 顶层（括号深度 0）出现的运算符决定标签，接近 Raycast 的 "Sum" 等提示。
    private static func operationLabel(_ tokens: [Token]) -> String {
        var depth = 0
        var ops: Set<Character> = []
        for token in tokens {
            switch token {
            case .lparen: depth += 1
            case .rparen: depth -= 1
            case .op(let o) where depth == 0 && o != "u": ops.insert(o)
            default: break
            }
        }
        if ops.contains("+") { return String(localized: "Sum") }
        if ops.contains("-") { return String(localized: "Difference") }
        if ops.contains("*") { return String(localized: "Product") }
        if ops.contains("/") { return String(localized: "Quotient") }
        if ops.contains("%") { return String(localized: "Remainder") }
        if ops.contains("^") { return String(localized: "Power") }
        return String(localized: "Result")
    }
}

/// 一条计算历史。
struct ALCalcEntry: Codable, Hashable, Identifiable {
    let expression: String
    let result: String
    let date: Date
    var id: String { "\(date.timeIntervalSince1970):\(expression)" }
}

/// 计算器历史，持久化到 `UserDefaults`，最多保留 50 条。
enum ALCalculatorHistory {
    private static let key = "AgenticLauncher.calcHistory"
    private static let limit = 50

    static func record(expression: String, result: String) {
        var items = all()
        items.removeAll { $0.expression == expression && $0.result == result }
        items.insert(ALCalcEntry(expression: expression, result: result, date: Date()), at: 0)
        if items.count > limit { items = Array(items.prefix(limit)) }
        if let data = try? JSONEncoder().encode(items) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }

    static func all() -> [ALCalcEntry] {
        guard let data = UserDefaults.standard.data(forKey: key),
              let items = try? JSONDecoder().decode([ALCalcEntry].self, from: data)
        else { return [] }
        return items
    }
}
