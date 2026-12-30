import Foundation

/// Tile source metadata advertised for a tileset or described by a style.
struct TilesetSource: Equatable {
    static let defaultTileSize = 256

    var tileSet: TileSetInfo
    var tileSize: Int
    var encoding: String?

    func terrain(named name: String, requested: TerrainEncoding? = nil) throws -> TerrainSource {
        // Tileset tiles are stored in one encoding, so the advertised one wins.
        let chosen: TerrainEncoding
        if let encoding {
            guard let parsed = TerrainEncoding.parse(encoding) else {
                throw TileDriveError("Unsupported terrain encoding: \(encoding)", detail: encoding, kind: .invalidResponse)
            }
            chosen = parsed
        } else if let requested {
            chosen = requested
        } else {
            throw TileDriveError("\(name) does not declare a supported terrain encoding", kind: .invalidResponse)
        }
        return TerrainSource(dataset: name, encoding: chosen, tileSet: tileSet, size: tileSize)
    }

    /// Makes a root-relative URL absolute and rejects anything that is not http or https.
    static func absolute(_ url: String, origin: URL) -> String? {
        var text = url.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("/"), !text.hasPrefix("//") {
            guard let base = URLParts(origin.absoluteString) else { return nil }
            text = "\(base.scheme)://\(base.authority)\(text)"
        }
        guard let parts = URLParts(text), Origin(URL(string: "\(parts.scheme)://\(parts.authority)/")) != nil else { return nil }
        return text
    }

    /// Builds a source. Earlier documents take precedence for each field.
    static func merge(origin: URL, _ layers: [[String: Any]?]) -> TilesetSource? {
        let documents = layers.compactMap { $0 }
        func first<T>(_ read: ([String: Any]) -> T?) -> T? {
            for document in documents { if let value = read(document) { return value } }
            return nil
        }
        let tiles: [String]? = first { document in
            let list = JSONValue.strings(document["tiles"]).compactMap { absolute($0, origin: origin) }
            return list.isEmpty ? nil : list
        }
        guard let tiles else { return nil }
        var tileSet = TileSetInfo(json: [:], tiles: tiles)
        tileSet.minZoom = first { JSONValue.zoom($0["minzoom"]) }
        tileSet.maxZoom = first { JSONValue.zoom($0["maxzoom"]) }
        if let low = tileSet.minZoom, let high = tileSet.maxZoom, low > high {
            tileSet.minZoom = nil
            tileSet.maxZoom = nil
        }
        tileSet.bounds = first { JSONValue.clampedBounds($0["bounds"]) }
        tileSet.attribution = first { JSONValue.text($0["attribution"]) }
        tileSet.usesTMS = first { JSONValue.text($0["scheme"]) }?.lowercased() == "tms"
        return TilesetSource(
            tileSet: tileSet,
            tileSize: first { JSONValue.tileSize($0) } ?? defaultTileSize,
            encoding: first { JSONValue.text($0["encoding"]) })
    }
}

/// Finds the advertised tile source of a raster or terrain tileset.
struct TilesetResolver: Sendable {
    let client: TileDriveClient

    private var origin: URL { client.config.origin }

    func terrain(_ tilesetId: String, requested: TerrainEncoding? = nil) async throws -> TerrainSource {
        try await redacting {
            let id = try URLText.segment(tilesetId)
            return try await resolve(id, terrainOnly: true).terrain(named: "Tileset \(id)", requested: requested)
        }
    }

    func raster(_ tilesetId: String) async throws -> TilesetSource {
        try await redacting { try await resolve(try URLText.segment(tilesetId), terrainOnly: false) }
    }

    private func redacting<T>(_ work: () async throws -> T) async throws -> T {
        do { return try await work() } catch let error as TileDriveError { throw client.transport.auth.redact(error) }
    }

    static func refused(_ error: TileDriveError) -> Bool {
        error.status.map { [401, 403, 404].contains($0) } ?? false
    }

