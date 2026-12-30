import Foundation
import XCTest
@testable import TileDrive

extension TestServer.Request {
    var tilesetToken: String? { headers["x-spatial-token"] }
}

final class TilesetTokenTests: XCTestCase {
    private var home: TestServer!
    private var other: TestServer!
    private let secret = "private-secret-7"

    override func setUpWithError() throws {
        home = try TestServer()
        other = try TestServer()
    }

    override func tearDown() {
        home.stop()
        other.stop()
    }

    private func client(_ key: String? = nil) throws -> TileDriveClient {
        let client = home.client(token: key)
        try client.setTilesetToken(secret, for: "7")
        return client
    }

    @discardableResult
    private func get(_ client: TileDriveClient, _ url: String) async throws -> Int {
        try await client.transport.send(URLRequest(url: try XCTUnwrap(URL(string: url)))).1.statusCode
    }

    private func assertClean(_ server: TestServer, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertFalse(server.requests.isEmpty, file: file, line: line)
        for request in server.requests {
            XCTAssertNil(request.tilesetToken, request.target, file: file, line: line)
            XCTAssertFalse(request.target.contains(secret), file: file, line: line)
            XCTAssertFalse(request.headers.values.contains { $0.contains(secret) }, file: file, line: line)
        }
    }

    func testTokenGoesOnlyToItsOwnRoutes() async throws {
        for key in [nil, "sct_test"] {
            let client = try client(key)
            try client.setTilesetToken("private-secret-8", for: "8")
            for path in ["/tiles/services/7/1/0/0.pbf", "/tiles/services/7/tiles.json", "/tiles/services/7.pmtiles",
                         "/raster/s/7/tiles/WebMercatorQuad/1/0/0.png", "/tiles/ogc/collections/7"] {
                try await get(client, home.origin + path)
                XCTAssertEqual(home.requests.last?.tilesetToken, secret, path)
                XCTAssertEqual(home.requests.last?.authorization, key.map { "Bearer \($0)" })
            }
            try await get(client, home.origin + "/tiles/services/8/tiles.json")
            XCTAssertEqual(home.requests.last?.tilesetToken, "private-secret-8")
            for path in ["/tiles/services/70/tiles.json", "/tiles/services/9/tiles.json", "/api/v1/tilesets/7",
                         "/maps/7/style.json", "/api/public/view/tiles/7", "/tiles/services/7/1/0/0.pbf?delivery=abc"] {
                try await get(client, home.origin + path)
                XCTAssertNil(home.requests.last?.tilesetToken, path)
            }
            client.removeTilesetToken(for: "7")
            try await get(client, home.origin + "/tiles/services/7/tiles.json")
            XCTAssertNil(home.requests.last?.tilesetToken)
        }
    }

    func testRouteMatching() throws {
        let tokens = TilesetTokens(origin: try XCTUnwrap(URL(string: "https://example.com/td/")))
        XCTAssertEqual(tokens.tileset(path: "/td/tiles/services/7/a"), "7")
        for path in ["/tiles/services/7/a", "/tdx/tiles/services/7/a", "/td/tiles/services/7x/a", "/td/tiles/services/x/a",
                     "/td/tiles/services/7/../../x", "/td/tiles/services/7/%2e%2e/x", "/td/tiles/services/7/a%2Fb"] {
            XCTAssertNil(tokens.tileset(path: path), path)
        }
    }

    func testOtherOriginsNeverReceiveTheToken() async throws {
        let client = try client()
        try await get(client, other.origin + "/tiles/services/7/tiles.json")
        var manual = URLRequest(url: try XCTUnwrap(URL(string: other.origin + "/manual")))
        manual.setValue(secret, forHTTPHeaderField: "X-Spatial-Token")
        _ = try await client.transport.send(manual)
        assertClean(other)

        let auth = OriginScopedAuth(origin: try XCTUnwrap(URL(string: "https://maps.example.com")), apiKey: nil)
        try auth.tilesetTokens.set(secret, for: "7")
        XCTAssertEqual(auth.tilesetToken(for: URL(string: "https://maps.example.com:443/tiles/services/7/a")), secret)
        for origin in ["http://maps.example.com", "https://maps.example.com:8443", "https://cdn.maps.example.com",
                       "https://maps.example.com.evil.test"] {
            XCTAssertNil(auth.tilesetToken(for: URL(string: origin + "/tiles/services/7/a")), origin)
        }
    }

