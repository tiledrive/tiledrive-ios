#if canImport(UIKit)
import MapLibre
import UIKit
import XCTest
@testable import TileDrive

@MainActor
final class MapRenewalTests: XCTestCase {
    private var cloud: FakeCloud!
    private var window: UIWindow!
    private var maps: [TileDriveMapView] = []
    private static let frame = CGRect(x: 0, y: 0, width: 320, height: 480)

    override func setUp() async throws {
        cloud = try FakeCloud()
        cloud.tile = Fixtures.tile
        cloud.dem = Fixtures.demTile
        window = UIWindow(frame: Self.frame)
        window.isHidden = false
    }

    override func tearDown() async throws {
        for map in maps { map.removeFromSuperview() }
        maps = []
        window.isHidden = true
        window = nil
        cloud.server.stop()
    }

    private func makeMap(token: String? = "sct_renew") -> TileDriveMapView {
        let map = TileDriveMapView(client: cloud.client(token: token), frame: Self.frame)
        window.addSubview(map)
        map.layoutIfNeeded()
        map.moveCamera(latitude: 45, longitude: -75, zoom: 5, animated: false)
        maps.append(map)
        return map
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

    @discardableResult
    private func ready(_ map: TileDriveMapView) async throws -> MLNStyle {
        try await waitFor("style") { map.readyStyle != nil }
        return try XCTUnwrap(map.readyStyle)
    }

    private func overlay(_ map: TileDriveMapView, _ id: String) async -> Result<String, Error> {
        await withCheckedContinuation { continuation in
            map.addRasterTileset(identifier: "overlay", tilesetId: id) { continuation.resume(returning: $0) }
        }
    }

    private func terrain(_ start: (@escaping (Result<TerrainEncoding, Error>) -> Void) -> Void) async -> Result<TerrainEncoding, Error> {
        await withCheckedContinuation { continuation in start { continuation.resume(returning: $0) } }
    }

    private func latest(_ prefix: String) -> String? { cloud.issued.last { $0.hasPrefix(prefix) } }

    func testRenewalKeepsCameraOverlaysAndAuthentication() async throws {
        let map = makeMap()
        map.loadBasemap(archive: "planet", style: "light")
        let style = try await ready(map)
        let added = await overlay(map, "80")
        XCTAssertEqual(try added.get(), "overlay-raster")
        let first = try XCTUnwrap(latest("hbd1"))
        try await waitFor("tiles") { !self.cloud.tiles(with: first).isEmpty }

        cloud.advance(FakeCloud.lifetime + 60)
        map.moveCamera(latitude: 44, longitude: -74, zoom: 7, bearing: 20, animated: false)
        try await waitFor("renewed tiles") {
            guard let fresh = self.latest("hbd1"), fresh != first else { return false }
            return !self.cloud.tiles(with: fresh).isEmpty
        }
        let fresh = try XCTUnwrap(latest("hbd1"))
        XCTAssertTrue(cloud.tiles(with: fresh).allSatisfy { $0.authorization == "Bearer sct_renew" })
        XCTAssertTrue(map.style === style)
        XCTAssertNotNil(style.layer(withIdentifier: "overlay-raster"))
        XCTAssertEqual(map.centerCoordinate.latitude, 44, accuracy: 0.01)
        XCTAssertEqual(map.zoomLevel, 7, accuracy: 0.05)
        XCTAssertEqual(map.direction, 20, accuracy: 0.5)
    }

    func testRejectedTokenIsRetried() async throws {
        let map = makeMap()
        map.loadBasemap(archive: "planet", style: "light")
        try await ready(map)
        let first = try XCTUnwrap(latest("hbd1"))
        try await waitFor("tiles") { !self.cloud.tiles(with: first).isEmpty }
        cloud.revokeAll()
        map.moveCamera(latitude: 10, longitude: 10, zoom: 8, animated: false)
        try await waitFor("retry") {
            guard let fresh = self.latest("hbd1"), fresh != first else { return false }
            return !self.cloud.tiles(with: fresh).isEmpty
        }
    }

    func testAnonymousPublicMapRenewsAndAppliesSavedCamera() async throws {
        let map = makeMap(token: nil)
        map.loadPublishedMap(id: "19")
        try await ready(map)
        try await waitFor("saved camera") { abs(map.zoomLevel - 12) < 0.05 }
        XCTAssertEqual(map.centerCoordinate.latitude, 45.4, accuracy: 0.01)
        XCTAssertEqual(map.centerCoordinate.longitude, -75.7, accuracy: 0.01)
        XCTAssertEqual(map.direction, 30, accuracy: 0.5)
        XCTAssertEqual(Double(map.camera.pitch), 20, accuracy: 0.5)

        let first = try XCTUnwrap(latest("hmd1"))
        cloud.advance(FakeCloud.lifetime + 60)
        map.moveCamera(latitude: 40, longitude: -70, zoom: 8, animated: false)
        try await waitFor("renewed tiles") {
            guard let fresh = self.latest("hmd1"), fresh != first else { return false }
            return !self.cloud.tiles(with: fresh).isEmpty
        }
        XCTAssertTrue(cloud.server.requests.allSatisfy { $0.authorization == nil })
    }

    func testAuthenticatedPublicMapKeepsAttributionAndCamera() async throws {
        let map = makeMap()
        map.loadPublishedMap(id: "19", applySavedCamera: false)
        try await ready(map)
        let first = try XCTUnwrap(latest("hmd1"))
        try await waitFor("tiles") { !self.cloud.tiles(with: first).isEmpty }
        XCTAssertEqual(map.zoomLevel, 5, accuracy: 0.05)
        cloud.advance(FakeCloud.lifetime + 60)
        map.moveCamera(latitude: 40, longitude: -70, zoom: 8, animated: false)
        try await waitFor("renewed tiles") {
            guard let fresh = self.latest("hmd1"), fresh != first else { return false }
            return !self.cloud.tiles(with: fresh).isEmpty
        }
        XCTAssertEqual(DeliveryToken(latest("hmd1"))?.identity, DeliveryToken(first)?.identity)
        XCTAssertTrue(cloud.server.requests(prefix: "/basemap-svc/tiles/").allSatisfy { FakeCloud.delivery($0) != nil })
    }

    func testFailedRenewalIsReported() async throws {
        let map = makeMap()
        var errors: [TileDriveError] = []
        var tiles: [TileLoadError] = []
        map.onError = { if let error = $0 as? TileDriveError { errors.append(error) } }
        map.onTileError = { tiles.append($0) }
        map.loadBasemap(archive: "planet", style: "light")
        try await ready(map)
        let first = try XCTUnwrap(latest("hbd1"))
        try await waitFor("tiles") { !self.cloud.tiles(with: first).isEmpty }
        cloud.setDown(true)
        cloud.advance(FakeCloud.lifetime + 60)
        map.moveCamera(latitude: 10, longitude: 10, zoom: 8, animated: false)
        try await waitFor("errors") { !errors.isEmpty && !tiles.isEmpty }
        XCTAssertEqual(errors.first?.status, 503)
        XCTAssertEqual(tiles.first?.status, 401)
        XCTAssertFalse(tiles.contains { $0.url.contains("hbd1") || $0.message.contains("hbd1") })
    }

    func testReturningToForegroundRenews() async throws {
        let map = makeMap(token: nil)
        map.loadPublishedMap(id: "19")
        try await ready(map)
        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        cloud.advance(FakeCloud.lifetime + 60)
        NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        try await waitFor("renewal") { self.cloud.issued.count == 2 }
    }

    func testTilesetAndStyleTerrain() async throws {
        let map = makeMap()
        map.loadBasemap(archive: "test", style: "dem")
        let style = try await ready(map)
        let fromStyle = await terrain { map.enableStyleTerrain(completion: $0) }
        XCTAssertEqual(try fromStyle.get(), .mapbox)
        try await waitFor("style terrain") { !self.cloud.server.requests(prefix: "/dem/").isEmpty }

        let fromTileset = await terrain { map.enableTerrain(tilesetId: "76", completion: $0) }
        XCTAssertEqual(try fromTileset.get(), .terrarium)
        try await waitFor("tileset terrain") { !self.cloud.server.requests(prefix: "/tiles/services/76/").isEmpty }
        XCTAssertNotNil(style.source(withIdentifier: TileDriveMapView.terrainSourceIdentifier) as? MLNRasterDEMSource)

        let legacy = await terrain { map.enableTerrain(dataset: "76", encoding: nil, completion: $0) }
        XCTAssertEqual(try legacy.get(), .terrarium)
    }

    func testRasterTilesetHonorsMetadata() async throws {
        let map = makeMap()
        map.loadBasemap(archive: "test", style: "plain")
        let style = try await ready(map)
        map.moveCamera(latitude: 45, longitude: -75, zoom: 12, animated: false)
        let added = await overlay(map, "80")
        XCTAssertEqual(try added.get(), "overlay-raster")
        let source = try XCTUnwrap(style.source(withIdentifier: "overlay") as? MLNRasterTileSource)
        XCTAssertTrue(source.attributionInfos.contains { $0.title.string.contains("Overlay credit") })
        try await waitFor("overlay tiles") { !self.cloud.server.requests(prefix: "/tiles/services/80/").isEmpty }
        let zooms = cloud.server.requests(prefix: "/tiles/services/80/").compactMap { MapFailure.coordinates($0.path)?.z }
        XCTAssertTrue(zooms.allSatisfy { $0 >= 2 && $0 <= 9 }, "\(zooms)")

        let missing = await overlay(map, "404")
        guard case .failure(let error) = missing else { return XCTFail("Expected an error") }
        XCTAssertEqual((error as? TileDriveError)?.kind, .notFound)
        map.removeTileset(identifier: "overlay")
        XCTAssertNil(style.source(withIdentifier: "overlay"))
    }

    func testBuildingsSourceIsDiscovered() async throws {
        let map = makeMap()
        map.loadBasemap(archive: "test", style: "city")
        let style = try await ready(map)
        map.enable3DBuildings()
        let layer = try XCTUnwrap(style.layer(withIdentifier: TileDriveMapView.buildingsLayerIdentifier) as? MLNFillExtrusionStyleLayer)
        XCTAssertEqual(layer.sourceIdentifier, "scbm-openmaptiles")
        XCTAssertEqual(layer.sourceLayerIdentifier, "building")
    }

    func testLoadErrorsAreReportedWithoutCredentials() async throws {
        let map = makeMap()
        var errors: [TileDriveError] = []
        var tiles: [TileLoadError] = []
        map.onError = { if let error = $0 as? TileDriveError { errors.append(error) } }
        map.onTileError = { tiles.append($0) }
        map.loadBasemap(archive: "test", style: "absent")
        try await waitFor("style error") { !errors.isEmpty }
        XCTAssertEqual(errors.first?.status, 404)

        map.loadBasemap(archive: "test", style: "broken")
        try await waitFor("tile error") { !tiles.isEmpty }
        let error = try XCTUnwrap(tiles.first)
        XCTAssertEqual(error.status, 403)
        XCTAssertNotNil(error.z)
        XCTAssertFalse(error.url.contains("hidden-value"))
    }

    private func privateServer(other: TestServer, secret: String) throws -> TestServer {
        let server = try TestServer()
        let o = server.origin, x = other.origin, tile = Fixtures.tile
        other.handle { _ in .bytes(tile, type: "image/png") }
        server.handle { request in
            func source(_ tiles: String) -> [String: Any] { ["type": "raster", "tileSize": 256, "tiles": [tiles]] }
            let path = request.path
            if path == "/plain.json" { return .json(["version": 8, "sources": [String: Any](), "layers": [Any]()]) }
            guard request.tilesetToken == secret else { return .notFound }
            switch path {
            case "/tiles/services/7/style.json":
                return .json(["version": 8, "sources": [
                    "own": source(o + "/tiles/services/7/{z}/{x}/{y}.png"),
                    "hop": source(o + "/tiles/services/7/hop/{z}/{x}/{y}.png"),
                    "far": source(x + "/tiles/services/7/{z}/{x}/{y}.png"),
                ], "layers": ["own", "hop", "far"].map { ["id": $0, "type": "raster", "source": $0] }])
            case "/tiles/services/7/tiles.json":
                return .json(["tiles": [o + "/tiles/services/7/{z}/{x}/{y}.png"]])
            case let p where p.hasPrefix("/tiles/services/7/hop/"):
                return .redirect(x + p)
            default:
                return .bytes(tile, type: "image/png")
            }
        }
        return server
    }

    private func privateMap(_ server: TestServer, token: String) throws -> TileDriveMapView {
        let client = server.client(token: nil)
        try client.setTilesetToken(token, for: "7")
        let map = TileDriveMapView(client: client, frame: Self.frame)
        window.addSubview(map)
        map.layoutIfNeeded()
        map.moveCamera(latitude: 45, longitude: -75, zoom: 5, animated: false)
        maps.append(map)
        return map
    }

    func testPrivateTilesetLoadsAndKeepsItsToken() async throws {
        let other = try TestServer()
        let server = try privateServer(other: other, secret: "map-secret-7")
        defer { server.stop(); other.stop() }
        let map = try privateMap(server, token: "map-secret-7")
        map.loadTileset(id: "7")
        try await ready(map)
        try await waitFor("tiles") {
            server.requests(prefix: "/tiles/services/7/").contains { !$0.path.contains("/hop/") && MapFailure.coordinates($0.path) != nil }
                && !other.requests(prefix: "/tiles/services/7/hop/").isEmpty
                && other.requests.contains { !$0.path.contains("/hop/") }
        }
        XCTAssertTrue(server.requests.allSatisfy { $0.tilesetToken == "map-secret-7" })
        XCTAssertTrue(other.requests.allSatisfy { $0.tilesetToken == nil })
        let added = await overlay(map, "7")
        XCTAssertEqual(try added.get(), "overlay-raster")
    }

    func testWrongTilesetTokenIsReported() async throws {
        let other = try TestServer()
        let server = try privateServer(other: other, secret: "map-secret-7")
        defer { server.stop(); other.stop() }
        let map = try privateMap(server, token: "wrong-map-secret")
        var errors: [TileDriveError] = []
        var tiles: [TileLoadError] = []
        map.onError = { if let error = $0 as? TileDriveError { errors.append(error) } }
        map.onTileError = { tiles.append($0) }
        map.loadTileset(id: "7")
        try await waitFor("style error") { !errors.isEmpty }
        XCTAssertEqual(errors.first?.kind, .notFound)
        map.loadStyle(url: try XCTUnwrap(URL(string: server.origin + "/plain.json")))
        try await ready(map)
        map.addVectorTileset(identifier: "mine", tilesetId: "7", sourceLayer: "pts")
        try await waitFor("source error") { !tiles.isEmpty }
        XCTAssertEqual(tiles.first?.status, 404)
        XCTAssertFalse(tiles.contains { $0.message.contains("wrong-map-secret") })
    }
}
#endif
