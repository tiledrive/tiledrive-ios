# TileDrive iOS SDK

Official iOS SDK for TileDrive Cloud and self-hosted TileDrive installations. Version 0.1.0.

Map rendering uses [MapLibre Native for iOS](https://github.com/maplibre/maplibre-native). This SDK does not include a proprietary renderer.

The SDK is licensed under the MIT License. See [LICENSE](LICENSE).

## Install

Swift Package Manager, after the repository is public:

```swift
.package(url: "https://github.com/AcuGIS/tiledrive-ios.git", from: "0.1.0")
```

The GitHub repository is currently private. Consumers need access to `AcuGIS/tiledrive-ios` until it is published.

```swift
.product(name: "TileDrive", package: "tiledrive-ios")
```

## Configure

```swift
let client = TileDriveClient(
    config: TileDriveConfig(
        url: URL(string: "https://app.tiledrive.com")!,
        apiKey: ProcessInfo.processInfo.environment["TILEDRIVE_API_TOKEN"]
    )
)
```

Self-hosted installations use their own origin. Set `basemapUrl` when Basemap Server is published separately.

The token needs `services:read` for Location APIs. Restrict tokens used in a mobile application.

## Map

```swift
let map = TileDriveMapView(client: client)
map.loadBasemap(archive: "luxembourg", style: "light")
map.moveCamera(latitude: 49.6116, longitude: 6.1319, zoom: 12)
```

`loadPublishedMap(id:)` loads `/maps/{id}/style.json`. Layer visibility, raster and vector tilesets, 3D buildings, and terrain helpers call MapLibre Native.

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
try await client.location.staticMap(archive: "luxembourg", style: "light", query: query)
```

Unavailable optional services return HTTP 503. Geographic coverage is the dataset installed on that Basemap Server.

## Example

Open `Example/` in Xcode on macOS, add this package, and run the TileDriveExample target. Set `TILEDRIVE_URL` and `TILEDRIVE_API_TOKEN` in the scheme environment when the installation requires a token.

iOS build and runtime acceptance require macOS and Xcode. GitHub Actions runs that build on a macOS runner.
