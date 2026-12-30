#if canImport(UIKit)
import CoreLocation
import MapLibre
import UIKit

/// MapLibre Native map view configured for TileDrive styles and tiles.
///
/// Each map view keeps its own credentials. The token of `client` is sent only
/// for resources that this view loads from the origin of `client.config.url`.
///
/// Signed delivery URLs are renewed automatically while the map is in use.
/// Renewal changes only outgoing requests, so the camera and overlays stay in place.
///
/// Load styles with ``loadStyle(url:)``, ``loadStyle(json:)``, or one of the
/// other loading methods. Assigning the inherited `styleURL` or `styleJSON`
/// directly bypasses authentication, renewal, and error reporting.
///
/// Creating a map view replaces the delegate of the shared
/// `MLNNetworkConfiguration` for the rest of the process. Replacing that
/// delegate yourself stops TileDrive maps from loading.
public final class TileDriveMapView: MLNMapView {
    public static let terrainSourceIdentifier = "tiledrive-terrain"
    public static let terrainLayerIdentifier = "tiledrive-hillshade"
    public static let buildingsLayerIdentifier = "tiledrive-3d-buildings"

    static let placeholderName = "tiledrive-placeholder"
    static let emptyStyle = #"{"version":8,"name":"tiledrive-placeholder","sources":{},"layers":[]}"#

    public let client: TileDriveClient

    /// Called on the main thread when a style, tileset, or shaded relief request
    /// fails, or when signed delivery URLs cannot be renewed. The `status` of a
    /// ``TileDriveError`` holds the HTTP status when one is known.
    public var onError: ((Error) -> Void)?

    /// Called on the main thread when a tile or a tile source description on the
    /// TileDrive origin fails to load. HTTP 404 is not reported, because MapLibre
    /// draws a missing tile as empty. The exception is the description of a
    /// private tileset, which answers 404 when its access token is wrong.
    public var onTileError: ((TileLoadError) -> Void)?

    /// The style URL most recently requested through this view.
    public private(set) var loadedStyleURL: URL?

    let scope: MapScope?
    private let events = MapEvents()
    private var terrainTask: Task<Void, Never>?
    private var terrain: TerrainSource?
    private var tilesetLayers: [String: [String]] = [:]
    private var overlayTasks: [String: Task<Void, Never>] = [:]
    private var pendingCamera: CameraTarget?
    private var styleDocument: [String: Any]?
    private var applySavedCamera = false
    private var styleFailureReported = false

    public init(client: TileDriveClient, frame: CGRect = .zero) {
        self.client = client
        scope = MapScope(transport: client.transport, origin: client.config.origin, allowAnonymous: true)
        if scope != nil { MapNetwork.install() }
        super.init(frame: frame, styleJSON: Self.emptyStyle)
        observeEvents()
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
        for task in overlayTasks.values { task.cancel() }
        events.stop()
        scope?.invalidate()
    }

    private func observeEvents() {
        let events = self.events
        scope?.observe(
            failure: { [weak self] failure in
                DispatchQueue.main.async { self?.failed(failure) }
            },
            style: { [weak self] url, data in
                events.store(data, for: url)
                DispatchQueue.main.async { self?.styleArrived() }
            })
        if let renewal = client.transport.renewal {
            events.renewal = renewal
            events.listener = renewal.addListener { [weak self] error in
                DispatchQueue.main.async { self?.report(error) }
            }
            // Tokens may have expired while the app was in the background.
            events.foreground = NotificationCenter.default.addObserver(
                forName: UIApplication.willEnterForegroundNotification, object: nil, queue: nil
            ) { _ in
                guard renewal.hasGrants else { return }
                Task { await renewal.refreshDue() }
            }
        }
        // Applies the saved camera before the delegate hears that the style loaded.
        events.style = observe(\TileDriveMapView.style, options: [.new]) { [weak self] _, _ in
            guard Thread.isMainThread else { return }
            self?.styleArrived()
        }
    }

    private func styleArrived() {
        guard let data = events.take() else { return }
        styleDocument = try? TileDriveClient.decodeJSON(data)
        styleFailureReported = false
        if applySavedCamera, let saved = StyleInfo.camera(styleDocument) {
            applySavedCamera = false
            moveCamera(latitude: saved.latitude, longitude: saved.longitude, zoom: saved.zoom,
                       bearing: saved.bearing, pitch: saved.pitch, animated: false)
        }
    }

