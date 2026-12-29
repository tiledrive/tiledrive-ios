#if canImport(UIKit)
import MapLibre
import UIKit

/// MapLibre Native map view configured for TileDrive styles and tiles.
public final class TileDriveMapView: MLNMapView {
    public let client: TileDriveClient

    public init(client: TileDriveClient, frame: CGRect = .zero) {
        self.client = client
        super.init(frame: frame, styleURL: nil)
        applyAuthorization()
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

    public func loadBasemap(archive: String, style: String) {
        styleURL = client.styleURL(archive: archive, style: style)
    }

    public func loadPublishedMap(id: String) {
        styleURL = client.publishedMapStyleURL(id: id)
    }

    public func loadTileset(id: String) {
        styleURL = client.tilesetStyleURL(id: id)
    }

    public func moveCamera(latitude: Double, longitude: Double, zoom: Double = 12, bearing: Double = 0, pitch: Double = 0, animated: Bool = true) {
        let camera = MLNMapCamera(
            lookingAtCenter: CLLocationCoordinate2D(latitude: latitude, longitude: longitude),
            altitude: MLNAltitudeForZoomLevel(zoom, pitch, latitude, frame.size),
            pitch: pitch,
            heading: bearing
        )
        setCamera(camera, animated: animated)
        setCenter(CLLocationCoordinate2D(latitude: latitude, longitude: longitude), zoomLevel: zoom, animated: animated)
    }

    public func setLayerVisible(_ identifier: String, visible: Bool) {
        style?.layer(withIdentifier: identifier)?.isVisible = visible
    }

    public func addRasterTiles(identifier: String, tileURL: String) {
        guard let style else { return }
        if style.source(withIdentifier: identifier) == nil {
            let source = MLNRasterTileSource(identifier: identifier, tileURLTemplates: [tileURL], options: [.tileSize: 256])
            style.addSource(source)
            style.addLayer(MLNRasterStyleLayer(identifier: "\(identifier)-raster", source: source))
        }
    }

    public func addVectorTileset(identifier: String, tilesetId: String, sourceLayer: String) {
        guard let style else { return }
        if style.source(withIdentifier: identifier) == nil {
            let source = MLNVectorTileSource(identifier: identifier, configurationURL: client.tilesetTileJSONURL(id: tilesetId))
            style.addSource(source)
            let fill = MLNFillStyleLayer(identifier: "\(identifier)-fill", source: source)
            fill.sourceLayerIdentifier = sourceLayer
            fill.fillColor = NSExpression(forConstantValue: UIColor.systemTeal.withAlphaComponent(0.45))
            style.addLayer(fill)
        }
    }

    /// Adds a fill-extrusion layer when the current style already has a building source.
    public func enable3DBuildings(sourceIdentifier: String = "protomaps", sourceLayer: String = "buildings") {
        guard let style, style.source(withIdentifier: sourceIdentifier) != nil else { return }
        if style.layer(withIdentifier: "tiledrive-3d-buildings") != nil { return }
        let layer = MLNFillExtrusionStyleLayer(identifier: "tiledrive-3d-buildings", source: style.source(withIdentifier: sourceIdentifier)!)
        layer.sourceLayerIdentifier = sourceLayer
        layer.fillExtrusionColor = NSExpression(forConstantValue: UIColor(white: 0.82, alpha: 1))
        layer.fillExtrusionHeight = NSExpression(forConstantValue: 12)
        layer.fillExtrusionOpacity = NSExpression(forConstantValue: 0.85)
        style.addLayer(layer)
        let camera = self.camera
        camera.pitch = 45
        setCamera(camera, animated: true)
    }

    /// Adds a raster DEM source and hillshade when elevation terrain tiles are published.
    public func enableTerrain(dataset: String) {
        guard let style else { return }
        let identifier = "tiledrive-terrain"
        if style.source(withIdentifier: identifier) == nil {
            let template = client.config.basemapOrigin.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                + "/elevation/\(dataset)/terrain/{z}/{x}/{y}.png"
            let source = MLNRasterDEMSource(identifier: identifier, tileURLTemplates: [template], options: [.tileSize: 256])
            style.addSource(source)
            let hillshade = MLNHillshadeStyleLayer(identifier: "tiledrive-hillshade", source: source)
            style.addLayer(hillshade)
        }
        let camera = self.camera
        camera.pitch = 50
        setCamera(camera, animated: true)
    }

    private func applyAuthorization() {
        guard let apiKey = client.config.apiKey, !apiKey.isEmpty else { return }
        let configuration = MLNNetworkConfiguration.sharedManager.sessionConfiguration ?? URLSessionConfiguration.default
        var headers = configuration.httpAdditionalHeaders ?? [:]
        headers["Authorization"] = "Bearer \(apiKey)"
        configuration.httpAdditionalHeaders = headers
        MLNNetworkConfiguration.sharedManager.sessionConfiguration = configuration
    }
}
#endif
