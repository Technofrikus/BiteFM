import XCTest
@testable import BiteFMCore

final class LiveNowTests: XCTestCase {
    private func response(image: String = "https://example.com/a.jpg") throws -> LiveMetadataResponse {
        let json = """
        {
          "tracks": {"web": ["A &amp; B - Song", "  ", "C - Older"], "hh": []},
          "artistImageURL": {"web": "\(image)"},
          "current_show_title": {"web": "Sendung &quot;X&quot;"},
          "current_show_subtitle": {"web": ""},
          "current_show_time": {"web": "10:00 - 12:00"}
        }
        """
        return try JSONDecoder().decode(LiveMetadataResponse.self, from: Data(json.utf8))
    }

    func testDecodesAndSplitsTracks() throws {
        let now = try response().now(for: .web)
        XCTAssertEqual(now.track, "A & B - Song")
        XCTAssertEqual(now.history, ["C - Older"])
        XCTAssertEqual(now.show, "Sendung \"X\"")
        XCTAssertNil(now.subtitle)
        XCTAssertEqual(now.time, "10:00 - 12:00")
        XCTAssertEqual(now.artworkURL, URL(string: "https://example.com/a.jpg"))
    }

    func testBlankArtworkIsFiltered() throws {
        let now = try response(image: "https://www.byte.fm/static/img/blank.png").now(for: .web)
        XCTAssertNil(now.artworkURL)
    }

    func testMissingStreamAndNilResponseAreEmpty() throws {
        let hh = try response().now(for: .hh)
        XCTAssertNil(hh.track)
        XCTAssertTrue(hh.history.isEmpty)
        XCTAssertNil(hh.show)

        let none = LiveNow(nil, stream: .web)
        XCTAssertNil(none.track)
        XCTAssertNil(none.artworkURL)
    }
}
