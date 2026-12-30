import Foundation

/// Encoding of the elevation values stored in raster DEM tiles.
public enum TerrainEncoding: String, CaseIterable, Sendable {
    /// Terrarium encoding, the TileDrive Basemap Server default and the preferred encoding.
    case terrarium
    /// Mapbox Terrain-RGB encoding.
    case mapbox

    public static let preferred = TerrainEncoding.terrarium

    /// Returns the encoding named `value`, or `nil` when it is not recognized.
    public static func parse(_ value: String?) -> TerrainEncoding? {
        switch value?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "terrarium": return .terrarium
        case "mapbox", "terrain-rgb", "mapbox-rgb": return .mapbox
        default: return nil
        }
    }
}

/// Geographic extent in WGS 84 degrees.
public struct GeoBounds: Equatable, Sendable {
    public let west: Double
    public let south: Double
    public let east: Double
    public let north: Double

    public init?(west: Double, south: Double, east: Double, north: Double) {
        guard west >= -180, east <= 180, south >= -90, north <= 90, west < east, south < north else { return nil }
        self.west = west
        self.south = south
        self.east = east
        self.north = north
    }

    init?(json: Any?) {
        guard let values = json as? [Any], values.count == 4 else { return nil }
        let numbers = values.compactMap(JSONValue.number)
        guard numbers.count == 4 else { return nil }
        self.init(west: numbers[0], south: numbers[1], east: numbers[2], north: numbers[3])
    }

    public var centerLatitude: Double { (south + north) / 2 }
    public var centerLongitude: Double { (west + east) / 2 }

    public func contains(latitude: Double, longitude: Double) -> Bool {
        longitude >= west && longitude <= east && latitude >= south && latitude <= north
    }
}

/// Metadata of an elevation dataset published by Basemap Server.
public struct ElevationDataset: Equatable, Sendable, Identifiable {
    public let id: String
    public let name: String
    public let coverage: String?
    public let encoding: TerrainEncoding?
    public let bounds: GeoBounds?
    public let attribution: String?

    init?(json: [String: Any]) {
        guard let id = JSONValue.text(json["id"]) else { return nil }
        self.id = id
        name = JSONValue.text(json["name"]) ?? id
        coverage = JSONValue.text(json["coverage"])
        encoding = TerrainEncoding.parse(json["encoding"] as? String)
        bounds = GeoBounds(json: json["bounds"])
        attribution = JSONValue.text(json["attribution"])
    }

    static func list(from json: [String: Any]) -> [ElevationDataset] {
        (json["datasets"] as? [Any] ?? []).compactMap { item in
            (item as? [String: Any]).flatMap { ElevationDataset(json: $0) }
        }
    }

    /// The dataset covering a point, or the first dataset when none does.
    public static func best(in datasets: [ElevationDataset], latitude: Double, longitude: Double) -> ElevationDataset? {
        datasets.first { $0.bounds?.contains(latitude: latitude, longitude: longitude) == true } ?? datasets.first
    }
}

enum JSONValue {
    static func number(_ value: Any?) -> Double? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let result = number.doubleValue
        return result.isFinite ? result : nil
    }

    static func text(_ value: Any?) -> String? {
        guard let text = value as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return text
    }

    /// MapLibre tile source options accept zoom levels from 0 to 22.
    static func zoom(_ value: Any?) -> Int? {
        guard let number = number(value), number >= 0, number <= 30 else { return nil }
        return min(Int(number.rounded(.down)), 22)
    }
}

/// Validated tile source metadata from a TileJSON document.
struct TileSetInfo: Equatable {
    var tiles: [String]
    var minZoom: Int?
    var maxZoom: Int?
    var bounds: GeoBounds?
    var attribution: String?
    var usesTMS = false

    init(json: [String: Any], tiles: [String]? = nil) {
        self.tiles = tiles ?? (json["tiles"] as? [Any] ?? []).compactMap(JSONValue.text)
        minZoom = JSONValue.zoom(json["minzoom"])
        maxZoom = JSONValue.zoom(json["maxzoom"])
        if let low = minZoom, let high = maxZoom, low > high {
            minZoom = nil
            maxZoom = nil
        }
        bounds = GeoBounds(json: json["bounds"])
        attribution = JSONValue.text(json["attribution"])
        usesTMS = (json["scheme"] as? String)?.lowercased() == "tms"
    }
}

