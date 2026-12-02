import SwiftUI

/// Wurzel der Watch-App: Warteschlange („Als Nächstes“) und neueste ungehörte Ausgaben — nur von
/// Favoriten-Sendungen, ohne Favoriten alle ungehörten. Die Auswahl trifft das iPhone (`WatchLibraryBuilder`).
///
/// - Tippen spielt die Ausgabe auf dem iPhone ab und öffnet die Fernbedienung. Eine unterbrochene
///   Archiv-Ausgabe kommt dabei vorne in die Warteschlange.
/// - Wischen reiht ein („Als Nächstes“ / „Später“) bzw. entfernt aus der Warteschlange.
struct LibraryView: View {
    @EnvironmentObject private var link: PhoneLink
    @Environment(\.scenePhase) private var scenePhase

    /// Fernbedienung wieder aufschlagen (setzt den Navigationspfad in `BiteFMWatchApp`).
    let showRemote: () -> Void

    private var library: WatchRemote.Library { link.library }

    var body: some View {
        List {
            if let error = link.errorMessage {
                Text(error)
                    .font(.footnote)
                    .foregroundStyle(.red)
                    .listRowBackground(Color.clear)
            }

            if !library.queue.isEmpty {
                Section("Als Nächstes") {
                    ForEach(library.queue) { entry in
                        row(entry)
                            .swipeActions(edge: .trailing) {
                                Button(role: .destructive) {
                                    link.send(.dequeue, terminID: entry.terminID)
                                } label: {
                                    Label("Entfernen", systemImage: "minus.circle")
                                }
                            }
                    }
                }
            }

            Section(library.showsAllUnplayed ? "Neu · alle ungehörten" : "Neu · Favoriten") {
                if library.recent.isEmpty {
                    emptyRecent
                } else {
                    ForEach(library.recent) { entry in
                        row(entry)
                            .swipeActions(edge: .leading) {
                                Button {
                                    link.send(.playNext, terminID: entry.terminID)
                                } label: {
                                    Label("Als Nächstes", systemImage: "text.line.first.and.arrowtriangle.forward")
                                }
                                .tint(.blue)
                            }
                            .swipeActions(edge: .trailing) {
                                Button {
                                    link.send(.enqueue, terminID: entry.terminID)
                                } label: {
                                    Label("Später", systemImage: "text.append")
                                }
                                .tint(.indigo)
                            }
                    }
                }
            }
        }
        .navigationTitle("Neu im Archiv")
        .toolbar {
            // Zurück zur Fernbedienung, sobald etwas läuft oder zuletzt lief (auch Live oder ältere Ausgaben,
            // die nicht in der Liste stehen).
            if link.state.kind != .none {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(action: showRemote) {
                        Image(systemName: "waveform")
                            .symbolEffect(.variableColor.iterative, isActive: link.state.isPlaying)
                    }
                    .accessibilityLabel(link.state.isPlaying ? "Läuft gerade" : "Zuletzt gespielt")
                }
            }
        }
        .onAppear { link.refreshLibrary() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { link.refreshLibrary() }
        }
    }

    @ViewBuilder
    private var emptyRecent: some View {
        if !library.isLoaded {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Wird geladen …").foregroundStyle(.secondary)
            }
            .font(.footnote)
        } else {
            Text(library.showsAllUnplayed ? "Alles gehört." : "Alle neuen Ausgaben deiner Favoriten gehört.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }

    private func row(_ entry: WatchRemote.Library.Entry) -> some View {
        let isCurrent = link.state.kind == .archive && link.state.terminID == entry.terminID
        return Button {
            showRemote()
            if isCurrent {
                // Laufende Ausgabe nicht neu starten, nur fortsetzen.
                if !link.state.isPlaying { link.send(.resume) }
            } else {
                link.send(.play, terminID: entry.terminID)
            }
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    if isCurrent {
                        Image(systemName: link.state.isPlaying ? "speaker.wave.2.fill" : "pause.fill")
                            .font(.caption2)
                            .foregroundStyle(.tint)
                            .accessibilityLabel(link.state.isPlaying ? "Läuft" : "Pausiert")
                    }
                    Text(entry.title)
                        .font(.headline)
                        .lineLimit(2)
                }
                if !entry.subtitle.isEmpty, entry.subtitle != entry.title {
                    Text(entry.subtitle)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                Text(entry.dateLabel)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .disabled(link.isSending)
    }
}
