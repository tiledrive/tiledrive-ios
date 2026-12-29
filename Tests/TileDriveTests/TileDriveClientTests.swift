import XCTest
@testable import TileDrive

final class TileDriveClientTests: XCTestCase {
    func testStyleURLsUseConfiguredOrigins() {
        let client = TileDriveClient(
            config: TileDriveConfig(
                url: URL(string: "https://maps.example")!,
                apiKey: "sct_example",
                basemapUrl: URL(string: "https://basemaps.example")!
            )
        )
        XCTAssertEqual(client.styleURL(archive: "luxembourg", style: "light").absoluteString, "https://basemaps.example/styles/luxembourg/light.json")
        XCTAssertEqual(client.publishedMapStyleURL(id: "7").absoluteString, "https://maps.example/maps/7/style.json")
    }

    func testErrorReadsBasemapErrorField() {
        let data = Data(#"{"error":"Isochrones is disabled","code":"disabled"}"#.utf8)
        let error = TileDriveError.from(status: 503, data: data)
        XCTAssertEqual(error.status, 503)
        XCTAssertEqual(error.message, "Isochrones is disabled")
    }
}
