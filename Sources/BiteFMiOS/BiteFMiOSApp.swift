import SwiftUI
import SwiftData
import UIKit
import Intents
import BiteFMCore

/// Relays background `URLSession` events so downloads can finish after the app was suspended,
/// and routes Siri media intents into the app.
final class BiteFMiOSAppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        handleEventsForBackgroundURLSession identifier: String,
        completionHandler: @escaping () -> Void
    ) {
        if identifier == IOSDownloadManager.backgroundSessionIdentifier {
            IOSDownloadManager.shared.setBackgroundCompletionHandler(completionHandler)
        } else {
            completionHandler()
        }
    }

    /// In-App Intent Handling: Antippen eines Siri-Vorschlags (siehe `NowPlayingIntentHandler`).
    func application(_ application: UIApplication, handlerFor intent: INIntent) -> Any? {
        intent is INPlayMediaIntent ? NowPlayingIntentHandler() : nil
    }
}

@main
struct BiteFMiOSApp: App {
    @UIApplicationDelegateAdaptor(BiteFMiOSAppDelegate.self) private var appDelegate

    let container: ModelContainer

    init() {
        do {
            let container = try BiteFMBootstrap.createModelContainer()
            BiteFMBootstrap.configureServices(modelContainer: container)
            // Früh aktivieren: Die Watch kann die App im Hintergrund wecken, ohne dass eine View erscheint.
            WatchRemoteServer.shared.activate()
            Self.configureTabBarBadgeAppearance()
            self.container = container
            LogManager.shared.log("ModelContainer initialized (iOS)", type: .info)
        } catch {
            LogManager.shared.log("CRITICAL ERROR: Could not initialize ModelContainer: \(error)", type: .error)
            fatalError("Could not initialize ModelContainer")
        }
    }

    /// Das Zähler-Badge am Tab „Playlist“ ist nur ein Hinweis, kein Alarm: weiß statt Systemrot.
    private static func configureTabBarBadgeAppearance() {
        let appearance = UITabBarAppearance()
        appearance.configureWithDefaultBackground()
        for itemAppearance in [appearance.stackedLayoutAppearance, appearance.inlineLayoutAppearance, appearance.compactInlineLayoutAppearance] {
            for state in [itemAppearance.normal, itemAppearance.selected] {
                state.badgeBackgroundColor = .white
                state.badgeTextAttributes = [.foregroundColor: UIColor.black]
            }
        }
        UITabBar.appearance().standardAppearance = appearance
        UITabBar.appearance().scrollEdgeAppearance = appearance
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(APIClient.shared)
                .environmentObject(LiveMetadataStore.shared)
                .environmentObject(AudioPlayerManager.shared)
                .environmentObject(ActivePlaybackStore.shared)
                .environmentObject(FavoritePlayedStore.shared)
                .environmentObject(PlaybackProgressStore.shared)
                .environmentObject(IOSDownloadManager.shared)
                .environmentObject(NowPlayingDetailStore.shared)
                .environmentObject(AppRestorationStore.shared)
        }
        .modelContainer(container)
    }
}
