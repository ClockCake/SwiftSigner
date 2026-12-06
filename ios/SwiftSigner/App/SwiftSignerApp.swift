import SwiftUI

/// 应用主入口
@main
struct SwiftSignerApp: App {
    @StateObject private var store = SignerStore()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(store)
        }
    }
}
