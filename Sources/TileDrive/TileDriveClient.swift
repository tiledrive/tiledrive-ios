import Foundation

/// Client for the TileDrive REST and Location APIs.
///
/// The client is safe to share between tasks. It sends
/// `config.apiKey` only to the origin (scheme, host, and port) of `config.url`.
/// It also renews signed delivery URLs before they expire.
/// The same policy applies when a custom `session` is supplied.
public final class TileDriveClient: Sendable {
    public let config: TileDriveConfig
    let transport: Transport

    public var session: URLSession { transport.session }

    /// Location APIs on the configured Basemap Server.
    public var location: LocationAPI { LocationAPI(client: self) }

    public init(config: TileDriveConfig, session: URLSession? = nil) {
        self.config = config
        let valid = (try? config.validate()) != nil
        let auth = OriginScopedAuth(origin: config.origin, apiKey: valid ? config.token : nil)
        let renewal = valid ? DeliveryRenewal(origin: config.origin, basemap: config.basemapOrigin, canAuthenticate: auth.isEnabled) : nil
        transport = Transport(auth: auth, session: session, timeout: config.timeout, renewal: renewal)
    }

    var hasApiKey: Bool { transport.auth.isEnabled }

    /// Sets the access token of the private tileset `id`. TileDrive shows this
    /// token once, as `access_token`, when a private tileset is published or its
    /// token is rotated. It is separate from `config.apiKey` and works without one.
    ///
    /// The token is sent in the `X-Spatial-Token` header, only to the tile,
    /// raster, and OGC routes of this tileset on the origin (scheme, host, and
    /// port) of `config.url`. It is never sent to another host, through a
    /// cross-origin redirect, or with a signed delivery URL. The SDK holds the
    /// token in memory only, and only this client and its maps use it.
    ///
    /// Call this before loading the tileset. Calling it again replaces the token
    /// for later requests.
    ///
    /// - Throws: ``TileDriveError`` when `id` is not a number, when `token` is
    ///   empty or contains characters that a header cannot carry, or when the
    ///   configuration is invalid.
    public func setTilesetToken(_ token: String, for id: String) throws {
        try config.validate()
        try transport.auth.tilesetTokens.set(token, for: id)
    }

    /// Stops sending the access token of tileset `id`. Tiles already drawn stay
    /// until the style reloads.
    public func removeTilesetToken(for id: String) {
        transport.auth.tilesetTokens.remove(id)
    }

    func hasTilesetToken(_ id: String) -> Bool { transport.auth.tilesetTokens.has(id) }

    /// Reads a JSON document by absolute URL.
    func document(_ url: URL) async throws -> [String: Any] {
        try await requestJSON(method: "GET", url: url)
    }

    public func styleURL(archive: String, style: String) -> URL {
        build(config.basemapOrigin) { "/styles/\(try URLText.segment(archive))/\(try URLText.segment(style)).json" }
    }

    public func tileJSONURL(archive: String) -> URL {
        build(config.basemapOrigin) { "/tiles/\(try URLText.segment(archive)).json" }
    }

    public func publishedMapStyleURL(id: String) -> URL {
        build(config.origin) { "/maps/\(try URLText.segment(id))/style.json" }
    }

    public func tilesetStyleURL(id: String) -> URL {
        build(config.origin) { "/tiles/services/\(try URLText.segment(id))/style.json" }
    }

    public func tilesetTileJSONURL(id: String) -> URL {
        build(config.origin) { "/tiles/services/\(try URLText.segment(id))/tiles.json" }
    }

    public func account() async throws -> [String: Any] {
        try await getJSON(path: "/api/v1/account")
    }

    public func maps() async throws -> [String: Any] {
        try await getJSON(path: "/api/v1/maps")
    }

    public func tilesets() async throws -> [String: Any] {
        try await getJSON(path: "/api/v1/tilesets")
    }

    public func publishedMap(id: String) async throws -> [String: Any] {
        let url = try resolve(config.origin, "/api/public/view/maps/\(try URLText.segment(id))")
        return try await requestJSON(method: "GET", url: url, auth: false)
    }

    public func publishedMapStyle(id: String) async throws -> [String: Any] {
        let url = try resolve(config.origin, "/maps/\(try URLText.segment(id))/style.json")
        return try await requestJSON(method: "GET", url: url, auth: false)
    }

    /// TileJSON of a tileset. For a private tileset with an access token from
    /// ``setTilesetToken(_:for:)``, this also works without an API token.
    public func tilesetTileJSON(id: String) async throws -> [String: Any] {
        try await tilesetDocument(id, "tilejson") { try await TilesetResolver(client: self).privateTileJSON($0) }
    }

