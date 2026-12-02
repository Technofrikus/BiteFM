import SwiftUI
import WidgetKit

/// Complication: Antippen öffnet die Watch-App mit `bitefm-watch://resume`, die dann die iPhone-App
/// fortsetzen lässt (zuletzt Gespieltes, nicht automatisch Live).
struct ComplicationEntry: TimelineEntry {
    let date: Date
    let state: WatchRemote.State
}

struct ComplicationProvider: TimelineProvider {
    func placeholder(in context: Context) -> ComplicationEntry {
        ComplicationEntry(date: Date(), state: .init(kind: .archive, terminID: nil, title: "Sendung", subtitle: "", songTitle: nil, isPlaying: false,
                                                     isPreparing: false, canSkipNext: false, errorMessage: nil, updatedAt: Date()))
    }

    func getSnapshot(in context: Context, completion: @escaping (ComplicationEntry) -> Void) {
        completion(ComplicationEntry(date: Date(), state: loadState()))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<ComplicationEntry>) -> Void) {
        // Aktualisiert wird nur, wenn die Watch-App neuen Zustand vom iPhone bekommt (reloadAllTimelines).
        completion(Timeline(entries: [ComplicationEntry(date: Date(), state: loadState())], policy: .never))
    }

    private func loadState() -> WatchRemote.State {
        WatchRemote.State.decode(UserDefaults(suiteName: WatchRemote.appGroupID)?
            .data(forKey: WatchRemote.widgetStateDefaultsKey)) ?? .empty
    }
}

struct ComplicationView: View {
    @Environment(\.widgetFamily) private var family
    let entry: ComplicationEntry

    private var state: WatchRemote.State { entry.state }
    private var symbol: String { state.isPlaying ? "waveform" : "play.fill" }
    private var detail: String {
        if state.kind == .none || state.title.isEmpty { return "Tippen zum Fortsetzen" }
        return state.title
    }

    var body: some View {
        switch family {
        case .accessoryCircular:
            ZStack {
                AccessoryWidgetBackground()
                VStack(spacing: 0) {
                    Image(systemName: symbol)
                        .font(.title3)
                    Text("BiteFM")
                        .font(.system(size: 9, weight: .semibold))
                        .minimumScaleFactor(0.6)
                }
            }
        case .accessoryCorner:
            Image(systemName: symbol)
                .font(.title3)
                .widgetLabel { Text(detail) }
        case .accessoryInline:
            Label("BiteFM · \(detail)", systemImage: symbol)
        default:
            VStack(alignment: .leading, spacing: 1) {
                Label(state.isPlaying ? "BiteFM läuft" : "BiteFM", systemImage: symbol)
                    .font(.headline)
                    .widgetAccentable()
                Text(detail)
                    .font(.body)
                    .lineLimit(1)
                Text(state.kind == .live ? "Live" : (state.subtitle.isEmpty ? "Weiter hören" : state.subtitle))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

@main
struct BiteFMComplication: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "BiteFMResume", provider: ComplicationProvider()) { entry in
            ComplicationView(entry: entry)
                .containerBackground(.clear, for: .widget)
                .widgetURL(WatchRemote.resumeURL)
        }
        .configurationDisplayName("BiteFM fortsetzen")
        .description("Setzt auf dem iPhone fort, was zuletzt lief.")
        .supportedFamilies([.accessoryCircular, .accessoryRectangular, .accessoryInline, .accessoryCorner])
    }
}
