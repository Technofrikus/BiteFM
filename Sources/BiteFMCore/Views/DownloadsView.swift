#if os(iOS)
import SwiftUI
import SwiftData

/// Tab „Downloads“: heruntergeladene Sendungen, Verwaltung und Einstellungen.
struct DownloadsView: View {
    @Environment(\.modelContext) private var modelContext
    @EnvironmentObject private var downloadManager: IOSDownloadManager
    @EnvironmentObject private var playerManager: AudioPlayerManager
    @EnvironmentObject private var apiClient: APIClient
    @EnvironmentObject private var favoritePlayedStore: FavoritePlayedStore
    @EnvironmentObject private var nowPlayingDetail: NowPlayingDetailStore

    @Query(sort: [
        SortDescriptor(\StoredDownloadedEpisode.broadcastDate, order: .reverse),
        SortDescriptor(\StoredDownloadedEpisode.terminID, order: .reverse)
    ])
    private var allEpisodes: [StoredDownloadedEpisode]

    @State private var showSettings = false
    @State private var showDeleteAllConfirm = false
    @State private var showDeletePlayedConfirm = false
    @State private var editMode: EditMode = .inactive
    @State private var selection = Set<Int>()

    /// Memo-Cache für die sortierte/ranking-Reihenfolge. Wird nur neu berechnet, wenn sich die
    /// rohen `allEpisodes` ändern — nicht bei jedem `body`-Durchlauf (der z. B. durch das
    /// `downloadManager`-EnvironmentObject bei Fortschritts-Ticks erneut feuert).
    @State private var listRowsCache: [StoredDownloadedEpisode]?

    /// Summe der fertigen Downloads (inkl. Dateigröße von der Platte, falls `fileSizeBytes` fehlt).
    /// Memoiziert über `totalDownloadedBytesCache`, da es über alle Reihen iteriert.
    @State private var totalDownloadedBytesCache: Int64 = 0

    /// Freier Gerätespeicher; wird in `refreshCaches()` aktualisiert.
    @State private var deviceFreeBytesCache: Int64?

    private var listRows: [StoredDownloadedEpisode] {
        listRowsCache ?? allEpisodes
    }

    /// Befüllt `listRowsCache`/`totalDownloadedBytesCache` außerhalb von `body` (in `.task`/`.onChange`).
    private func refreshCaches() {
        let sorted = allEpisodes.sorted { lhs, rhs in
            let lRank = rowRank(lhs)
            let rRank = rowRank(rhs)
            if lRank != rRank { return lRank < rRank }
            if lhs.broadcastDate != rhs.broadcastDate { return lhs.broadcastDate > rhs.broadcastDate }
            return lhs.terminID > rhs.terminID
        }
        listRowsCache = sorted
        deviceFreeBytesCache = IOSDownloadManager.deviceFreeBytes()
        totalDownloadedBytesCache = sorted
            .filter { $0.status == .downloaded }
            .reduce(Int64(0)) { $0 + IOSDownloadManager.effectiveDownloadedAudioBytes(for: $1) }
    }

    /// Downloading/queued first, then failed, then completed (still date order within groups).
    private func rowRank(_ row: StoredDownloadedEpisode) -> Int {
        switch row.status {
        case .downloading, .queued, .preparing, .awaitingBudgetDecision: return 0
        case .failed: return 1
        case .downloaded: return 2
        }
    }

    /// Summe der fertigen Downloads (inkl. Dateigröße von der Platte, falls `fileSizeBytes` fehlt).
    private var totalDownloadedAudioBytes: Int64 {
        totalDownloadedBytesCache
    }

