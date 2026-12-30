import Foundation
import XCTest
@testable import TileDrive

final class AuthenticationTests: XCTestCase {
    private var home: TestServer!
    private var other: TestServer!

    override func setUpWithError() throws {
        home = try TestServer()
        other = try TestServer()
    }

    override func tearDown() {
        home.stop()
        other.stop()
    }

    func testOriginComparesSchemeHostAndPort() {
        let auth = OriginScopedAuth(origin: URL(string: "https://maps.example")!, apiKey: "sct_test")
        XCTAssertTrue(auth.authorizes(URL(string: "https://maps.example/a")))
        XCTAssertTrue(auth.authorizes(URL(string: "HTTPS://MAPS.example:443/a")))
        for url in ["http://maps.example/a", "https://maps.example:8443/a", "https://cdn.maps.example/a",
                    "https://maps.example.evil.test/a", "https://maps.example@evil.test/a", "file:///tmp/a"] {
            XCTAssertFalse(auth.authorizes(URL(string: url)), url)
        }
        XCTAssertFalse(OriginScopedAuth(origin: URL(string: "https://maps.example")!, apiKey: "  ").isEnabled)
    }

    func testTokenIsSentToConfiguredOrigin() async throws {
        let client = home.client()
        _ = try await client.account()
        _ = try await client.location.status()
        XCTAssertEqual(home.requests.map(\.authorization), ["Bearer sct_test", "Bearer sct_test"])
    }

    func testTokenIsNotSentToSeparateBasemapOrigin() async throws {
        let client = home.client(basemap: other.url)
        _ = try await client.location.status()
        _ = try await client.location.directions(["mode": "driving"])
        _ = try await client.location.staticMap(archive: "planet", style: "light", query: [:])
        XCTAssertEqual(other.requests.count, 3)
        XCTAssertTrue(other.requests.allSatisfy { $0.authorization == nil })
    }

    func testBasemapOnSameOriginReceivesToken() async throws {
        let client = home.client(basemap: URL(string: home.origin + "/custom/"))
        _ = try await client.location.status()
        XCTAssertEqual(home.requests.first?.path, "/custom/api/location/status")
        XCTAssertEqual(home.requests.first?.authorization, "Bearer sct_test")
    }

    func testPublicReadsOmitToken() async throws {
        let client = home.client()
        _ = try await client.publishedMap(id: "2")
        _ = try await client.publishedMapStyle(id: "2")
        XCTAssertEqual(home.requests.count, 2)
        XCTAssertTrue(home.requests.allSatisfy { $0.authorization == nil })
    }

    func testSameOriginRedirectKeepsToken() async throws {
        home.handle { $0.path == "/start" ? .redirect("/end") : .json("{}") }
        _ = try await home.client().getJSON(path: "/start")
        XCTAssertEqual(home.requests.map(\.path), ["/start", "/end"])
        XCTAssertEqual(home.requests.last?.authorization, "Bearer sct_test")
    }

    func testCrossOriginRedirectDropsTokenPermanently() async throws {
        let homeOrigin = home.origin, otherOrigin = other.origin
        home.handle { $0.path == "/start" ? .redirect(otherOrigin + "/hop") : .json("{}") }
        other.handle { _ in .redirect(homeOrigin + "/back") }
        _ = try await home.client().getJSON(path: "/start")
        XCTAssertEqual(home.requests.map(\.path), ["/start", "/back"])
        XCTAssertEqual(home.requests.first?.authorization, "Bearer sct_test")
        XCTAssertNil(other.requests.first?.authorization)
        XCTAssertNil(home.requests.last?.authorization)
    }

    func testRedirectFromOtherOriginNeverGainsToken() async throws {
        let homeOrigin = home.origin
        other.handle { _ in .redirect(homeOrigin + "/landing") }
        _ = try await home.client(basemap: other.url).location.status()
        XCTAssertEqual(home.requests.count, 1)
        XCTAssertNil(home.requests.first?.authorization)
    }

    func testCustomSessionFollowsTheSamePolicy() async throws {
        let otherOrigin = other.origin
        home.handle { _ in .redirect(otherOrigin + "/hop", status: 307) }
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        _ = try await home.client(session: session).getJSON(path: "/start")
        XCTAssertEqual(home.requests.first?.authorization, "Bearer sct_test")
        XCTAssertEqual(other.requests.count, 1)
        XCTAssertNil(other.requests.first?.authorization)
    }

    func testRedirectGuardStripsForwardedHeader() {
        let auth = OriginScopedAuth(origin: URL(string: "https://maps.example")!, apiKey: "sct_test")
        let guardian = RedirectGuard(auth: auth, active: true)
        var hop = URLRequest(url: URL(string: "https://evil.test/")!)
        hop.setValue("Bearer sct_test", forHTTPHeaderField: "Authorization")
        XCTAssertNil(guardian.next(hop).value(forHTTPHeaderField: "Authorization"))
        let back = URLRequest(url: URL(string: "https://maps.example/")!)
        XCTAssertNil(guardian.next(back).value(forHTTPHeaderField: "Authorization"))
    }