    /// MapLibre style of a tileset. For a private tileset with an access token
    /// from ``setTilesetToken(_:for:)``, this also works without an API token.
    public func tilesetStyleJSON(id: String) async throws -> [String: Any] {
        try await tilesetDocument(id, "style.json") { try await self.getJSON(path: "/tiles/services/\($0)/style.json") }
    }

    private func tilesetDocument(
        _ tilesetId: String, _ name: String, fallback: (String) async throws -> [String: Any]
    ) async throws -> [String: Any] {
        let id = try URLText.segment(tilesetId)
        let path = "/api/v1/tilesets/\(id)/\(name)"
        guard hasTilesetToken(id) else { return try await getJSON(path: path) }
        guard hasApiKey else { return try await fallback(id) }
        do {
            return try await getJSON(path: path)
        } catch let error as TileDriveError where TilesetResolver.refused(error) {
            return try await fallback(id)
        }
    }

    public func getJSON(path: String, query: [String: String?] = [:]) async throws -> [String: Any] {
        try await requestJSON(method: "GET", url: resolve(config.origin, path, query: query))
    }

    public func locationJSON(method: String, path: String, query: [String: String?] = [:], body: [String: Any]? = nil) async throws -> [String: Any] {
        try await requestJSON(method: method, url: resolve(config.basemapOrigin, path, query: query), body: body)
    }

    public func locationData(method: String, path: String, query: [String: String?] = [:], body: [String: Any]? = nil) async throws -> Data {
        try await requestData(method: method, url: resolve(config.basemapOrigin, path, query: query), body: body, auth: true)
    }

    func resolve(_ base: URL, _ path: String, query: [String: String?] = [:]) throws -> URL {
        try config.validate()
        return try URLText.join(base, path, query: query)
    }

    func requestJSON(method: String, url: URL, body: [String: Any]? = nil, auth: Bool = true) async throws -> [String: Any] {
        let data = try await requestData(method: method, url: url, body: body, auth: auth)
        return try Self.decodeJSON(data)
    }

    func requestData(method: String, url: URL, body: [String: Any]? = nil, auth: Bool = true) async throws -> Data {
        try config.validate()
        let method = method.uppercased()
        guard ["GET", "POST", "PUT", "PATCH", "DELETE", "HEAD"].contains(method) else {
            throw TileDriveError("Unsupported HTTP method", kind: .invalidRequest)
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body {
            guard method != "GET", method != "HEAD" else {
                throw TileDriveError("\(method) requests cannot have a body", kind: .invalidRequest)
            }
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try Self.encodeJSON(body)
        }
        let data: Data
        let response: HTTPURLResponse
        do {
            (data, response) = try await transport.send(request, authenticate: auth)
        } catch {
            // Network errors can carry the failing URL.
            if url.absoluteString.contains("delivery=") { throw TileDriveError.sanitized(error) }
            throw error
        }
        guard (200..<300).contains(response.statusCode) else {
            throw transport.auth.redact(TileDriveError.from(status: response.statusCode, data: data))
        }
        return data
    }

    static func encodeJSON(_ body: [String: Any]) throws -> Data {
        // JSONSerialization raises an Objective-C exception for invalid input.
        guard JSONSerialization.isValidJSONObject(body) else {
            throw TileDriveError("Request body is not valid JSON", kind: .invalidRequest)
        }
        do {
            return try JSONSerialization.data(withJSONObject: body)
        } catch {
            throw TileDriveError("Request body is not valid JSON", kind: .invalidRequest)
        }
    }

    static func decodeJSON(_ data: Data) throws -> [String: Any] {
        if data.allSatisfy({ $0 == 0x20 || $0 == 0x0A || $0 == 0x0D || $0 == 0x09 }) { return [:] }
        let object: Any
        do {
            object = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        } catch {
            throw TileDriveError("Response is not valid JSON", kind: .invalidResponse)
        }
        return object as? [String: Any] ?? ["value": object]
    }

    private func build(_ base: URL, _ path: () throws -> String) -> URL {
        (try? resolve(base, path())) ?? URLText.invalid
    }
}

extension TileDriveClient: CustomStringConvertible, CustomReflectable {
    public var description: String { "TileDriveClient(config: \(config))" }
    public var customMirror: Mirror { Mirror(self, children: ["config": config]) }
}

public final class LocationAPI: Sendable {
    private let client: TileDriveClient
    init(client: TileDriveClient) { self.client = client }

    public func status() async throws -> [String: Any] {
        try await client.locationJSON(method: "GET", path: "/api/location/status")
    }

    public func geocode(_ q: String, options: [String: String?] = [:]) async throws -> [String: Any] {
        var query = options
        query["q"] = q
        return try await client.locationJSON(method: "GET", path: "/api/geocoding/search", query: query)
    }