    var body: some View {
        Group {
            if listRows.isEmpty {
                ContentUnavailableView {
                    Label("Keine Downloads", systemImage: "arrow.down.circle")
                } description: {
                    Text("Lade Sendungen aus dem Archiv oder den Favoriten herunter, um sie offline anzuhören.")
                } actions: {
                    Button("Download-Einstellungen") {
                        showSettings = true
                    }
                    .buttonStyle(.bordered)
                }
            } else {
                List(selection: $selection) {
                    Section {
                        ForEach(listRows, id: \.terminID) { row in
                            let item = row.toArchiveItem()
                            makeBroadcastRow(
                                item: item,
                                metaLineSizeSuffix: downloadSizeLabel(for: row),
                                showTimeInDateLine: false,
                                showDownloadSpeed: true,
                                favoritePlayed: favoritePlayedStore.state
                            )
                            .tag(row.terminID)
                            .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                Button(role: .destructive) {
                                    selection.remove(row.terminID)
                                    downloadManager.removeDownload(for: row.terminID)
                                } label: {
                                    Label("Löschen", systemImage: "trash")
                                }
                            }
                        }
                    } footer: {
                        VStack(spacing: 4) {
                            if totalDownloadedAudioBytes > 0 {
                                HStack(alignment: .firstTextBaseline, spacing: 8) {
                                    Text("Belegter Speicher")
                                    Spacer(minLength: 8)
                                    Text(Self.formatStorageBytes(totalDownloadedAudioBytes))
                                        .fontWeight(.medium)
                                        .monospacedDigit()
                                }
                            }
                            if let hint = downloadManager.networkWaitHint {
                                HStack {
                                    Text(hint)
                                    Spacer(minLength: 8)
                                }
                            }
                            if let free = deviceFreeBytesCache {
                                HStack(alignment: .firstTextBaseline, spacing: 8) {
                                    Text("Freier Speicher   ")
                                    Spacer(minLength: 8)
                                    Text(Self.formatStorageBytes(free))
                                        .fontWeight(.medium)
                                        .monospacedDigit()
                                }
                            }
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textCase(nil)
                    }
                }
                .listStyle(.insetGrouped)
                .environment(\.editMode, $editMode)
                .onChange(of: listRows.map(\.terminID)) { _, ids in
                    let valid = Set(ids)
                    selection = selection.intersection(valid)
                }
            }
        }
        .navigationTitle("Downloads")
        .navigationBarTitleDisplayMode(.large)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button {
                    withAnimation {
                        editMode = editMode == .active ? .inactive : .active
                        if editMode == .inactive { selection.removeAll() }
                    }
                } label: {
                    if editMode == .active {
                        Image(systemName: "checkmark")
                            .fontWeight(.semibold)
                    } else {
                        Image(systemName: "pencil")
                            .fontWeight(.semibold)
                    }
                }
                .accessibilityLabel(editMode == .active ? "Fertig" : "Bearbeiten")
            }
            ToolbarItem(placement: .topBarTrailing) {
                HStack {
                    if editMode == .active, !selection.isEmpty {
                        Button("Löschen (\(selection.count))", role: .destructive) {
                            for id in selection {
                                downloadManager.removeDownload(for: id)
                            }
                            selection.removeAll()
                            withAnimation {
                                editMode = .inactive
                            }
                        }
                    }
                    Button {
                        showDeletePlayedConfirm = true
                    } label: {
                        Label("Gehörte löschen", systemImage: "checkmark.circle")
                    }
                    .disabled(!hasPlayedDownloads)
                    Button {
                        showDeleteAllConfirm = true
                    } label: {
                        Label("Alle löschen", systemImage: "trash")
                    }
                    .disabled(listRows.isEmpty)
                    Button {
                        showSettings = true
                    } label: {
                        Image(systemName: "gearshape")
                    }
                    .accessibilityLabel("Download-Einstellungen")
                }
            }
        }
        .broadcastInspector(isPresented: nowPlayingDetail.isPresentedBinding, selectedItem: nowPlayingDetail.itemBinding)
        .sheet(isPresented: $showSettings) {
            DownloadsSettingsView()
                .environmentObject(downloadManager)
        }
        .alert("Alle Downloads löschen?", isPresented: $showDeleteAllConfirm) {
            Button("Alle löschen", role: .destructive) {
                deleteAllDownloads()
            }
            Button("Abbrechen", role: .cancel) {}
        } message: {
            Text("Alle heruntergeladenen Sendungen und zugehörigen Dateien werden von diesem Gerät entfernt.")
        }
        .alert("Gehörte Downloads löschen?", isPresented: $showDeletePlayedConfirm) {
            Button("Gehörte löschen", role: .destructive) {
                deletePlayedDownloads()
            }
            Button("Abbrechen", role: .cancel) {}
        } message: {
            Text("Alle bereits abgespielten heruntergeladenen Sendungen und zugehörigen Dateien werden von diesem Gerät entfernt.")
        }
        .task {
            await downloadManager.runForegroundMaintenance()
            refreshCaches()
        }
        .onChange(of: allEpisodes) { _, _ in refreshCaches() }
    }

    private func deleteAllDownloads() {
        let fd = FetchDescriptor<StoredDownloadedEpisode>()
        guard let rows = try? modelContext.fetch(fd) else { return }
        let ids = rows.map(\.terminID)
        for id in ids {
            downloadManager.removeDownload(for: id)
        }
    }

    private var hasPlayedDownloads: Bool {
        listRows.contains { apiClient.isPlayed(broadcastID: $0.terminID) }
    }

    private func deletePlayedDownloads() {
        let fd = FetchDescriptor<StoredDownloadedEpisode>()
        guard let rows = try? modelContext.fetch(fd) else { return }
        for row in rows where apiClient.isPlayed(broadcastID: row.terminID) {
            downloadManager.removeDownload(for: row.terminID)
        }
    }

    /// MB-Anzeige: fertig = messen aus Datei; unterwegs = erwartete Größe aus HEAD.
    private func downloadSizeLabel(for row: StoredDownloadedEpisode) -> String? {
        let bytes = row.fileSizeBytes > 0 ? row.fileSizeBytes : row.expectedSizeBytes
        guard bytes > 0 else { return nil }
        return downloadMegabytesString(bytes: bytes, tilde: row.status != .downloaded)
    }

    private func downloadMegabytesString(bytes: Int64, tilde: Bool) -> String {
        let mb = Double(bytes) / (1024 * 1024)
        let core: String
        if mb >= 100 { core = String(format: "%.0f MB", mb) }
        else { core = String(format: "%.1f MB", mb) }
        return tilde ? "~\(core)" : core
    }

    fileprivate static func formatStorageBytes(_ bytes: Int64) -> String {
        guard bytes > 0 else { return "0 MB" }
        let gb = Double(bytes) / (1024 * 1024 * 1024)
        if gb >= 1 {
            return String(format: "%.2f GB", gb)
        }
        let mb = Double(bytes) / (1024 * 1024)
        if mb >= 100 { return String(format: "%.0f MB", mb) }
        return String(format: "%.1f MB", mb)
    }
}

