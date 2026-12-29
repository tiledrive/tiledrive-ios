import Foundation

public final class TileDriveClient: @unchecked Sendable {
    public let config: TileDriveConfig
    public let session: URLSession
    public lazy var location = LocationAPI(client: self)

    public init(config: TileDriveConfig, session: URLSession? = nil) {
        self.config = config
        if let session {
            self.session = session
        } else {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = config.timeout
            self.session = URLSession(configuration: configuration)
        }
    }

    public func styleURL(archive: String, style: String) -> URL {
        join(config.basemapOrigin, "/styles/\(archive)/\(style).json")
    }

    public func tileJSONURL(archive: String) -> URL {
        join(config.basemapOrigin, "/tiles/\(archive).json")
    }

    public func publishedMapStyleURL(id: String) -> URL {
        join(config.origin, "/maps/\(id)/style.json")
    }

    public func tilesetStyleURL(id: String) -> URL {
        join(config.origin, "/tiles/services/\(id)/style.json")
    }

    public func tilesetTileJSONURL(id: String) -> URL {
        join(config.origin, "/tiles/services/\(id)/tiles.json")
    }

    public func account() async throws -> [String: Any] {
        try await getJSON(path: "/api/v1/account")
    }

    public func maps() async throws -> [String: Any] {
        try await getJSON(path: "/api/v1/maps")
    }

    public func publishedMap(id: String) async throws -> [String: Any] {
        try await requestJSON(method: "GET", url: join(config.origin, "/api/public/view/maps/\(id)"), auth: false)
    }

    public func publishedMapStyle(id: String) async throws -> [String: Any] {
        try await requestJSON(method: "GET", url: publishedMapStyleURL(id: id), auth: false)
    }

    public func tilesetTileJSON(id: String) async throws -> [String: Any] {
        try await getJSON(path: "/api/v1/tilesets/\(id)/tilejson")
    }

    public func tilesetStyleJSON(id: String) async throws -> [String: Any] {
        try await getJSON(path: "/api/v1/tilesets/\(id)/style.json")
    }

    public func getJSON(path: String, query: [String: String?] = [:]) async throws -> [String: Any] {
        try await requestJSON(method: "GET", url: join(config.origin, path), query: query)
    }

    public func locationJSON(method: String, path: String, query: [String: String?] = [:], body: [String: Any]? = nil) async throws -> [String: Any] {
        try await requestJSON(method: method, url: join(config.basemapOrigin, path), query: query, body: body)
    }

    public func locationData(method: String, path: String, query: [String: String?] = [:], body: [String: Any]? = nil) async throws -> Data {
        try await requestData(method: method, url: join(config.basemapOrigin, path), query: query, body: body, auth: true)
    }

    func requestJSON(method: String, url: URL, query: [String: String?] = [:], body: [String: Any]? = nil, auth: Bool = true) async throws -> [String: Any] {
        let data = try await requestData(method: method, url: url, query: query, body: body, auth: auth)
        if data.isEmpty { return [:] }
        let object = try JSONSerialization.jsonObject(with: data)
        return object as? [String: Any] ?? ["value": object]
    }

    func requestData(method: String, url: URL, query: [String: String?] = [:], body: [String: Any]? = nil, auth: Bool = true) async throws -> Data {
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)!
        let items = query.compactMap { key, value -> URLQueryItem? in
            guard let value else { return nil }
            return URLQueryItem(name: key, value: value)
        }
        if !items.isEmpty { components.queryItems = items }
        var request = URLRequest(url: components.url!)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if auth, let apiKey = config.apiKey, !apiKey.isEmpty {
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let (data, response) = try await session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        if status >= 400 {
            throw TileDriveError.from(status: status, data: data)
        }
        return data
    }

    private func join(_ base: URL, _ path: String) -> URL {
        let prefix = base.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let suffix = path.hasPrefix("/") ? path : "/\(path)"
        return URL(string: prefix + suffix)!
    }
}

public final class LocationAPI: @unchecked Sendable {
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

    public func geolocate(address: String? = nil) async throws -> [String: Any] {
        let path = address.map { "/api/geolocation/ip/\($0)" } ?? "/api/geolocation/ip"
        return try await client.locationJSON(method: "GET", path: path)
    }

    public func searchCRS(_ q: String) async throws -> [String: Any] {
        try await client.locationJSON(method: "GET", path: "/api/coordinates/search", query: ["q": q])
    }

    public func crs(_ code: String) async throws -> [String: Any] {
        try await client.locationJSON(method: "GET", path: "/api/coordinates/crs/\(code)")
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
        try await client.locationData(method: "GET", path: "/api/static-maps/\(archive)/\(style)", query: query)
    }

    public func staticMap(archive: String, style: String, body: [String: Any]) async throws -> Data {
        try await client.locationData(method: "POST", path: "/api/static-maps/\(archive)/\(style)", body: body)
    }

    public func renderedTileJSON(archive: String, style: String) async throws -> [String: Any] {
        try await client.locationJSON(method: "GET", path: "/tiles/rendered/\(archive)/\(style).json")
    }
}
