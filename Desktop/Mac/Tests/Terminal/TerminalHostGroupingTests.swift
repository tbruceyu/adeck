import AppKit
import SystemConfiguration
import Testing
@testable import Adeck

@Suite
@MainActor
struct TerminalHostGroupingTests {
    @Test func bonjourHostIsLocalEvenWhenNetworkDnsNameIsDifferent() {
        let names = VerticalTabRail.localHostnames(from: ["Local-Mac", "network-address.corp.example"])
        let tab = makeTab(title: "user@Local-Mac:~/Projects/local", pwd: "/tmp/local")
        #expect(VerticalTabRail.remoteHost(for: tab, localHostnames: names) == nil)
        #expect(names.contains("local-mac.local"))
    }

    @Test func localAliasesMatchCaseAndTrailingDnsDot() {
        let names = VerticalTabRail.localHostnames(from: ["Local-Mac", "Local-Mac.local."])
        for host in ["LOCAL-MAC", "local-mac.local", "Local-Mac.local."] {
            let tab = makeTab(title: "user@\(host):~/Projects/local", pwd: "/tmp/local")
            #expect(VerticalTabRail.remoteHost(for: tab, localHostnames: names) == nil)
        }
    }

    @Test func sameShortNameOnAnotherDomainRemainsRemote() {
        let names = VerticalTabRail.localHostnames(from: ["local-mac.local"])
        let tab = makeTab(title: "user@local-mac.remote.example:~/remote", pwd: "/tmp/local")
        #expect(VerticalTabRail.remoteHost(for: tab, localHostnames: names) == "local-mac.remote.example")
    }

    @Test func realRemoteHostAndSshCommandKeepTheirHostSections() {
        let names = VerticalTabRail.localHostnames(from: ["local-mac.local"])
        let remote = makeTab(title: "user@build.example:~/project", pwd: "/tmp/local")
        let ssh = makeTab(title: "ssh user@build.example", pwd: "/tmp/local")
        #expect(VerticalTabRail.remoteHost(for: remote, localHostnames: names) == "build.example")
        #expect(VerticalTabRail.remoteHost(for: ssh, localHostnames: names) == "build.example")
    }

    @Test func titleWithoutHostAndLoopbackHostStayLocal() {
        let names = VerticalTabRail.localHostnames(from: [])
        #expect(VerticalTabRail.remoteHost(for: makeTab(title: "Saved task"), localHostnames: names) == nil)
        #expect(VerticalTabRail.remoteHost(for: makeTab(title: "user@localhost:/tmp"), localHostnames: names) == nil)
        #expect(VerticalTabRail.remoteHost(for: makeTab(title: "user@127.0.0.1:/tmp"), localHostnames: names) == nil)
        #expect(VerticalTabRail.remoteHost(for: makeTab(title: "git clone git@git.example.com:org/sample-app.git"), localHostnames: names) == nil)
        #expect(VerticalTabRail.remoteHost(for: makeTab(title: "git fetch"), localHostnames: names) == nil)
        #expect(VerticalTabRail.remoteHost(for: makeTab(title: "scp foo.txt user@build.example:/tmp/"), localHostnames: names) == nil)
        #expect(VerticalTabRail.remoteHost(for: makeTab(title: "rsync -av ./ user@build.example:/srv/app"), localHostnames: names) == nil)
    }

    @Test func actualSystemLocalHostUsesLocalPathAndVisualOrdering() throws {
        let host = try #require(SCDynamicStoreCopyLocalHostName(nil) as String?)
        let first = makeTab(title: "Saved local task", pwd: "/tmp/project-a")
        let second = makeTab(title: "user@\(host):~/old-path", pwd: "/tmp/project-b")
        let third = makeTab(title: "Another local task", pwd: "/tmp/project-a")
        #expect(VerticalTabRail.remoteHost(for: second) == nil)
        #expect(VerticalTabRail.groupPath(for: second) == "/tmp/project-b")
        let order = WindowTabsModel.visualOrder(for: [first, second, third], autoGroup: true)
        #expect(order.map(\.id) == [first, third, second].map(\.id))
    }

    @Test func renamedSshSessionsAreGroupedByEndpointInsteadOfLocalDirectory() throws {
        let endpoint = try #require(SSHConnectionIdentity.parse(arguments: ["ssh", "user@build.example", "-p", "ignored-remote-command"]))
        let tab = makeTab(title: "Renamed agent task", pwd: "/tmp/local", sshState: .remote(endpoint))
        #expect(VerticalTabRail.remoteHost(for: tab, localHostnames: []) == "user@build.example")
        #expect(VerticalTabRail.groupPath(for: tab).isEmpty)
    }

