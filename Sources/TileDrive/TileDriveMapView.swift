#if canImport(UIKit)
import CoreLocation
import MapLibre
import UIKit

/// MapLibre Native map view configured for TileDrive styles and tiles.
///
/// Each map view keeps its own credentials. The token of `client` is sent only
/// for resources that this view loads from the origin of `client.config.url`.
public final class TileDriveMapView: MLNMapView {
    public static let terrainSourceIdentifier = "tiledrive-terrain"
    public static let terrainLayerIdentifier = "tiledrive-hillshade"
    public static let buildingsLayerIdentifier = "tiledrive-3d-buildings"

    static let placeholderName = "tiledrive-placeholder"
    static let emptyStyle = #"{"version":8,"name":"tiledrive-placeholder","sources":{},"layers":[]}"#

    public let client: TileDriveClient

    /// Called on the main thread when a style, tileset, or shaded relief request fails.
    public var onError: ((Error) -> Void)?

    /// The style URL most recently requested through this view.
    public private(set) var loadedStyleURL: URL?

    let scope: MapScope?
    private var terrainTask: Task<Void, Never>?
    private var terrain: TerrainSource?
    private var tilesetLayers: [String: [String]] = [:]
    private var pendingCamera: CameraTarget?

    public init(client: TileDriveClient, frame: CGRect = .zero) {
        self.client = client
        scope = MapScope(transport: client.transport, origin: client.config.origin)
        if scope != nil { MapNetwork.install() }
        super.init(frame: frame, styleJSON: Self.emptyStyle)
        showsUserLocation = false
        showsAttributionButton = true
        showsLogoView = true
        allowsTilting = true
        allowsRotating = true
        compassView.isHidden = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        terrainTask?.cancel()
        scope?.invalidate()
    }

    // MARK: Styles

    public func loadBasemap(archive: String, style: String) {
        loadStyle(url: client.styleURL(archive: archive, style: style))
    }

    public func loadPublishedMap(id: String) {
        loadStyle(url: client.publishedMapStyleURL(id: id))
    }

    public func loadTileset(id: String) {
        loadStyle(url: client.tilesetStyleURL(id: id))
    }

    /// Loads a style document. Use this instead of assigning `styleURL`, so that
    /// resources on the TileDrive origin are authenticated.
    public func loadStyle(url: URL) {
        guard url != URLText.invalid, Origin(url) != nil else {
            report(TileDriveError("Invalid style URL", kind: .invalidRequest))
            return
        }
        resetStyleState()
        loadedStyleURL = client.transport.auth.withoutToken(url)
        if let scope {
            MapNetwork.install()
            styleURL = scope.scoped(url)
        } else {
            styleURL = url
        }
    }

    /// Loads an inline style document with this view's credentials.
    public func loadStyle(json: String) {
        do {
            let document = try TileDriveClient.decodeJSON(Data(json.utf8))
            let text = try Self.serialize(scope?.scopedStyle(document) ?? document)
            resetStyleState()
            loadedStyleURL = nil
            styleJSON = text
        } catch {
            report(error)
        }
    }

    /// Returns a URL or tile template that authenticates with this view's token.
    /// Use it for sources you add to `style` yourself. URLs on other origins are unchanged.
    public func authenticatedURL(_ url: String) -> String {
        scope?.scoped(url) ?? url
    }

    static func serialize(_ document: [String: Any]) throws -> String {
        guard document["version"] != nil, document["layers"] is [Any] else {
            throw TileDriveError("Response is not a MapLibre style", kind: .invalidResponse)
        }
        let data = try JSONSerialization.data(withJSONObject: document, options: [.withoutEscapingSlashes])
        return String(decoding: data, as: UTF8.self)
    }

    private func resetStyleState() {
        terrainTask?.cancel()
        terrainTask = nil
        terrain = nil
        tilesetLayers = [:]
    }

    /// The loaded style, ignoring the placeholder shown before the first style arrives.
    var readyStyle: MLNStyle? {
        guard let style, style.name != Self.placeholderName else { return nil }
        return style
    }

    // MARK: Camera

