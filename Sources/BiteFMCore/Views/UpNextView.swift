import SwiftUI

/// Seite „Als Nächstes“: laufende Ausgabe, manuelle Warteschlange und — darunter — die Endlos-Wiedergabe
/// aus „Neu im Archiv“. iPhone: eigener Tab. Mac/iPad: Eintrag in der Seitenleiste.
struct UpNextView: View {
    @EnvironmentObject private var apiClient: APIClient
    @EnvironmentObject private var playerManager: AudioPlayerManager
    @EnvironmentObject private var favoritePlayedStore: FavoritePlayedStore
    @ObservedObject private var queue = PlaybackQueueStore.shared
    @ObservedObject private var continuous = ContinuousPlaybackStore.shared
    #if os(iOS)
    @ObservedObject private var downloadPreferences = DownloadPreferences.shared
    @State private var editMode: EditMode = .inactive
    #endif
    @State private var clearConfirmationPresented = false

    var body: some View {
        List {
            nowPlayingSection
            queueSection
            continuousSettingsSection
            if continuous.isEnabled {
                continuousPreviewSections
            }
        }
        #if os(iOS)
        .listStyle(.insetGrouped)
        .environment(\.editMode, $editMode)
        .onChange(of: queue.isEmpty) { _, isEmpty in
            if isEmpty { editMode = .inactive }
        }
        #else
        .listStyle(.inset)
        #endif
        .environment(\.offersContinuousPlayback, true)
        .navigationTitle("Playlist")
        .toolbar { toolbarContent }
        .confirmationDialog("Warteschlange leeren?", isPresented: $clearConfirmationPresented, titleVisibility: .visible) {
            Button("Warteschlange leeren", role: .destructive) { queue.clear() }
        }
        .task { continuous.recompute() }
    }

    private var favoritePlayed: FavoritePlayedState { favoritePlayedStore.state }

    private func favoriteAction(for item: ArchiveItem) -> (() -> Void)? {
        guard apiClient.isLoggedIn else { return nil }
        return { Task { await apiClient.toggleFavoriteBroadcast(slug: item.sendungSlug, displayTitle: item.sendungTitel) } }
    }

    // MARK: - Läuft gerade / Zuletzt gehört

    @ViewBuilder
    private var nowPlayingSection: some View {
        if let current = playerManager.currentItem, !playerManager.isLive {
            Section("Läuft gerade") {
                makeBroadcastRow(
                    item: current,
                    onFavoriteTap: favoriteAction(for: current),
                    favoritePlayed: favoritePlayed
                )
                .moveDisabled(true)
                .deleteDisabled(true)
            }
        } else if playerManager.isLive, let interrupted = playerManager.interruptedArchiveItem {
            // Für den Live-Stream unterbrochene Ausgabe: bleibt erreichbar und setzt beim Antippen
            // an der gespeicherten Stelle fort.
            Section("Zuletzt gehört") {
                makeBroadcastRow(
                    item: interrupted,
                    onFavoriteTap: favoriteAction(for: interrupted),
                    favoritePlayed: favoritePlayed,
                    playAction: { playerManager.play(item: interrupted) }
                )
                .moveDisabled(true)
                .deleteDisabled(true)
            }
        }
    }

    // MARK: - Warteschlange

    private var queueSection: some View {
        Section {
            ForEach(queue.items) { item in
                makeBroadcastRow(
                    item: item,
                    onFavoriteTap: favoriteAction(for: item),
                    favoritePlayed: favoritePlayed,
                    playAction: { playerManager.playFromQueue(item) }
                )
                #if os(macOS)
                // Auf dem Mac gibt es kein Wischen zum Löschen.
                .contextMenu {
                    Button(role: .destructive) {
                        queue.remove(item)
                    } label: {
                        Label("Aus Warteschlange entfernen", systemImage: "minus.circle")
                    }
                }
                #endif
            }
            .onMove { queue.move(fromOffsets: $0, toOffset: $1) }
            .onDelete { queue.remove(atOffsets: $0) }
        } header: {
            HStack {
                Text("Warteschlange")
                Spacer()
                if !queue.isEmpty {
                    Text("\(queue.items.count)")
                        .monospacedDigit()
                }
            }
        } footer: {
            if queue.isEmpty {
                #if os(iOS)
                Text("Leer. Sendungen nach rechts wischen oder über ihr Kontextmenü einreihen.")
                #else
                Text("Leer. Sendungen über ihr Kontextmenü einreihen.")
                #endif
            }
        }
    }

    // MARK: - Endlos-Wiedergabe

