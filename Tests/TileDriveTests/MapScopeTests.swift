import Foundation
import XCTest
@testable import TileDrive

final class MapScopeTests: XCTestCase {
    private var home: TestServer!
    private var other: TestServer!
    private var session: URLSession!

    override func setUpWithError() throws {
        home = try TestServer()
        other = try TestServer()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ScopedMapProtocol.self]
        session = URLSession(configuration: configuration)
    }

    override func tearDown() {
        session.invalidateAndCancel()
        home.stop()
        other.stop()
    }

    private func scope(_ token: String) throws -> MapScope {
        let client = home.client(token: token)
        return try XCTUnwrap(MapScope(transport: client.transport, origin: client.config.origin))
    }

    private func fetch(_ url: String, headers: [String: String] = [:]) async throws -> (Data, Int) {
        var request = URLRequest(url: try XCTUnwrap(URL(string: url)))
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        let (data, response) = try await session.data(for: request)
        return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
    }

    func testScopeRequiresToken() {
        let client = home.client(token: nil)
        XCTAssertNil(MapScope(transport: client.transport, origin: client.config.origin))
    }

    func testOnlyTrustedURLsAreScoped() throws {
        let scope = try scope("sct_a")
        let template = home.origin + "/t/{z}/{x}/{y}.pbf?encoding=terrarium"
        let scoped = scope.scoped(template)
        XCTAssertEqual(scoped, "http://\(scope.aliasHost)/t/{z}/{x}/{y}.pbf?encoding=terrarium")
        XCTAssertFalse(scoped.contains("sct_a"))
        XCTAssertEqual(scope.scoped("pmtiles://" + home.origin + "/a.pmtiles"), "pmtiles://http://\(scope.aliasHost)/a.pmtiles")
        for url in [other.origin + "/t/{z}", "https://tiles.example/{z}", "asset://a", "mapbox://a",
                    "http://user@127.0.0.1:\(home.port)/a", "/relative"] {
            XCTAssertEqual(scope.scoped(url), url)
        }
        let real = home.origin + "/fonts/Noto%20Sans/0-255.pbf?a=1"
        let alias = try XCTUnwrap(URL(string: scope.scoped(real)))
        XCTAssertEqual(scope.resolved(alias)?.absoluteString, real)
    }

    func testStyleResourcesAreScoped() throws {
        let scope = try scope("sct_a")
        let o = home.origin
        let style: [String: Any] = [
            "version": 8,
            "glyphs": o + "/fonts/{fontstack}/{range}.pbf",
            "sprite": [["id": "default", "url": o + "/sprites/light"]],
            "font-faces": ["Noto": [["url": o + "/noto.ttf"]]],
            "sources": [
                "a": ["type": "vector", "url": o + "/tiles.json"],
                "b": ["type": "raster", "tiles": [o + "/{z}.png", other.origin + "/{z}.png"]],
                "c": ["type": "geojson", "data": o + "/c.geojson"],
                "d": ["type": "geojson", "data": ["type": "FeatureCollection", "features": [Any]()]],
            ],
            "layers": [Any](),
        ]
        let text = String(decoding: try JSONSerialization.data(withJSONObject: scope.scopedStyle(style), options: [.withoutEscapingSlashes]), as: UTF8.self)
        XCTAssertFalse(text.contains(o))
        XCTAssertTrue(text.contains(other.origin))
        XCTAssertEqual(text.components(separatedBy: scope.aliasHost).count - 1, 6)
    }

    func testInstancesKeepSeparateCredentials() async throws {
        let first = try scope("sct_first"), second = try scope("sct_second")
        XCTAssertNotEqual(first.aliasHost, second.aliasHost)
        _ = try await fetch(first.scoped(home.origin + "/one"))
        _ = try await fetch(second.scoped(home.origin + "/two"))
        _ = try await fetch(home.origin + "/unscoped")
        XCTAssertEqual(home.requests(prefix: "/one").first?.authorization, "Bearer sct_first")
        XCTAssertEqual(home.requests(prefix: "/two").first?.authorization, "Bearer sct_second")
        XCTAssertEqual(home.requests(prefix: "/unscoped").count, 1)
        XCTAssertNil(home.requests(prefix: "/unscoped").first?.authorization)
    }

    func testReleasedScopeStopsServing() async throws {
        let scope = try scope("sct_a")
        let url = scope.scoped(home.origin + "/gone")
        scope.invalidate()
        do {
            _ = try await fetch(url)
            XCTFail("Expected failure")
        } catch {}
        XCTAssertTrue(home.requests.isEmpty)
    }

    func testTileJSONIsScoped() async throws {
        let scope = try scope("sct_a")
        let o = home.origin, x = other.origin
        home.handle { _ in .json(["tiles": [o + "/{z}.pbf", x + "/{z}.pbf"], "maxzoom": 12]) }
        let (data, status) = try await fetch(scope.scoped(o + "/tiles.json"))
        XCTAssertEqual(status, 200)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(json["tiles"] as? [String], ["http://\(scope.aliasHost)/{z}.pbf", x + "/{z}.pbf"])
        XCTAssertEqual(json["maxzoom"] as? Int, 12)
    }

    func testEmbeddedTokenStaysOutOfMapLibre() async throws {
        let scope = try scope("sct_a")
        let o = home.origin
        XCTAssertEqual(scope.scoped(o + "/t/{z}.pbf?key=sct_a"), "http://\(scope.aliasHost)/t/{z}.pbf")
        home.handle { _ in .json(["tiles": [o + "/{z}.pbf?key=sct_a"]]) }
        let (data, _) = try await fetch(scope.scoped(o + "/tiles.json"))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(json["tiles"] as? [String], ["http://\(scope.aliasHost)/{z}.pbf"])
    }

    func testCrossOriginRedirectDropsTokenAndIsNotRewritten() async throws {
        let scope = try scope("sct_a")
        let o = home.origin, x = other.origin
        home.handle { _ in .redirect(x + "/tiles.json") }
        other.handle { _ in .json(["tiles": [o + "/{z}.pbf"]]) }
        let (data, _) = try await fetch(scope.scoped(o + "/tiles.json"))
        XCTAssertNil(other.requests.first?.authorization)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(json["tiles"] as? [String], [o + "/{z}.pbf"])
    }

    func testRedirectBackToTrustedOriginIsNotRewritten() async throws {
        let scope = try scope("sct_a")
        let o = home.origin, x = other.origin
        home.handle { $0.path == "/start" ? .redirect(x + "/hop") : .json(["tiles": [o + "/{z}.pbf"]]) }
        other.handle { _ in .redirect(o + "/back") }
        let (data, _) = try await fetch(scope.scoped(o + "/start"))
        XCTAssertNil(home.requests(prefix: "/back").first?.authorization)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(json["tiles"] as? [String], [o + "/{z}.pbf"])
    }

    func testStatusAndRangePassThrough() async throws {
        let scope = try scope("sct_a")
        home.handle { _ in .notFound }
        let (_, status) = try await fetch(scope.scoped(home.origin + "/missing"), headers: ["Range": "bytes=0-9"])
        XCTAssertEqual(status, 404)
        XCTAssertEqual(home.requests.first?.headers["range"], "bytes=0-9")
    }
}
