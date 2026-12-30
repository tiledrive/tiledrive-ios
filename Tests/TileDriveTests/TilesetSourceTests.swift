import Foundation
import XCTest
@testable import TileDrive

final class TilesetSourceTests: XCTestCase {
    private var server: TestServer!
    private var o: String!
    private var routes: [String: String] = [:]

    override func setUpWithError() throws {
        server = try TestServer()
        let o = server.origin
        self.o = o
        let cog = "\(o)/raster/s/80/tiles/WebMercatorQuad/{z}/{x}/{y}.png?bidx=1"
        routes = [
            "/api/v1/tilesets/76/tilejson": """
            {"tiles":["\(o)/tiles/services/76/{z}/{x}/{y}.webp"],"minzoom":0,"maxzoom":12,"attribution":"Mapterhorn",
            "scheme":"xyz","format":"webp","tileSize":512,"encoding":"terrarium","bounds":[-180,-85.05,180,85.05]}
            """,
            "/basemap-svc/elevation/76/terrain.json": #"{"error":"dataset not found"}"#,
            "/basemap-svc/elevation/99/terrain.json": #"{"error":"dataset not found"}"#,
            "/api/v1/tilesets/53/tilejson": #"{"tiles":["\#(o)/tiles/services/53/{z}/{x}/{y}.pbf"],"vector_layers":[{"id":"a"}]}"#,
            "/api/v1/tilesets/80/tilejson": #"{"tilejson_url":"\#(cog)","kind":"raster"}"#,
            "/api/v1/tilesets/80/integration": """
            {"kind":"raster","urls":{"tiles":"\(cog)","tilejson":"\(o)/raster/s/80/WebMercatorQuad/tilejson.json?bidx=1"},
            "bounds":[-75.72,45.41,-75.68,45.44],"minzoom":13,"maxzoom":18,"tile_type":"png","tile_size":256,
            "attribution":"Hill - TileDrive","attribution_declared":false}
            """,
            "/api/v1/tilesets/80": #"{"kind":"raster","attribution":"NRCan","xyz":"\#(cog)","tilejson_url":"\#(o)/raster/s/80/WebMercatorQuad/tilejson.json"}"#,
            "/raster/s/80/WebMercatorQuad/tilejson.json": """
            {"tiles":["\(o)/raster/s/80/tiles/WebMercatorQuad/{z}/{x}/{y}.png"],"minzoom":13,"maxzoom":18,
            "bounds":[-75.72,45.41,-75.68,45.44],"tileSize":256}
            """,
            "/api/public/view/tiles/80": """
            {"service_kind":"raster","minzoom":0,"maxzoom":14,"attribution":"Public credit",
            "bounds":[-75.72,45.41,-75.68,45.44],"tilejson_url":"\(o)/raster/s/80/WebMercatorQuad/tilejson.json",
            "style":{"sources":{"service":{"type":"raster","tiles":["\(cog)"],"tileSize":256}}}}
            """,
            "/dem.json": #"{"tiles":["\#(o)/c/{z}/{x}/{y}.png"],"encoding":"terrarium","maxzoom":9}"#,
        ]
        serve()
    }

    override func tearDown() { server.stop() }

    private func serve() {
        let table = routes
        server.handle { request in
            if request.path.hasPrefix("/api/v1/"), request.authorization == nil { return .json("{}", status: 401) }
            return table[request.path].map { .json($0) } ?? .notFound
        }
    }

    private var resolver: TilesetResolver { TilesetResolver(client: server.client()) }
    private func json(_ text: String) throws -> [String: Any] { try TileDriveClient.decodeJSON(Data(text.utf8)) }

    func testTilesetTerrainHonorsEncodingAndTileSize() async throws {
        let source = try await resolver.terrain("76")
        XCTAssertEqual(source.encoding, .terrarium)
        XCTAssertEqual(source.size, 512)
        XCTAssertEqual(source.tileSet.maxZoom, 12)
        XCTAssertEqual(source.tileSet.attribution, "Mapterhorn")
        // Stored tiles keep their own encoding.
        let other = try await resolver.terrain("76", requested: .mapbox)
        XCTAssertEqual(other.encoding, .terrarium)
    }