    private func failed(_ failure: MapFailure) {
        if events.expects(failure.request) {
            // MapLibre retries server and network errors. Report the first failure only.
            guard !styleFailureReported else { return }
            styleFailureReported = true
            report(failure.styleError)
            return
        }
        if let onTileError, let error = failure.tileError { onTileError(error) }
    }

    // MARK: Styles

    public func loadBasemap(archive: String, style: String) {
        loadStyle(url: client.styleURL(archive: archive, style: style))
    }

    /// Loads a published map and moves to the camera saved with it.
    public func loadPublishedMap(id: String) {
        loadPublishedMap(id: id, applySavedCamera: true)
    }

    /// Loads a published map. Pass `false` for `applySavedCamera` to keep the
    /// current camera. Public maps load without an API token.
    public func loadPublishedMap(id: String, applySavedCamera: Bool) {
        open(client.publishedMapStyleURL(id: id), applySavedCamera: applySavedCamera)
    }

    /// Loads the style of a tileset. For a private tileset, call
    /// ``TileDriveClient/setTilesetToken(_:for:)`` first.
    public func loadTileset(id: String) {
        loadStyle(url: client.tilesetStyleURL(id: id))
    }

    /// Loads a style document. Use this instead of assigning `styleURL`, so that
    /// resources on the TileDrive origin are authenticated, signed delivery URLs
    /// are renewed, and load failures reach ``onError`` and ``onTileError``.
    public func loadStyle(url: URL) {
        open(url, applySavedCamera: false)
    }

    private func open(_ url: URL, applySavedCamera: Bool) {
        guard url != URLText.invalid, Origin(url) != nil else {
            report(TileDriveError("Invalid style URL", kind: .invalidRequest))
            return
        }
        resetStyleState()
        loadedStyleURL = client.transport.auth.withoutToken(url)
        self.applySavedCamera = applySavedCamera
        if let scope {
            MapNetwork.install()
            let alias = scope.scoped(url)
            events.expect(scope.resolved(alias))
            styleURL = alias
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
            styleDocument = document
            styleJSON = text
        } catch {
            report(error)
        }
    }

    /// Returns a URL or tile template that authenticates with this view's API
    /// token and private tileset tokens and keeps signed delivery URLs renewed. Use it for sources you add to
    /// `style` yourself. URLs on other origins are unchanged.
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
        for task in overlayTasks.values { task.cancel() }
        overlayTasks = [:]
        styleDocument = nil
        applySavedCamera = false
        styleFailureReported = false
        events.expect(nil)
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