    /// TileJSON of a private tileset, read from its delivery routes.
    func privateTileJSON(_ id: String) async throws -> [String: Any] {
        do {
            return try await client.getJSON(path: "/tiles/services/\(id)/tiles.json")
        } catch let error as TileDriveError where error.status == 404 {
            // Cloud Optimized GeoTIFF tilesets serve TileJSON from the raster route only.
            do {
                return try await client.getJSON(path: "/raster/s/\(id)/WebMercatorQuad/tilejson.json")
            } catch let missing as TileDriveError where Self.refused(missing) {
                throw error
            }
        }
    }

    private func resolve(_ id: String, terrainOnly: Bool) async throws -> TilesetSource {
        if client.hasTilesetToken(id) { return try fromTileJSON(id, try await privateTileJSON(id)) }
        var refusal: TileDriveError?
        if client.hasApiKey {
            var tileJSON: [String: Any]?
            do {
                tileJSON = try await client.getJSON(path: "/api/v1/tilesets/\(id)/tilejson")
            } catch let error as TileDriveError where Self.refused(error) {
                refusal = error
            }
            if let tileJSON {
                if !JSONValue.strings(tileJSON["tiles"]).isEmpty { return try fromTileJSON(id, tileJSON) }
                if terrainOnly { throw TileDriveError("Tileset \(id) has no terrain tiles", kind: .notFound) }
                return try await fromIntegration(id, pointer: tileJSON)
            }
        }
        do {
            return try await fromPublic(id)
        } catch let error as TileDriveError {
            // Report the original refusal when the public route adds nothing.
            if let refusal, Self.refused(error), refusal.status != 404 { throw refusal }
            throw error
        }
    }

    private func requireRaster(_ id: String, _ json: [String: Any]) throws {
        let kind = JSONValue.text(json["kind"]) ?? JSONValue.text(json["service_kind"]) ?? JSONValue.text(json["type"])
        let format = (JSONValue.text(json["format"]) ?? JSONValue.text(json["tile_type"]))?.lowercased() ?? ""
        let tile = JSONValue.strings(json["tiles"]).first ?? ""
        let path = String(tile.prefix { $0 != "?" }).lowercased()
        let vector = kind == "vector" || !((json["vector_layers"] as? [Any]) ?? []).isEmpty
            || format == "pbf" || format == "mvt" || path.hasSuffix(".pbf") || path.hasSuffix(".mvt")
        if vector { throw TileDriveError("Tileset \(id) is a vector tileset", kind: .invalidRequest) }
    }

    private func merged(_ id: String, _ layers: [[String: Any]?]) throws -> TilesetSource {
        guard let source = TilesetSource.merge(origin: origin, layers) else {
            throw TileDriveError("Tileset \(id) advertises no tile URL", kind: .notFound)
        }
        return source
    }

    private func fromTileJSON(_ id: String, _ tileJSON: [String: Any]) throws -> TilesetSource {
        try requireRaster(id, tileJSON)
        return try merged(id, [tileJSON])
    }

    /// Cloud Optimized GeoTIFF tilesets describe their tiles in the integration resource.
    private func fromIntegration(_ id: String, pointer: [String: Any]) async throws -> TilesetSource {
        let integration = try await optional("/api/v1/tilesets/\(id)/integration")
        if let integration { try requireRaster(id, integration) }
        let urls = JSONValue.object(integration?["urls"])
        let declared = integration != nil && ((integration?["attribution_declared"] as? Bool) ?? true)
        var record: [String: Any]?
        if !declared { record = try await optional("/api/v1/tilesets/\(id)") }
        if let record { try requireRaster(id, record) }

        let pointed = JSONValue.text(pointer["tilejson_url"])
        let advertised = JSONValue.text(urls?["tiles"]) ?? JSONValue.text(record?["xyz"])
            ?? pointed.flatMap { Self.isTemplate($0) ? $0 : nil }
        var described: [String: Any] = [:]
        if let advertised { described["tiles"] = [advertised] }

        var tileJSON: [String: Any]?
        if integration == nil || advertised == nil {
            let candidates = [JSONValue.text(urls?["tilejson"]), JSONValue.text(record?["tilejson_url"]), pointed]
            let link = candidates.compactMap { $0 }.first { !Self.isTemplate($0) }
                ?? advertised.flatMap(Self.derivedTileJSON)
                ?? URLText.trimmingTrailingSlashes(origin.absoluteString) + "/raster/s/\(id)/WebMercatorQuad/tilejson.json"
            tileJSON = try await fetchLink(link)
            if let tileJSON { try requireRaster(id, tileJSON) }
        }
        var credit: [String: Any] = [:]
        if let text = JSONValue.text(record?["attribution"]) { credit["attribution"] = text }
        var fallback: [String: Any] = [:]
        if let size = JSONValue.tileSize(record) { fallback["tileSize"] = size }
        return try merged(id, [described, credit, integration, tileJSON, fallback])
    }