    public func moveCamera(latitude: Double, longitude: Double, zoom: Double = 12, bearing: Double = 0, pitch: Double = 0, animated: Bool = true) {
        let zoomRange = minimumZoomLevel...max(minimumZoomLevel, maximumZoomLevel)
        let lowPitch = Double(minimumPitch)
        let pitchRange = lowPitch...max(lowPitch, Double(maximumPitch))
        guard let target = CameraTarget(
            latitude: latitude, longitude: longitude, zoom: zoom, bearing: bearing, pitch: pitch,
            zoomRange: zoomRange, pitchRange: pitchRange
        ) else {
            report(TileDriveError("Invalid camera position", kind: .invalidRequest))
            return
        }
        // MapLibre derives zoom from the view height, so wait for layout.
        guard frame.size.height > 0 else {
            pendingCamera = target
            return
        }
        pendingCamera = nil
        apply(target, animated: animated)
    }

    public override func layoutSubviews() {
        super.layoutSubviews()
        if let target = pendingCamera, frame.size.height > 0 {
            pendingCamera = nil
            apply(target, animated: false)
        }
    }

    private func apply(_ target: CameraTarget, animated: Bool) {
        let pitch = CGFloat(target.pitch)
        let camera = MLNMapCamera(
            lookingAtCenter: CLLocationCoordinate2D(latitude: target.latitude, longitude: target.longitude),
            altitude: MLNAltitudeForZoomLevel(target.zoom, pitch, target.latitude, frame.size),
            pitch: pitch,
            heading: target.bearing
        )
        setCamera(camera, animated: animated)
    }

    // MARK: Layers

    public func setLayerVisible(_ identifier: String, visible: Bool) {
        style?.layer(withIdentifier: identifier)?.isVisible = visible
    }

    /// Adds raster tiles. Calling again with the same identifier replaces them.
    public func addRasterTiles(identifier: String, tileURL: String) {
        guard let style = readyStyle else { return reportMissingStyle() }
        guard let parts = URLParts(tileURL), Origin(URL(string: "\(parts.scheme)://\(parts.authority)/")) != nil else {
            return report(TileDriveError("Invalid tile URL", kind: .invalidRequest))
        }
        guard clearTileset(identifier, in: style) else { return }
        let source = MLNRasterTileSource(
            identifier: identifier,
            tileURLTemplates: [authenticatedURL(tileURL)],
            options: [.tileSize: NSNumber(value: 256)]
        )
        let layer = MLNRasterStyleLayer(identifier: "\(identifier)-raster", source: source)
        install(source, layers: [layer], in: style)
    }

    /// Adds a vector tileset and draws its polygons, lines, and points.
    /// Calling again with the same identifier replaces the tileset.
    public func addVectorTileset(identifier: String, tilesetId: String, sourceLayer: String) {
        addVectorTileset(identifier: identifier, tilesetId: tilesetId, sourceLayer: sourceLayer) { source in
            let color = UIColor.systemTeal
            let fill = MLNFillStyleLayer(identifier: "\(identifier)-fill", source: source)
            fill.fillColor = NSExpression(forConstantValue: color.withAlphaComponent(0.45))
            fill.predicate = Self.geometry("Polygon")
            let line = MLNLineStyleLayer(identifier: "\(identifier)-line", source: source)
            line.lineColor = NSExpression(forConstantValue: color)
            line.lineWidth = NSExpression(forConstantValue: 2)
            line.predicate = Self.geometry("LineString")
            let circle = MLNCircleStyleLayer(identifier: "\(identifier)-circle", source: source)
            circle.circleColor = NSExpression(forConstantValue: color)
            circle.circleRadius = NSExpression(forConstantValue: 5)
            circle.predicate = Self.geometry("Point")
            return [fill, line, circle]
        }
    }

    /// Adds a vector tileset with custom layers. `sourceLayer` is applied to each layer.
    /// A blank `sourceLayer` keeps the source layer already set on a layer.
    public func addVectorTileset(
        identifier: String,
        tilesetId: String,
        sourceLayer: String,
        layers makeLayers: (MLNVectorTileSource) -> [MLNVectorStyleLayer]
    ) {
        guard let style = readyStyle else { return reportMissingStyle() }
        let url = client.tilesetTileJSONURL(id: tilesetId)
        guard url != URLText.invalid else {
            return report(TileDriveError("Invalid tileset identifier", kind: .invalidRequest))
        }
        guard clearTileset(identifier, in: style) else { return }
        let source = MLNVectorTileSource(identifier: identifier, configurationURL: scope?.scoped(url) ?? url)
        let layers = makeLayers(source)
        let named = !sourceLayer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        for layer in layers where named { layer.sourceLayerIdentifier = sourceLayer }
        install(source, layers: layers, in: style)
    }

