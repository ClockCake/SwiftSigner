import SwiftUI

/// 应用主入口（支持全局明暗切换、iPad 多窗口台前调度与妙控键盘菜单快捷键）
@main
struct SwiftSignerApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var store = SignerStore()
    @StateObject private var nav = NavigationCoordinator()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(store)
                .environmentObject(nav)
                .preferredColorScheme(store.appearanceMode.preferredColorScheme)
        }
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase == .active {
                store.resumePendingInstallMonitors()
            }
        }
        .commands {
            CommandMenu("签名与导航") {
                Button("证书与有效期") {
                    nav.selectedTab = .certificates
                }
                .keyboardShortcut("1", modifiers: [.command])

                Button("IPA 签名工作台") {
                    nav.selectedTab = .sign
                }
                .keyboardShortcut("2", modifiers: [.command])

                Button("已签应用库") {
                    nav.selectedTab = .signedApps
                }
                .keyboardShortcut("3", modifiers: [.command])

                Button("系统设置") {
                    nav.selectedTab = .settings
                }
                .keyboardShortcut("4", modifiers: [.command])

                Divider()

                Button("导入签名证书...") {
                    nav.selectedTab = .certificates
                    nav.triggerImportCertSheet = true
                }
                .keyboardShortcut("i", modifiers: [.command])

                Button("选择待签名 IPA...") {
                    nav.selectedTab = .sign
                    nav.triggerPickIPADialog = true
                }
                .keyboardShortcut("o", modifiers: [.command])

                Divider()

                Picker("外观模式", selection: $store.appearanceMode) {
                    ForEach(AppearanceMode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
            }
        }
    }
}
