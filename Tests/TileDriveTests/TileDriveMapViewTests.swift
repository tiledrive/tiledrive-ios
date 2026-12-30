#if canImport(UIKit)
import MapLibre
import UIKit
import XCTest
@testable import TileDrive

/// Map view tests. They need an iOS simulator or device.
@MainActor
final class TileDriveMapViewTests: XCTestCase {
    private var home: TestServer!
    private var other: TestServer!
    private var window: UIWindow!
    private var maps: [TileDriveMapView] = []

    private static let frame = CGRect(x: 0, y: 0, width: 320, height: 480)

    override func setUp() async throws {
        let home = try TestServer(), other = try TestServer()
        self.home = home
        self.other = other
        let o = home.origin, x = other.origin
        let tile = Fixtures.tile, dem = Fixtures.demTile
        other.handle { _ in .bytes(tile, type: "image/png") }
        home.handle { request in
            switch request.path {
            case "/basemap-svc/styles/test/plain.json":
                return .json(Fixtures.style())
            case "/basemap-svc/styles/test/mixed.json":
                return .json(Fixtures.style(raster: ["own": o + "/own/{z}/{x}/{y}.png",
                                                     "third": x + "/third/{z}/{x}/{y}.png",
                                                     "hop": o + "/redirect/{z}/{x}/{y}.png"]))
            case let path where path.hasPrefix("/redirect/"):
                return .redirect(x + "/hop.png")
            case let path where path.hasPrefix("/own/") || path.hasPrefix("/first/") || path.hasPrefix("/second/"):
                return .bytes(tile, type: "image/png")
            case "/tiles/services/7/tiles.json":
                return .json(["tilejson": "3.0.0", "tiles": [o + "/vector/{z}/{x}/{y}.pbf"], "maxzoom": 10])
            case let path where path.hasPrefix("/vector/"):
                return .bytes(Fixtures.vectorTile, type: "application/x-protobuf")
            case let path where path.hasPrefix("/basemap-svc/elevation/"):
                let parts = path.split(separator: "/")
                let dataset = String(parts[2])
                guard dataset == "dem" || dataset == "alt" else { return .json(#"{"error":"dataset not found"}"#) }
                let encoding = request.query == "encoding=mapbox" || dataset == "alt" ? "mapbox" : "terrarium"
                if parts[3] == "terrain.json" {
                    return .json(["encoding": encoding, "minzoom": 0, "maxzoom": 10, "bounds": [-20, -20, 40, 40],
                                  "attribution": "Test elevation", "tiles": [o + "/x/{z}/{x}/{y}.png"]])
                }
                return .bytes(dem, type: "image/png")
            default:
                return .notFound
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
        home.stop()
        other.stop()
    }

    private func makeMap(token: String? = "sct_device") -> TileDriveMapView {
        let map = TileDriveMapView(client: home.client(token: token), frame: Self.frame)
        window.addSubview(map)
        map.layoutIfNeeded()
        map.moveCamera(latitude: 10, longitude: 10, zoom: 8, animated: false)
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
    private func load(_ map: TileDriveMapView, _ name: String = "plain") async throws -> MLNStyle {
        map.loadBasemap(archive: "test", style: name)
        try await waitFor("style") { map.readyStyle != nil }
        return try XCTUnwrap(map.readyStyle)
    }

    private func terrain(_ map: TileDriveMapView, _ dataset: String, exaggeration: Double = 0.8,
                         encoding: TerrainEncoding? = nil) async -> Result<TerrainEncoding, Error> {
        await withCheckedContinuation { continuation in
            map.enableTerrain(dataset: dataset, exaggeration: exaggeration, encoding: encoding) {
                continuation.resume(returning: $0)
            }
        }
    }

    // MARK: Authentication

    func testTokenIsNotStoredGlobally() {
        _ = makeMap()
        let headers = MLNNetworkConfiguration.sharedManager.sessionConfiguration.httpAdditionalHeaders ?? [:]
        XCTAssertNil(headers["Authorization"])
    }

    func testMapSendsTokenOnlyToTileDriveOrigin() async throws {
        try await load(makeMap(), "mixed")
        try await waitFor("tiles") {
            !self.home.requests(prefix: "/own/").isEmpty && !self.other.requests(prefix: "/third/").isEmpty
                && !self.other.requests(prefix: "/hop").isEmpty
        }
        XCTAssertTrue(home.requests.allSatisfy { $0.authorization == "Bearer sct_device" })
        XCTAssertTrue(other.requests.allSatisfy { $0.authorization == nil })
    }

    func testMapInstancesAreIsolated() async throws {
        let first = makeMap(token: "sct_first"), second = makeMap(token: "sct_second"), open = makeMap(token: nil)
        for map in [first, second, open] { try await load(map) }
        first.addRasterTiles(identifier: "r", tileURL: home.origin + "/first/{z}/{x}/{y}.png")
        second.addRasterTiles(identifier: "r", tileURL: home.origin + "/second/{z}/{x}/{y}.png")
        open.addRasterTiles(identifier: "r", tileURL: home.origin + "/own/{z}/{x}/{y}.png")
        try await waitFor("tiles") {
            ["/first/", "/second/", "/own/"].allSatisfy { !self.home.requests(prefix: $0).isEmpty }
        }
        XCTAssertTrue(home.requests(prefix: "/first/").allSatisfy { $0.authorization == "Bearer sct_first" })
        XCTAssertTrue(home.requests(prefix: "/second/").allSatisfy { $0.authorization == "Bearer sct_second" })
        XCTAssertTrue(home.requests(prefix: "/own/").allSatisfy { $0.authorization == nil })
    }

    // MARK: Camera

    func testCameraKeepsZoomBearingAndPitch() {
        let map = makeMap()
        map.moveCamera(latitude: 49.6, longitude: 6.1, zoom: 12, bearing: 90, pitch: 40, animated: false)
        XCTAssertEqual(map.centerCoordinate.latitude, 49.6, accuracy: 0.001)
        XCTAssertEqual(map.centerCoordinate.longitude, 6.1, accuracy: 0.001)
        XCTAssertEqual(map.zoomLevel, 12, accuracy: 0.01)
        XCTAssertEqual(map.direction, 90, accuracy: 0.1)
        XCTAssertEqual(Double(map.camera.pitch), 40, accuracy: 0.1)
    }

    func testAnimatedCameraKeepsBearingAndPitch() async throws {
        let map = makeMap()
        try await load(map)
        map.moveCamera(latitude: 11, longitude: 11, zoom: 9, bearing: -45, pitch: 30)
        try await waitFor("camera") { abs(map.zoomLevel - 9) < 0.01 && abs(Double(map.camera.pitch) - 30) < 0.1 }
        let heading = map.direction < 0 ? map.direction + 360 : map.direction
        XCTAssertEqual(heading, 315, accuracy: 0.5)
    }

    func testCameraWaitsForLayout() {
        let map = TileDriveMapView(client: home.client(token: nil))
        map.moveCamera(latitude: 20, longitude: 30, zoom: 10, bearing: 45, pitch: 20)
        map.frame = Self.frame
        window.addSubview(map)
        maps.append(map)
        map.setNeedsLayout()
        map.layoutIfNeeded()
        XCTAssertEqual(map.zoomLevel, 10, accuracy: 0.01)
        XCTAssertEqual(map.direction, 45, accuracy: 0.1)
        XCTAssertEqual(Double(map.camera.pitch), 20, accuracy: 0.1)
    }

    // MARK: Layers

    func testVectorTilesetLayers() async throws {
        let map = makeMap()
        let style = try await load(map)
        map.addVectorTileset(identifier: "v", tilesetId: "7", sourceLayer: "parcels")
        for suffix in ["fill", "line", "circle"] {
            let layer = try XCTUnwrap(style.layer(withIdentifier: "v-\(suffix)") as? MLNVectorStyleLayer)
            XCTAssertEqual(layer.sourceLayerIdentifier, "parcels")
        }
        try await waitFor("vector tiles") { !self.home.requests(prefix: "/vector/").isEmpty }
        XCTAssertTrue(home.requests(prefix: "/vector/").allSatisfy { $0.authorization == "Bearer sct_device" })

        map.setLayerVisible("v-fill", visible: false)
        XCTAssertEqual(style.layer(withIdentifier: "v-fill")?.isVisible, false)

        map.addVectorTileset(identifier: "v", tilesetId: "7", sourceLayer: "roads") { source in
            [MLNLineStyleLayer(identifier: "custom", source: source)]
        }
        XCTAssertNil(style.layer(withIdentifier: "v-fill"))
        XCTAssertEqual((style.layer(withIdentifier: "custom") as? MLNVectorStyleLayer)?.sourceLayerIdentifier, "roads")

        map.removeTileset(identifier: "v")
        XCTAssertNil(style.source(withIdentifier: "v"))
        XCTAssertNil(style.layer(withIdentifier: "custom"))
    }

    func testRasterTilesAndConflicts() async throws {
        let map = makeMap()
        let style = try await load(map, "mixed")
        var errors: [Error] = []
        map.onError = { errors.append($0) }
        map.addRasterTiles(identifier: "own", tileURL: home.origin + "/first/{z}/{x}/{y}.png")
        map.addRasterTiles(identifier: "bad", tileURL: "not a url")
        map.loadBasemap(archive: "..", style: "light")
        XCTAssertEqual(errors.count, 3)
        map.addRasterTiles(identifier: "r", tileURL: home.origin + "/first/{z}/{x}/{y}.png")
        map.addRasterTiles(identifier: "r", tileURL: home.origin + "/second/{z}/{x}/{y}.png")
        XCTAssertNotNil(style.layer(withIdentifier: "r-raster"))
        XCTAssertEqual(errors.count, 3)
    }

    // MARK: Shaded relief

    func testTerrainOptions() throws {
        let source = try TerrainSource(
            basemapOrigin: home.url, dataset: "dem",
            tileJSON: ["tiles": ["x"], "encoding": "terrarium", "minzoom": 2, "maxzoom": 12,
                       "bounds": [5, 49, 7, 51], "attribution": "Test"],
            requested: nil)
        let options = TileDriveMapView.options(for: source)
        XCTAssertEqual((options[TileDriveMapView.demEncodingOption] as? NSNumber)?.uintValue, MLNDEMEncoding.terrarium.rawValue)
        XCTAssertEqual((options[.minimumZoomLevel] as? NSNumber)?.intValue, 2)
        XCTAssertEqual((options[.maximumZoomLevel] as? NSNumber)?.intValue, 12)
        XCTAssertEqual(options[.attributionHTMLString] as? String, "Test")
        let boxed = try XCTUnwrap(options[.coordinateBounds] as? NSValue)
        var bounds = MLNCoordinateBounds()
        boxed.getValue(&bounds, size: MemoryLayout<MLNCoordinateBounds>.size)
        XCTAssertEqual(bounds.sw.latitude, 49)
        XCTAssertEqual(bounds.ne.longitude, 7)
    }

    func testShadedReliefLifecycle() async throws {
        let map = makeMap()
        let style = try await load(map)
        let firstResult = await terrain(map, "dem")
        let first = try firstResult.get()
        XCTAssertEqual(first, .terrarium)
        XCTAssertNotNil(style.source(withIdentifier: TileDriveMapView.terrainSourceIdentifier) as? MLNRasterDEMSource)
        XCTAssertEqual(Double(map.camera.pitch), 0, accuracy: 0.01)
        try await waitFor("dem tiles") { self.home.requests.contains { $0.target.hasSuffix(".png?encoding=terrarium") } }

        let secondResult = await terrain(map, "alt", exaggeration: 3)
        let second = try secondResult.get()
        XCTAssertEqual(second, .mapbox)
        let layer = try XCTUnwrap(style.layer(withIdentifier: TileDriveMapView.terrainLayerIdentifier) as? MLNHillshadeStyleLayer)
        let strength = try XCTUnwrap((layer.hillshadeExaggeration.mgl_jsonExpressionObject as? NSNumber)?.doubleValue)
        XCTAssertEqual(strength, 1, accuracy: 0.001)
        try await waitFor("switched tiles") { self.home.requests.contains { $0.target.contains("/alt/terrain/") } }

        map.disableTerrain()
        XCTAssertNil(style.layer(withIdentifier: TileDriveMapView.terrainLayerIdentifier))
        XCTAssertNil(style.source(withIdentifier: TileDriveMapView.terrainSourceIdentifier))
    }

    func testShadedReliefErrors() async throws {
        let map = makeMap()
        guard case .failure(let early) = await terrain(map, "dem") else { return XCTFail("Expected an error") }
        XCTAssertEqual((early as? TileDriveError)?.kind, .invalidState)
        let style = try await load(map)
        guard case .failure(let missing) = await terrain(map, "missing") else { return XCTFail("Expected an error") }
        XCTAssertEqual((missing as? TileDriveError)?.kind, .notFound)
        XCTAssertNil(style.source(withIdentifier: TileDriveMapView.terrainSourceIdentifier))
    }

    func testDisableCancelsPendingRelief() async throws {
        let map = makeMap()
        let style = try await load(map)
        map.enableTerrain(dataset: "dem")
        map.disableTerrain()
        try await Task.sleep(nanoseconds: 1_000_000_000)
        XCTAssertNil(style.source(withIdentifier: TileDriveMapView.terrainSourceIdentifier))
    }
}

enum Fixtures {
    static func style(raster: [String: String] = [:]) -> [String: Any] {
        var sources: [String: Any] = [:]
        var layers: [[String: Any]] = [["id": "bg", "type": "background", "paint": ["background-color": "#808080"]]]
        for (id, url) in raster {
            sources[id] = ["type": "raster", "tileSize": 256, "tiles": [url]]
            layers.append(["id": id, "type": "raster", "source": id])
        }
        return ["version": 8, "sources": sources, "layers": layers]
    }

    static let tile = png(UIColor(red: 0.2, green: 0.4, blue: 0.6, alpha: 1))
    static let demTile = png(UIColor(red: 129 / 255, green: 0.5, blue: 0, alpha: 1))

    private static func png(_ color: UIColor) -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let size = CGSize(width: 256, height: 256)
        return UIGraphicsImageRenderer(size: size, format: format).pngData { context in
            color.setFill()
            context.fill(CGRect(origin: .zero, size: size))
        }
    }

    /// One square polygon in a layer named "parcels".
    static let vectorTile: Data = {
        func varint(_ value: Int) -> [UInt8] {
            var v = value, out: [UInt8] = []
            while v >= 0x80 { out.append(UInt8((v & 0x7F) | 0x80)); v >>= 7 }
            return out + [UInt8(v)]
        }
        func field(_ n: Int, _ body: [UInt8]) -> [UInt8] { varint((n << 3) | 2) + varint(body.count) + body }
        func int(_ n: Int, _ v: Int) -> [UInt8] { varint(n << 3) + varint(v) }
        func zz(_ v: Int) -> Int { (v << 1) ^ (v >> 31) }
        let commands: [Int] = [9, zz(512), zz(512), 26, zz(3072), zz(0), zz(0), zz(3072), zz(-3072), zz(0), 15]
        let geometry = commands.flatMap(varint)
        var feature = int(1, 1)
        feature += int(3, 3)
        feature += field(4, geometry)
        var layer = int(15, 2)
        layer += field(1, Array("parcels".utf8))
        layer += field(2, feature)
        layer += int(5, 4096)
        return Data(field(3, layer))
    }()
}
#endif