    func testEmbeddedTokenIsRemovedFromText() {
        let embedded = EmbeddedToken(token: "sct_test", origin: URL(string: "https://h")!)
        let cases = [
            "https://h/a?key=sct_test": "https://h/a",
            "https://h/a?key=sct_test&b=1": "https://h/a?b=1",
            "https://h/a?b=1&key=sct_test": "https://h/a?b=1",
            "https://h/a?b=1&key=sct_test&c=2": "https://h/a?b=1&c=2",
            "https://h/a?key=sct_test#f": "https://h/a#f",
            "https://h/é?key=sct_test": "https://h/é",
            "https://h/a?key=other&delivery=hmd1.x": "https://h/a?key=other&delivery=hmd1.x",
            "https://h/a?key=sct_test2": "https://h/a?key=sct_test2",
            #"{"a":"https:\/\/h\/a?b=1\u0026key=sct_test"}"#: #"{"a":"https:\/\/h\/a?b=1"}"#,
        ]
        for (input, expected) in cases { XCTAssertEqual(embedded.strip(input), expected) }
        XCTAssertEqual(embedded.tileset(path: "/tiles/services/70/1/2/3.pbf"), "70")
        XCTAssertNil(embedded.tileset(path: "/basemap-svc/tiles/planet.json"))
    }

    func testEmbeddedTokenIsRemovedFromResponses() async throws {
        let o = home.origin
        home.handle { _ in .json(["tiles": [o + "/basemap-svc/t/{z}.pbf?key=sct_test"]]) }
        let json = try await home.client().location.renderedTileJSON(archive: "planet", style: "light")
        XCTAssertEqual(json["tiles"] as? [String], [o + "/basemap-svc/t/{z}.pbf"])
    }

    func testTilesetDeliveryKeepsKeyOnTheWireOnly() async throws {
        let o = home.origin, x = other.origin
        home.handle { request in
            if request.path.hasPrefix("/api/") { return .json(["tiles": [o + "/tiles/services/70/{z}.pbf?key=sct_test"]]) }
            if request.path.hasSuffix("/hop") { return .redirect(x + "/tiles/services/70/landing") }
            return .json("{}")
        }
        let client = home.client()
        let json = try await client.tilesetTileJSON(id: "70")
        XCTAssertEqual(json["tiles"] as? [String], [o + "/tiles/services/70/{z}.pbf"])
        _ = try await client.getJSON(path: "/tiles/services/70/1.pbf")
        _ = try await client.getJSON(path: "/tiles/services/79/1.pbf")
        _ = try await client.getJSON(path: "/tiles/services/70/hop")
        XCTAssertEqual(home.requests(prefix: "/tiles/services/70/1").first?.query, "key=sct_test")
        XCTAssertNil(home.requests(prefix: "/tiles/services/79/1").first?.query)
        XCTAssertEqual(other.requests.count, 1)
        XCTAssertNil(other.requests.first?.query)
        XCTAssertNil(other.requests.first?.authorization)
    }

    func testRefusedTilesetIsRetriedWithKey() async throws {
        home.handle { $0.query == "key=sct_test" ? .json("{}") : .json("{}", status: 401) }
        let client = home.client()
        _ = try await client.getJSON(path: "/tiles/services/53/tiles.json")
        _ = try await client.getJSON(path: "/tiles/services/53/1.pbf")
        XCTAssertEqual(home.requests.map(\.target), [
            "/tiles/services/53/tiles.json",
            "/tiles/services/53/tiles.json?key=sct_test",
            "/tiles/services/53/1.pbf?key=sct_test",
        ])
    }

    func testTokenIsRedacted() async throws {
        let config = TileDriveConfig(url: home.url, apiKey: "sct_secret_value")
        let client = TileDriveClient(config: config)
        var dumped = ""
        dump(config, to: &dumped)
        dump(client, to: &dumped)
        dump(client.transport.auth, to: &dumped)
        for text in [String(describing: config), String(reflecting: config), "\(config)", "\(client)", dumped] {
            XCTAssertFalse(text.contains("sct_secret_value"), text)
        }
        XCTAssertTrue(config.description.contains("<redacted>"))

        home.handle { _ in .json(#"{"detail":"bad token sct_secret_value"}"#, status: 401) }
        do {
            _ = try await client.account()
            XCTFail("Expected an error")
        } catch let error as TileDriveError {
            XCTAssertEqual(error.kind, .authentication)
            XCTAssertFalse(error.message.contains("sct_secret_value"))
        }
    }
}
