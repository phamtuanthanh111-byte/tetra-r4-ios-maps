import SwiftUI

@main
struct TetraR4MapsApp: App {
    @StateObject private var bridge = NativeWatchBridge()

    var body: some Scene {
        WindowGroup {
            WatchMapWebView(bridge: bridge)
                .ignoresSafeArea()
                .preferredColorScheme(.dark)
                .onOpenURL { url in
                    bridge.handleIncomingDeepLink(url)
                }
        }
    }
}