    /// Removes a tileset added with `addVectorTileset` or `addRasterTiles`.
    public func removeTileset(identifier: String) {
        guard let style = readyStyle, tilesetLayers[identifier] != nil else { return }
        _ = clearTileset(identifier, in: style)
    }

    /// MapLibre Native reports multi-geometries by their single type.
    private static func geometry(_ type: String) -> NSPredicate {
        let filter: [Any] = ["==", ["geometry-type"], type]
        return NSPredicate(mglJSONObject: filter)
    }

    private func install(_ source: MLNSource, layers: [MLNStyleLayer], in style: MLNStyle) {
        var seen = Set<String>()
        for layer in layers {
            guard style.layer(withIdentifier: layer.identifier) == nil, seen.insert(layer.identifier).inserted else {
                return report(TileDriveError("Layer \(layer.identifier) already exists", kind: .invalidState))
            }
        }
        style.addSource(source)
        for layer in layers { style.addLayer(layer) }
        tilesetLayers[source.identifier] = layers.map(\.identifier)
    }

    private func clearTileset(_ identifier: String, in style: MLNStyle) -> Bool {
        guard let source = style.source(withIdentifier: identifier) else {
            tilesetLayers[identifier] = nil
            return true
        }
        guard let layers = tilesetLayers[identifier] else {
            report(TileDriveError("Source \(identifier) already exists", kind: .invalidState))
            return false
        }
        for id in layers {
            if let layer = style.layer(withIdentifier: id) { style.removeLayer(layer) }
        }
        do {
            try style.removeSource(source)
        } catch {
            report(error)
            return false
        }
        tilesetLayers[identifier] = nil
        return true
    }

    /// Adds a fill-extrusion layer when the current style already has a building source.
    public func enable3DBuildings(sourceIdentifier: String = "protomaps", sourceLayer: String = "buildings") {
        guard let style = readyStyle, let source = style.source(withIdentifier: sourceIdentifier) else { return }
        if style.layer(withIdentifier: Self.buildingsLayerIdentifier) != nil { return }
        let layer = MLNFillExtrusionStyleLayer(identifier: Self.buildingsLayerIdentifier, source: source)
        layer.sourceLayerIdentifier = sourceLayer
        layer.fillExtrusionColor = NSExpression(forConstantValue: UIColor(white: 0.82, alpha: 1))
        layer.fillExtrusionHeight = NSExpression(forConstantValue: 12)
        layer.fillExtrusionOpacity = NSExpression(forConstantValue: 0.85)
        style.addLayer(layer)
        let camera = self.camera
        camera.pitch = min(max(45, minimumPitch), maximumPitch)
        setCamera(camera, animated: true)
    }

    // MARK: Shaded relief

    /// Adds shaded relief (hillshade) from a TileDrive elevation dataset.
    /// Failures go to `onError`.
    public func enableTerrain(dataset: String) {
        startTerrain(dataset: dataset, exaggeration: TerrainSource.defaultExaggeration, encoding: nil) { [weak self] result in
            if case .failure(let error) = result { self?.report(error) }
        }
    }

    /// Adds shaded relief (hillshade) from a TileDrive elevation dataset.
    ///
    /// The relief is drawn flat on the map and the camera does not move. The
    /// dataset's encoding, zoom range, bounds, and attribution are applied.
    ///
    /// - Parameters:
    ///   - exaggeration: Hillshade strength from 0 to 1. Other values are clamped.
    ///   - encoding: Encoding to request. `nil` uses the encoding the dataset advertises.
    ///   - completion: Called on the main thread unless the request is superseded or cancelled.
    public func enableTerrain(
        dataset: String,
        exaggeration: Double = 0.5,
        encoding: TerrainEncoding?,
        completion: ((Result<TerrainEncoding, Error>) -> Void)? = nil
    ) {
        startTerrain(dataset: dataset, exaggeration: exaggeration, encoding: encoding) { [weak self] result in
            if let completion {
                completion(result)
            } else if case .failure(let error) = result {
                self?.report(error)
            }
        }
    }

    /// Removes the shaded relief added by `enableTerrain` and cancels a pending request.
    public func disableTerrain() {
        terrainTask?.cancel()
        terrainTask = nil
        terrain = nil
        if let style {
            do { try removeTerrain(from: style) } catch { report(error) }
        }
    }

