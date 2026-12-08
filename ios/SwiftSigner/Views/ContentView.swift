import SwiftUI

/// 顶级导航栏目枚举
enum AppSectionTab: String, Hashable {
    case certificates
    case sign
    case signedApps
    case location
    case settings
}

/// 主导航容器（采用 iOS/iPadOS 18+ Tab 与 sidebarAdaptable，无缝适配 iPhone、iPhone Duo 与 iPad 侧边栏/悬浮胶囊栏）
struct ContentView: View {
    @EnvironmentObject private var store: SignerStore
    @EnvironmentObject private var nav: NavigationCoordinator
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var updater = AppUpdateService.shared

    var body: some View {
        TabView(selection: $nav.selectedTab) {
            Tab("证书", systemImage: "checkmark.seal", value: .certificates) {
                CertificateListView {
                    nav.selectedTab = .sign
                }
            }

            Tab("签名", systemImage: "signature", value: .sign) {
                SignIPAView {
                    nav.selectedTab = .signedApps
                }
            }

            Tab("已签应用", systemImage: "app.badge.checkmark", value: .signedApps) {
                SignedAppsView()
            }
            .badge(store.availableSignedPackageCount)

            Tab("定位", systemImage: "location.circle", value: .location) {
                LocationSimulatorView()
            }

            Tab("设置", systemImage: "gearshape", value: .settings) {
                SettingsView()
            }
            .badge(updater.hasAvailableUpdate ? Text("新") : nil)
        }
        .tabViewStyle(.sidebarAdaptable)
        .task {
            await updater.checkForUpdatesIfNeeded()
        }
        .onChange(of: scenePhase) { _, newPhase in
            if newPhase == .active {
                Task { await updater.checkForUpdatesIfNeeded() }
            }
        }
        .sheet(isPresented: $updater.isShowingUpdateSheet) {
            AppUpdateSheet(updater: updater)
                .environmentObject(store)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
        .onOpenURL { url in
            let ext = url.pathExtension.lowercased()
            guard ext == "ipa" else { return }
            nav.selectedTab = .sign
            Task {
                _ = try? await store.importSourceIPA(from: url)
            }
        }
    }
}