    public func autocomplete(_ q: String, options: [String: String?] = [:]) async throws -> [String: Any] {
        var query = options
        query["q"] = q
        return try await client.locationJSON(method: "GET", path: "/api/geocoding/autocomplete", query: query)
    }

    public func reverse(lat: Double, lon: Double, options: [String: String?] = [:]) async throws -> [String: Any] {
        var query = options
        query["lat"] = String(lat)
        query["lon"] = String(lon)
        return try await client.locationJSON(method: "GET", path: "/api/geocoding/reverse", query: query)
    }

    public func geocodeBatch(_ queries: [[String: Any]]) async throws -> [String: Any] {
        try await client.locationJSON(method: "POST", path: "/api/geocoding/batch", body: ["queries": queries])
    }

    public func directions(_ body: [String: Any]) async throws -> [String: Any] {
        try await client.locationJSON(method: "POST", path: "/api/routing/directions", body: body)
    }

    public func match(_ body: [String: Any]) async throws -> [String: Any] {
        try await client.locationJSON(method: "POST", path: "/api/routing/match", body: body)
    }

    public func isochrones(_ body: [String: Any]) async throws -> [String: Any] {
        try await client.locationJSON(method: "POST", path: "/api/isochrones", body: body)
    }

    public func matrix(_ body: [String: Any]) async throws -> [String: Any] {
        try await client.locationJSON(method: "POST", path: "/api/matrix", body: body)
    }

    public func optimize(_ body: [String: Any]) async throws -> [String: Any] {
        try await client.locationJSON(method: "POST", path: "/api/optimize", body: body)
    }

    public func elevation(lat: Double, lon: Double, dataset: String? = nil) async throws -> [String: Any] {
        try await client.locationJSON(method: "GET", path: "/api/elevation/point", query: [
            "lat": String(lat), "lon": String(lon), "dataset": dataset,
        ])
    }

    public func elevationBatch(_ body: [String: Any]) async throws -> [String: Any] {
        try await client.locationJSON(method: "POST", path: "/api/elevation/batch", body: body)
    }

    public func elevationProfile(_ body: [String: Any]) async throws -> [String: Any] {
        try await client.locationJSON(method: "POST", path: "/api/elevation/profile", body: body)
    }

    public func elevationDatasets() async throws -> [String: Any] {
        try await client.locationJSON(method: "GET", path: "/api/elevation/datasets")
    }

    /// Elevation datasets on the configured Basemap Server.
    public func listElevationDatasets() async throws -> [ElevationDataset] {
        ElevationDataset.list(from: try await elevationDatasets())
    }

    public func geolocate(address: String? = nil) async throws -> [String: Any] {
        var path = "/api/geolocation/ip"
        if let address, !address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            path += "/" + (try URLText.segment(address))
        }
        return try await client.locationJSON(method: "GET", path: path)
    }

    public func searchCRS(_ q: String) async throws -> [String: Any] {
        try await client.locationJSON(method: "GET", path: "/api/coordinates/search", query: ["q": q])
    }

    public func crs(_ code: String) async throws -> [String: Any] {
        try await client.locationJSON(method: "GET", path: "/api/coordinates/crs/\(try URLText.segment(code))")
    }

    public func coordinateOperations(source: String, target: String) async throws -> [String: Any] {
        try await client.locationJSON(method: "GET", path: "/api/coordinates/operations", query: [
            "source_crs": source, "target_crs": target,
        ])
    }

    public func transform(_ body: [String: Any]) async throws -> [String: Any] {
        try await client.locationJSON(method: "POST", path: "/api/coordinates/transform", body: body)
    }

    public func transformBatch(_ body: [String: Any]) async throws -> [String: Any] {
        try await client.locationJSON(method: "POST", path: "/api/coordinates/batch", body: body)
    }

    public func staticMap(archive: String, style: String, query: [String: String?]) async throws -> Data {
        try await client.locationData(method: "GET", path: staticMapPath(archive, style), query: query)
    }

    public func staticMap(archive: String, style: String, body: [String: Any]) async throws -> Data {
        try await client.locationData(method: "POST", path: staticMapPath(archive, style), body: body)
    }

    public func renderedTileJSON(archive: String, style: String) async throws -> [String: Any] {
        try await client.locationJSON(
            method: "GET",
            path: "/tiles/rendered/\(try URLText.segment(archive))/\(try URLText.segment(style)).json"
        )
    }

    private func staticMapPath(_ archive: String, _ style: String) throws -> String {
        "/api/static-maps/\(try URLText.segment(archive))/\(try URLText.segment(style))"
    }
}