    func testRedirectGuardDecidesPerHop() throws {
        let auth = try client().transport.auth
        func hop(_ guardian: RedirectGuard, _ url: String) throws -> String? {
            var request = URLRequest(url: try XCTUnwrap(URL(string: url)))
            request.setValue(secret, forHTTPHeaderField: "X-Spatial-Token")
            return guardian.next(request).value(forHTTPHeaderField: "X-Spatial-Token")
        }
        let own = home.origin + "/tiles/services/7/a"
        let guardian = RedirectGuard(auth: auth, active: false, tilesets: true)
        XCTAssertEqual(try hop(guardian, own), secret)
        XCTAssertNil(try hop(guardian, home.origin + "/elsewhere"))
        XCTAssertNil(try hop(guardian, other.origin + "/tiles/services/7/a"))
        XCTAssertNil(try hop(guardian, own))
        let manual = RedirectGuard(auth: auth, active: false, supplied: secret, callerAuthorized: true)
        XCTAssertEqual(try hop(manual, own), secret)
        XCTAssertNil(try hop(manual, other.origin + "/a"))
    }

    #if !os(Linux)
    func testRedirects() async throws {
        let o = home.origin, x = other.origin
        home.handle { request in
            switch request.path {
            case "/tiles/services/7/away": return .redirect(x + "/tiles/services/7/a")
            case "/tiles/services/7/loop": return .redirect(x + "/loop")
            case "/tiles/services/7/near": return .redirect(o + "/tiles/services/7/end")
            case "/tiles/services/7/off": return .redirect(o + "/elsewhere")
            default: return .json("{}")
            }
        }
        other.handle { $0.path == "/loop" ? .redirect(o + "/tiles/services/7/back") : .json("{}") }
        for key in [nil, "sct_test"] {
            let client = try client(key)
            for name in ["away", "loop", "near", "off"] { try await get(client, o + "/tiles/services/7/" + name) }
        }
        var manual = URLRequest(url: try XCTUnwrap(URL(string: o + "/tiles/services/7/away")))
        manual.setValue("Bearer caller", forHTTPHeaderField: "Authorization")
        manual.setValue(secret, forHTTPHeaderField: "X-Spatial-Token")
        _ = try await client().transport.send(manual)
        assertClean(other)
        XCTAssertEqual(home.requests(prefix: "/tiles/services/7/back").count, 2)
        XCTAssertTrue(home.requests(prefix: "/tiles/services/7/back").allSatisfy { $0.tilesetToken == nil })
        XCTAssertTrue(home.requests(prefix: "/elsewhere").allSatisfy { $0.tilesetToken == nil })
        XCTAssertTrue(home.requests(prefix: "/tiles/services/7/end").allSatisfy { $0.tilesetToken == self.secret })
    }

