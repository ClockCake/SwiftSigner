import SwiftUI

/// 主导航容器（证书、签名、已签应用、设置四大模块）
struct ContentView: View {
    @EnvironmentObject private var store: SignerStore

    var body: some View {
        TabView {
            CertificateListView()
                .tabItem {
                    Label("证书", systemImage: "checkmark.seal")
                }

            SignIPAView()
                .tabItem {
                    Label("签名", systemImage: "signature")
                }

            SignedAppsView()
                .tabItem {
                    Label("已签应用", systemImage: "app.badge.checkmark")
                }
                .badge(store.signedRecords.count)

            SettingsView()
                .tabItem {
                    Label("设置", systemImage: "gearshape")
                }
        }
    }
}
