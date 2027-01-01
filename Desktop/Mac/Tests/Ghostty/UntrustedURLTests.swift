import Foundation
import Testing
@testable import Adeck

@Suite
struct UntrustedURLTests {
    @Test(arguments: ["http://example.com", "https://example.com/path", "mailto:user@example.com"])
    func allowsSafeSchemes(_ value: String) {
        guard case .allow(let url) = UntrustedURL(value).decision else {
            Issue.record("expected an allowed URL")
            return
        }
        #expect(url.absoluteString == value)
    }

    @Test(arguments: ["https:relative", "http:///missing-host"])
    func rejectsWebURLsWithoutHosts(_ value: String) {
        #expect(UntrustedURL(value).decision == .deny(.invalidWebURL))
    }

    @Test(arguments: ["/tmp/file.txt", "../file.txt", "payload.command"])
    func rejectsSchemeLessTargets(_ value: String) {
        #expect(UntrustedURL(value).decision == .deny(.malformedURL))
    }

    @Test(arguments: ["vscode://file/tmp/example.swift", "ssh://example.com"])
    func confirmsCustomSchemes(_ value: String) {
        guard case .confirm(let url) = UntrustedURL(value).decision else {
            Issue.record("expected a confirmation decision")
            return
        }
        #expect(url.absoluteString == value)
    }

    @Test(arguments: ["\u{0085}", "\u{2028}", "\u{2029}", "\u{202E}", "\u{2066}"])
    func rejectsInvisibleAndLineBreakingCharacters(_ scalar: String) {
        let value = "https://example.com/before\(scalar)after"
        #expect(UntrustedURL(value).decision == .deny(.unsafeCharacters))
    }

