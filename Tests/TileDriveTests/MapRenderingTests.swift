#if canImport(UIKit)
import MapLibre
import UIKit
import XCTest
@testable import TileDrive

/// Checks that MapLibre actually draws the features that the SDK delivers.
@MainActor
final class MapRenderingTests: XCTestCase {
    private var cloud: FakeCloud!
    private var other: TestServer!
    private var window: UIWindow!
    private var maps: [TileDriveMapView] = []
    private static let frame = CGRect(x: 0, y: 0, width: 320, height: 480)
    private static let secret = "render-secret-7"

    override func setUp() async throws {
        let cloud = try FakeCloud(), other = try TestServer()
        self.cloud = cloud
        self.other = other
        let o = cloud.origin, x = other.origin, secret = Self.secret
        let tile = TestServer.Response.bytes(Fixtures.vectorTile, type: "application/x-protobuf")
        other.handle { _ in tile }
        cloud.extra = { [unowned cloud] request in
            func source(_ tiles: String) -> [String: Any] { ["type": "vector", "tiles": [tiles], "maxzoom": 14] }
            func style(_ sources: [String: String]) -> TestServer.Response {
                let layers: [[String: Any]] = sources.keys.sorted().map {
                    ["id": $0, "type": "fill", "source": $0, "source-layer": "parcels", "paint": ["fill-color": "#ff0000"]]
                }
                return .json(["version": 8, "sources": sources.mapValues(source), "layers": layers])
            }
            let path = request.path
            if FakeCloud.delivery(request) != nil { return tile }
            if path == "/maps/21/style.json" {
                return style(["base": o + "/tiles/services/9/{z}/{x}/{y}.pbf?delivery=" + cloud.issue("hmd1", "21")])
            }
            guard path.hasPrefix("/tiles/services/7/") else { return nil }
            guard request.tilesetToken == secret else { return .notFound }
            let own = o + "/tiles/services/7/{z}/{x}/{y}.pbf"
            switch path {
            case "/tiles/services/7/style.json":
                return style(["own": own, "hop": o + "/tiles/services/7/hop/{z}/{x}/{y}.pbf",
                              "far": x + "/tiles/services/7/{z}/{x}/{y}.pbf"])
            case "/tiles/services/7/tiles.json":
                return .json(["tilejson": "3.0.0", "tiles": [own], "maxzoom": 14])
            case let p where p.hasPrefix("/tiles/services/7/hop/"):
                return .redirect(x + p)
            default:
                return tile
            }
        }
        window = UIWindow(frame: Self.frame)
        window.isHidden = false
    }

    override func tearDown() async throws {
        for map in maps { map.removeFromSuperview() }
        maps = []
        window.isHidden = true
        window = nil
        cloud.server.stop()
        other.stop()
    }

    private func makeMap(_ client: TileDriveClient, latitude: Double = 45, longitude: Double = -75, zoom: Double = 5) -> TileDriveMapView {
        let map = TileDriveMapView(client: client, frame: Self.frame)
        window.addSubview(map)
        map.layoutIfNeeded()
        map.moveCamera(latitude: latitude, longitude: longitude, zoom: zoom, animated: false)
        maps.append(map)
        return map
    }

    private func client(_ key: String? = nil) throws -> TileDriveClient {
        let client = cloud.client(token: key)
        try client.setTilesetToken(Self.secret, for: "7")
        return client
    }

    private func rendered(_ map: TileDriveMapView, _ layer: String? = nil) -> Int {
        map.triggerRepaint()
        let layers: Set<String>? = layer.map { [$0] }
        return map.visibleFeatures(in: map.bounds, styleLayerIdentifiers: layers).count
    }

    private func waitFor(_ what: String, timeout: TimeInterval = 30, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline {
                XCTFail("Timed out waiting for \(what)")
                throw URLError(.timedOut)
            }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
    }

    private func waitForFeatures(_ map: TileDriveMapView, _ layer: String, timeout: TimeInterval = 30) async throws {
        try await waitFor("rendered features in \(layer)", timeout: timeout) {
            map.readyStyle != nil && self.rendered(map, layer) > 0
        }
    }

    private func assertNothingLeaked(file: StaticString = #filePath, line: UInt = #line) {
        for request in other.requests {
            XCTAssertNil(request.tilesetToken, file: file, line: line)
            XCTAssertNil(request.authorization, file: file, line: line)
            XCTAssertFalse(request.target.contains(Self.secret), file: file, line: line)
        }
    }

    func testPrivateTilesetRendersAndKeepsCredentialsHome() async throws {
        for key in [nil, "sct_render"] {
            let map = makeMap(try client(key))
            map.loadTileset(id: "7")
            for layer in ["own", "far"] { try await waitForFeatures(map, layer) }
            try await waitFor("redirect") { !self.other.requests(prefix: "/tiles/services/7/hop/").isEmpty }
            assertNothingLeaked()
            map.removeFromSuperview()
        }
    }