struct TerrainSource: Equatable {
    static let tileSize = 256
    static let defaultExaggeration = 0.5

    let dataset: String
    let encoding: TerrainEncoding
    let tileSet: TileSetInfo

    var tileURL: String { tileSet.tiles[0] }

    static func tileJSONPath(_ dataset: String) throws -> String {
        "/elevation/\(try URLText.segment(dataset))/terrain.json"
    }

    /// MapLibre accepts hillshade exaggeration between 0 and 1.
    static func exaggeration(_ value: Double) -> Double {
        value.isNaN ? defaultExaggeration : min(max(value, 0), 1)
    }

    init(basemapOrigin: URL, dataset: String, tileJSON: [String: Any], requested: TerrainEncoding?) throws {
        let segment = try URLText.segment(dataset)
        guard let tiles = tileJSON["tiles"] as? [Any], !tiles.isEmpty else {
            let detail = JSONValue.text(tileJSON["error"]) ?? "No terrain tiles for dataset \(dataset)"
            throw TileDriveError(detail, detail: detail, kind: .notFound)
        }
        let encoding: TerrainEncoding
        if let requested {
            encoding = requested
        } else if let advertised = JSONValue.text(tileJSON["encoding"]) {
            guard let parsed = TerrainEncoding.parse(advertised) else {
                throw TileDriveError("Unsupported terrain encoding: \(advertised)", detail: advertised, kind: .invalidResponse)
            }
            encoding = parsed
        } else {
            encoding = .preferred
        }
        // Tiles always come from the configured Basemap Server, with the encoding
        // pinned so that they match how MapLibre decodes them.
        let base = URLText.trimmingTrailingSlashes(basemapOrigin.absoluteString)
        let template = "\(base)/elevation/\(segment)/terrain/{z}/{x}/{y}.png?encoding=\(encoding.rawValue)"
        var tileSet = TileSetInfo(json: tileJSON, tiles: [template])
        tileSet.usesTMS = false
        self.dataset = dataset
        self.encoding = encoding
        self.tileSet = tileSet
    }

    static func load(client: TileDriveClient, dataset: String, requested: TerrainEncoding?) async throws -> TerrainSource {
        let query: [String: String?] = ["encoding": requested?.rawValue]
        let json = try await client.locationJSON(method: "GET", path: tileJSONPath(dataset), query: query)
        do {
            return try TerrainSource(basemapOrigin: client.config.basemapOrigin, dataset: dataset, tileJSON: json, requested: requested)
        } catch let error as TileDriveError {
            throw client.transport.auth.redact(error)
        }
    }
}

/// Normalized camera target.
struct CameraTarget: Equatable {
    let latitude: Double
    let longitude: Double
    let zoom: Double
    let bearing: Double
    let pitch: Double

    init?(latitude: Double, longitude: Double, zoom: Double, bearing: Double, pitch: Double,
          zoomRange: ClosedRange<Double> = 0...22, pitchRange: ClosedRange<Double> = 0...60) {
        guard [latitude, longitude, zoom, bearing, pitch].allSatisfy({ $0.isFinite }),
              abs(latitude) <= 90 else { return nil }
        self.latitude = min(max(latitude, -85.051129), 85.051129)
        self.longitude = abs(longitude) <= 180 ? longitude : Self.wrap(longitude + 180, 360) - 180
        self.zoom = min(max(zoom, zoomRange.lowerBound), zoomRange.upperBound)
        // MapLibre ignores a negative heading.
        self.bearing = Self.wrap(bearing, 360)
        self.pitch = min(max(pitch, pitchRange.lowerBound), pitchRange.upperBound)
    }

    private static func wrap(_ value: Double, _ period: Double) -> Double {
        let remainder = value.truncatingRemainder(dividingBy: period)
        let wrapped = remainder < 0 ? remainder + period : remainder
        return wrapped >= period ? 0 : wrapped
    }
}
