import Foundation
import Testing
@testable import Adeck

@Suite
struct SSHConnectionIdentityTests {
    @Test func aliasesAndRemoteCommandsKeepTheInvokedDestination() {
        #expect(SSHConnectionIdentity.parse(arguments: ["ssh", "build-box", "remote@other:command"])?.groupLabel == "build-box")
        #expect(SSHConnectionIdentity.parse(arguments: ["ssh", "--", "user@target"])?.groupLabel == "user@target")
    }

    @Test func optionsAndProxyJumpDoNotReplaceTheDestination() {
        let endpoint = SSHConnectionIdentity.parse(arguments: [
            "ssh", "-J", "jump.example", "-vvp2222", "-l", "alice", "-i", "/tmp/key with spaces", "target.example"
        ])
        #expect(endpoint?.groupLabel == "alice@target.example:2222")
        #expect(SSHConnectionIdentity.parse(arguments: ["ssh", "-p", "22", "TARGET.EXAMPLE."])?.groupLabel == "target.example")
    }

    @Test func explicitConfigAndUrisProvideUserHostAndPort() {
        #expect(SSHConnectionIdentity.parse(arguments: [
            "ssh", "-o", "User=alice", "-o", "Port 2222", "-o", "HostName=real.example", "alias"
        ])?.groupLabel == "alice@real.example:2222")
        #expect(SSHConnectionIdentity.parse(arguments: ["ssh", "ssh://bob@[2001:db8::2]:2200"])?.groupLabel == "bob@[2001:db8::2]:2200")
    }

    @Test func forwardingQueriesMissingArgumentsAndUnsafeLabelsAreIgnored() {
        for arguments in [
            ["ssh"], ["ssh", "-p"], ["ssh", "-p", "invalid", "host"],
            ["ssh", "-G", "host"], ["ssh", "-Q", "cipher"],
            ["ssh", "-W", "target:22", "bastion"], ["ssh", "ssh://user:password@host"],
            ["ssh", "bad\nhost"], ["ssh", "user:password@host"],
            ["ssh", "-N", "-L", "8080:127.0.0.1:80", "bastion"],
            ["ssh", "-s", "user@host", "sftp"],
            ["ssh", "-o", "SendEnv=GIT_PROTOCOL", "git@git.example.com", "git-upload-pack 'org/sample-app.git'"],
            ["ssh", "git@github.com", "git-receive-pack", "'owner/repo.git'"],
            ["ssh", "git@github.com", "git", "upload-pack", "owner/repo.git"],
            ["ssh", "user@host", "rsync", "--server", "-vlogDtpre.iLsfxCIvu", ".", "/dst"],
            ["ssh", "user@host", "scp", "-t", "/tmp/file"]
        ] {
            #expect(SSHConnectionIdentity.parse(arguments: arguments) == nil)
        }
    }

    @Test func gitAndFileTransferSubprocessSshStaysLocal() {
        let gitFetch = [
            Ghostty.Surface.ProcessIdentity(
                pid: 100,
                executablePath: "/usr/bin/git",
                arguments: ["git", "fetch"]
            ),
            Ghostty.Surface.ProcessIdentity(
                pid: 101,
                executablePath: "/usr/bin/ssh",
                arguments: ["ssh", "-o", "SendEnv=GIT_PROTOCOL", "git@git.example.com", "git-upload-pack 'org/sample-app.git'"]
            ),
        ]
        #expect(Ghostty.Surface.sshConnectionState(from: gitFetch) == .local)
        #expect(Ghostty.Surface.sshCloneCommand(from: gitFetch) == nil)

        // Even before the remote command is visible (e.g. custom GIT_SSH_COMMAND),
        // a foreground group owned by git stays local.
        let gitCustomSsh = [
            Ghostty.Surface.ProcessIdentity(
                pid: 110,
                executablePath: "/opt/homebrew/bin/git",
                arguments: ["git", "pull"]
            ),
            Ghostty.Surface.ProcessIdentity(
                pid: 111,
                executablePath: "/usr/bin/ssh",
                arguments: ["ssh", "git@git.example.com"]
            ),
        ]
        #expect(Ghostty.Surface.sshConnectionState(from: gitCustomSsh) == .local)
        #expect(Ghostty.Surface.sshCloneCommand(from: gitCustomSsh) == nil)

        // Standalone git-upload-pack ssh invocation is also classified local, not remote.
        let standaloneGitSsh = [
            Ghostty.Surface.ProcessIdentity(
                pid: 120,
                executablePath: "/usr/bin/ssh",
                arguments: ["ssh", "git@git.example.com", "git-upload-pack 'org/repo.git'"]
            ),
        ]
        #expect(Ghostty.Surface.sshConnectionState(from: standaloneGitSsh) == .local)
    }

    @Test func cacheKeepsPositiveAndNegativeResultsUntilIdentityRefresh() throws {
        var cache = SSHConnectionCache()
        var loads = 0
        let endpoint = try #require(SSHConnectionIdentity.parse(arguments: ["ssh", "host"]))
        func load(_ group: Int) -> SSHConnectionState {
            loads += 1
            return group == 1 ? .remote(endpoint) : .local
        }
        #expect(cache.state(groupID: 1, now: 0, load: load) == .remote(endpoint))
        #expect(cache.state(groupID: 1, now: 1, load: load) == .remote(endpoint))
        #expect(loads == 1)
        #expect(cache.state(groupID: 2, now: 1, load: load) == .local)
        #expect(cache.state(groupID: 2, now: 2, load: load) == .local)
        #expect(loads == 2)
        #expect(cache.state(groupID: 2, now: 4, load: load) == .local)
        #expect(loads == 3)
        #expect(cache.state(groupID: nil, now: 5, load: load) == .unknown)
        #expect(cache.state(groupID: 1, now: 5, load: load) == .remote(endpoint))
        #expect(loads == 4)
    }

    @Test func foregroundGroupSelectsTheOuterSshRatherThanProxyJump() {
        let processes = [
            Ghostty.Surface.ProcessIdentity(pid: 10, executablePath: "/usr/bin/login", arguments: ["login"]),
            Ghostty.Surface.ProcessIdentity(pid: 20, executablePath: "/usr/bin/ssh", arguments: ["ssh", "-J", "jump", "user@target"]),
            Ghostty.Surface.ProcessIdentity(pid: 30, executablePath: "/usr/bin/ssh", arguments: ["ssh", "-W", "target:22", "jump"])
        ]
        #expect(Ghostty.Surface.sshConnectionState(from: processes) == .remote(
            SSHConnectionIdentity(host: "target", user: "user", port: nil)))
        #expect(Ghostty.Surface.sshConnectionState(from: [
            .init(pid: 1, executablePath: "/bin/zsh", arguments: ["ssh", "fake"])
        ]) == .local)
        #expect(Ghostty.Surface.sshConnectionState(from: []) == .unknown)
        #expect(Ghostty.Surface.sshConnectionState(from: [
            .init(pid: 1, executablePath: "/usr/bin/ssh", arguments: [])
        ]) == .unknown)
    }

    @Test func ghosttySshWrapperIsRecognizedBeforeAndDuringProbe() throws {
        let expected = SSHConnectionIdentity(host: "198.51.100.42", user: "alice", port: nil)
        #expect(SSHConnectionIdentity.parseWrapper(arguments: [
            "/Applications/Adeck.app/Contents/MacOS/adeck", "+ssh",
            "--forward-env", "--terminfo", "--", "alice@198.51.100.42"
        ]) == expected)
        #expect(SSHConnectionIdentity.parseWrapper(arguments: [
            "ghostty", "+ssh", "--ssh=/usr/bin/ssh", "-p", "2222", "alice@devbox"
        ]) == SSHConnectionIdentity(host: "devbox", user: "alice", port: 2222))
        #expect(SSHConnectionIdentity.parseWrapper(arguments: ["adeck", "+ssh", "--help"]) == nil)
        #expect(SSHConnectionIdentity.parseWrapper(arguments: ["adeck", "+ssh", "--", "-G", "host"]) == nil)

        let wrapperOnly = [
            Ghostty.Surface.ProcessIdentity(
                pid: 100,
                executablePath: "/Applications/Adeck.app/Contents/MacOS/adeck",
                arguments: ["adeck", "+ssh", "--forward-env", "--terminfo", "--", "alice@198.51.100.42"])
        ]
        #expect(Ghostty.Surface.sshConnectionState(from: wrapperOnly) == .remote(expected))

        let wrapperWithProbe = wrapperOnly + [
            Ghostty.Surface.ProcessIdentity(
                pid: 101,
                executablePath: "/usr/bin/ssh",
                arguments: ["ssh", "-G", "alice@198.51.100.42"])
        ]
        #expect(Ghostty.Surface.sshConnectionState(from: wrapperWithProbe) == .remote(expected))
    }

    @Test func cacheInvalidationAndUnknownStatesReloadImmediately() throws {
        var cache = SSHConnectionCache()
        let endpoint = try #require(SSHConnectionIdentity.parse(arguments: ["ssh", "host"]))
        var results: [SSHConnectionState] = [.local, .remote(endpoint), .unknown, .remote(endpoint)]
        var loads = 0
        func load(_ group: Int) -> SSHConnectionState {
            loads += 1
            return results.removeFirst()
        }

        #expect(cache.state(groupID: 1, now: 0, load: load) == .local)
        #expect(cache.state(groupID: 1, now: 0.1, load: load) == .local)
        #expect(loads == 1)

        cache.invalidate()
        #expect(cache.state(groupID: 1, now: 0.2, load: load) == .remote(endpoint))
        #expect(loads == 2)

        #expect(cache.state(groupID: 2, now: 0.3, load: load) == .unknown)
        #expect(cache.state(groupID: 2, now: 0.4, load: load) == .remote(endpoint))
        #expect(loads == 4)
    }

    @Test func remotePromptDirectoryParserExtractsLatestRemotePrompt() throws {
        let localNames = VerticalTabRail.localHostnames(from: ["Local-Mac"])
        let endpoint = try #require(SSHConnectionIdentity.parse(arguments: ["ssh", "alice@198.51.100.42"]))

        let sessionText = """
        alice@vm-devbox-01:~$ ls
        aiworkspace  android-sdk-linux
        alice@vm-devbox-01:~$ cd aiworkspace/
        alice@vm-devbox-01:~/aiworkspace$ pwd
        /home/alice/aiworkspace
        alice@vm-devbox-01:~/aiworkspace$
        """
        #expect(RemotePromptDirectoryParser.parse(
            visibleText: sessionText,
            endpoint: endpoint,
            localHostnames: localNames) == "~/aiworkspace")

        #expect(RemotePromptDirectoryParser.parse(
            visibleText: "alice@vm-devbox-01:~/aiworkspace$ cd ..\nalice@vm-devbox-01:~$ ",
            endpoint: endpoint,
            localHostnames: localNames) == "~")

        #expect(RemotePromptDirectoryParser.parse(
            visibleText: "(base) (venv) alice@vm-devbox-01:~/aiworkspace/ (main)$ ls",
            endpoint: endpoint,
            localHostnames: localNames) == "~/aiworkspace")

        #expect(RemotePromptDirectoryParser.parse(
            visibleText: "root@vm-devbox-01:/etc/nginx# systemctl status",
            endpoint: endpoint,
            localHostnames: localNames) == "/etc/nginx")

        #expect(RemotePromptDirectoryParser.parse(
            visibleText: "[alice@devbox aiworkspace]$ ls",
            endpoint: endpoint,
            localHostnames: localNames) == "aiworkspace")

        #expect(RemotePromptDirectoryParser.parse(
            visibleText: "[alice@devbox ~/go/pkg]$ ",
            endpoint: endpoint,
            localHostnames: localNames) == "~/go/pkg")

        #expect(RemotePromptDirectoryParser.parse(
            visibleText: "alice@devbox ~/aiworkspace % git status",
            endpoint: endpoint,
            localHostnames: localNames) == "~/aiworkspace")

        #expect(RemotePromptDirectoryParser.parse(
            visibleText: "alice@devbox:~/aiworkspace\n❯ ls",
            endpoint: endpoint,
            localHostnames: localNames) == "~/aiworkspace")
    }

    @Test func remotePromptDirectoryParserIgnoresLocalPromptsAndNonPrompts() throws {
        let localNames = VerticalTabRail.localHostnames(from: ["Local-Mac"])
        let endpoint = try #require(SSHConnectionIdentity.parse(arguments: ["ssh", "alice@198.51.100.42"]))

        let localAndNoise = """
        dev@Local-Mac:~/Projects/local$ ssh alice@198.51.100.42
        scp file.txt alice@198.51.100.42:/tmp/file
        alice@vm-devbox-01:/tmp/file.py:42: error $var
        alice@vm-devbox-01: Permission denied
        foo@bar.com $100
        """
        #expect(RemotePromptDirectoryParser.parse(
            visibleText: localAndNoise,
            endpoint: endpoint,
            localHostnames: localNames) == nil)

        let loopback = try #require(SSHConnectionIdentity.parse(arguments: ["ssh", "localhost"]))
        #expect(RemotePromptDirectoryParser.parse(
            visibleText: "dev@Local-Mac:~/Projects/work$ ",
            endpoint: loopback,
            localHostnames: localNames) == "~/Projects/work")
    }

    @Test func remotePromptDirectoryCacheRetainsLastDirectoryAcrossTuiAndResetsOnEndpointChange() throws {
        var cache = RemotePromptDirectoryCache()
        let first = try #require(SSHConnectionIdentity.parse(arguments: ["ssh", "alice@198.51.100.42"]))
        let second = try #require(SSHConnectionIdentity.parse(arguments: ["ssh", "alice@198.51.100.43"]))
        var loads = 0

        let initial = cache.directory(for: first, now: 0, ttl: 0.45) {
            loads += 1
            return "~/aiworkspace"
        }
        #expect(initial == "~/aiworkspace")
        #expect(loads == 1)

        // Within TTL, does not reload.
        #expect(cache.directory(for: first, now: 0.2, ttl: 0.45) {
            loads += 1
            return "~"
        } == "~/aiworkspace")
        #expect(loads == 1)

        // When a fullscreen TUI hides the prompt (load returns nil), keeps last directory.
        #expect(cache.directory(for: first, now: 1.0, ttl: 0.45) {
            loads += 1
            return nil
        } == "~/aiworkspace")
        #expect(loads == 2)

        // Changing endpoint clears the previous endpoint's directory.
        #expect(cache.directory(for: second, now: 1.1, ttl: 0.45) {
            loads += 1
            return nil
        } == nil)
        #expect(loads == 3)

        // Recording a title-reported path preserves it if the title is later replaced.
        cache.record(directory: "~/go/pkg", for: first, now: 2.0)
        #expect(cache.directory(for: first, now: 3.0, ttl: 0.45) {
            loads += 1
            return nil
        } == "~/go/pkg")
        #expect(loads == 4)

        cache.reset()
        #expect(cache.directory(for: first, now: 3.1, ttl: 0.45) { nil } == nil)
    }
}