    func testPublicMapRendersAfterRenewalWithPrivateOverlay() async throws {
        let client = try client()
        // A token registered for the public map's tileset must stay off signed URLs.
        try client.setTilesetToken("unused-secret-9", for: "9")
        let map = makeMap(client)
        var errors: [String] = []
        map.onError = { errors.append($0.localizedDescription) }
        map.onTileError = { errors.append($0.message) }
        map.loadPublishedMap(id: "21", applySavedCamera: false)
        try await waitForFeatures(map, "base")
        let style = try XCTUnwrap(map.readyStyle)
        map.addVectorTileset(identifier: "mine", tilesetId: "7", sourceLayer: "parcels")
        try await waitForFeatures(map, "mine-fill")

        let first = try XCTUnwrap(cloud.issued.last)
        cloud.advance(FakeCloud.lifetime + 60)
        map.moveCamera(latitude: -30, longitude: 120, zoom: 9, animated: false)
        try await waitFor("renewed tiles") {
            guard let fresh = self.cloud.issued.last, fresh != first else { return false }
            return !self.cloud.tiles(with: fresh).isEmpty
        }
        try await Task.sleep(nanoseconds: 500_000_000)
        try await waitForFeatures(map, "base")
        try await waitForFeatures(map, "mine-fill")

        let second = try XCTUnwrap(cloud.issued.last)
        cloud.revokeAll()
        cloud.advance(DeliveryRenewal.minInterval + 1)
        map.moveCamera(latitude: 10, longitude: 20, zoom: 11, animated: false)
        try await waitFor("tiles after rejection") {
            guard let fresh = self.cloud.issued.last, fresh != second else { return false }
            return !self.cloud.tiles(with: fresh).isEmpty
        }
        try await Task.sleep(nanoseconds: 500_000_000)
        try await waitForFeatures(map, "base")

        XCTAssertTrue(map.style === style)
        XCTAssertEqual(errors, [])
        let open = cloud.server.requests(prefix: "/tiles/services/9/") + cloud.server.requests(prefix: "/maps/")
        XCTAssertTrue(open.allSatisfy { $0.tilesetToken == nil && $0.authorization == nil })
    }

    func testRemovedTokenStopsRendering() async throws {
        let client = try client()
        let map = makeMap(client)
        map.loadTileset(id: "7")
        try await waitForFeatures(map, "own")
        map.removeFromSuperview()

        client.removeTilesetToken(for: "7")
        let again = makeMap(client)
        var errors: [TileDriveError] = []
        again.onError = { if let error = $0 as? TileDriveError { errors.append(error) } }
        again.loadTileset(id: "7")
        try await waitFor("refusal") { !errors.isEmpty }
        XCTAssertEqual(errors.first?.kind, .notFound)
        XCTAssertNil(again.readyStyle)
    }

    /// Runs only when `TILEDRIVE_LIVE_MAP_ID` names a public map on TileDrive Cloud.
    /// Pass it to xcodebuild as `TEST_RUNNER_TILEDRIVE_LIVE_MAP_ID`.
    func testLivePublicMapRendersAfterRenewal() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let id = environment["TILEDRIVE_LIVE_MAP_ID"], !id.isEmpty else {
            throw XCTSkip("TILEDRIVE_LIVE_MAP_ID is not set")
        }
        let config = try TileDriveConfig(urlString: environment["TILEDRIVE_LIVE_URL"] ?? "https://app.tiledrive.com")
        let client = TileDriveClient(config: config)
        let (data, _) = try await URLSession.shared.data(from: client.publishedMapStyleURL(id: id))
        let saved = try XCTUnwrap(StyleInfo.camera(try TileDriveClient.decodeJSON(data)))
        let tokens = DeliveryToken.scan(data)
        XCTAssertFalse(tokens.isEmpty)

        // Expire every token, so that nothing draws until the SDK renews it.
        var text = String(decoding: data, as: UTF8.self)
        let past = Int(Date().timeIntervalSince1970) - 3600
        for token in tokens {
            var parts = token.value.split(separator: ".").map(String.init)
            parts[3] = String(past)
            parts[parts.count - 1] = String(repeating: "0", count: 64)
            text = text.replacingOccurrences(of: token.value, with: parts.joined(separator: "."))
        }

        let map = makeMap(client, latitude: saved.latitude, longitude: saved.longitude, zoom: saved.zoom)
        var errors: [String] = []
        map.onError = { errors.append($0.localizedDescription) }
        map.loadStyle(json: text)
        try await waitFor("live features", timeout: 90) { map.readyStyle != nil && self.rendered(map) > 0 }
        XCTAssertEqual(errors, [])
        let renewal = try XCTUnwrap(client.transport.renewal)
        let stale = try XCTUnwrap(DeliveryToken.scan(Data(text.utf8)).first)
        let current = await renewal.current(stale, for: config.origin)
        XCTAssertGreaterThan(current.expires, past)
    }
}
#endif
