import SwiftUI

@main
struct BiteFMWatchApp: App {
    @StateObject private var link = PhoneLink.shared

    var body: some Scene {
        WindowGroup {
            RemoteView()
                .environmentObject(link)
                .onOpenURL { url in
                    // Complication angetippt → zuletzt Gespieltes auf dem iPhone fortsetzen.
                    if url == WatchRemote.resumeURL {
                        link.send(.resume)
                    }
                }
        }
    }
}
