import XCTest
@testable import BiteFMCore

final class ContinuousPlaybackSequenceTests: XCTestCase {

    static func item(_ id: Int, _ datum: String, _ start: String, slug: String = "sendung") -> ArchiveItem {
        ArchiveItem(
            audioFile1: "https://example.invalid/\(id).mp3",
            audioFile2: "",
            audioFile3: "",
            sendungTitel: "Sendung \(slug)",
            untertitelSendung: "",
            terminID: id,
            terminSlug: "termin-\(id)",
            sendungSlug: slug,
            sendungID: nil,
            datum: datum,
            datumDe: datum,
            startTime: start,
            endTime: "",
            untertitelTermin: ""
        )
    }

    /// Zwei Tage, bewusst durcheinander (wie aus SwiftData: neueste zuerst).
    static let archive: [ArchiveItem] = [
        item(22, "2026-12-16", "20:00", slug: "fav"),
        item(21, "2026-12-16", "08:00"),
        item(23, "2026-12-16", "6:00"),
        item(12, "2026-12-15", "22:00", slug: "fav"),
        item(11, "2026-12-15", "10:00"),
    ]

    private func filter(
        favoritesOnly: Bool = false,
        skipPlayed: Bool = true,
        favorites: Set<String> = ["fav"],
        listened: Set<Int> = [],
        excluded: Set<Int> = []
    ) -> ContinuousPlaybackSequence.Filter {
        .init(favoritesOnly: favoritesOnly, skipPlayed: skipPlayed, favoriteSlugs: favorites,
              listenedIDs: listened, excludedIDs: excluded)
    }

    private func ids(_ items: [ArchiveItem]) -> [Int] { items.map(\.terminID) }

    func testOrderDaysDescendingTimesAscending() {
        XCTAssertEqual(ids(ContinuousPlaybackSequence.ordered(Self.archive)), [23, 21, 22, 11, 12])
    }

    func testWithoutAnchorStartsAtNewestDayMorning() {
        let next = ContinuousPlaybackSequence.upcoming(archive: Self.archive, after: nil, filter: filter(), limit: 10)
        XCTAssertEqual(ids(next), [23, 21, 22, 11, 12])
    }

    func testContinuesAfterAnchorAcrossDayBoundary() {
        let anchor = ContinuousPlaybackAnchor(item: Self.archive[0]) // 22, letzter des neuesten Tages
        let next = ContinuousPlaybackSequence.upcoming(archive: Self.archive, after: anchor, filter: filter(), limit: 10)
        XCTAssertEqual(ids(next), [11, 12])
    }

    func testAnchorNoLongerInArchiveKeepsPosition() {
        let gone = ContinuousPlaybackAnchor(terminID: 999, datum: "2026-12-16", startTime: "12:00")
        let next = ContinuousPlaybackSequence.upcoming(archive: Self.archive, after: gone, filter: filter(), limit: 10)
        XCTAssertEqual(ids(next), [22, 11, 12])
    }

    func testSkipsPlayedAndExcluded() {
        let next = ContinuousPlaybackSequence.upcoming(
            archive: Self.archive, after: nil, filter: filter(listened: [21], excluded: [11]), limit: 10
        )
        XCTAssertEqual(ids(next), [23, 22, 12])
    }

    func testPlayedKeptWhenNotSkipping() {
        let next = ContinuousPlaybackSequence.upcoming(
            archive: Self.archive, after: nil, filter: filter(skipPlayed: false, listened: [21]), limit: 10
        )
        XCTAssertEqual(ids(next), [23, 21, 22, 11, 12])
    }

    func testFavoritesOnly() {
        let next = ContinuousPlaybackSequence.upcoming(
            archive: Self.archive, after: nil, filter: filter(favoritesOnly: true), limit: 10
        )
        XCTAssertEqual(ids(next), [22, 12])
    }

    func testEndReached() {
        var anchor = ContinuousPlaybackAnchor(item: Self.archive[3]) // 12, letzter überhaupt
        anchor.knownIDs = Set(Self.archive.map(\.terminID))
        XCTAssertTrue(ContinuousPlaybackSequence.upcoming(archive: Self.archive, after: anchor, filter: filter(), limit: 10).isEmpty)
    }

    func testLimit() {
        XCTAssertEqual(ids(ContinuousPlaybackSequence.upcoming(archive: Self.archive, after: nil, filter: filter(), limit: 2)), [23, 21])
    }

    func testNewerDaysMoveToTopForAnchorWithoutKnownIDs() {
        let anchor = ContinuousPlaybackAnchor(item: Self.archive[4]) // 11
        let next = ContinuousPlaybackSequence.upcoming(archive: Self.archive, after: anchor, filter: filter(listened: [23]), limit: 10)
        XCTAssertEqual(ids(next), [21, 22, 12])
    }
}

@MainActor
final class ContinuousPlaybackStoreTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suiteName: String!
    private var inputs = ContinuousPlaybackStore.Inputs(archive: ContinuousPlaybackSequenceTests.archive, favoriteSlugs: ["fav"])

    override func setUp() {
        super.setUp()
        suiteName = "ContinuousPlaybackStoreTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        super.tearDown()
    }

    private func makeStore() -> ContinuousPlaybackStore {
        ContinuousPlaybackStore(defaults: defaults, storageKey: "tests") { [unowned self] in self.inputs }
    }

    func testDisabledByDefaultButPreviewAvailable() {
        let store = makeStore()
        XCTAssertFalse(store.isEnabled)
        XCTAssertTrue(store.skipPlayed)
        XCTAssertNil(store.nextItem)
        XCTAssertEqual(store.upcoming.first?.terminID, 23)
    }

    func testMarkStartedAdvancesAndPersists() {
        let store = makeStore()
        store.setEnabled(true)
        store.setFavoritesOnly(true)
        store.markStarted(store.nextItem!)
        XCTAssertEqual(store.nextItem?.terminID, 12)

        let reloaded = makeStore()
        XCTAssertTrue(reloaded.isEnabled)
        XCTAssertTrue(reloaded.favoritesOnly)
        XCTAssertEqual(reloaded.anchor?.terminID, 22)
        XCTAssertEqual(reloaded.nextItem?.terminID, 12)
    }

    func testExcludesQueueAndCurrent() {
        inputs.queuedIDs = [23]
        inputs.currentTerminID = 21
        let store = makeStore()
        store.setEnabled(true)
        XCTAssertEqual(store.nextItem?.terminID, 22)
    }

    func testReachedEndAndRestart() {
        let store = makeStore()
        store.setEnabled(true)
        store.markStarted(ContinuousPlaybackSequenceTests.archive[3]) // 12
        XCTAssertTrue(store.hasReachedEnd)
        XCTAssertNil(store.nextItem)

        store.restartFromNewest()
        XCTAssertFalse(store.hasReachedEnd)
        XCTAssertEqual(store.nextItem?.terminID, 23)
    }

    func testNewlyPublishedShowsMoveToTop() {
        let store = makeStore()
        store.setEnabled(true)
        store.markStarted(ContinuousPlaybackSequenceTests.archive[4]) // 11; neuere waren schon bekannt
        XCTAssertEqual(store.upcoming.map(\.terminID), [12])

        inputs.archive.append(ContinuousPlaybackSequenceTests.item(31, "2026-12-17", "08:00"))
        store.recompute()
        XCTAssertEqual(store.upcoming.map(\.terminID), [31, 12])
        XCTAssertEqual(makeStore().upcoming.map(\.terminID), [31, 12])
    }
}