    private var continuousSettingsSection: some View {
        Section {
            Toggle(isOn: Binding(
                get: { continuous.isEnabled },
                set: { continuous.setEnabled($0) }
            )) {
                Label("Endlos-Wiedergabe", systemImage: "infinity")
            }

            if continuous.isEnabled {
                Picker("Sendungen", selection: Binding(
                    get: { continuous.favoritesOnly },
                    set: { continuous.setFavoritesOnly($0) }
                )) {
                    Text("Alle").tag(false)
                    Text("Nur Favoriten").tag(true)
                }
                .pickerStyle(.segmented)
                #if os(macOS)
                .labelsHidden()
                #endif

                if playerManager.currentItem == nil || playerManager.isLive, let first = continuous.upcoming.first {
                    Button {
                        playerManager.playContinuous(startingAt: first)
                    } label: {
                        Label("Wiedergabe starten", systemImage: "play.fill")
                    }
                }

                if continuous.countNewer > 0 {
                    Button {
                        continuous.restartFromNewest()
                    } label: {
                        Label(newerLabel, systemImage: "arrow.counterclockwise")
                    }
                }
            }
        } header: {
            Text("Danach automatisch")
        } footer: {
            Text(continuousFooter)
        }
    }

    private var newerLabel: String {
        let n = continuous.countNewer
        return n == 1 ? "1 neuere Sendung – von vorne beginnen" : "\(n) neuere Sendungen – von vorne beginnen"
    }

    private var continuousFooter: String {
        var text = "Spielt nach der Warteschlange die Sendungen aus „Neu im Archiv“: Tage von neu nach alt, innerhalb eines Tages in Sendereihenfolge."
        if continuous.skipPlayed {
            text += " Gehörte werden übersprungen."
        }
        return text
    }

    /// Vorschau, nach Sendetag gruppiert — so ist der Sprung zum Vortag sichtbar.
    @ViewBuilder
    private var continuousPreviewSections: some View {
        let groups = Self.groupByDay(continuous.upcoming)
        if groups.isEmpty {
            Section {
                endReachedRow
            }
        } else {
            ForEach(groups, id: \.datum) { group in
                Section {
                    ForEach(group.items) { item in
                        makeBroadcastRow(
                            item: item,
                            onFavoriteTap: favoriteAction(for: item),
                            favoritePlayed: favoritePlayed,
                            playAction: { playerManager.playContinuous(startingAt: item) }
                        )
                        .moveDisabled(true)
                        .deleteDisabled(true)
                    }
                } header: {
                    Text(ArchiveSectioner.newArchiveDaySectionHeader(for: StoredArchiveItem.parseDate(group.datum)))
                }
            }
        }
    }

    private var endReachedRow: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(
                continuous.anchor == nil ? "Keine passenden Sendungen" : "Ende von „Neu im Archiv“ erreicht",
                systemImage: "checkmark.circle"
            )
            .font(.headline)
            Text(continuous.anchor == nil
                ? (continuous.favoritesOnly
                    ? "In „Neu im Archiv“ gibt es keine ungehörten Sendungen deiner Favoriten."
                    : "In „Neu im Archiv“ gibt es keine ungehörten Sendungen.")
                : "Nach der laufenden Sendung stoppt die Wiedergabe.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            if continuous.anchor != nil {
                Button("Von vorne beginnen") {
                    continuous.restartFromNewest()
                }
                .buttonStyle(.bordered)
            }
        }
        .padding(.vertical, 6)
    }

    static func groupByDay(_ items: [ArchiveItem]) -> [(datum: String, items: [ArchiveItem])] {
        var groups: [(datum: String, items: [ArchiveItem])] = []
        for item in items {
            if let last = groups.indices.last, groups[last].datum == item.datum {
                groups[last].items.append(item)
            } else {
                groups.append((item.datum, [item]))
            }
        }
        return groups
    }

    // MARK: - Toolbar

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        #if os(iOS)
        ToolbarItem(placement: .topBarLeading) {
            if !queue.isEmpty {
                Button {
                    withAnimation {
                        editMode = editMode.isEditing ? .inactive : .active
                    }
                } label: {
                    Text(editMode.isEditing ? "Fertig" : "Bearbeiten")
                }
            }
        }
        #endif
        ToolbarItem(placement: .primaryAction) {
            Menu {
                Toggle(isOn: Binding(
                    get: { continuous.skipPlayed },
                    set: { continuous.setSkipPlayed($0) }
                )) {
                    Label("Gehörte überspringen", systemImage: "checkmark.circle")
                }
                #if os(iOS)
                Toggle(isOn: $downloadPreferences.autoDownloadQueue) {
                    Label("Warteschlange automatisch laden", systemImage: "arrow.down.circle")
                }
                #endif
                Divider()
                Button(role: .destructive) {
                    clearConfirmationPresented = true
                } label: {
                    Label("Warteschlange leeren", systemImage: "trash")
                }
                .disabled(queue.isEmpty)
            } label: {
                Image(systemName: "slider.horizontal.3")
            }
            .help("Optionen")
        }
    }
}