    private func fromPublic(_ id: String) async throws -> TilesetSource {
        let view: [String: Any]
        do {
            view = try await client.getJSON(path: "/api/public/view/tiles/\(id)")
        } catch let error as TileDriveError where error.status == 404 {
            let url = try client.resolve(origin, "/tiles/services/\(id)/tiles.json")
            return try fromTileJSON(id, try await client.document(url))
        }
        try requireRaster(id, view)
        let style = JSONValue.object(view["style"])
        let sources = JSONValue.object(style?["sources"]) ?? [:]
        let key = sources["service"] != nil ? "service" : sources.keys.sorted().first
        let source = key.flatMap { JSONValue.object(sources[$0]) }
        let dem = key.flatMap { JSONValue.object(StyleInfo.terrainSources(style)?[$0]) }
        var tileJSON: [String: Any]?
        if let link = JSONValue.text(view["tilejson_url"]) ?? JSONValue.text(source?["url"]) {
            tileJSON = try await fetchLink(link)
        }
        if let tileJSON { try requireRaster(id, tileJSON) }
        // The viewer's own zoom range is a placeholder for GeoTIFF tilesets, so it comes last.
        var credit: [String: Any] = [:]
        if let text = JSONValue.text(view["attribution"]) { credit["attribution"] = text }
        return try merged(id, [source, dem, tileJSON, credit, view])
    }

    private static func isTemplate(_ url: String) -> Bool {
        url.contains("{z}") || url.lowercased().contains("%7bz%7d")
    }

    private static func derivedTileJSON(_ template: String) -> String? {
        guard let match = template.range(of: #"^.*?/raster/s/[0-9]+/tiles/WebMercatorQuad/"#, options: .regularExpression) else { return nil }
        let base = String(template[match].dropLast("/tiles/WebMercatorQuad/".count))
        var link = base + "/WebMercatorQuad/tilejson.json"
        if let question = template.firstIndex(of: "?") { link += String(template[question...]) }
        return link
    }

    private func optional(_ path: String) async throws -> [String: Any]? {
        do { return try await client.getJSON(path: path) } catch let error as TileDriveError where Self.refused(error) { return nil }
    }

    /// Follows a TileJSON link on the TileDrive origin.
    private func fetchLink(_ link: String) async throws -> [String: Any]? {
        guard let text = TilesetSource.absolute(link, origin: origin), !Self.isTemplate(text),
              let url = URL(string: text), client.transport.auth.isTrusted(url) else { return nil }
        do { return try await client.document(url) } catch let error as TileDriveError where Self.refused(error) { return nil }
    }
}

/// One layer of a style, as far as building discovery needs it.
struct LayerRef {
    let source: String
    let sourceLayer: String
    let area: Bool
}

/// Reads TileDrive information from a MapLibre style document.
enum StyleInfo {
    static let terrainKey = "tiledrive:terrain"
    static let defaultBuildingSource = "protomaps"
    static let defaultBuildingLayer = "buildings"
    private static let buildingLayers: Set<String> = ["buildings", "building", "building_footprints", "buildings_3d", "3d_buildings"]

    /// Camera saved with a published map.
    struct SavedCamera: Equatable {
        let latitude: Double
        let longitude: Double
        let zoom: Double
        let bearing: Double
        let pitch: Double
    }

    static func camera(_ style: [String: Any]?) -> SavedCamera? {
        guard let center = JSONValue.numbers(style?["center"], count: 2) else { return nil }
        let lon = center[0], lat = center[1]
        guard abs(lat) <= 90, abs(lon) <= 180 else { return nil }
        return SavedCamera(
            latitude: lat, longitude: lon,
            zoom: min(max(JSONValue.number(style?["zoom"]) ?? 2, 0), 24),
            bearing: JSONValue.number(style?["bearing"]) ?? 0,
            pitch: min(max(JSONValue.number(style?["pitch"]) ?? 0, 0), 60))
    }

