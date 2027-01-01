public enum AgentProjectPathEncoding {
    /// Claude replaces every non-ASCII-alphanumeric character in a project
    /// path with "-". Trailing slashes are removed before encoding.
    public static func claudeProjectDirectory(_ path: String) -> String {
        var trimmed = path
        while trimmed.count > 1 && trimmed.hasSuffix("/") { trimmed.removeLast() }

        var result = ""
        for scalar in trimmed.unicodeScalars {
            switch scalar.value {
            case 48...57, 65...90, 97...122:
                result.append(Character(scalar))
            default:
                result.append("-")
            }
        }
        return result
    }
}