    func testNumericDatasetFallsBackToTileset() async throws {
        let client = server.client()
        let source = try await TerrainLoader.dataset(client: client, dataset: "76", requested: nil)
        XCTAssertEqual(source.size, 512)
        do {
            _ = try await TerrainLoader.dataset(client: client, dataset: "99", requested: nil)
            XCTFail("Expected an error")
        } catch let error as TileDriveError {
            XCTAssertEqual(error.message, "dataset not found")
        }
    }

    func testGeoTIFFOverlayUsesIntegrationMetadata() async throws {
        let source = try await resolver.raster("80")
        XCTAssertEqual(source.tileSet.tiles, ["\(o!)/raster/s/80/tiles/WebMercatorQuad/{z}/{x}/{y}.png?bidx=1"])
        XCTAssertEqual(source.tileSize, 256)
        XCTAssertEqual(source.tileSet.minZoom, 13)
        XCTAssertEqual(source.tileSet.maxZoom, 18)
        XCTAssertEqual(source.tileSet.bounds, GeoBounds(west: -75.72, south: 45.41, east: -75.68, north: 45.44))
        XCTAssertEqual(source.tileSet.attribution, "NRCan")
    }

    func testGeoTIFFOverlayWorksWithoutIntegration() async throws {
        routes["/api/v1/tilesets/80/integration"] = nil
        serve()
        let source = try await resolver.raster("80")
        XCTAssertTrue(source.tileSet.tiles[0].hasSuffix("?bidx=1"))
        XCTAssertEqual(source.tileSet.minZoom, 13)
        XCTAssertEqual(source.tileSet.attribution, "NRCan")
    }

    func testAnonymousOverlayUsesPublicDescription() async throws {
        let source = try await TilesetResolver(client: server.client(token: nil)).raster("80")
        XCTAssertTrue(source.tileSet.tiles[0].hasSuffix("?bidx=1"))
        XCTAssertEqual(source.tileSet.minZoom, 13)
        XCTAssertEqual(source.tileSet.maxZoom, 18)
        XCTAssertEqual(source.tileSet.attribution, "Public credit")
    }

    func testUnsuitableTilesetsAreRejected() async {
        let resolver = self.resolver
        await expectError(.invalidRequest) { _ = try await resolver.raster("53") }
        await expectError(.notFound) { _ = try await resolver.terrain("80") }
        await expectError(.invalidRequest) { _ = try await resolver.terrain("53") }
        await expectError(.notFound) { _ = try await resolver.raster("404") }
        await expectError(.invalidRequest) { _ = try await resolver.raster("..") }
    }

