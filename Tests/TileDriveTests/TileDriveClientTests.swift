import Foundation
import XCTest
@testable import TileDrive

final class TileDriveClientTests: XCTestCase {
    private var server: TestServer!

    override func setUpWithError() throws { server = try TestServer() }
    override func tearDown() { server.stop() }

    private func offlineClient() -> TileDriveClient {
        TileDriveClient(config: TileDriveConfig(
            url: URL(string: "https://maps.example")!,
            apiKey: "sct_example",
            basemapUrl: URL(string: "https://basemaps.example")!
        ))
    }

    func testStyleURLsUseConfiguredOrigins() {
        let client = offlineClient()
        XCTAssertEqual(client.styleURL(archive: "planet", style: "light").absoluteString, "https://basemaps.example/styles/planet/light.json")
        XCTAssertEqual(client.publishedMapStyleURL(id: "7").absoluteString, "https://maps.example/maps/7/style.json")
        XCTAssertEqual(client.tileJSONURL(archive: "planet").absoluteString, "https://basemaps.example/tiles/planet.json")
    }

    func testDefaultBasemapOrigin() {
        let config = TileDriveConfig(url: URL(string: "https://maps.example/")!)
        XCTAssertEqual(config.basemapOrigin.absoluteString, "https://maps.example/basemap-svc")
    }

    func testPathParametersAreEncoded() async throws {
        let client = offlineClient()
        XCTAssertEqual(client.styleURL(archive: "a b/c?d#e", style: "light").absoluteString,
                       "https://basemaps.example/styles/a%20b%2Fc%3Fd%23e/light.json")
        _ = try await server.client().location.crs("EPSG:4326")
        _ = try await server.client().location.geolocate(address: "2001:db8::1")
        _ = try await server.client().tilesetTileJSON(id: "../admin")
        XCTAssertEqual(server.requests.map(\.target), [
            "/basemap-svc/api/coordinates/crs/EPSG:4326",
            "/basemap-svc/api/geolocation/ip/2001:db8::1",
            "/api/v1/tilesets/..%2Fadmin/tilejson",
        ])
    }

    func testInvalidPathParametersAreRejected() async {
        XCTAssertEqual(offlineClient().publishedMapStyleURL(id: ".."), URLText.invalid)
        await expectError(.invalidRequest) { _ = try await self.server.client().publishedMap(id: "") }
        await expectError(.invalidRequest) { _ = try await self.server.client().getJSON(path: "/a/%2e%2e/b") }
        XCTAssertTrue(server.requests.isEmpty)
    }

    func testQueryIsEncoded() async throws {
        _ = try await server.client().location.geocode("A+B & C=D", options: ["limit": "3", "skip": nil])
        XCTAssertEqual(server.requests.first?.query, "limit=3&q=A%2BB%20%26%20C%3DD")
        _ = try await server.client().getJSON(path: "api/x y?keep=1", query: ["n": "2"])
        XCTAssertEqual(server.requests.last?.target, "/api/x%20y?keep=1&n=2")
    }

    func testPathsCannotChangeOrigin() throws {
        let base = URL(string: "https://maps.example")!
        for path in ["@evil.test/x", "//evil.test/x", ".evil.test"] {
            XCTAssertEqual(try URLText.join(base, path).host, "maps.example")
        }
    }

    func testInvalidConfigurationIsRejected() async {
        for text in ["", "maps.example", "ftp://maps.example", "https://user:pw@maps.example", "https://maps.example?x=1", "https://a b"] {
            XCTAssertThrowsError(try TileDriveConfig(urlString: text), text)
        }
        XCTAssertThrowsError(try TileDriveConfig(urlString: "https://maps.example", timeout: 0))
        XCTAssertThrowsError(try TileDriveConfig(urlString: "https://maps.example", apiKey: "a\r\nX: y"))
        XCTAssertNoThrow(try TileDriveConfig(urlString: "https://maps.example", apiKey: "sct_ok"))

        let client = TileDriveClient(config: TileDriveConfig(url: URL(string: "relative/path")!, apiKey: "sct_x"))
        XCTAssertEqual(client.styleURL(archive: "planet", style: "light"), URLText.invalid)
        await expectError(.invalidConfiguration) { _ = try await client.account() }
    }

    func testPostSendsJSON() async throws {
        server.handle { _ in .json(#"{"distance_km":12.5}"#) }
        let body = try await server.client().location.directions(["mode": "driving"])
        XCTAssertEqual(body["distance_km"] as? Double, 12.5)
        let request = try XCTUnwrap(server.requests.first)
        XCTAssertEqual(request.method, "POST")
        XCTAssertEqual(request.headers["content-type"], "application/json")
        let sent = try JSONSerialization.jsonObject(with: request.body) as? [String: String]
        XCTAssertEqual(sent, ["mode": "driving"])
    }

    func testInvalidRequestBodyThrows() async {
        let client = server.client()
        await expectError(.invalidRequest) { _ = try await client.location.directions(["x": Double.nan]) }
        await expectError(.invalidRequest) { _ = try await client.location.directions(["x": Date()]) }
        await expectError(.invalidRequest) { _ = try await client.locationJSON(method: "GET", path: "/x", body: [:]) }
        await expectError(.invalidRequest) { _ = try await client.locationJSON(method: "BREW", path: "/x") }
        XCTAssertTrue(server.requests.isEmpty)
    }

    func testResponseDecoding() async throws {
        let client = server.client()
        server.handle { _ in .json("") }
        let empty = try await client.account()
        XCTAssertTrue(empty.isEmpty)
        server.handle { _ in .json("[1,2]") }
        let list = try await client.account()
        XCTAssertEqual(list["value"] as? [Int], [1, 2])
        server.handle { _ in .json("<html>") }
        await expectError(.invalidResponse) { _ = try await client.account() }
    }

    func testErrorReadsBasemapErrorField() {
        let data = Data(#"{"error":"Isochrones is disabled","code":"disabled"}"#.utf8)
        let error = TileDriveError.from(status: 503, data: data)
        XCTAssertEqual(error.status, 503)
        XCTAssertEqual(error.message, "Isochrones is disabled")
        XCTAssertEqual(error.kind, .serviceUnavailable)
    }

    func testErrorDetailsAndKinds() async {
        XCTAssertEqual(TileDriveError.from(status: 422, data: Data(#"{"detail":[{"msg":"field required"}]}"#.utf8)).message, "field required")
        XCTAssertEqual(TileDriveError.from(status: 400, data: Data(#"{"detail":"","message":"nope"}"#.utf8)).message, "nope")
        XCTAssertEqual(TileDriveError.from(status: 500, data: Data("oops".utf8)).message, "HTTP 500")
        let cases: [(Int, TileDriveError.Kind)] = [(401, .authentication), (403, .permission), (404, .notFound), (429, .rateLimited), (500, .http)]
        for (status, kind) in cases {
            server.handle { _ in .json("{}", status: status) }
            await expectError(kind, status: status) { _ = try await self.server.client().account() }
        }
    }

    func testConcurrentUse() async throws {
        let client = server.client()
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<20 { group.addTask { _ = try await client.location.status() } }
            try await group.waitForAll()
        }
        XCTAssertEqual(server.requests.count, 20)
    }
}