/// Auch direkt aus der „Mobile Daten?“-Rückfrage des `IOSDownloadManager` präsentiert.
struct DownloadsSettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @EnvironmentObject private var downloadManager: IOSDownloadManager
    @ObservedObject private var preferences = DownloadPreferences.shared

    /// Aus der Rückfrage heraus liegt die Ansicht womöglich über einem anderen Sheet (z. B. der
    /// Warteschlange); die Abmelde-Bestätigung am Root wäre dann verdeckt. Dort darum ohne „Abmelden“.
    var showsLogout = true

    @State private var maxPickIndex: Int = 2
    @State private var retentionWeeks: Int = 0

    private let maxOptions = StoredDownloadSettings.storageLimitOptions

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Speicher für Downloads", selection: $maxPickIndex) {
                        ForEach(maxOptions.indices, id: \.self) { i in
                            Text(maxOptions[i].label).tag(i)
                        }
                    }
                    .onChange(of: maxPickIndex) { _, _ in saveSettings() }
                } footer: {
                    Text(storageBudgetFooterText)
                }

                Section {
                    Picker("Automatisch löschen nach", selection: $retentionWeeks) {
                        Text("Nie").tag(0)
                        Text("1 Woche").tag(1)
                        Text("2 Wochen").tag(2)
                        Text("3 Wochen").tag(3)
                        Text("4 Wochen").tag(4)
                    }
                    .onChange(of: retentionWeeks) { _, _ in saveSettings() }
                } footer: {
                    Text("Nur abgeschlossene Downloads; die aktuell laufende Wiedergabe wird nicht gelöscht.")
                }

                Section {
                    Picker("Mobile Daten", selection: $preferences.cellularPolicy) {
                        ForEach(CellularDownloadPolicy.allCases, id: \.self) { policy in
                            Text(policy.label).tag(policy)
                        }
                    }
                } footer: {
                    Text("Ob Downloads mobile Daten nutzen dürfen – gilt auch für einen persönlichen Hotspot. „Nachfragen“ fragt, sobald ein Download außerhalb des WLANs ansteht – höchstens einmal pro App-Start; bis dahin wartet er auf WLAN.")
                }

                Section {
                    Toggle("Warteschlange automatisch laden", isOn: $preferences.autoDownloadQueue)
                } footer: {
                    Text("Sendungen in der Warteschlange werden heruntergeladen und nach dem Hören wieder gelöscht. Selbst gestartete Downloads bleiben erhalten. Im Datensparmodus und bei vollem Speicherlimit wird nicht automatisch geladen.")
                }

                if showsLogout {
                    Section {
                        Button("Abmelden", role: .destructive) {
                            // Sheet zuerst schließen: Die Bestätigung hängt am Root (`ContentView`) und wäre sonst verdeckt.
                            dismiss()
                            Task { @MainActor in
                                try? await Task.sleep(nanoseconds: 400_000_000)
                                APIClient.shared.requestLogoutConfirmation()
                            }
                        }
                    } header: {
                        Text("Konto")
                    }
                }
            }
            .navigationTitle("Download-Einstellungen")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Fertig") { dismiss() }
                }
            }
            .onAppear { loadSettings() }
        }
    }

    private func loadSettings() {
        guard let s = try? StoredDownloadSettings.fetchOrCreate(context: modelContext) else { return }
        if let idx = maxOptions.firstIndex(where: { $0.bytes == s.maxDownloadStorageBytes }) {
            maxPickIndex = idx
        } else {
            let nearest = maxOptions.enumerated().min(by: { abs($0.element.bytes - s.maxDownloadStorageBytes) < abs($1.element.bytes - s.maxDownloadStorageBytes) })?.offset ?? 0
            maxPickIndex = nearest
            s.maxDownloadStorageBytes = maxOptions[nearest].bytes
            try? modelContext.save()
        }
        retentionWeeks = min(4, max(0, s.retentionWeeks))
    }

    private func saveSettings() {
        guard let s = try? StoredDownloadSettings.fetchOrCreate(context: modelContext) else { return }
        s.maxDownloadStorageBytes = maxOptions[min(maxPickIndex, maxOptions.count - 1)].bytes
        s.retentionWeeks = retentionWeeks
        try? modelContext.save()
        Task {
            await downloadManager.runForegroundMaintenance()
        }
    }

    private var storageBudgetFooterText: String {
        let used = (try? IOSDownloadManager.totalDownloadedBytes(context: modelContext)) ?? 0
        let usedStr = DownloadsView.formatStorageBytes(used)
        let freeStr = IOSDownloadManager.deviceFreeBytes().map { DownloadsView.formatStorageBytes($0) } ?? "unbekannt"
        return "Nur die heruntergeladenen Audiodateien. Aktuell belegt: \(usedStr). Frei auf dem Gerät: \(freeStr). Wenn das Limit voll ist, kannst du älteste Sendungen löschen oder das Limit hier erhöhen."
    }
}

#endif