    private func startTerrain(
        dataset: String,
        exaggeration: Double,
        encoding: TerrainEncoding?,
        completion: @escaping (Result<TerrainEncoding, Error>) -> Void
    ) {
        guard let style = readyStyle else { return completion(.failure(Self.missingStyle)) }
        terrainTask?.cancel()
        let client = self.client
        let strength = TerrainSource.exaggeration(exaggeration)
        terrainTask = Task { @MainActor [weak self] in
            let result: Result<TerrainSource, Error>
            do {
                result = .success(try await TerrainSource.load(client: client, dataset: dataset, requested: encoding))
            } catch {
                result = .failure(error)
            }
            guard !Task.isCancelled, let self, let current = self.readyStyle, current === style else { return }
            self.terrainTask = nil
            switch result {
            case .success(let source):
                do {
                    try self.applyTerrain(source, exaggeration: strength, to: current)
                    completion(.success(source.encoding))
                } catch {
                    completion(.failure(error))
                }
            case .failure(let error):
                completion(.failure(error))
            }
        }
    }

    private func applyTerrain(_ source: TerrainSource, exaggeration: Double, to style: MLNStyle) throws {
        let strength = NSExpression(forConstantValue: exaggeration)
        if terrain == source, style.source(withIdentifier: Self.terrainSourceIdentifier) != nil,
           let existing = style.layer(withIdentifier: Self.terrainLayerIdentifier) as? MLNHillshadeStyleLayer {
            existing.hillshadeExaggeration = strength
            return
        }
        try removeTerrain(from: style)
        terrain = nil
        let dem = MLNRasterDEMSource(
            identifier: Self.terrainSourceIdentifier,
            tileURLTemplates: [authenticatedURL(source.tileURL)],
            options: Self.options(for: source)
        )
        style.addSource(dem)
        let hillshade = MLNHillshadeStyleLayer(identifier: Self.terrainLayerIdentifier, source: dem)
        hillshade.hillshadeExaggeration = strength
        style.addLayer(hillshade)
        terrain = source
    }

    private func removeTerrain(from style: MLNStyle) throws {
        if let layer = style.layer(withIdentifier: Self.terrainLayerIdentifier) { style.removeLayer(layer) }
        if let source = style.source(withIdentifier: Self.terrainSourceIdentifier) { try style.removeSource(source) }
    }

    static let demEncodingOption = MLNTileSourceOption(rawValue: "MLNTileSourceOptionDEMEncoding")

    static func options(for source: TerrainSource) -> [MLNTileSourceOption: Any] {
        let encoding: MLNDEMEncoding = source.encoding == .terrarium ? .terrarium : .mapbox
        var options: [MLNTileSourceOption: Any] = [
            .tileSize: NSNumber(value: TerrainSource.tileSize),
            demEncodingOption: NSNumber(value: encoding.rawValue),
        ]
        if let zoom = source.tileSet.minZoom { options[.minimumZoomLevel] = NSNumber(value: zoom) }
        if let zoom = source.tileSet.maxZoom { options[.maximumZoomLevel] = NSNumber(value: zoom) }
        if let bounds = source.tileSet.bounds { options[.coordinateBounds] = boxed(bounds) }
        if let attribution = source.tileSet.attribution { options[.attributionHTMLString] = attribution }
        return options
    }

    static func boxed(_ bounds: GeoBounds) -> NSValue {
        var value = MLNCoordinateBoundsMake(
            CLLocationCoordinate2D(latitude: bounds.south, longitude: bounds.west),
            CLLocationCoordinate2D(latitude: bounds.north, longitude: bounds.east)
        )
        // MapLibre reads the raw struct bytes from the value.
        let type = "{MLNCoordinateBounds={CLLocationCoordinate2D=dd}{CLLocationCoordinate2D=dd}}"
        return withUnsafePointer(to: &value) { pointer in
            type.withCString { NSValue(bytes: pointer, objCType: $0) }
        }
    }

    // MARK: Errors

    private static var missingStyle: TileDriveError {
        TileDriveError("Load a map style before adding layers", kind: .invalidState)
    }

    private func reportMissingStyle() { report(Self.missingStyle) }

    private func report(_ error: Error) {
        if let onError {
            onError(error)
        } else {
            NSLog("TileDrive: %@", error.localizedDescription)
        }
    }
}
#endif