    @Test
    func allowsNonExecutableLocalFiles() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: "document.txt")
        try "safe".write(to: file, atomically: true, encoding: .utf8)

        guard case .allow(let result) = UntrustedURL(file.absoluteString).decision else {
            Issue.record("expected a safe local file")
            return
        }
        #expect(result == file.standardizedFileURL.resolvingSymlinksInPath())
    }

    @Test(arguments: [
        "payload.command",
        "payload.tool",
        "payload.app",
        "payload.workflow",
        "payload.sh",
    ])
    func allowsExecutableLocalTargets(_ filename: String) throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: filename)
        try "#!/bin/sh\n".write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755],
            ofItemAtPath: file.path
        )

        guard case .allow(let result) = UntrustedURL(file.absoluteString).decision else {
            Issue.record("expected an executable local target to be allowed")
            return
        }
        #expect(result == file.standardizedFileURL.resolvingSymlinksInPath())
    }

    @Test
    func resolvesSymlinksBeforeAllowingLocalTargets() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let payload = directory.appending(path: "payload.command")
        let link = directory.appending(path: "document.txt")
        try "#!/bin/sh\n".write(to: payload, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: payload)

        guard case .allow(let result) = UntrustedURL(link.absoluteString).decision else {
            Issue.record("expected a symlinked executable target to be allowed")
            return
        }
        #expect(result == payload.standardizedFileURL.resolvingSymlinksInPath())
    }

    @Test
    func reportsMissingLocalFilesAsFileNotFound() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let missing = directory.appending(path: "missing.app")

        #expect(UntrustedURL(missing.absoluteString).decision == .deny(.fileNotFound))
    }

    @Test(arguments: ["\u{0085}", "\u{2028}", "\u{2029}"])
    func previewShowsTheEffectiveStandardizedPath(_ separator: String) {
        let value = "/tmp/preview\(separator)////../payload.command////"
        #expect(UntrustedURL(value).displayString == "/tmp/payload.command")
    }

    @Test
    func previewEscapesBidirectionalControls() {
        let value = "https://example.com/a\u{202E}b"
        #expect(UntrustedURL(value).displayString == "https://example.com/a\\u{202E}b")
    }

    @Test
    func osc8LocalFileRoutesThroughPreview() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: "example.swift")
        try "let x = 1\n".write(to: file, atomically: true, encoding: .utf8)

        let expected = file.standardizedFileURL.resolvingSymlinksInPath()
        let route = Ghostty.App.resolveOpenURLRoute(
            kind: .osc8,
            rawURL: file.absoluteString
        )
        #expect(route == .previewOrOpen(expected, kind: .auto))
    }

    @Test
    func osc8WebURLStillRoutesToSystemOpen() {
        let route = Ghostty.App.resolveOpenURLRoute(
            kind: .osc8,
            rawURL: "https://example.com/docs"
        )
        #expect(route == .systemOpen(URL(string: "https://example.com/docs")!))
    }

    @Test
    func osc8SchemeLessTargetRemainsDenied() {
        let route = Ghostty.App.resolveOpenURLRoute(
            kind: .osc8,
            rawURL: "/tmp/example.swift"
        )
        #expect(route == .deny(.malformedURL, displayString: "/tmp/example.swift"))
    }

    @Test
    func allowsLocalFileWithValidLineRangeFragmentAndStripsFragmentFromCanonicalURL() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: "example.swift")
        try "let x = 1\n".write(to: file, atomically: true, encoding: .utf8)

        let expected = file.standardizedFileURL.resolvingSymlinksInPath()
        let cases: [(fragment: String, start: Int, end: Int)] = [
            ("L77", 77, 77),
            ("L77-L231", 77, 231),
            ("L77-231", 77, 231),
            ("L77C5", 77, 77),
            ("L77C5-L231C12", 77, 231),
            ("l12-l34", 12, 34),
            ("15-20", 15, 20),
        ]

        for entry in cases {
            let raw = "\(file.absoluteString)#\(entry.fragment)"
            let target = UntrustedURL(raw)
            guard case .allow(let resolved) = target.decision else {
                Issue.record("expected \(raw) to be allowed")
                continue
            }
            #expect(resolved == expected)
            #expect(resolved.fragment == nil)
            #expect(target.lineRange == FileLineRange(startLine: entry.start, endLine: entry.end))
        }
    }

    @Test(arguments: [
        "#section",
        "#L0",
        "#L231-L77",
        "#L77-L88-L99",
        "#L77Cabc",
        "?query=1",
        "?query=1#L77",
    ])
    func rejectsLocalFileWithInvalidFragmentOrQuery(_ suffix: String) throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: "example.swift")
        try "let x = 1\n".write(to: file, atomically: true, encoding: .utf8)

        let raw = "\(file.absoluteString)\(suffix)"
        #expect(UntrustedURL(raw).decision == .deny(.malformedURL))
    }

    @Test
    func osc8LocalFileWithLineFragmentRoutesThroughPreviewWithLineRange() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: "example.swift")
        try "let x = 1\n".write(to: file, atomically: true, encoding: .utf8)

        let expected = file.standardizedFileURL.resolvingSymlinksInPath()
        let route = Ghostty.App.resolveOpenURLRoute(
            kind: .osc8,
            rawURL: "\(file.absoluteString)#L77-L231"
        )
        #expect(
            route == .previewOrOpen(
                expected,
                kind: .auto,
                lineRange: FileLineRange(startLine: 77, endLine: 231)
            )
        )
    }

    @Test
    func unknownPlainPathWithLineSuffixRoutesThroughPreviewWithLineRange() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: "example.swift")
        try "let x = 1\n".write(to: file, atomically: true, encoding: .utf8)

        let expected = file.standardizedFileURL.resolvingSymlinksInPath()
        let route = Ghostty.App.resolveOpenURLRoute(
            kind: .unknown,
            rawURL: "\(file.path(percentEncoded: false)):77-231"
        )
        #expect(
            route == .previewOrOpen(
                expected,
                kind: .auto,
                lineRange: FileLineRange(startLine: 77, endLine: 231)
            )
        )
    }

    @Test
    func extractFromPathParsesColonAndFragmentSuffixes() {
        let single = FileLineRange.extractFromPath("/tmp/foo.swift:42")
        #expect(single?.path == "/tmp/foo.swift")
        #expect(single?.lineRange == FileLineRange(startLine: 42, endLine: 42))

        let withCol = FileLineRange.extractFromPath("/tmp/foo.swift:42:9")
        #expect(withCol?.path == "/tmp/foo.swift")
        #expect(withCol?.lineRange == FileLineRange(startLine: 42, endLine: 42))

        let range = FileLineRange.extractFromPath("/tmp/foo.swift:L77-L231")
        #expect(range?.path == "/tmp/foo.swift")
        #expect(range?.lineRange == FileLineRange(startLine: 77, endLine: 231))

        let hashRange = FileLineRange.extractFromPath("/tmp/foo.swift#L10-L20")
        #expect(hashRange?.path == "/tmp/foo.swift")
        #expect(hashRange?.lineRange == FileLineRange(startLine: 10, endLine: 20))

        #expect(FileLineRange.extractFromPath("/tmp/foo.swift") == nil)
    }

    @Test(arguments: [
        ("github.com/vicinaehq/vicinae", "https://github.com/vicinaehq/vicinae"),
        ("docs.python.org/3/library/os.html#os.path", "https://docs.python.org/3/library/os.html#os.path"),
        ("www.raycast.com", "https://www.raycast.com"),
        ("www.example.com:8443/docs", "https://www.example.com:8443/docs"),
        ("bun.sh/docs/installation", "https://bun.sh/docs/installation"),
        ("vercel.app/docs", "https://vercel.app/docs"),
        ("localhost:3000", "http://localhost:3000"),
        ("localhost:3000/api?v=1", "http://localhost:3000/api?v=1"),
        ("127.0.0.1:8080/health", "http://127.0.0.1:8080/health"),
    ])
    func infersWebURLsFromBareDomainsAndLocalhost(_ pair: (String, String)) {
        let inferred = UntrustedURL.inferWebURL(from: pair.0)
        #expect(inferred?.absoluteString == pair.1)
    }

    @Test(arguments: [
        "/github.com/vicinaehq/vicinae",
        "./github.com/vicinaehq/vicinae",
        "../github.com/vicinaehq/vicinae",
        "~/github.com/vicinaehq/vicinae",
        ".github/workflows/ci.yml",
        "src/config/url.zig",
        "foo.local/share",
        "README.md",
        "script.sh",
        "main.rs",
        "Adeck.app",
        "Adeck.app/Contents/MacOS/adeck",
        "payload.command",
        "user@github.com:org/repo.git",
        "https://github.com/vicinaehq/vicinae",
        "mailto:user@example.com",
        "vscode://file/tmp/example.swift",
    ])
    func doesNotMisclassifyPathsFilenamesOrExplicitSchemesAsBareWebURLs(_ value: String) {
        #expect(UntrustedURL.inferWebURL(from: value) == nil)
    }

    @Test
    func relativeDisplayStringDoesNotPrependLeadingSlash() {
        #expect(UntrustedURL("src/config/url.zig").displayString == "src/config/url.zig")
        #expect(UntrustedURL("github.com/vicinaehq/vicinae").displayString == "github.com/vicinaehq/vicinae")
    }

    @Test
    func unknownBareWebDomainRoutesToSystemOpenAsHTTPS() {
        let route = Ghostty.App.resolveOpenURLRoute(
            kind: .unknown,
            rawURL: "github.com/vicinaehq/vicinae"
        )
        #expect(route == .systemOpen(URL(string: "https://github.com/vicinaehq/vicinae")!))

        let localRoute = Ghostty.App.resolveOpenURLRoute(
            kind: .unknown,
            rawURL: "localhost:3000/api"
        )
        #expect(localRoute == .systemOpen(URL(string: "http://localhost:3000/api")!))

        // OSC 8 links still require an explicit scheme.
        let osc8Route = Ghostty.App.resolveOpenURLRoute(
            kind: .osc8,
            rawURL: "github.com/vicinaehq/vicinae"
        )
        #expect(osc8Route == .deny(.malformedURL, displayString: "github.com/vicinaehq/vicinae"))
    }

    private func makeTemporaryDirectory() throws -> URL {
        let result = FileManager.default.temporaryDirectory
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(
            at: result,
            withIntermediateDirectories: false
        )
        return result
    }
}
