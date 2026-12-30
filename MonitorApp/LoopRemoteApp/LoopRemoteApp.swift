import LoopCore
import LoopRemoteUI
import SwiftUI

/// Entry point for the lightweight iOS remote control companion (`LoopRemote`).
@main
struct LoopRemoteApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @State private var store = RemoteHubStore()

    var body: some Scene {
        WindowGroup {
            LoopRemoteRootView(store: store)
                .onOpenURL { url in
                    guard url.scheme?.lowercased() == "loop-remote" else { return }
                    Task {
                        do {
                            try await store.pair(payloadString: url.absoluteString)
                        } catch {
                            store.lastActionError = error.localizedDescription
                        }
                    }
                }
                .onChange(of: scenePhase) { _, phase in
                    switch phase {
                    case .active:
                        store.handleSceneDidBecomeActive()
                    case .background:
                        store.handleSceneDidEnterBackground()
                    case .inactive:
                        break
                    @unknown default:
                        break
                    }
                }
        }
    }
}