    static func terrainSources(_ style: [String: Any]?) -> [String: Any]? {
        JSONValue.object(JSONValue.object(style?["metadata"])?[terrainKey])
    }

    /// Terrain candidates in order: those described in `tiledrive:terrain`, then
    /// the source named by the style's `terrain` property, then other raster-dem sources.
    static func terrainCandidates(_ style: [String: Any]?) -> [(key: String, source: [String: Any])] {
        var found: [(key: String, source: [String: Any])] = []
        var seen = Set<String>()
        let described = terrainSources(style) ?? [:]
        for key in described.keys.sorted() {
            if let source = JSONValue.object(described[key]) {
                found.append((key, source))
                seen.insert(key)
            }
        }
        let sources = JSONValue.object(style?["sources"]) ?? [:]
        let named = JSONValue.text(JSONValue.object(style?["terrain"])?["source"])
        for key in (named.map { [$0] } ?? []) + sources.keys.sorted() where !seen.contains(key) {
            if let source = JSONValue.object(sources[key]), JSONValue.text(source["type"]) == "raster-dem" {
                found.append((key, source))
                seen.insert(key)
            }
        }
        return found
    }

    /// Picks the source and source layer for 3D buildings.
    static func buildings(
        _ layers: [LayerRef], source: String, sourceLayer: String, hasSource: (String) -> Bool
    ) -> (source: String, sourceLayer: String)? {
        let explicitLayer = sourceLayer != defaultBuildingLayer
        if source != defaultBuildingSource { return hasSource(source) ? (source, sourceLayer) : nil }
        func rank(_ layer: LayerRef) -> Int {
            (layer.source == defaultBuildingSource ? 0 : 4) + (layer.area ? 0 : 2) + (layer.sourceLayer == defaultBuildingLayer ? 0 : 1)
        }
        var chosen: LayerRef?
        for layer in layers where !layer.source.isEmpty && !layer.sourceLayer.isEmpty && hasSource(layer.source) {
            let matches = explicitLayer ? layer.sourceLayer == sourceLayer : buildingLayers.contains(layer.sourceLayer.lowercased())
            guard matches else { continue }
            if let best = chosen, rank(best) <= rank(layer) { continue }
            chosen = layer
        }
        if let chosen { return (chosen.source, chosen.sourceLayer) }
        // Keep the earlier behavior for a Protomaps source whose layers draw no buildings.
        return hasSource(source) ? (source, sourceLayer) : nil
    }
}

/// Loads terrain descriptions for the map view.
enum TerrainLoader {
    static func dataset(client: TileDriveClient, dataset: String, requested: TerrainEncoding?) async throws -> TerrainSource {
        do {
            return try await TerrainSource.load(client: client, dataset: dataset, requested: requested)
        } catch let error as TileDriveError where error.kind == .notFound {
            guard !dataset.isEmpty, dataset.utf8.count <= 18, dataset.allSatisfy({ $0.isASCII && $0.isNumber }) else { throw error }
            do {
                return try await TilesetResolver(client: client).terrain(dataset, requested: requested)
            } catch let missing as TileDriveError where missing.kind == .notFound {
                throw error
            }
        }
    }

    static func style(client: TileDriveClient, style: [String: Any]?) async throws -> TerrainSource {
        var problem: TileDriveError?
        let origin = client.config.origin
        for (key, candidate) in StyleInfo.terrainCandidates(style) {
            do {
                var document: [String: Any]?
                if JSONValue.strings(candidate["tiles"]).isEmpty, let link = JSONValue.text(candidate["url"]),
                   let text = TilesetSource.absolute(link, origin: origin), let url = URL(string: text) {
                    document = try await client.document(url)
                }
                guard let source = TilesetSource.merge(origin: origin, [candidate, document]) else { continue }
                return try source.terrain(named: "Style source \(key)")
            } catch let error as TileDriveError {
                if problem == nil { problem = error }
            }
        }
        throw client.transport.auth.redact(problem ?? TileDriveError("The map style describes no terrain", kind: .notFound))
    }
}
