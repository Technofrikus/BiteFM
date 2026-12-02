import AppIntents
import BiteFMCore

/// „BiteFM fortsetzen“ — für Siri, Kurzbefehle, Action Button und Kontrollzentrum. `AudioPlaybackIntent`
/// erlaubt iOS, die App dafür im Hintergrund zu starten und Audio zu beginnen, ohne sie zu öffnen.
struct ResumePlaybackIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "BiteFM fortsetzen"
    static let description = IntentDescription("Setzt fort, was zuletzt in BiteFM lief – Archiv-Ausgabe oder Livestream.")
    static let openAppWhenRun = false

    @MainActor
    func perform() async throws -> some IntentResult {
        guard AudioPlayerManager.shared.resumeLastPlayback() else {
            throw ResumeError.nothingToResume
        }
        return .result()
    }

    enum ResumeError: Error, CustomLocalizedStringResourceConvertible {
        case nothingToResume
        var localizedStringResource: LocalizedStringResource { "Es gibt nichts zum Fortsetzen." }
    }
}

struct PausePlaybackIntent: AudioPlaybackIntent {
    static let title: LocalizedStringResource = "BiteFM pausieren"
    static let openAppWhenRun = false

    @MainActor
    func perform() async throws -> some IntentResult {
        AudioPlayerManager.shared.pause()
        return .result()
    }
}

struct BiteFMShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: ResumePlaybackIntent(),
            phrases: [
                "\(.applicationName) fortsetzen",
                "\(.applicationName) weiter abspielen",
                "Spiele \(.applicationName) weiter"
            ],
            shortTitle: "Fortsetzen",
            systemImageName: "play.fill"
        )
        AppShortcut(
            intent: PausePlaybackIntent(),
            phrases: ["\(.applicationName) pausieren"],
            shortTitle: "Pausieren",
            systemImageName: "pause.fill"
        )
    }
}
