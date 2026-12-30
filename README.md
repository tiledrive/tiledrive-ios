# TileDrive iOS SDK

Official iOS SDK for TileDrive Cloud and self-hosted TileDrive installations. Version 0.1.1.

Map rendering uses [MapLibre Native for iOS](https://github.com/maplibre/maplibre-native). This SDK does not include a proprietary renderer.

The SDK is licensed under the MIT License. See [LICENSE](LICENSE). Changes are listed in [CHANGELOG.md](CHANGELOG.md).

## Install

Swift Package Manager:

```swift
.package(url: "https://github.com/tiledrive/tiledrive-ios.git", from: "0.1.1")
```

```swift
.product(name: "TileDrive", package: "tiledrive-ios")
```

The package requires iOS 15.5 or newer, the minimum for MapLibre Native 7.

## Configure

```swift
let client = TileDriveClient(
    config: try TileDriveConfig(
        urlString: "https://app.tiledrive.com",
        apiKey: ProcessInfo.processInfo.environment["TILEDRIVE_API_TOKEN"]
    )
)
```

Self-hosted installations use their own origin. Set `basemapUrl` when Basemap Server is published separately. `TileDriveClient` is safe to share between tasks.

The token needs `services:read` for Location APIs. Restrict tokens used in a mobile application.

### Authentication

- The client sends the token only to the origin (scheme, host, and port) of `url`. Other hosts, including a `basemapUrl` on a different origin, do not receive it.
- A redirect to another origin drops the token for the rest of that request.
- Printing a configuration or client hides the token, and error messages from the client have it removed.
- TileDrive Cloud copies the token into URLs inside styles and API responses. The SDK removes it there and authenticates those URLs when they are requested through the SDK.
- The same rules apply to a custom `URLSession`. Do not put an `Authorization` header in its `httpAdditionalHeaders`.

## Map

```swift
let map = TileDriveMapView(client: client)
map.onError = { error in print(error.localizedDescription) }
map.loadBasemap(archive: "planet", style: "light")
map.moveCamera(latitude: 49.6116, longitude: 6.1319, zoom: 12)
```

`planet` is the archive on TileDrive Cloud. Use your own archive name on a self-hosted installation.

`loadPublishedMap(id:)` loads `/maps/{id}/style.json`. `loadTileset(id:)` loads the tileset Style JSON. Layer visibility and 3D buildings helpers call MapLibre Native. `moveCamera` applies position, zoom, bearing, and pitch together and waits for layout when the view has no size yet.

### Credentials per map

Each `TileDriveMapView` authenticates only its own requests. Load styles with the methods above or with `loadStyle(url:)` and `loadStyle(json:)`, because assigning `styleURL` directly bypasses authentication. Read the requested URL from `loadedStyleURL`. For sources you add yourself, wrap the URL with `authenticatedURL(_:)`. An authenticated map view takes over the shared `MLNNetworkConfiguration` delegate.

### Tilesets

Add tilesets after the style has loaded, for example in `mapView(_:didFinishLoading:)`.

```swift
map.addVectorTileset(identifier: "parcels", tilesetId: "12", sourceLayer: "parcels")

map.addVectorTileset(identifier: "roads", tilesetId: "13", sourceLayer: "roads") { source in
    [MLNLineStyleLayer(identifier: "roads-line", source: source)]
}

map.removeTileset(identifier: "roads")
```

The default form draws polygons, lines, and points. Calling it again with the same identifier replaces the tileset.

### Shaded relief

`enableTerrain` adds flat shaded relief (hillshade) from an elevation dataset. The SDK reads the dataset's encoding, zoom range, bounds, and attribution. Terrarium is the preferred encoding, and Mapbox is also supported.

```swift
let datasets = try await client.location.listElevationDatasets()
if let dataset = ElevationDataset.best(in: datasets, latitude: 49.6116, longitude: 6.1319) {
    map.enableTerrain(dataset: dataset.id, exaggeration: 0.5, encoding: .preferred) { result in
        // .success(encoding) or .failure(error)
    }
}
map.disableTerrain()
```

Pass `encoding: nil` to use the encoding the dataset advertises.

## Location APIs

```swift
try await client.location.geocode("Luxembourg")
try await client.location.reverse(lat: 49.6116, lon: 6.1319)
try await client.location.directions(body)
try await client.location.isochrones(body)
try await client.location.matrix(body)
try await client.location.optimize(body)
try await client.location.elevation(lat: 49.6116, lon: 6.1319)
try await client.location.geolocate(address: "1.1.1.1")
try await client.location.transform(body)
try await client.location.staticMap(archive: "planet", style: "light", query: query)
```

Unavailable optional services return HTTP 503. Geographic coverage is the dataset installed on that Basemap Server.

## Errors

`TileDriveError.kind` classifies a failure, for example `.authentication`, `.notFound`, `.invalidRequest`, or `.invalidResponse`. `status` holds the HTTP status when there is one.

## Example

See [Example/README.md](Example/README.md).

## Tests

The tests use local HTTP servers and need macOS with Xcode:

```bash
xcodebuild test -scheme TileDrive -destination 'platform=iOS Simulator,name=iPhone 16'
```

GitHub Actions runs the tests and builds the example on a macOS runner.
