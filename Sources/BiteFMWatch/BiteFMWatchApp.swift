import SwiftUI

/// Ziele im Navigationsstapel der Watch-App. Wurzel ist die Liste „Neu im Archiv“, darüber liegt die
/// Fernbedienung — beim Start ist sie schon aufgeschlagen, der Zurück-Pfeil führt zur Liste.
enum WatchRoute: Hashable {
    case remote
}

@main
struct BiteFMWatchApp: App {
    @StateObject private var link = PhoneLink.shared
    @State private var path: [WatchRoute] = [.remote]

    var body: some Scene {
        WindowGroup {
            NavigationStack(path: $path) {
                LibraryView(showRemote: showRemote)
                    .navigationDestination(for: WatchRoute.self) { route in
                        switch route {
                        case .remote: RemoteView()
                        }
                    }
            }
            .environmentObject(link)
            .onOpenURL { url in
                // Complication angetippt → zuletzt Gespieltes auf dem iPhone fortsetzen.
                if url == WatchRemote.resumeURL {
                    showRemote()
                    link.send(.resume)
                }
            }
        }
    }

    private func showRemote() {
        if path != [.remote] { path = [.remote] }
    }
}
