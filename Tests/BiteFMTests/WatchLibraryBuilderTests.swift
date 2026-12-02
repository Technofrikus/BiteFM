import XCTest
@testable import BiteFMCore

final class WatchLibraryBuilderTests: XCTestCase {

    private func item(_ id: Int, show: String = "sendung", title: String = "Sendung") -> ArchiveItem {
        ArchiveItem(
            audioFile1: "", audioFile2: "", audioFile3: "",
            sendungTitel: title, untertitelSendung: "",
            terminID: id, terminSlug: "termin-\(id)", sendungSlug: show, sendungID: nil,
            datum: "2026-12-01", datumDe: "01.12.2026", startTime: "10:00", endTime: "11:00",
            untertitelTermin: ""
        )
    }

    func testFavoritesOnlyUnplayedFromFavoriteShows() {
        let archive = [item(1, show: "fav"), item(2, show: "other"), item(3, show: "fav")]
        let snap = WatchLibraryBuilder.build(archive: archive, queue: [], favoriteSlugs: ["fav"],
                                             listenedIDs: [3], activeTerminID: nil)
        XCTAssertEqual(snap.filter, .favorites)
        XCTAssertEqual(snap.recent.map(\.terminID), [1])
    }

    func testFavoriteMatchByTitle() {
        let archive = [item(1, show: "x", title: "Mixtape")]
        let snap = WatchLibraryBuilder.build(archive: archive, queue: [], favoriteSlugs: ["Mixtape"],
                                             listenedIDs: [], activeTerminID: nil)
        XCTAssertEqual(snap.recent.map(\.terminID), [1])
    }

    func testNoFavoritesFallsBackToAllUnplayed() {
        let archive = [item(1), item(2), item(3)]
        let snap = WatchLibraryBuilder.build(archive: archive, queue: [], favoriteSlugs: [],
                                             listenedIDs: [2], activeTerminID: nil)
        XCTAssertEqual(snap.filter, .allUnplayed)
        XCTAssertEqual(snap.recent.map(\.terminID), [1, 3])
    }

    func testFavoritesAllPlayedStaysEmptyWithoutFallback() {
        let archive = [item(1, show: "fav"), item(2, show: "other")]
        let snap = WatchLibraryBuilder.build(archive: archive, queue: [], favoriteSlugs: ["fav"],
                                             listenedIDs: [1], activeTerminID: nil)
        XCTAssertEqual(snap.filter, .favorites)
        XCTAssertTrue(snap.recent.isEmpty)
    }

    func testActiveItemStaysVisibleEvenIfPlayedOrNotFavorite() {
        let archive = [item(1, show: "other"), item(2, show: "fav")]
        let snap = WatchLibraryBuilder.build(archive: archive, queue: [], favoriteSlugs: ["fav"],
                                             listenedIDs: [1], activeTerminID: 1)
        XCTAssertEqual(snap.recent.map(\.terminID), [1, 2])
    }

    func testQueuedItemsAreNotDuplicatedInRecent() {
        let archive = [item(1), item(2), item(3)]
        let snap = WatchLibraryBuilder.build(archive: archive, queue: [item(2), item(9)], favoriteSlugs: [],
                                             listenedIDs: [], activeTerminID: nil)
        XCTAssertEqual(snap.queue.map(\.terminID), [2, 9])
        XCTAssertEqual(snap.recent.map(\.terminID), [1, 3])
    }

    func testLimits() {
        let archive = (1...40).map { item($0) }
        let snap = WatchLibraryBuilder.build(archive: archive, queue: (100...120).map { item($0) },
                                             favoriteSlugs: [], listenedIDs: [], activeTerminID: nil,
                                             recentLimit: 5, queueLimit: 3)
        XCTAssertEqual(snap.recent.map(\.terminID), [1, 2, 3, 4, 5])
        XCTAssertEqual(snap.queue.map(\.terminID), [100, 101, 102])
    }
}
