# TileDrive iOS SDK

Official iOS SDK for TileDrive Cloud and self-hosted TileDrive installations. Version 0.2.0.

Map rendering uses [MapLibre Native for iOS](https://github.com/maplibre/maplibre-native). This SDK does not include a proprietary renderer.

The SDK is licensed under the MIT License. See [LICENSE](LICENSE). Changes are listed in [CHANGELOG.md](CHANGELOG.md). See [MIGRATION.md](MIGRATION.md) when upgrading.

## Install

Swift Package Manager:

```swift
.package(url: "https://github.com/tiledrive/tiledrive-ios.git", from: "0.2.0")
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
- Printing a configuration or client hides the token. Error messages and SDK log output have API tokens and signed delivery tokens removed.
- If a server embeds the API token itself in a URL, the SDK removes it and authenticates that URL when it is requested through the SDK.
- The same rules apply to a custom `URLSession`. Do not put an `Authorization` or `X-Spatial-Token` header in its `httpAdditionalHeaders`, because that session sends those headers to every host.

### Private tilesets

A private tileset has its own access token, which TileDrive returns once as `access_token` when the tileset is published or its token is rotated. An API token alone does not open a private tileset. Give the access token to the client before you load the tileset:

```swift
try client.setTilesetToken(accessToken, for: "42")
map.loadTileset(id: "42")

client.removeTilesetToken(for: "42") // Stops sending it.
```

- The token works with `loadTileset`, `addVectorTileset`, `addRasterTileset`, `enableTerrain`, `enableStyleTerrain`, and URLs wrapped with `authenticatedURL(_:)`. `tilesetTileJSON(id:)` and `tilesetStyleJSON(id:)` also work without an API token.
- The SDK sends it in the `X-Spatial-Token` header, only to the tile, raster, and OGC routes of that tileset on the origin of `url`. Other hosts and cross-origin redirects never receive it.
- Signed delivery URLs, such as those in public maps, are sent without it and keep renewing as usual. You can add a private tileset on top of a public map.
- The SDK keeps the token in memory and removes it from error messages. Only that client and its maps use it. Store it in the Keychain if your app needs it again.
- Calling `setTilesetToken` again replaces the token. It throws `TileDriveError` when the ID is not a number or the token is empty or invalid.
- TileDrive answers HTTP 404 when the token is missing or wrong, so a rejected token appears as a `.notFound` error. `onTileError` reports this for the description of a private tileset.

### Signed delivery URLs

TileDrive Cloud signs the tile URLs inside styles and TileJSON with a `delivery` parameter that expires after 12 hours. The SDK renews these URLs automatically:

- A URL is renewed shortly before it expires, and once more when the server rejects it with HTTP 401.
- Concurrent requests share one renewal. When the app returns to the foreground, URLs that expired in the background are renewed.
- Renewal changes only outgoing requests. The style, camera, and overlays stay in place.
- The replacement always covers the same account and map or tileset. Usage on a public map stays attributed to the map's owner, and public maps renew without an API token.
- When renewal fails, `onError` is called and the SDK waits before trying again.
- MapLibre receives an opaque placeholder, so signed tokens stay out of its logs and cache.

API responses still contain signed URLs. Request them through the SDK, and wrap them with `authenticatedURL(_:)` for sources you add yourself.

## Map

```swift
let map = TileDriveMapView(client: client)
map.onError = { error in print(error.localizedDescription) }
map.onTileError = { error in print(error.status ?? 0, error.url) }
map.loadBasemap(archive: "planet", style: "light")
map.moveCamera(latitude: 49.6116, longitude: 6.1319, zoom: 12)
```

`planet` is the archive on TileDrive Cloud. Use your own archive name on a self-hosted installation.

`loadPublishedMap(id:)` loads `/maps/{id}/style.json` and moves to the camera saved with the map. Public maps load without an API token. To keep the current camera, call `loadPublishedMap(id:applySavedCamera: false)`.

`loadTileset(id:)` loads the tileset Style JSON. `setLayerVisible(_:visible:)` calls MapLibre Native. `enable3DBuildings()` finds the building source and source layer in the current style, including those of published maps. Pass `sourceIdentifier` and `sourceLayer` to choose them yourself.

`moveCamera` applies position, zoom, bearing, and pitch together and waits for layout when the view has no size yet.

`onError` reports styles that fail to load, failed renewals, and failed tileset or relief requests. `onTileError` reports tiles and tile sources on the TileDrive origin that fail to load, with their HTTP status and tile coordinates. Tiles that return HTTP 404 are treated as empty and are not reported. Both callbacks run on the main thread.

### Credentials per map

Each `TileDriveMapView` authenticates only its own requests. Load styles with the methods above or with `loadStyle(url:)` and `loadStyle(json:)`. Read the requested URL from `loadedStyleURL`. For sources you add yourself, wrap the URL with `authenticatedURL(_:)`.

### Assigning `styleURL` directly

`TileDriveMapView` inherits `styleURL` and `styleJSON` from `MLNMapView`. Setting either one directly hands the style to MapLibre without passing through the SDK:

- Requests carry no API token or private tileset token, so styles and tiles that require one fail to load.
- Signed delivery URLs are not renewed, and their tokens can reach MapLibre logs and the map cache.
- `onError` and `onTileError` do not report network failures for that style. The saved camera is not applied, and `enableStyleTerrain` cannot see the style's terrain.
- `loadedStyleURL` keeps its earlier value. After a load through the SDK, reading `styleURL` returns an internal per-map URL, so use `loadedStyleURL`.

### Shared network delegate

Creating a `TileDriveMapView` sets the delegate of the shared `MLNNetworkConfiguration`, whether or not the client has an API token. MapLibre has one such delegate per process, and it stays in place after the map views are released.

- The SDK replaces any delegate your app set earlier. That delegate's `willSendRequest`, `didReceiveResponse`, and session methods are no longer called, including for plain `MLNMapView` instances.
- All MapLibre requests then use one session that the SDK builds from `MLNNetworkConfiguration.sessionConfiguration` on first use. Set that configuration before the first map loads, because later changes are ignored. The session has no `URLCache`.
- If your app replaces the delegate later, TileDrive maps stop loading until the next `loadStyle(url:)` call restores it.
- The `delegate` of an individual `MLNMapView` is unaffected.

### Tilesets

Add tilesets after the style has loaded, for example in `mapView(_:didFinishLoading:)`.

```swift
map.addVectorTileset(identifier: "parcels", tilesetId: "12", sourceLayer: "parcels")

map.addVectorTileset(identifier: "roads", tilesetId: "13", sourceLayer: "roads") { source in
    [MLNLineStyleLayer(identifier: "roads-line", source: source)]
}

map.addRasterTileset(identifier: "imagery", tilesetId: "80") { result in
    // .success(layerIdentifier) or .failure(error)
}

map.removeTileset(identifier: "roads")
```

The default vector form draws polygons, lines, and points. `addRasterTileset` adds a GeoTIFF, raster PMTiles, or Community raster tileset with the tile URLs, tile size, zoom limits, bounds, and attribution that TileDrive advertises. `addRasterTiles(identifier:tileURL:)` adds 256-pixel tiles from a URL template. Calling any of them again with the same identifier replaces the tileset.

### Shaded relief

The relief methods add flat shaded relief (hillshade). Terrarium is the preferred encoding, and Mapbox is also supported.

```swift
map.enableTerrain(tilesetId: "76") // A terrain tileset, such as a Community Terrain RGB tileset.
map.enableStyleTerrain()           // Terrain described by the current style.
```

Both apply the advertised encoding, tile size, zoom limits, bounds, and attribution, and accept `exaggeration` and a completion handler. `enableStyleTerrain` reads the `tiledrive:terrain` metadata and `raster-dem` sources of the style.

`enableTerrain(dataset:)` uses a Basemap Server elevation dataset and reads its encoding, tile size, zoom range, bounds, and attribution. A numeric dataset ID that Basemap Server does not know is tried as a terrain tileset.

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

`MapRenderingTests` checks that MapLibre draws private tilesets and public maps after their signed URLs renew. Set `TEST_RUNNER_TILEDRIVE_LIVE_MAP_ID` to the ID of a public map on TileDrive Cloud to include a live renewal and rendering check.

GitHub Actions runs the tests and builds the example on a macOS runner.
