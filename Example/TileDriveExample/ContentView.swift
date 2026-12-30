import MapLibre
import SwiftUI
import TileDrive

/// Settings read from the scheme environment.
struct ExampleSettings {
    let config: TileDriveConfig?
    let archive: String
    let style: String
    let mapID: String?
    let terrain: String?
    let latitude: Double
    let longitude: Double
    let problem: String?
    let usesPublicFallback: Bool

    init(environment: [String: String] = ProcessInfo.processInfo.environment) {
        func value(_ key: String) -> String? {
            guard let text = environment[key], !text.isEmpty else { return nil }
            return text
        }
        let token = value("TILEDRIVE_API_TOKEN")
        // Without a token, fall back to the public Basemap Server.
        let usePublic = token == nil && value("TILEDRIVE_URL") == nil
        usesPublicFallback = usePublic
        let url = value("TILEDRIVE_URL") ?? (usePublic ? "https://basemaps.tiledrive.com" : "https://app.tiledrive.com")
        let basemap = value("TILEDRIVE_BASEMAP_URL") ?? (usePublic ? url : nil)
        archive = value("TILEDRIVE_ARCHIVE") ?? (usePublic ? "austria" : "planet")
        style = value("TILEDRIVE_STYLE") ?? "light"
        mapID = value("TILEDRIVE_MAP_ID")
        terrain = value("TILEDRIVE_TERRAIN")
        latitude = value("TILEDRIVE_LAT").flatMap(Double.init) ?? (usePublic ? 47.2692 : 49.6116)
        longitude = value("TILEDRIVE_LON").flatMap(Double.init) ?? (usePublic ? 11.4041 : 6.1319)
        do {
            config = try TileDriveConfig(urlString: url, apiKey: token, basemapUrlString: basemap)
            problem = nil
        } catch {
            config = nil
            problem = error.localizedDescription
        }
    }
}

@MainActor
final class ExampleModel: ObservableObject {
    @Published var status = "TileDrive example"
    let settings = ExampleSettings()
    let client: TileDriveClient?
    let map: TileDriveMapView?
    private var buildingsVisible = true
    private var reliefVisible = false

    // Location API samples in Luxembourg.
    private let start: [String: Any] = ["lat": 49.6116, "lon": 6.1319]
    private let middle: [String: Any] = ["lat": 49.6, "lon": 6.1296]
    private let end: [String: Any] = ["lat": 49.5044, "lon": 5.9472]

    init() {
        if let config = settings.config {
            let client = TileDriveClient(config: config)
            self.client = client
            map = TileDriveMapView(client: client)
        } else {
            client = nil
            map = nil
        }
        guard let map else {
            status = settings.problem ?? "Invalid configuration"
            return
        }
        map.onError = { [weak self] error in self?.status = error.localizedDescription }
        showBasemap()
    }

    func showBasemap() {
        buildingsVisible = true
        reliefVisible = false
        map?.moveCamera(latitude: settings.latitude, longitude: settings.longitude, zoom: 12, animated: false)
        map?.loadBasemap(archive: settings.archive, style: settings.style)
        status = "Basemap \(settings.archive)/\(settings.style)"
    }

    func showPublishedMap() {
        guard let id = settings.mapID else {
            status = "Set TILEDRIVE_MAP_ID to load a published map"
            return
        }
        reliefVisible = false
        map?.loadPublishedMap(id: id)
        status = "Published map \(id)"
    }

    func toggleBuildings() {
        buildingsVisible.toggle()
        map?.setLayerVisible("buildings", visible: buildingsVisible)
        map?.setLayerVisible("scbm-buildings", visible: buildingsVisible)
        status = buildingsVisible ? "Buildings visible" : "Buildings hidden"
    }

    func show3DBuildings() {
        map?.enable3DBuildings()
        status = "3D buildings"
    }