    func testMapScopesKeepTheirOwnTokens() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ScopedMapProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let mine = try client(), theirs = home.client(token: nil)
        let first = try XCTUnwrap(MapScope(transport: mine.transport, origin: home.url, allowAnonymous: true))
        let second = try XCTUnwrap(MapScope(transport: theirs.transport, origin: home.url, allowAnonymous: true))
        let url = home.origin + "/tiles/services/7/1/0/0.pbf"
        XCTAssertFalse(first.scoped(url).contains(secret))
        _ = try await session.data(from: try XCTUnwrap(URL(string: first.scoped(url))))
        XCTAssertEqual(home.requests.last?.tilesetToken, secret)
        _ = try await session.data(from: try XCTUnwrap(URL(string: second.scoped(url))))
        XCTAssertNil(home.requests.last?.tilesetToken)
        let foreign = other.origin + "/tiles/services/7/1/0/0.pbf"
        XCTAssertEqual(first.scoped(foreign), foreign)
    }
    #endif

    func testInvalidInputAndRedaction() async throws {
        let client = try client()
        XCTAssertThrowsError(try client.setTilesetToken(secret, for: "abc"))
        XCTAssertThrowsError(try client.setTilesetToken("", for: "7"))
        XCTAssertThrowsError(try client.setTilesetToken("bad\r\nvalue", for: "7")) { error in
            XCTAssertFalse("\(error)".contains("value"))
        }
        XCTAssertFalse(Redaction.redact("failed with \(secret)").contains(secret))
        XCTAssertEqual(Redaction.redact("X-Spatial-Token: unseen-value"), "X-Spatial-Token: <redacted>")
        var dumped = ""
        dump(client.transport.auth.tilesetTokens, to: &dumped)
        dump(client, to: &dumped)
        XCTAssertFalse((dumped + "\(client.transport.auth.tilesetTokens)").contains(secret))
        let secret = self.secret
        home.handle { _ in .json(["detail": "rejected \(secret)"], status: 400) }
        do {
            _ = try await client.tilesetTileJSON(id: "7")
            XCTFail("Expected an error")
        } catch let error as TileDriveError {
            XCTAssertFalse(error.message.contains(secret))
        }
    }

    func testDocumentsAndOverlaysUseDeliveryRoutes() async throws {
        let o = home.origin, secret = self.secret
        home.handle { request in
            guard request.tilesetToken == secret else { return .notFound }
            switch request.path {
            case "/tiles/services/7/tiles.json":
                return .json(["tiles": [o + "/tiles/services/7/{z}/{x}/{y}.png"], "encoding": "terrarium"])
            case "/tiles/services/7/style.json", "/tiles/services/8/style.json":
                return .json(["version": 8])
            case "/raster/s/8/WebMercatorQuad/tilejson.json":
                return .json(["tiles": [o + "/raster/s/8/tiles/WebMercatorQuad/{z}/{x}/{y}.png"]])
            default: return .notFound
            }
        }
        for key in [nil, "sct_test"] {
            let client = try client(key)
            try client.setTilesetToken(secret, for: "8")
            try client.setTilesetToken("wrong-secret", for: "9")
            let resolver = TilesetResolver(client: client)
            for id in ["7", "8"] {
                let tileJSON = try await client.tilesetTileJSON(id: id)
                XCTAssertNotNil(tileJSON["tiles"])
                let style = try await client.tilesetStyleJSON(id: id)
                XCTAssertNotNil(style["version"])
                _ = try await resolver.raster(id)
            }
            let terrain = try await resolver.terrain("7")
            XCTAssertEqual(terrain.encoding, .terrarium)
            await expectError(.notFound, status: 404) { _ = try await resolver.raster("9") }
        }
        XCTAssertTrue(home.requests.allSatisfy { $0.query?.contains("key=") != true })
        XCTAssertTrue(home.requests(prefix: "/api/").allSatisfy { $0.tilesetToken == nil })
    }

    func testRenewalIgnoresTilesetTokens() async throws {
        let cloud = try FakeCloud()
        defer { cloud.server.stop() }
        for (key, path, tile) in [(nil, "/maps/19/style.json", "/tiles/services/80/3/1/2.png"),
                                  ("sct_renew", "/api/v1/tilesets/80/tilejson", "/tiles/services/80/3/1/2.png")] {
            let client = cloud.client(token: key)
            try client.setTilesetToken(secret, for: "80")
            _ = try await client.getJSON(path: path)
            let old = try XCTUnwrap(cloud.issued.last)
            cloud.advance(FakeCloud.lifetime + 60)
            let status = try await get(client, "\(cloud.origin)\(tile)?delivery=\(old)")
            XCTAssertEqual(status, 200)
            XCTAssertNotEqual(cloud.issued.last, old)
        }
        assertClean(cloud.server)
    }

    func testMissingPrivateSourceIsReported() throws {
        let source = try XCTUnwrap(URL(string: "https://example.com/tiles/services/7/tiles.json"))
        let tile = try XCTUnwrap(URL(string: "https://example.com/tiles/services/7/1/0/0.pbf"))
        XCTAssertNil(MapFailure(request: source, status: 404, reason: nil).tileError)
        XCTAssertEqual(MapFailure(request: source, status: 404, reason: nil, isPrivate: true).tileError?.status, 404)
        XCTAssertNil(MapFailure(request: tile, status: 404, reason: nil, isPrivate: true).tileError)
    }
}