    /// Adds a raster overlay for the tileset `tilesetId`.
    ///
    /// The overlay uses the tile URLs, tile size, zoom limits, bounds, and
    /// attribution that TileDrive advertises. GeoTIFF, raster PMTiles, and
    /// Community tilesets are supported. Community tilesets need an API token.
    /// Calling again with the same identifier replaces the overlay.
    ///
    /// - Parameter completion: Called on the main thread with the identifier of
    ///   the added layer. Without it, failures go to `onError`.
    public func addRasterTileset(
        identifier: String,
        tilesetId: String,
        completion: ((Result<String, Error>) -> Void)? = nil
    ) {
        let finish: (Result<String, Error>) -> Void = { [weak self] result in
            if let completion {
                completion(result)
            } else if case .failure(let error) = result {
                self?.report(error)
            }
        }
        guard let style = readyStyle else { return finish(.failure(Self.missingStyle)) }
        overlayTasks[identifier]?.cancel()
        let resolver = TilesetResolver(client: client)
        overlayTasks[identifier] = Task { @MainActor [weak self] in
            let result: Result<TilesetSource, Error>
            do {
                result = .success(try await resolver.raster(tilesetId))
            } catch {
                result = .failure(TileDriveError.sanitized(error))
            }
            guard !Task.isCancelled, let self, let current = self.readyStyle, current === style else { return }
            self.overlayTasks[identifier] = nil
            switch result {
            case .success(let found):
                if let conflict = self.clearConflict(identifier, in: current) { return finish(.failure(conflict)) }
                let layerID = "\(identifier)-raster"
                guard current.layer(withIdentifier: layerID) == nil else {
                    return finish(.failure(TileDriveError("Layer \(layerID) already exists", kind: .invalidState)))
                }
                let source = MLNRasterTileSource(
                    identifier: identifier,
                    tileURLTemplates: found.tileSet.tiles.map { self.authenticatedURL($0) },
                    options: Self.options(for: found.tileSet, tileSize: found.tileSize))
                self.install(source, layers: [MLNRasterStyleLayer(identifier: layerID, source: source)], in: current)
                finish(.success(layerID))
            case .failure(let error):
                finish(.failure(error))
            }
        }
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

    /// Removes a tileset added with `addVectorTileset`, `addRasterTileset`, or `addRasterTiles`.
    public func removeTileset(identifier: String) {
        overlayTasks.removeValue(forKey: identifier)?.cancel()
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
        overlayTasks.removeValue(forKey: identifier)?.cancel()
        guard let conflict = clearConflict(identifier, in: style) else { return true }
        report(conflict)
        return false
    }

    /// Removes an earlier tileset with this identifier. Returns why that was not possible.
    private func clearConflict(_ identifier: String, in style: MLNStyle) -> Error? {
        guard let source = style.source(withIdentifier: identifier) else {
            tilesetLayers[identifier] = nil
            return nil
        }
        guard let layers = tilesetLayers[identifier] else {
            return TileDriveError("Source \(identifier) already exists", kind: .invalidState)
        }
        for id in layers {
            if let layer = style.layer(withIdentifier: id) { style.removeLayer(layer) }
        }
        do {
            try style.removeSource(source)
        } catch {
            return error
        }
        tilesetLayers[identifier] = nil
        return nil
    }

    /// Adds a fill-extrusion layer for buildings.
    ///
    /// With the default arguments, the source and source layer are found from the
    /// building layers of the current style. A different `sourceIdentifier` is
    /// used as given. Nothing happens when the style has no building data.
    public func enable3DBuildings(sourceIdentifier: String = "protomaps", sourceLayer: String = "buildings") {
        guard let style = readyStyle, style.layer(withIdentifier: Self.buildingsLayerIdentifier) == nil else { return }
        let layers = style.layers.compactMap { layer -> LayerRef? in
            guard let vector = layer as? MLNVectorStyleLayer, let source = vector.sourceIdentifier,
                  let name = vector.sourceLayerIdentifier else { return nil }
            let area = vector is MLNFillStyleLayer || vector is MLNFillExtrusionStyleLayer
            guard area || vector is MLNLineStyleLayer else { return nil }
            return LayerRef(source: source, sourceLayer: name, area: area)
        }
        guard let found = StyleInfo.buildings(layers, source: sourceIdentifier, sourceLayer: sourceLayer,
                                              hasSource: { style.source(withIdentifier: $0) != nil }),
              let source = style.source(withIdentifier: found.source) else { return }
        let layer = MLNFillExtrusionStyleLayer(identifier: Self.buildingsLayerIdentifier, source: source)
        layer.sourceLayerIdentifier = found.sourceLayer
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
        enableTerrain(dataset: dataset, exaggeration: TerrainSource.defaultExaggeration, encoding: nil, completion: nil)
    }

    /// Adds shaded relief (hillshade) from a TileDrive elevation dataset.
    ///
    /// The relief is drawn flat on the map and the camera does not move. The
    /// dataset's encoding, tile size, zoom range, bounds, and attribution are applied.
    /// When `dataset` is a number and no elevation dataset has that name, the
    /// terrain tileset with that ID is used.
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
        let client = self.client
        startTerrain(exaggeration: exaggeration, completion: completion) {
            try await TerrainLoader.dataset(client: client, dataset: dataset, requested: encoding)
        }
    }

    /// Adds shaded relief (hillshade) from a terrain tileset, such as a Community
    /// Terrain RGB tileset. The advertised encoding, tile size, zoom limits,
    /// bounds, and attribution are applied.
    ///
    /// - Parameters:
    ///   - exaggeration: Hillshade strength from 0 to 1. Other values are clamped.
    ///   - encoding: Used only when the tileset declares no encoding.
    ///   - completion: Called on the main thread. Without it, failures go to `onError`.
    public func enableTerrain(
        tilesetId: String,
        exaggeration: Double = 0.5,
        encoding: TerrainEncoding? = nil,
        completion: ((Result<TerrainEncoding, Error>) -> Void)? = nil
    ) {
        let resolver = TilesetResolver(client: client)
        startTerrain(exaggeration: exaggeration, completion: completion) {
            try await resolver.terrain(tilesetId, requested: encoding)
        }
    }

