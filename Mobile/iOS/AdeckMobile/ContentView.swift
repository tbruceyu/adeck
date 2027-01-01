import SwiftUI

struct ContentView: View {
    @StateObject private var store = MobileStore()
    @StateObject private var networkPermission = MobileNetworkPermissionMonitor()
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        content
        .preferredColorScheme(store.appearanceMode.colorScheme)
        .tint(Theme.accent)
        .task {
            networkPermission.onAccessRestored = { [weak store] in
                guard let store else { return }
                store.clearNetworkAccessErrorIfNeeded()
                store.handleAppDidBecomeActive()
            }
            networkPermission.onNetworkPathChanged = { [weak store] signature, recoveredFromOutage in
                guard let store else { return }
                store.clearNetworkAccessErrorIfNeeded()
                store.handleNetworkPathChanged(
                    signature: signature,
                    recoveredFromOutage: recoveredFromOutage
                )
            }
            networkPermission.start(server: store.server)
        }
        .task(id: store.activeAccountID) { await store.restore() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                networkPermission.handleForeground(server: store.server)
                store.handleAppDidBecomeActive()
            } else if phase == .background {
                store.handleAppDidEnterBackground()
            }
        }
    }

    @ViewBuilder
    private var content: some View {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-uitest-login") {
            LoginView(store: store, networkPermission: networkPermission)
        } else if ProcessInfo.processInfo.arguments.contains("-uitest-settings") {
            NavigationStack {
                SettingsView(store: store)
            }
        } else if ProcessInfo.processInfo.arguments.contains("-uitest-terminal") {
            TerminalScreen(store: store, device: DemoData.device, demo: .terminal)
        } else if ProcessInfo.processInfo.arguments.contains("-uitest-drawer") {
            TerminalScreen(store: store, device: DemoData.device, demo: .drawer)
        } else if let accountID = store.activeAccountID, store.login != nil {
            authenticatedRoot(accountID: accountID)
        } else {
            LoginView(store: store, networkPermission: networkPermission)
        }
        #else
        if let accountID = store.activeAccountID, store.login != nil {
            authenticatedRoot(accountID: accountID)
        } else {
            LoginView(store: store, networkPermission: networkPermission)
        }
        #endif
    }

    @ViewBuilder
    private func authenticatedRoot(accountID: String) -> some View {
        AgentRootView(store: store)
            .id(accountID)
            .safeAreaInset(edge: .top, spacing: 0) {
                if networkPermission.status == .restricted {
                    NetworkPermissionBannerView(
                        isProbing: networkPermission.isProbing,
                        onOpenSettings: { networkPermission.openSystemSettings() },
                        onRetry: { networkPermission.retry(server: store.server) }
                    )
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(Theme.bg)
                }
            }
    }
}

#if DEBUG
enum DemoData {
    static let device = RemoteDevice(
        id: "1", name: "Production", online: true,
        last_seen: ISO8601DateFormatter().string(from: Date()), terminal_count: 3
    )
    static let terminal = RemoteTerminal(id: "t1", name: "ubuntu@数据库", ended: false)
    static let terminals = [
        RemoteTerminal(id: "t1", name: "生产环境", ended: false),
        RemoteTerminal(id: "t2", name: "数据库", ended: false),
        RemoteTerminal(id: "t3", name: "网关代理", ended: false)
    ]
    static var snapshot: String {
        let gray = "\u{1b}[38;2;163;167;177m"
        let green = "\u{1b}[1;38;2;0;216;121m"
        return [
            gray + "欢迎使用 Adeck。",
            gray + "正在连接到 ubuntu@10.0.0.52（数据库）...",
            gray + "连接已成功建立。",
            "",
            green + "ubuntu@db-replica:~# psql -U postgres",
            gray + "psql (14.5 (Ubuntu 14.5-0ubuntu0.22.04.1))",
            gray + "Type \"help\" for help.",
            "",
            green + "postgres=# \\dt",
            gray + "List of relations",
            gray + "Schema | Name | Type | Owner",
            gray + "-------+------+-------+----------",
            gray + "public | users  | table | postgres",
            gray + "public | orders | table | postgres",
            gray + "(2 rows)",
            "",
            green + "postgres=# "
        ].joined(separator: "\r\n")
    }
}
#endif
