import Foundation
import XCTest
@testable import TileDrive

final class TerrainTests: XCTestCase {
    private let base = URL(string: "https://maps.example/basemap-svc")!

    private func tileJSON(_ extra: [String: Any] = [:]) throws -> [String: Any] {
        var json: [String: Any] = [
            "tiles": ["http://127.0.0.1:8088/elevation/dem/terrain/{z}/{x}/{y}.png"],
            "encoding": "terrarium", "minzoom": 0, "maxzoom": 12,
            "bounds": [5.7, 49.4, 6.5, 50.2], "attribution": "Copernicus",
        ]
        json.merge(extra) { $1 }
        return try TileDriveClient.decodeJSON(JSONSerialization.data(withJSONObject: json))
    }

    private func source(_ extra: [String: Any] = [:], requested: TerrainEncoding? = nil) throws -> TerrainSource {
        try TerrainSource(basemapOrigin: base, dataset: "dem", tileJSON: tileJSON(extra), requested: requested)
    }

    func testEncodingNames() {
        XCTAssertEqual(TerrainEncoding.preferred, .terrarium)
        XCTAssertEqual(TerrainEncoding.parse(" Terrarium "), .terrarium)
        XCTAssertEqual(TerrainEncoding.parse("terrain-rgb"), .mapbox)
        XCTAssertNil(TerrainEncoding.parse("custom"))
        XCTAssertNil(TerrainEncoding.parse(nil))
    }

    func testMetadataIsApplied() throws {
        let source = try source()
        XCTAssertEqual(source.encoding, .terrarium)
        XCTAssertEqual(source.tileURL, "https://maps.example/basemap-svc/elevation/dem/terrain/{z}/{x}/{y}.png?encoding=terrarium")
        XCTAssertEqual(source.tileSet.minZoom, 0)
        XCTAssertEqual(source.tileSet.maxZoom, 12)
        XCTAssertEqual(source.tileSet.bounds, GeoBounds(west: 5.7, south: 49.4, east: 6.5, north: 50.2))
        XCTAssertEqual(source.tileSet.attribution, "Copernicus")
    }

    func testEncodingSelection() throws {
        XCTAssertEqual(try source(["encoding": "mapbox"]).encoding, .mapbox)
        XCTAssertEqual(try source(["encoding": ""]).encoding, .terrarium)
        let requested = try source(requested: .mapbox)
        XCTAssertEqual(requested.encoding, .mapbox)
        XCTAssertTrue(requested.tileURL.hasSuffix("?encoding=mapbox"))
        XCTAssertThrowsError(try source(["encoding": "custom"]))
    }

    func testInvalidMetadataIsIgnored() throws {
        let source = try source(["minzoom": 10, "maxzoom": 4, "bounds": [6, 50, 5, 49], "attribution": ""])
        XCTAssertNil(source.tileSet.minZoom)
        XCTAssertNil(source.tileSet.maxZoom)
        XCTAssertNil(source.tileSet.bounds)
        XCTAssertNil(source.tileSet.attribution)
        XCTAssertNil(try self.source(["maxzoom": true]).tileSet.maxZoom)
        XCTAssertEqual(try self.source(["maxzoom": 24]).tileSet.maxZoom, 22)
    }

    func testUnknownDataset() {
        XCTAssertThrowsError(try TerrainSource(basemapOrigin: base, dataset: "x", tileJSON: ["error": "dataset not found"], requested: nil)) {
            XCTAssertEqual(($0 as? TileDriveError)?.kind, .notFound)
            XCTAssertEqual(($0 as? TileDriveError)?.message, "dataset not found")
        }
        XCTAssertThrowsError(try TerrainSource.tileJSONPath(".."))
    }

    func testLoadRequestsEncoding() async throws {
        let server = try TestServer()
        defer { server.stop() }
        server.handle { _ in .json(#"{"tiles":["x"],"encoding":"mapbox"}"#) }
        let source = try await TerrainSource.load(client: server.client(), dataset: "my dem", requested: .mapbox)
        XCTAssertEqual(source.encoding, .mapbox)
        XCTAssertEqual(server.requests.first?.target, "/basemap-svc/elevation/my%20dem/terrain.json?encoding=mapbox")
    }

    func testExaggerationIsClamped() {
        XCTAssertEqual(TerrainSource.exaggeration(1.5), 1)
        XCTAssertEqual(TerrainSource.exaggeration(-1), 0)
        XCTAssertEqual(TerrainSource.exaggeration(.nan), 0.5)
    }

    func testDatasetList() async throws {
        let server = try TestServer()
        defer { server.stop() }
        server.handle { _ in .json(#"""
        {"datasets":[{"id":"a","bounds":[0,0,1,1],"encoding":"mapbox"},{"name":"no id"},
        {"id":"copernicus-glo30-luxembourg","name":"Luxembourg","bounds":[5.7,49.4,6.5,50.2],"encoding":"terrarium"}]}
        """#) }
        let datasets = try await server.client().location.listElevationDatasets()
        XCTAssertEqual(datasets.map(\.id), ["a", "copernicus-glo30-luxembourg"])
        XCTAssertEqual(datasets[0].name, "a")
        XCTAssertEqual(ElevationDataset.best(in: datasets, latitude: 49.6, longitude: 6.1)?.encoding, .terrarium)
        XCTAssertEqual(ElevationDataset.best(in: datasets, latitude: -40, longitude: 100)?.id, "a")
        XCTAssertNil(ElevationDataset.best(in: [], latitude: 0, longitude: 0))
    }

    func testCameraNormalization() throws {
        let target = try XCTUnwrap(CameraTarget(latitude: 49, longitude: 190, zoom: 40, bearing: -90, pitch: 80))
        XCTAssertEqual(target.longitude, -170, accuracy: 1e-9)
        XCTAssertEqual(target.zoom, 22)
        XCTAssertEqual(target.bearing, 270, accuracy: 1e-9)
        XCTAssertEqual(target.pitch, 60)
        XCTAssertNil(CameraTarget(latitude: 95, longitude: 0, zoom: 1, bearing: 0, pitch: 0))
        XCTAssertNil(CameraTarget(latitude: .nan, longitude: 0, zoom: 1, bearing: 0, pitch: 0))
    }
}