    /// Adds shaded relief (hillshade) from the terrain that the current style
    /// describes in its `tiledrive:terrain` metadata or its `raster-dem` sources.
    /// The described encoding, tile size, zoom limits, bounds, and attribution are applied.
    public func enableStyleTerrain(
        exaggeration: Double = 0.5,
        completion: ((Result<TerrainEncoding, Error>) -> Void)? = nil
    ) {
        styleArrived()
        let client = self.client
        let document = StyleDocument(value: styleDocument)
        startTerrain(exaggeration: exaggeration, completion: completion) {
            try await TerrainLoader.style(client: client, style: document.value)
        }
    }

    /// Removes the shaded relief added by `enableTerrain` or `enableStyleTerrain` and cancels a pending request.
    public func disableTerrain() {
        terrainTask?.cancel()
        terrainTask = nil
        terrain = nil
        if let style {
            do { try removeTerrain(from: style) } catch { report(error) }
        }
    }

    private func startTerrain(
        exaggeration: Double,
        completion handler: ((Result<TerrainEncoding, Error>) -> Void)?,
        load: @escaping @Sendable () async throws -> TerrainSource
    ) {
        let completion: (Result<TerrainEncoding, Error>) -> Void = { [weak self] result in
            if let handler {
                handler(result)
            } else if case .failure(let error) = result {
                self?.report(error)
            }
        }
        guard let style = readyStyle else { return completion(.failure(Self.missingStyle)) }
        terrainTask?.cancel()
        let strength = TerrainSource.exaggeration(exaggeration)
        terrainTask = Task { @MainActor [weak self] in
            let result: Result<TerrainSource, Error>
            do {
                result = .success(try await load())
            } catch {
                result = .failure(TileDriveError.sanitized(error))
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
        if source.same(as: terrain), style.source(withIdentifier: Self.terrainSourceIdentifier) != nil,
           let existing = style.layer(withIdentifier: Self.terrainLayerIdentifier) as? MLNHillshadeStyleLayer {
            existing.hillshadeExaggeration = strength
            return
        }
        try removeTerrain(from: style)
        terrain = nil
        let dem = MLNRasterDEMSource(
            identifier: Self.terrainSourceIdentifier,
            tileURLTemplates: source.tileSet.tiles.map { authenticatedURL($0) },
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
        var options = Self.options(for: source.tileSet, tileSize: source.size)
        options[demEncodingOption] = NSNumber(value: encoding.rawValue)
        return options
    }

    static let tileSchemeOption = MLNTileSourceOption(rawValue: "MLNTileSourceOptionTileCoordinateSystem")

    static func options(for tileSet: TileSetInfo, tileSize: Int) -> [MLNTileSourceOption: Any] {
        var options: [MLNTileSourceOption: Any] = [.tileSize: NSNumber(value: tileSize)]
        if let zoom = tileSet.minZoom { options[.minimumZoomLevel] = NSNumber(value: zoom) }
        if let zoom = tileSet.maxZoom { options[.maximumZoomLevel] = NSNumber(value: zoom) }
        if let bounds = tileSet.bounds { options[.coordinateBounds] = boxed(bounds) }
        if let attribution = tileSet.attribution { options[.attributionHTMLString] = attribution }
        // MLNTileCoordinateSystemTMS
        if tileSet.usesTMS { options[tileSchemeOption] = NSNumber(value: 1) }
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
        let error = TileDriveError.sanitized(error)
        if let onError {
            onError(error)
        } else {
            NSLog("TileDrive: %@", Redaction.redact(error.localizedDescription))
        }
    }
}

/// An immutable style document passed to a loading task.
private struct StyleDocument: @unchecked Sendable {
    let value: [String: Any]?
}

/// Observers and the pending style document of one map view.
private final class MapEvents: @unchecked Sendable {
    var renewal: DeliveryRenewal?
    var listener: UUID?
    var foreground: NSObjectProtocol?
    var style: NSKeyValueObservation?

    private let lock = NSLock()
    private var expected: URL?
    private var arrived: Data?

    func expect(_ url: URL?) {
        lock.lock(); defer { lock.unlock() }
        expected = url
        arrived = nil
    }

    func expects(_ url: URL) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return expected == url
    }

    func store(_ data: Data, for url: URL) {
        lock.lock(); defer { lock.unlock() }
        if expected == url { arrived = data }
    }

    func take() -> Data? {
        lock.lock(); defer { lock.unlock() }
        let data = arrived
        arrived = nil
        return data
    }

    func stop() {
        if let listener { renewal?.removeListener(listener) }
        if let foreground { NotificationCenter.default.removeObserver(foreground) }
        style?.invalidate()
    }
}
#endif
