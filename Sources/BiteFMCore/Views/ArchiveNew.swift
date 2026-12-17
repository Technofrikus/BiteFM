import SwiftUI
import SwiftData

struct ArchiveNew: View {
    @EnvironmentObject private var apiClient: APIClient
    @EnvironmentObject private var activePlayback: ActivePlaybackStore
    @EnvironmentObject private var favoritePlayedStore: FavoritePlayedStore
    @EnvironmentObject private var nowPlayingDetail: NowPlayingDetailStore
    @Environment(\.modelContext) private var modelContext
    #if os(iOS)
    @EnvironmentObject private var downloadManager: IOSDownloadManager
    #endif

    @Query(sort: [
        SortDescriptor(\StoredArchiveItem.datum, order: .reverse),
        SortDescriptor(\StoredArchiveItem.startTime, order: .reverse)
    ]) 
    private var storedItems: [StoredArchiveItem]
    
    /// iPhone-Tab „Aktuell“: flache Live-Zeile über den neuen Sendungen (Mac/iPad haben Live in der Sidebar).
    private let showsLiveCard: Bool

    init(showsLiveCard: Bool = false) {
        self.showsLiveCard = showsLiveCard
    }

    /// Welche Zeilen gerade sichtbar sind, um oben den obersten sichtbaren Tag als Titel zu zeigen.
    /// Nicht beobachtet: nur `visibleDayTitle` löst Neuzeichnen aus.
    @State private var visibleRows = VisibleRowTracker()
    @State private var visibleDayTitle: String?

    @State private var hidePlayed = false
    @State private var favoritesOnly = false
    /// Narrow snapshot of the favorite/played state `BroadcastRow` needs, sourced from the
    /// shared `FavoritePlayedStore` (no per-view `@State` or `.onChange` duplication).

    /// Deep sectioning module: owns both memo-caches and collation rules.
    @State private var sectioner = ArchiveSectioner()

    private var filteredItems: [StoredArchiveItem] {
        var items = storedItems
        if hidePlayed {
            let pinnedTerminID: Int? = activePlayback.isActivePlaying ? nil : activePlayback.activeTerminID
            items = items.filter { stored in
                !apiClient.isPlayed(broadcastID: stored.terminID) || stored.terminID == pinnedTerminID
            }
        }
        if favoritesOnly {
            items = items.filter { apiClient.isFavorite(slug: $0.sendungSlug, title: $0.sendungTitel) }
        }
        return items
    }

    /// Befüllt den `sectioner`-Cache außerhalb von `body` (in `.task`/`.onChange`), damit kein
    /// State während des View-Updates mutiert wird.
    private func refreshDaySections() {
        // sectioner.sectionByDay(_:) hat seinen eigenen internen Cache;
        // dieser Aufruf wärmt den Cache auf, damit der `body`-Zugriff nur "cached hit" sieht.
        _ = sectioner.sectionByDay(filteredItems)
    }

    private var emptyFilterUnavailable: (title: String, systemImage: String, description: String) {
        if hidePlayed && favoritesOnly {
            let anyFavoriteInList = storedItems.contains { apiClient.isFavorite(slug: $0.sendungSlug, title: $0.sendungTitel) }
            if !anyFavoriteInList {
                return (
                    title: "Keine Favoriten-Sendungen",
                    systemImage: "heart",
                    description: "In dieser Liste sind keine Sendungen von als Favorit markierten Sendereihen."
                )
            }
            return (
                title: "Keine passenden Sendungen",
                systemImage: "checkmark.circle",
                description: "Keine ungehörten Sendungen von Favoriten-Sendungen in dieser Liste."
            )
        }
        if hidePlayed {
            return (
                title: "Alle Sendungen gehört",
                systemImage: "checkmark.circle",
                description: "Du hast alle aktuellen Sendungen in dieser Liste bereits gehört."
            )
        }
        if favoritesOnly {
            return (
                title: "Keine Favoriten-Sendungen",
                systemImage: "heart",
                description: "In dieser Liste sind keine Sendungen von als Favorit markierten Sendereihen."
            )
        }
        preconditionFailure("emptyFilterUnavailable without active filters")
    }
    
