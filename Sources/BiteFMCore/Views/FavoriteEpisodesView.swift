/*
  FavoriteEpisodesView.swift
  BiteFM

  Lists favorite episodes from get_favorites → shows[].
*/

import SwiftUI

struct FavoriteEpisodesView: View {
    enum SortMode: String, CaseIterable {
        case episodeDate = "Ausgabedatum"
        case favoritedAt = "Favorisiert am"
    }
    
    @EnvironmentObject private var apiClient: APIClient
    @EnvironmentObject private var playerManager: AudioPlayerManager
    @EnvironmentObject private var favoritePlayedStore: FavoritePlayedStore
    @EnvironmentObject private var nowPlayingDetail: NowPlayingDetailStore
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #if os(iOS)
    @EnvironmentObject private var downloadManager: IOSDownloadManager
    #endif
    @State private var sortMode: SortMode = .episodeDate
    /// Narrow snapshot of the favorite/played state `BroadcastRow` needs, sourced from the
    /// shared `FavoritePlayedStore` (no per-view `@State` or `.onChange` duplication).
    
    private var sortedEpisodes: [FavoriteShowItem] {
        let items = apiClient.favoriteShowItems
        switch sortMode {
        case .episodeDate:
            return items.sorted { lhs, rhs in
                let ld = lhs.episodeBroadcastDateForSort
                let rd = rhs.episodeBroadcastDateForSort
                if ld != rd { return ld > rd }
                return lhs.id > rhs.id
            }
        case .favoritedAt:
            return items.sorted { lhs, rhs in
                let lf = apiClient.resolvedFavoritedAt(for: lhs)
                let rf = apiClient.resolvedFavoritedAt(for: rhs)
                if lf != rf { return lf > rf }
                return lhs.id > rhs.id
            }
        }
    }
    
    var body: some View {
        #if os(macOS)
        NavigationStack { episodesContent }
        #else
        episodesContent
        #endif
    }

    private var episodesContent: some View {
        Group {
            if apiClient.favoriteShowItems.isEmpty {
                if apiClient.lastListRefreshFailedWithoutNetwork {
                    ContentUnavailableView(
                        "Keine Verbindung",
                        systemImage: "wifi.slash",
                        description: Text("Du bist offline oder das Netzwerk ist nicht erreichbar. Favoriten können jetzt nicht geladen werden.")
                    )
                } else {
                    ContentUnavailableView(
                        "Keine Ausgaben-Favoriten",
                        systemImage: "heart.text.square",
                        description: Text("Favorisierte Einzel-Ausgaben erscheinen hier, sobald du welche auf byte.fm speicherst.")
                    )
                }
            } else {
                ScrollViewReader { proxy in
                    List {
                        ForEach(sortedEpisodes, id: \.id) { entry in
                            let item = entry.toArchiveItem()
                            makeBroadcastRow(
                                item: item,
                                showShowTitle: false,
                                showHeart: true,
                                onFavoriteTap: apiClient.isLoggedIn
                                    ? { Task { await apiClient.toggleFavoriteEpisode(showID: item.terminID) } }
                                    : nil,
                                favoritePlayed: favoritePlayedStore.state
                            )
                            .id(entry.id)
                        }
                    }
                    #if os(iOS)
                    .listStyle(.insetGrouped)
                    #else
                    .listStyle(.inset)
                    #endif
                    .task {
                        // Kein Scroll-Anker-Restore mehr.
                    }
                    .onChange(of: apiClient.favoriteShowItems.count) { _, _ in
                        // Kein Scroll-Anker-Restore mehr.
                    }
                }
            }
        }
        .navigationTitle("Favoriten: Ausgaben")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            if horizontalSizeClass == .compact {
                // Nicht `.principal`: dort würde das Menü den Titel „Favoriten: Ausgaben“ verdecken
                // (wie bei „Favoriten: Tracks“ soll oben stehen, wo man ist).
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Picker("Sortierung", selection: $sortMode) {
                            ForEach(SortMode.allCases, id: \.self) { mode in
                                Text(mode.rawValue).tag(mode)
                            }
                        }
                    } label: {
                        Label("Sortierung: \(sortMode.rawValue)", systemImage: "arrow.up.arrow.down.circle")
                            .labelStyle(.iconOnly)
                    }
                    .accessibilityLabel("Sortierung: \(sortMode.rawValue)")
                }
            } else {
                ToolbarItem(placement: .principal) {
                    Picker("Sortierung", selection: $sortMode) {
                        ForEach(SortMode.allCases, id: \.self) { mode in
                            Text(mode.rawValue).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(maxWidth: 420)
                }
            }
            #if os(macOS)
            ToolbarItem(placement: .primaryAction) {
                Button {
                    nowPlayingDetail.toggle()
                } label: {
                    Label("Details anzeigen", systemImage: "sidebar.right")
                }
                .help("Info ein-/ausblenden")
            }
            #endif
        }
        .broadcastInspector(isPresented: nowPlayingDetail.isPresentedBinding, selectedItem: nowPlayingDetail.itemBinding)
        .refreshable {
            guard !nowPlayingDetail.isPresented else { return }
            await apiClient.fetchFavorites()
        }
    }
}

#Preview {
    NavigationStack {
        FavoriteEpisodesView()
            .environmentObject(APIClient.shared)
            .environmentObject(AudioPlayerManager.shared)
            .environmentObject(ActivePlaybackStore.shared)
            .environmentObject(PlaybackProgressStore.shared)
    }
}
