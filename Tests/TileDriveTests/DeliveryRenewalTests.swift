import Foundation
import XCTest
@testable import TileDrive

/// A fake TileDrive Cloud that issues and checks delivery tokens.
final class FakeCloud: @unchecked Sendable {
    static let lifetime = 43_200

    let server: TestServer
    private let lock = NSLock()
    private var time = 1_800_000_000
    private var serial = 0
    private var revoked = Set<String>()
    private var down = false
    private var issuedTokens: [String] = []
    private var substitute: String?
    private var delay: TimeInterval = 0
    var tile = Data("tile".utf8)
    var dem = Data("dem".utf8)
    var camera: [String: Any] = ["center": [-75.7, 45.4], "zoom": 12, "bearing": 30, "pitch": 20]
    /// Answers requests before the built-in routes. Set it before the first request.
    var extra: ((TestServer.Request) -> TestServer.Response?)?

    init() throws {
        server = try TestServer()
        server.handle { [unowned self] in self.handle($0) }
    }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock(); defer { lock.unlock() }
        return body()
    }

    var origin: String { server.origin }
    var now: Int { locked { time } }
    var issued: [String] { locked { issuedTokens } }
    func advance(_ seconds: Int) { locked { time += seconds } }
    func revokeAll() { locked { revoked.formUnion(issuedTokens) } }
    func setDown(_ value: Bool) { locked { down = value } }
    func setDelay(_ value: TimeInterval) { locked { delay = value } }
    func substituteCustomer(_ value: String?) { locked { substitute = value } }

    func client(token: String? = "sct_renew") -> TileDriveClient {
        let client = server.client(token: token)
        client.transport.renewal?.setClock { [unowned self] in self.now }
        return client
    }

    func issue(_ kind: String, _ subject: String, _ suffix: String = "") -> String {
        locked {
            serial += 1
            let digits = String(serial, radix: 16)
            let signature = String(repeating: "0", count: 64 - digits.count) + digits
            let token = "\(kind).\(substitute ?? "7").\(subject).\(time + Self.lifetime)\(suffix).\(signature)"
            issuedTokens.append(token)
            return token
        }
    }

    static func delivery(_ request: TestServer.Request) -> String? {
        request.query?.split(separator: "&").first { $0.hasPrefix("delivery=") }.map { String($0.dropFirst(9)) }
    }

    func tiles(with token: String) -> [TestServer.Request] {
        server.requests.filter { Self.delivery($0) == token }
    }

    private func style(_ path: String, _ token: String) -> [String: Any] {
        ["version": 8,
         "sources": ["base": ["type": "raster", "tileSize": 256, "tiles": ["\(origin)\(path)/{z}/{x}/{y}.png?delivery=\(token)"]]],
         "layers": [["id": "base", "type": "raster", "source": "base"]]]
    }

    private func issuer(_ build: () -> Any) -> TestServer.Response {
        let (isDown, wait) = locked { (down, delay) }
        if wait > 0 { Thread.sleep(forTimeInterval: wait) }
        return isDown ? .json(#"{"detail":"down"}"#, status: 503) : .json(build())
    }

    private func handle(_ request: TestServer.Request) -> TestServer.Response {
        let path = request.path
        if let token = Self.delivery(request) {
            let expires = DeliveryToken(token)?.expires ?? 0
            let valid = locked { !revoked.contains(token) && expires > time }
            guard valid else { return .json(#"{"detail":"expired"}"#, status: 401) }
            if let response = extra?(request) { return response }
            return .bytes(path.contains("/services/76/") ? dem : tile, type: "image/png")
        }
        if let response = extra?(request) { return response }
        switch path {
        case "/maps/19/style.json":
            return issuer {
                var document = self.style("/basemap-svc/tiles/planet", self.issue("hmd1", "19"))
                document.merge(self.camera) { $1 }
                return document
            }
        case "/basemap-svc/styles/planet/light.json":
            return issuer { self.style("/basemap-svc/tiles/planet", self.issue("hbd1", "m", ".5")) }
        case "/basemap-svc/tiles/planet.json":
            return issuer { ["tiles": ["\(self.origin)/basemap-svc/tiles/planet/{z}/{x}/{y}.png?delivery=\(self.issue("hbd1", "m", ".5"))"]] }
        case "/api/v1/tilesets/76/tilejson":
            return issuer {
                ["tiles": ["\(self.origin)/tiles/services/76/{z}/{x}/{y}.png?delivery=\(self.issue("hcd1", "76", ".5"))"],
                 "encoding": "terrarium", "tileSize": 512, "minzoom": 0, "maxzoom": 12, "attribution": "Terrain credit"]
            }
        case "/api/v1/tilesets/80/tilejson":
            return issuer {
                ["tiles": ["\(self.origin)/tiles/services/80/{z}/{x}/{y}.png?delivery=\(self.issue("hcd1", "80", ".5"))"],
                 "tileSize": 512, "minzoom": 2, "maxzoom": 9, "bounds": [-80, 40, -70, 50], "attribution": "Overlay credit"]
            }
        case "/basemap-svc/elevation/76/terrain.json":
            return .json(#"{"error":"dataset not found"}"#)
        case "/basemap-svc/styles/test/plain.json":
            return .json(["version": 8, "sources": [String: Any](), "layers": [Any]()])
        case "/basemap-svc/styles/test/dem.json":
            let source: [String: Any] = ["type": "raster-dem", "tiles": ["\(origin)/dem/{z}/{x}/{y}.png"],
                                         "encoding": "mapbox", "tileSize": 512, "maxzoom": 10]
            return .json(["version": 8, "sources": [String: Any](), "layers": [Any](),
                          "metadata": ["tiledrive:terrain": ["relief": source]]])
        case "/basemap-svc/styles/test/broken.json":
            return .json(["version": 8,
                          "sources": ["b": ["type": "raster", "tiles": ["\(origin)/broken/{z}/{x}/{y}.png?token=hidden-value"]]],
                          "layers": [["id": "b", "type": "raster", "source": "b"]]])
        case "/basemap-svc/styles/test/city.json":
            return .json(["version": 8,
                          "sources": ["scbm-openmaptiles": ["type": "vector", "tiles": ["\(origin)/v/{z}/{x}/{y}.pbf"]]],
                          "layers": [["id": "scbm-building", "type": "fill", "source": "scbm-openmaptiles", "source-layer": "building"]]])
        case let p where p.hasPrefix("/dem/"):
            return .bytes(dem, type: "image/png")
        case let p where p.hasPrefix("/broken/"):
            return .json("{}", status: 403)
        case let p where p.hasPrefix("/echo"):
            return .json(["detail": "bad \(origin)/x?delivery=\(issue("hmd1", "1")) for sct_renew"], status: 400)
        default:
            return .notFound
        }
    }
}

final class ErrorLog: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [TileDriveError] = []
    func add(_ error: TileDriveError) { lock.lock(); items.append(error); lock.unlock() }
    var all: [TileDriveError] { lock.lock(); defer { lock.unlock() }; return items }
}

final class DeliveryRenewalTests: XCTestCase {
    private var cloud: FakeCloud!

    override func setUpWithError() throws { cloud = try FakeCloud() }
    override func tearDown() { cloud.server.stop() }

    private func tileURL(_ token: String, path: String = "/basemap-svc/tiles/planet/3/1/2.png") -> URL {
        URL(string: "\(cloud.origin)\(path)?delivery=\(token)")!
    }

    @discardableResult
    private func get(_ client: TileDriveClient, _ url: URL) async throws -> Int {
        try await client.transport.send(URLRequest(url: url)).1.statusCode
    }

    private func learn(_ client: TileDriveClient, _ path: String) async throws -> String {
        _ = try await client.getJSON(path: path)
        return try XCTUnwrap(cloud.issued.last)
    }

    func testTokenParsing() throws {
        let signature = String(repeating: "a", count: 64)
        let token = try XCTUnwrap(DeliveryToken("hcd1.7.53.1900000000.5.\(signature)"))
        XCTAssertEqual(token.subject, "53")
        XCTAssertEqual(token.identity, "hcd1.7.53.5")
        XCTAssertFalse(token.description.contains(signature))
        XCTAssertNotNil(DeliveryToken("hbd1.7.ms.1900000000.5.\(signature)"))
        for bad in ["hmd1.x", "hmd1.7.19.1900000000.abc", "hbd1.7.zz.1900000000.5.\(signature)", "xxxx.7.1.2.\(signature)"] {
            XCTAssertNil(DeliveryToken(bad), bad)
        }
        let url = URL(string: "https://h/t?a=1&delivery=old&b=%2F")!
        XCTAssertEqual(DeliveryToken.replacing(in: url, with: token).absoluteString, "https://h/t?a=1&delivery=\(token.value)&b=%2F")
    }

    func testRenewsBeforeExpiry() async throws {
        let client = cloud.client()
        let first = try await learn(client, "/basemap-svc/styles/planet/light.json")
        try await get(client, tileURL(first))
        XCTAssertEqual(cloud.issued.count, 1)
        cloud.advance(FakeCloud.lifetime - 300)
        let status = try await get(client, tileURL(first))
        XCTAssertEqual(status, 200)
        XCTAssertEqual(cloud.issued.count, 2)
        XCTAssertEqual(cloud.tiles(with: cloud.issued[1]).first?.authorization, "Bearer sct_renew")
        // Later requests that still name the first token use the replacement.
        try await get(client, tileURL(first))
        XCTAssertEqual(cloud.tiles(with: cloud.issued[1]).count, 2)
        XCTAssertEqual(cloud.issued.count, 2)
    }

    func testRetriesOnceAfterRejection() async throws {
        let client = cloud.client()
        let first = try await learn(client, "/api/v1/tilesets/76/tilejson")
        cloud.revokeAll()
        let status = try await get(client, tileURL(first, path: "/tiles/services/76/3/1/2.png"))
        XCTAssertEqual(status, 200)
        XCTAssertEqual(cloud.server.requests(prefix: "/api/v1/tilesets/76/tilejson").count, 2)
    }

    func testUnknownBasemapTokenFindsItsIssuer() async throws {
        let client = cloud.client()
        let first = cloud.issue("hbd1", "m", ".5")
        cloud.advance(FakeCloud.lifetime + 10)
        let status = try await get(client, tileURL(first))
        XCTAssertEqual(status, 200)
        XCTAssertEqual(cloud.server.requests(prefix: "/basemap-svc/tiles/planet.json").count, 1)
    }

    func testPublicMapRenewsWithoutCredentials() async throws {
        for key in [nil, "sct_renew"] as [String?] {
            let client = cloud.client(token: key)
            _ = try await client.publishedMapStyle(id: "19")
            let first = try XCTUnwrap(cloud.issued.last)
            cloud.advance(FakeCloud.lifetime + 10)
            let status = try await get(client, tileURL(first))
            XCTAssertEqual(status, 200)
            let fresh = try XCTUnwrap(cloud.issued.last)
            XCTAssertEqual(DeliveryToken(fresh)?.identity, DeliveryToken(first)?.identity)
            XCTAssertEqual(cloud.tiles(with: fresh).count, 1)
            XCTAssertTrue(cloud.server.requests(prefix: "/maps/").allSatisfy { $0.authorization == nil })
        }
    }

    func testConcurrentRequestsShareOneRenewal() async throws {
        let client = cloud.client()
        let first = try await learn(client, "/maps/19/style.json")
        cloud.advance(FakeCloud.lifetime + 10)
        cloud.setDelay(0.3)
        let url = tileURL(first)
        let statuses = try await withThrowingTaskGroup(of: Int.self) { group -> [Int] in
            for _ in 0..<12 {
                group.addTask { () async throws -> Int in
                    let (_, response) = try await client.transport.send(URLRequest(url: url))
                    return response.statusCode
                }
            }
            var all: [Int] = []
            for try await status in group { all.append(status) }
            return all
        }
        XCTAssertEqual(statuses, Array(repeating: 200, count: 12))
        XCTAssertEqual(cloud.server.requests(prefix: "/maps/19/style.json").count, 2)
    }

    func testFailedRenewalBacksOffAndRecovers() async throws {
        let client = cloud.client()
        let log = ErrorLog()
        _ = client.transport.renewal?.addListener { log.add($0) }
        let first = try await learn(client, "/maps/19/style.json")
        cloud.advance(FakeCloud.lifetime + 10)
        cloud.setDown(true)
        var status = try await get(client, tileURL(first))
        XCTAssertEqual(status, 401)
        status = try await get(client, tileURL(first))
        XCTAssertEqual(status, 401)
        XCTAssertEqual(log.all.map(\.status), [503])
        XCTAssertEqual(cloud.server.requests(prefix: "/maps/19/style.json").count, 2)
        // The delivery parameter is never dropped.
        XCTAssertEqual(cloud.tiles(with: first).count, 2)

        cloud.setDown(false)
        cloud.advance(DeliveryRenewal.minBackoff + 1)
        status = try await get(client, tileURL(first))
        XCTAssertEqual(status, 200)
    }

    func testTokenForAnotherAccountIsRejected() async throws {
        let client = cloud.client()
        let first = try await learn(client, "/maps/19/style.json")
        cloud.substituteCustomer("8")
        cloud.revokeAll()
        let status = try await get(client, tileURL(first))
        XCTAssertEqual(status, 401)
        XCTAssertTrue(cloud.server.requests.allSatisfy { !(FakeCloud.delivery($0) ?? "").hasPrefix("hmd1.8.") })
    }

    func testOtherOriginsAreLeftAlone() async throws {
        let other = try TestServer()
        defer { other.stop() }
        let client = cloud.client()
        let token = cloud.issue("hmd1", "19")
        cloud.advance(FakeCloud.lifetime + 10)
        try await get(client, URL(string: "\(other.origin)/t?delivery=\(token)")!)
        XCTAssertEqual(FakeCloud.delivery(try XCTUnwrap(other.requests.first)), token)
        XCTAssertTrue(cloud.server.requests.isEmpty)
    }

    func testRefreshDueRenewsIdleTokens() async throws {
        let client = cloud.client()
        _ = try await learn(client, "/maps/19/style.json")
        await client.transport.renewal?.refreshDue()
        XCTAssertEqual(cloud.issued.count, 1)
        cloud.advance(FakeCloud.lifetime + 10)
        await client.transport.renewal?.refreshDue()
        XCTAssertEqual(cloud.issued.count, 2)
    }

    func testCredentialsAreRedacted() async throws {
        let token = cloud.issue("hmd1", "19")
        Redaction.register("custom-secret-value")
        let text = "GET https://h/t?a=1&delivery=\(token) and \(token) Bearer abc.def sct_live123 custom-secret-value ?key=zzz"
        let clean = Redaction.redact(text)
        for secret in [token, "abc.def", "sct_live123", "custom-secret-value", "zzz"] {
            XCTAssertFalse(clean.contains(secret), clean)
        }
        XCTAssertTrue(clean.contains("a=1"))

        do {
            _ = try await cloud.client().getJSON(path: "/echo")
            XCTFail("Expected an error")
        } catch let error as TileDriveError {
            XCTAssertFalse(error.message.contains("hmd1."))
            XCTAssertFalse(error.message.contains("sct_renew"))
            XCTAssertFalse(error.detail?.contains("hmd1.") ?? true)
        }

        let failure = URLError(.timedOut, userInfo: [NSURLErrorFailingURLErrorKey: tileURL(token)])
        XCTAssertFalse(String(describing: TileDriveError.sanitized(failure)).contains(token))
        let reported = try XCTUnwrap(MapFailure(request: tileURL(token), status: 500, reason: nil).tileError)
        XCTAssertFalse(reported.url.contains(token))
        XCTAssertEqual(reported.z, 3)
    }

    func testMapLibreNeverSeesDeliveryTokens() async throws {
        let client = cloud.client(token: nil)
        let scope = try XCTUnwrap(MapScope(transport: client.transport, origin: client.config.origin, allowAnonymous: true))
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ScopedMapProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let (data, _) = try await session.data(from: scope.scoped(client.publishedMapStyleURL(id: "19")))
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertFalse(text.contains("hmd1."))
        let json = try TileDriveClient.decodeJSON(data)
        let base = try XCTUnwrap(JSONValue.object(JSONValue.object(json["sources"])?["base"]))
        let template = try XCTUnwrap(JSONValue.strings(base["tiles"]).first)
        let tile = try XCTUnwrap(URL(string: template.replacingOccurrences(of: "{z}/{x}/{y}", with: "1/0/0")))
        cloud.advance(FakeCloud.lifetime + 10)
        let (_, response) = try await session.data(from: tile)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertEqual(cloud.tiles(with: try XCTUnwrap(cloud.issued.last)).count, 1)
    }
}