    func toggleRelief() async {
        guard let client, let map else { return }
        if reliefVisible {
            map.disableTerrain()
            reliefVisible = false
            status = "Shaded relief off"
            return
        }
        status = "Loading shaded relief"
        if settings.terrain == nil {
            // Prefer terrain described by the map style.
            let described: Result<TerrainEncoding, Error> = await withCheckedContinuation { continuation in
                map.enableStyleTerrain(exaggeration: 0.6) { continuation.resume(returning: $0) }
            }
            if case .success(let encoding) = described {
                reliefVisible = true
                status = "Shaded relief from the map style (\(encoding.rawValue))"
                return
            }
        }
        do {
            let dataset: String
            if let chosen = settings.terrain {
                dataset = chosen
            } else {
                let datasets = try await client.location.listElevationDatasets()
                let center = map.centerCoordinate
                guard let best = ElevationDataset.best(in: datasets, latitude: center.latitude, longitude: center.longitude) else {
                    status = "No elevation dataset is available"
                    return
                }
                dataset = best.id
                if let bounds = best.bounds, !bounds.contains(latitude: center.latitude, longitude: center.longitude) {
                    map.moveCamera(latitude: bounds.centerLatitude, longitude: bounds.centerLongitude, zoom: 10)
                }
            }
            map.enableTerrain(dataset: dataset, exaggeration: 0.6, encoding: .preferred) { [weak self] (result: Result<TerrainEncoding, Error>) in
                switch result {
                case .success(let encoding):
                    self?.reliefVisible = true
                    self?.status = "Shaded relief from \(dataset) (\(encoding.rawValue))"
                case .failure(let error):
                    self?.status = error.localizedDescription
                }
            }
        } catch {
            status = error.localizedDescription
        }
    }

    func geocode() async {
        guard let client else { return }
        do {
            let body = try await client.location.geocode("Luxembourg")
            let first = (body["results"] as? [[String: Any]])?.first
            // The public fallback basemap does not cover the sample location.
            if !settings.usesPublicFallback, let lat = first?["latitude"] as? Double, let lon = first?["longitude"] as? Double {
                map?.moveCamera(latitude: lat, longitude: lon, zoom: 13)
            }
            status = first?["label"] as? String ?? "No results"
        } catch {
            status = error.localizedDescription
        }
    }

    func route() async {
        guard let client else { return }
        do {
            let body = try await client.location.directions(["mode": "driving", "locations": [start, end]])
            status = "Route \(body["distance_km"] ?? "?") km"
        } catch {
            status = error.localizedDescription
        }
    }

    func services() async {
        guard let api = client?.location else { return }
        status = "Calling Location APIs"
        var lines: [String] = []
        func count(_ body: [String: Any], _ key: String) -> String {
            "\((body[key] as? [Any])?.count ?? 0)"
        }
        func record(_ name: String, _ work: () async throws -> String) async {
            do { lines.append("\(name): \(try await work())") }
            catch { lines.append("\(name): \(error.localizedDescription)") }
        }
        await record("status") { count(try await api.status(), "services") }
        await record("reverse") { count(try await api.reverse(lat: 49.6116, lon: 6.1319), "results") }
        await record("isochrones") {
            count(try await api.isochrones(["location": self.start, "mode": "driving", "contours": [5, 10]]), "features")
        }
        await record("matrix") {
            count(try await api.matrix(["origins": [self.start], "destinations": [self.end], "mode": "driving"]), "matrix")
        }
        await record("optimize") {
            count(try await api.optimize(["mode": "driving", "locations": [self.start, self.middle, self.end]]), "order")
        }
        await record("elevation") { "\(try await api.elevation(lat: 49.6116, lon: 6.1319)["elevation"] ?? "none")" }
        await record("ip") { "\(try await api.geolocate(address: "1.1.1.1")["country"] ?? "unknown")" }
        await record("crs") {
            let body = try await api.transform(["source_crs": "EPSG:4326", "target_crs": "EPSG:3857", "coordinates": [6.1319, 49.6116]])
            return "\(body["coordinates"] ?? "")"
        }
        await record("static") {
            let data = try await api.staticMap(archive: self.settings.archive, style: self.settings.style, query: [
                "lon": String(self.settings.longitude), "lat": String(self.settings.latitude),
                "zoom": "12", "width": "320", "height": "200",
            ])
            return "\(data.count) bytes"
        }
        status = lines.joined(separator: " | ")
    }
}

struct ContentView: View {
    @StateObject private var model = ExampleModel()

    var body: some View {
        VStack(spacing: 0) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack {
                    Button("Basemap") { model.showBasemap() }
                    Button("Published map") { model.showPublishedMap() }
                    Button("Toggle layer") { model.toggleBuildings() }
                    Button("3D buildings") { model.show3DBuildings() }
                    Button("Shaded relief") { Task { await model.toggleRelief() } }
                    Button("Geocode") { Task { await model.geocode() } }
                    Button("Route") { Task { await model.route() } }
                    Button("Location APIs") { Task { await model.services() } }
                }
                .padding(8)
            }
            if let map = model.map {
                MapContainer(map: map)
            } else {
                Spacer()
            }
            Text(model.status)
                .font(.footnote)
                .padding(8)
        }
    }
}

struct MapContainer: UIViewRepresentable {
    let map: TileDriveMapView

    func makeUIView(context: Context) -> TileDriveMapView { map }

    func updateUIView(_ uiView: TileDriveMapView, context: Context) {}
}
