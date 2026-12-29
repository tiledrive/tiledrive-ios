import SwiftUI
import MapLibre
import TileDrive

struct ContentView: View {
    @State private var status = "TileDrive example"
    private let client = TileDriveClient(
        config: TileDriveConfig(
            url: URL(string: ProcessInfo.processInfo.environment["TILEDRIVE_URL"] ?? "https://agent.acugis.com")!,
            apiKey: ProcessInfo.processInfo.environment["TILEDRIVE_API_TOKEN"]
        )
    )

    var body: some View {
        VStack(spacing: 0) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack {
                    Button("Basemap") { status = "Basemap" }
                    Button("Published map") { status = "Published map" }
                    Button("Toggle layer") { status = "Toggle layer" }
                    Button("3D buildings") { status = "3D buildings" }
                    Button("Terrain") { status = "Terrain" }
                    Button("Geocode") { Task { await geocode() } }
                    Button("Route") { Task { await route() } }
                    Button("Location APIs") { Task { await services() } }
                }
                .padding(8)
            }
            MapContainer(client: client, status: $status)
            Text(status)
                .font(.footnote)
                .padding(8)
        }
    }

    private func geocode() async {
        do {
            let body = try await client.location.geocode("Luxembourg")
            status = String(describing: body["results"] ?? body)
        } catch {
            status = error.localizedDescription
        }
    }

    private func route() async {
        do {
            let body = try await client.location.directions([
                "mode": "driving",
                "locations": [
                    ["lon": 6.1296, "lat": 49.6116],
                    ["lon": 6.1319, "lat": 49.6000],
                ],
            ])
            status = "Route \(body["distance_km"] ?? "") km"
        } catch {
            status = error.localizedDescription
        }
    }

    private func services() async {
        var lines: [String] = []
        func record(_ name: String, _ work: () async throws -> String) async {
            do { lines.append("\(name): \(try await work())") }
            catch { lines.append("\(name): \(error.localizedDescription)") }
        }
        await record("status") { "\(try await client.location.status()["services"] ?? "")" }
        await record("reverse") { "\(try await client.location.reverse(lat: 49.6116, lon: 6.1319)["results"] ?? "")" }
        await record("isochrones") {
            let body = try await client.location.isochrones(["lat": 49.6116, "lon": 6.1319, "mode": "driving", "contours": [5, 10]])
            return "\(body["features"] ?? "")"
        }
        await record("matrix") {
            let body = try await client.location.matrix([
                "origins": [["lat": 49.6116, "lon": 6.1319]],
                "destinations": [["lat": 49.6, "lon": 6.1296]],
                "mode": "driving",
            ])
            return "\(body["matrix"] ?? "")"
        }
        await record("optimize") {
            let body = try await client.location.optimize([
                "mode": "driving",
                "locations": [
                    ["lat": 49.6116, "lon": 6.1319],
                    ["lat": 49.6, "lon": 6.1296],
                    ["lat": 49.5044, "lon": 5.9472],
                ],
            ])
            return "\(body["order"] ?? "")"
        }
        await record("elevation") { "\(try await client.location.elevation(lat: 49.6116, lon: 6.1319))" }
        await record("ip") { "\(try await client.location.geolocate(address: "1.1.1.1"))" }
        await record("crs") {
            "\(try await client.location.transform(["source_crs": "EPSG:4326", "target_crs": "EPSG:3857", "coordinates": [6.1319, 49.6116]]))"
        }
        await record("static") {
            let data = try await client.location.staticMap(archive: "luxembourg", style: "light", query: [
                "lon": "6.13", "lat": "49.61", "zoom": "12", "width": "320", "height": "200",
            ])
            return "\(data.count) bytes"
        }
        status = lines.joined(separator: " | ")
    }
}

struct MapContainer: UIViewRepresentable {
    let client: TileDriveClient
    @Binding var status: String

    func makeUIView(context: Context) -> TileDriveMapView {
        let map = TileDriveMapView(client: client)
        map.loadBasemap(archive: "luxembourg", style: "light")
        map.moveCamera(latitude: 49.6116, longitude: 6.1319, zoom: 12)
        return map
    }

    func updateUIView(_ uiView: TileDriveMapView, context: Context) {
        if status == "Published map" {
            uiView.loadPublishedMap(id: "2")
        } else if status == "Basemap" {
            uiView.loadBasemap(archive: "luxembourg", style: "light")
        } else if status == "Toggle layer" {
            let visible = uiView.style?.layer(withIdentifier: "buildings")?.isVisible ?? true
            uiView.setLayerVisible("buildings", visible: !visible)
        } else if status == "3D buildings" {
            uiView.enable3DBuildings()
        } else if status == "Terrain" {
            uiView.enableTerrain(dataset: "copernicus-glo30")
        }
    }
}