    @Test func explicitSshLoopbackIsRemoteButAnExitedSshIsLocal() throws {
        let endpoint = try #require(SSHConnectionIdentity.parse(arguments: ["ssh", "localhost"]))
        #expect(VerticalTabRail.remoteHost(for: makeTab(title: "Task", sshState: .remote(endpoint)),
                                          localHostnames: ["localhost"]) == "localhost")
        let exited = makeTab(title: "user@build.example:~/project", pwd: "/tmp/local", sshState: .local)
        #expect(VerticalTabRail.remoteHost(for: exited) == nil)
        #expect(VerticalTabRail.groupPath(for: exited) == "/tmp/local")
    }

    @Test func windowRenameDoesNotHideAnUnderlyingRemotePrompt() {
        let titles = [WindowTabsModel.Tab.SurfaceTitle(id: UUID(), title: "user@build.example:~/project", isFocused: true)]
        let tab = makeTab(title: "Manual tab title", pwd: "/tmp/local", surfaceTitles: titles)
        #expect(VerticalTabRail.remoteHost(for: tab, localHostnames: []) == "build.example")
        #expect(VerticalTabRail.groupPath(for: tab) == "~/project")
    }

    @Test func bareAliasesAndDifferentEndpointSectionsStayIndependent() throws {
        let bare = makeTab(title: "ssh build-box", pwd: "/tmp/local")
        #expect(VerticalTabRail.remoteHost(for: bare, localHostnames: []) == "build-box")
        #expect(VerticalTabRail.groupPath(for: bare).isEmpty)
        #expect(VerticalTabRail.groupPath(for: makeTab(title: "ssh://user@host:2222", pwd: "/tmp/local")).isEmpty)
        let firstEndpoint = try #require(SSHConnectionIdentity.parse(arguments: ["ssh", "alice@host"]))
        let secondEndpoint = try #require(SSHConnectionIdentity.parse(arguments: ["ssh", "-p", "2222", "alice@host"]))
        let first = makeTab(title: "First task", sshState: .remote(firstEndpoint))
        let second = makeTab(title: "Second task", sshState: .remote(secondEndpoint))
        let third = makeTab(title: "Third task", sshState: .remote(firstEndpoint))
        let local = makeTab(title: "Local task", sshState: .local)
        let input = [first, second, third, local]
        #expect(WindowTabsModel.visualOrder(for: input, autoGroup: true).map(\.id)
            == [local, first, third, second].map(\.id))
        #expect(WindowTabsModel.visualOrder(for: input, autoGroup: false).map(\.id) == input.map(\.id))
    }

    @Test func sshIpAndAliasFollowRemotePromptDirectoryAndGroupTogether() throws {
        let localNames = VerticalTabRail.localHostnames(from: ["Local-Mac"])
        let endpoint = try #require(SSHConnectionIdentity.parse(arguments: ["ssh", "alice@198.51.100.42"]))
        let home = makeTab(title: "alice@devbox-01: ~", pwd: "/tmp/local", sshState: .remote(endpoint))
        let goTab = makeTab(title: "alice@devbox-01: ~/go", pwd: "/tmp/local", sshState: .remote(endpoint))
        let goTrailingSlash = makeTab(title: "alice@devbox-01: ~/go/", pwd: "/tmp/local", sshState: .remote(endpoint))
        let pkgTab = makeTab(title: "alice@devbox-01: ~/go/pkg", pwd: "/tmp/local", sshState: .remote(endpoint))

        #expect(VerticalTabRail.remoteHost(for: home, localHostnames: localNames) == "alice@198.51.100.42")
        #expect(VerticalTabRail.groupPath(for: home, localHostnames: localNames) == "~")
        #expect(VerticalTabRail.groupLabel(for: VerticalTabRail.groupPath(for: home, localHostnames: localNames)) == "~")
        #expect(VerticalTabRail.groupPath(for: goTab, localHostnames: localNames) == "~/go")
        #expect(VerticalTabRail.groupPath(for: goTrailingSlash, localHostnames: localNames) == "~/go")
        #expect(VerticalTabRail.groupLabel(for: VerticalTabRail.groupPath(for: goTab, localHostnames: localNames)) == "go")
        #expect(VerticalTabRail.groupPath(for: pkgTab, localHostnames: localNames) == "~/go/pkg")
        #expect(VerticalTabRail.groupLabel(for: VerticalTabRail.groupPath(for: pkgTab, localHostnames: localNames)) == "pkg")

        let visual = WindowTabsModel.visualOrder(for: [goTab, pkgTab, goTrailingSlash], autoGroup: true)
        #expect(visual.map(\.id) == [goTab, goTrailingSlash, pkgTab].map(\.id))
    }

    @Test func staleLocalPromptTitleDoesNotLeakIntoRemoteSshDirectoryGroup() throws {
        let localNames = VerticalTabRail.localHostnames(from: ["Local-Mac"])
        let remoteEndpoint = try #require(SSHConnectionIdentity.parse(arguments: ["ssh", "alice@198.51.100.42"]))
        let staleLocal = makeTab(title: "user@Local-Mac:~/Projects/local", pwd: "/tmp/local", sshState: .remote(remoteEndpoint))
        #expect(VerticalTabRail.groupPath(for: staleLocal, localHostnames: localNames).isEmpty)

        let loopbackEndpoint = try #require(SSHConnectionIdentity.parse(arguments: ["ssh", "localhost"]))
        let loopbackTab = makeTab(title: "user@Local-Mac:~/Projects/work", pwd: "/tmp/local", sshState: .remote(loopbackEndpoint))
        #expect(VerticalTabRail.groupPath(for: loopbackTab, localHostnames: localNames) == "~/Projects/work")
    }

    @Test func sshTabsWithoutPromptTitlesFollowRemotePromptDirectoryFallback() throws {
        let localNames = VerticalTabRail.localHostnames(from: ["Local-Mac"])
        let endpoint = try #require(SSHConnectionIdentity.parse(arguments: ["ssh", "alice@198.51.100.42"]))

        let sshCmdTab = makeTab(
            title: "ssh alice@198.51.100.42",
            pwd: "/tmp/local",
            sshState: .remote(endpoint),
            remotePromptDirectory: "~/aiworkspace")
        let clonedSshTab = makeTab(
            title: "/usr/bin/ssh -o SendEnv=COLORTERM alice@198.51.100.42",
            pwd: "/tmp/local",
            sshState: .remote(endpoint),
            remotePromptDirectory: "~")
        let titleOverridesPrompt = makeTab(
            title: "alice@devbox-01: ~/go/pkg",
            pwd: "/tmp/local",
            sshState: .remote(endpoint),
            remotePromptDirectory: "~/aiworkspace")

        #expect(VerticalTabRail.groupPath(for: sshCmdTab, localHostnames: localNames) == "~/aiworkspace")
        #expect(VerticalTabRail.groupLabel(for: VerticalTabRail.groupPath(for: sshCmdTab, localHostnames: localNames)) == "aiworkspace")
        #expect(VerticalTabRail.groupPath(for: clonedSshTab, localHostnames: localNames) == "~")
        #expect(VerticalTabRail.groupLabel(for: VerticalTabRail.groupPath(for: clonedSshTab, localHostnames: localNames)) == "~")
        #expect(VerticalTabRail.groupPath(for: titleOverridesPrompt, localHostnames: localNames) == "~/go/pkg")

        let unknownCloned = makeTab(
            title: "/usr/bin/ssh -o SendEnv=COLORTERM -L 8080:localhost:80 alice@198.51.100.42",
            pwd: "/tmp/local",
            sshState: .unknown)
        #expect(VerticalTabRail.remoteHost(for: unknownCloned, localHostnames: localNames) == "198.51.100.42")
        #expect(VerticalTabRail.groupPath(for: unknownCloned, localHostnames: localNames).isEmpty)

        let envPrefixedCloned = makeTab(
            title: "/usr/bin/env TERM=xterm-256color /usr/bin/ssh -t -o SendEnv=COLORTERM alice@198.51.100.42 'cd -- \"$HOME\"/aiworkspace 2>/dev/null; exec \"$SHELL\" -l'",
            pwd: "/tmp/local",
            sshState: .unknown)
        #expect(VerticalTabRail.remoteHost(for: envPrefixedCloned, localHostnames: localNames) == "198.51.100.42")
        #expect(VerticalTabRail.groupPath(for: envPrefixedCloned, localHostnames: localNames).isEmpty)

        let wrapperCloned = makeTab(
            title: "/Applications/Adeck.app/Contents/MacOS/adeck +ssh --terminfo=false -- -t alice@198.51.100.42 'cd -- \"$HOME\"/aiworkspace 2>/dev/null; exec \"$SHELL\" -l'",
            pwd: "/tmp/local",
            sshState: .unknown)
        #expect(VerticalTabRail.remoteHost(for: wrapperCloned, localHostnames: localNames) == "198.51.100.42")
        #expect(VerticalTabRail.groupPath(for: wrapperCloned, localHostnames: localNames).isEmpty)
    }

    private func makeTab(
        title: String, pwd: String? = "/tmp", sshState: SSHConnectionState = .unknown,
        surfaceTitles: [WindowTabsModel.Tab.SurfaceTitle] = [],
        remotePromptDirectory: String? = nil
    ) -> WindowTabsModel.Tab {
        let window = NSWindow(contentRect: .zero, styleMask: [], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        return WindowTabsModel.Tab(
            id: ObjectIdentifier(window), title: title, surfaceTitles: surfaceTitles, isSelected: false,
            hasBell: false, hasAgentAttention: false, tabColor: .none, window: window, pwd: pwd,
            sshConnectionState: sshState, remotePromptDirectory: remotePromptDirectory)
    }
}
