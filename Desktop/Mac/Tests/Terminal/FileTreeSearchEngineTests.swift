import Foundation
import Testing
@testable import Adeck

@Suite("FileTreeSearchEngine")
struct FileTreeSearchEngineTests {
    private func makeFixtureRepo() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("adeck-fts-\(UUID().uuidString.prefix(8))", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)

        // Initialize `.git` directory and `.gitignore` so ripgrep applies ignore rules.
        try fm.createDirectory(at: root.appendingPathComponent(".git"), withIntermediateDirectories: true)
        try "ref: refs/heads/main\n".write(
            to: root.appendingPathComponent(".git/HEAD"),
            atomically: true,
            encoding: .utf8
        )
        try "ignored_dir/\n*.tmp\n".write(
            to: root.appendingPathComponent(".gitignore"),
            atomically: true,
            encoding: .utf8
        )

        let files: [(String, String)] = [
            ("README.md", "# Demo"),
            (".env.example", "KEY=value"),
            ("Sources/Features/AgentControl/AgentControlServer.swift", "struct S {}"),
            ("Sources/Features/AgentControl/BotHelper.swift", "struct B {}"),
            ("ignored_dir/SecretIgnored.swift", "ignored"),
            ("scratch.tmp", "tmp"),
            ("node_modules/pkg/index.js", "module.exports = {}"),
        ]
        for (rel, body) in files {
            let fileURL = root.appendingPathComponent(rel)
            try fm.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try body.write(to: fileURL, atomically: true, encoding: .utf8)
        }
        return root
    }

    @Test("parseNullDelimitedPaths strips leading ./ and enforces cap")
    func parsesNullDelimitedOutput() {
        let data = Data("./a/b.swift\0c/d.rs\0./e.txt".utf8)
        #expect(FileTreeSearch.parseNullDelimitedPaths(data, limit: 10) == ["a/b.swift", "c/d.rs", "e.txt"])
        #expect(FileTreeSearch.parseNullDelimitedPaths(data, limit: 2) == ["a/b.swift", "c/d.rs"])
    }

    @Test("ripgrep fast path finds files, directories, hidden dotfiles, path queries, and honors gitignore")
    func ripgrepSearchFindsFilesDirectoriesAndHonorsGitignore() async throws {
        guard let rgPath = FileTreeSearch.resolveRipgrepPath() else {
            return
        }
        let root = try makeFixtureRepo()
        defer {
            FileTreeSearch.invalidateCache(forRootPath: root.path)
            try? FileManager.default.removeItem(at: root)
        }

        let target = FileTreeSearchTarget(groupID: nil, projectName: nil, rootPath: root.path)

        // File + directory match via basename.
        let controlMatches = try #require(await FileTreeSearch.find(
            targets: [target],
            query: "AgentControl",
            options: AgentSessionSearchOptions(),
            ripgrepPathOverride: .some(rgPath)
        ))
        #expect(controlMatches.contains(where: { $0.relativePath == "Sources/Features/AgentControl" && $0.isDirectory }))
        #expect(controlMatches.contains(where: { $0.relativePath == "Sources/Features/AgentControl/AgentControlServer.swift" && !$0.isDirectory }))

        // Hidden dotfiles included, while .git and gitignored paths are excluded.
        let envMatches = try #require(await FileTreeSearch.find(
            targets: [target],
            query: ".env",
            options: AgentSessionSearchOptions(),
            ripgrepPathOverride: .some(rgPath)
        ))
        #expect(envMatches.map(\.relativePath) == [".env.example"])

        let gitMatches = try #require(await FileTreeSearch.find(
            targets: [target],
            query: "HEAD",
            options: AgentSessionSearchOptions(matchCase: true),
            ripgrepPathOverride: .some(rgPath)
        ))
        #expect(gitMatches.isEmpty)

        let ignoredMatches = try #require(await FileTreeSearch.find(
            targets: [target],
            query: "SecretIgnored",
            options: AgentSessionSearchOptions(),
            ripgrepPathOverride: .some(rgPath)
        ))
        #expect(ignoredMatches.isEmpty)

        // Path substring search when query contains '/'.
        let pathMatches = try #require(await FileTreeSearch.find(
            targets: [target],
            query: "AgentControl/Bot",
            options: AgentSessionSearchOptions(),
            ripgrepPathOverride: .some(rgPath)
        ))
        #expect(pathMatches.map(\.relativePath) == ["Sources/Features/AgentControl/BotHelper.swift"])

        // Regex search option works cleanly.
        let regexMatches = try #require(await FileTreeSearch.find(
            targets: [target],
            query: "^Bot.*\\.swift$",
            options: AgentSessionSearchOptions(useRegularExpression: true),
            ripgrepPathOverride: .some(rgPath)
        ))
        #expect(regexMatches.map(\.relativePath) == ["Sources/Features/AgentControl/BotHelper.swift"])
    }

    @Test("fallback enumerator skips heavy directories and matches files and directories when rg is absent")
    func fallbackSearchPrunesHeavyDirectories() async throws {
        let root = try makeFixtureRepo()
        defer { try? FileManager.default.removeItem(at: root) }

        let target = FileTreeSearchTarget(groupID: nil, projectName: nil, rootPath: root.path)

        let swiftMatches = try #require(await FileTreeSearch.find(
            targets: [target],
            query: "BotHelper",
            options: AgentSessionSearchOptions(),
            ripgrepPathOverride: .some(nil)
        ))
        #expect(swiftMatches.map(\.relativePath) == ["Sources/Features/AgentControl/BotHelper.swift"])

        // node_modules and .git are pruned in fallback mode too.
        let nodeMatches = try #require(await FileTreeSearch.find(
            targets: [target],
            query: "index.js",
            options: AgentSessionSearchOptions(),
            ripgrepPathOverride: .some(nil)
        ))
        #expect(nodeMatches.isEmpty)

        let gitMatches = try #require(await FileTreeSearch.find(
            targets: [target],
            query: "HEAD",
            options: AgentSessionSearchOptions(matchCase: true),
            ripgrepPathOverride: .some(nil)
        ))
        #expect(gitMatches.isEmpty)
    }
}