    var body: some View {
        let filtered = filteredItems
        // Rein lesend: Cache des Sectioners nutzt eigenes Signatur-Memo; KEIN State-Write in `body`.
        let sections = sectioner.sectionByDay(filtered)
        ZStack {
            ScrollViewReader { proxy in
                List {
                    if showsLiveCard {
                        Section {
                            LiveNowCard()
                                .listRowInsets(EdgeInsets(top: 4, leading: 12, bottom: 4, trailing: 12))
                                .onAppear {
                                    visibleRows.liveCardVisible = true
                                    updateVisibleDayTitle(order: sections)
                                }
                                .onDisappear {
                                    visibleRows.liveCardVisible = false
                                    updateVisibleDayTitle(order: sections)
                                }
                        }
                    }
                    ForEach(sections, id: \.dayStart) { section in
                        Section(header: Text(section.header)) {
                            let rows = section.items
                            ForEach(Array(rows.enumerated()), id: \.element.terminID) { idx, storedItem in
                                let isFirst = idx == 0
                                let isLast = idx == rows.count - 1
                                let top: CGFloat = isFirst ? 12 : 4
                                let bottom: CGFloat = isLast ? 12 : 4
                                let item = storedItem.toArchiveItem()
                                let favoriteAction: (() -> Void)? = apiClient.isLoggedIn
                                    ? { Task { await apiClient.toggleFavoriteBroadcast(slug: item.sendungSlug, displayTitle: item.sendungTitel) } }
                                    : nil

                                makeBroadcastRow(
                                    item: item,
                                    onFavoriteTap: favoriteAction,
                                    favoritePlayed: favoritePlayedStore.state
                                )
                                // Erste/letzte echte Row schaffen die Section-Luft; keine extra
                                // Spacer-Zeile, da `List` sonst eine Mindesthöhe erzwingt.
                                .listRowInsets(EdgeInsets(top: top, leading: 10, bottom: bottom, trailing: 12))
                                .id(storedItem.terminID)
                                .modifier(VisibleRowReporter(enabled: showsLiveCard) { visible in
                                    visibleRows.setRow(storedItem.terminID, day: section.dayStart, visible: visible)
                                    updateVisibleDayTitle(order: sections)
                                })
                            }
                            }
                        }
                    }
                .refreshable {
                    await apiClient.fetchArchive()
                }
                #if os(iOS)
                .listStyle(.insetGrouped)
                #else
                .listStyle(.inset)
                #endif
                // Mit Live-Karte bleibt die Liste sichtbar, damit Live auch bei leerem Filter erreichbar ist.
                .opacity(filtered.isEmpty && !showsLiveCard ? 0 : 1)
                .task {
                    await apiClient.fetchArchive()
                    refreshDaySections()
                }
                .onChange(of: storedItems) { _, _ in
                    // Kein Scroll-Anker-Restore mehr.
                    refreshDaySections()
                }
                .onChange(of: filteredItems) { _, _ in
                    refreshDaySections()
                }
            }
            
            if filtered.isEmpty && !storedItems.isEmpty {
                let empty = emptyFilterUnavailable
                ContentUnavailableView {
                    Label(empty.title, systemImage: empty.systemImage)
                } description: {
                    Text(empty.description)
                } actions: {
                    Button("Filter zurücksetzen") {
                        hidePlayed = false
                        favoritesOnly = false
                    }
                    .buttonStyle(.bordered)
                }
            }
        }
        .environment(\.offersContinuousPlayback, true)
        .broadcastInspector(isPresented: nowPlayingDetail.isPresentedBinding, selectedItem: nowPlayingDetail.itemBinding)
        .modifier(PhoneTabTitle(enabled: showsLiveCard, title: visibleDayTitle ?? "Aktuell"))
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Button(action: { hidePlayed.toggle() }) {
                        Label(
                            hidePlayed ? "Gehörte einblenden" : "Gehörte ausblenden",
                            systemImage: hidePlayed ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle"
                        )
                    }

                    Button(action: { favoritesOnly.toggle() }) {
                        Label(
                            favoritesOnly ? "Alle Sendungen" : "Nur Favoriten-Sendungen",
                            systemImage: favoritesOnly ? "heart.fill" : "heart"
                        )
                    }

                    #if os(macOS)
                    Button(action: { nowPlayingDetail.toggle() }) {
                        Label(nowPlayingDetail.isPresented ? "Details ausblenden" : "Details anzeigen", systemImage: "sidebar.right")
                    }
                    #endif
                } label: {
                    Image(systemName: "slider.horizontal.3")
                }
                .help("Optionen")
            }
        }
        .onDisappear {
            // Kein Scroll-Anker-Restore mehr: Scroll-Position wird nicht mehr gespeichert.
        }
    }
}

// MARK: - Sichtbarer Tag als Titel (iPhone-Tab „Aktuell“)

typealias ArchiveDaySection = (dayStart: Date, header: String, items: [StoredArchiveItem])

extension ArchiveNew {
    /// Live-Karte sichtbar → „Aktuell“; sonst der Tag der obersten sichtbaren Zeile.
    fileprivate func updateVisibleDayTitle(order: [ArchiveDaySection]) {
        guard showsLiveCard else { return }
        var title: String?
        if !visibleRows.liveCardVisible {
            title = order.first(where: { visibleRows.isDayVisible($0.dayStart) })?.header
        }
        if title != visibleDayTitle {
            visibleDayTitle = title
        }
    }
}

/// Nicht beobachtete Ablage der sichtbaren Zeilen (Änderungen lösen kein Neuzeichnen aus).
final class VisibleRowTracker {
    var liveCardVisible = false
    private var visibleRowDays: [Int: Date] = [:]

    func setRow(_ id: Int, day: Date, visible: Bool) {
        visibleRowDays[id] = visible ? day : nil
    }

    func isDayVisible(_ day: Date) -> Bool {
        visibleRowDays.values.contains(day)
    }
}

/// `onAppear`/`onDisappear` kommen in `List` zuverlässig, wenn eine Zeile ins Bild kommt oder es verlässt —
/// anders als Positionsmessungen, die beim Scrollen von UIKit nicht immer neu ausgelöst werden.
private struct VisibleRowReporter: ViewModifier {
    let enabled: Bool
    let report: (Bool) -> Void

    func body(content: Content) -> some View {
        if enabled {
            content
                .onAppear { report(true) }
                .onDisappear { report(false) }
        } else {
            content
        }
    }
}

private struct PhoneTabTitle: ViewModifier {
    let enabled: Bool
    let title: String

    func body(content: Content) -> some View {
        if enabled {
            content.navigationTitle(title)
        } else {
            content
        }
    }
}