    func testStyleTerrainIsDiscovered() async throws {
        let client = server.client()
        let style = try json("""
        {"version":8,"sources":{},"layers":[],"metadata":{"tiledrive:terrain":{
        "a":{"type":"raster-dem","tiles":["\(o!)/a/{z}/{x}/{y}.png"]},
        "b":{"type":"raster-dem","tiles":["/b/{z}/{x}/{y}.png"],"tileSize":512,"encoding":"mapbox","maxzoom":11}}}}
        """)
        let source = try await TerrainLoader.style(client: client, style: style)
        XCTAssertEqual(source.encoding, .mapbox)
        XCTAssertEqual(source.size, 512)
        XCTAssertEqual(source.tileURL, "\(o!)/b/{z}/{x}/{y}.png")

        let linked = try json(#"{"terrain":{"source":"c"},"sources":{"c":{"type":"raster-dem","url":"\#(o!)/dem.json","tileSize":512}}}"#)
        let resolved = try await TerrainLoader.style(client: client, style: linked)
        XCTAssertEqual(resolved.size, 512)
        XCTAssertEqual(resolved.tileSet.maxZoom, 9)
        await expectError(.notFound) { _ = try await TerrainLoader.style(client: client, style: ["sources": [String: Any]()]) }
    }

    func testRenewedTokenIsTheSameTerrain() throws {
        func make(_ token: String) throws -> TerrainSource {
            let document: [String: Any] = ["tiles": ["\(o!)/t/{z}/{x}/{y}.png?delivery=\(token)"], "encoding": "terrarium"]
            return try XCTUnwrap(TilesetSource.merge(origin: server.url, [document])).terrain(named: "t")
        }
        XCTAssertTrue(try make("one").same(as: try make("two")))
    }

    func testSavedCameraIsRead() throws {
        let camera = StyleInfo.camera(try json(#"{"center":[-75.7,45.4],"zoom":15,"bearing":30,"pitch":80}"#))
        XCTAssertEqual(camera, StyleInfo.SavedCamera(latitude: 45.4, longitude: -75.7, zoom: 15, bearing: 30, pitch: 60))
        XCTAssertNil(StyleInfo.camera(try json(#"{"zoom":3}"#)))
        XCTAssertNil(StyleInfo.camera(try json(#"{"center":[0,120]}"#)))
    }

    func testBuildingsAreDiscovered() {
        func find(_ layers: [LayerRef], _ sources: Set<String>, id: String = "protomaps", layer: String = "buildings") -> String? {
            StyleInfo.buildings(layers, source: id, sourceLayer: layer) { sources.contains($0) }.map { "\($0.source)/\($0.sourceLayer)" }
        }
        let base = LayerRef(source: "protomaps", sourceLayer: "buildings", area: true)
        XCTAssertEqual(find([base], ["protomaps"]), "protomaps/buildings")
        XCTAssertEqual(find([LayerRef(source: "scbm-other", sourceLayer: "buildings", area: false),
                             LayerRef(source: "scbm-openmaptiles", sourceLayer: "building", area: true)],
                            ["scbm-other", "scbm-openmaptiles"]), "scbm-openmaptiles/building")
        XCTAssertEqual(find([], ["protomaps"]), "protomaps/buildings")
        XCTAssertEqual(find([], ["mine"], id: "mine", layer: "houses"), "mine/houses")
        XCTAssertNil(find([base], ["protomaps"], id: "absent"))
        XCTAssertNil(find([LayerRef(source: "s", sourceLayer: "roads", area: false)], ["s"]))
    }

    func testTileCoordinatesAreParsed() {
        XCTAssertEqual(MapFailure.coordinates("/basemap-svc/tiles/planet/5/1/2.mvt")?.z, 5)
        XCTAssertEqual(MapFailure.coordinates("/r/5/1/2@2x.png")?.y, 2)
        XCTAssertNil(MapFailure.coordinates("/fonts/Noto/0-255.pbf"))
    }

    func testLocationAPIsStillWork() async throws {
        server.handle { _ in .json(#"{"ok":true}"#) }
        let api = server.client().location
        _ = try await api.status()
        _ = try await api.geocode("Ottawa")
        _ = try await api.autocomplete("Ott")
        _ = try await api.reverse(lat: 45, lon: -75)
        _ = try await api.geocodeBatch([["q": "Ottawa"]])
        _ = try await api.directions(["mode": "driving"])
        _ = try await api.match([:])
        _ = try await api.isochrones([:])
        _ = try await api.matrix([:])
        _ = try await api.optimize([:])
        _ = try await api.elevation(lat: 45, lon: -75)
        _ = try await api.elevationBatch([:])
        _ = try await api.elevationProfile([:])
        _ = try await api.elevationDatasets()
        _ = try await api.geolocate(address: "1.1.1.1")
        _ = try await api.searchCRS("utm")
        _ = try await api.crs("EPSG:4326")
        _ = try await api.coordinateOperations(source: "EPSG:4326", target: "EPSG:3857")
        _ = try await api.transform([:])
        _ = try await api.transformBatch([:])
        _ = try await api.staticMap(archive: "planet", style: "light", query: ["zoom": "3"])
        _ = try await api.renderedTileJSON(archive: "planet", style: "light")
        let requests = server.requests
        XCTAssertEqual(requests.count, 22)
        XCTAssertTrue(requests.allSatisfy { $0.authorization == "Bearer sct_test" && $0.path.hasPrefix("/basemap-svc/") })
        XCTAssertEqual(requests.filter { $0.method == "POST" }.count, 10)
    }
}
