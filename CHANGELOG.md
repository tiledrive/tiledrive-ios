# Changelog

## 0.1.1

### Security

- The API token is sent only to the origin (scheme, host, and port) of `TileDriveConfig.url`. Version 0.1.0 put the token in MapLibre's shared session headers, where every host a map contacted could receive it. If a 0.1.0 app loaded styles that reference third-party hosts, revoke and replace its token.
- Each `TileDriveMapView` keeps its own credentials. Other map views cannot inherit them.
- The token is dropped when a redirect leaves the trusted origin and is not restored later in the same redirect chain.
- The token is hidden in descriptions and debug output and removed from error messages.
- TileDrive Cloud copies the API token into the URLs inside styles, TileJSON, and tileset listings. The SDK removes it from those URLs, so it does not reach MapLibre logs, the map cache, or API responses. These URLs work when requested through the SDK.
- Request paths cannot leave the configured origin or contain relative segments.

### Fixed

- Community tilesets on TileDrive Cloud load with an API token.
- Map requests are authenticated even when MapLibre has already created its network session.
- `enableTerrain` reads the dataset's terrain encoding and supports Terrarium and Mapbox. It also applies the dataset's zoom range, bounds, and attribution, switches datasets, and reports unknown datasets.
- Animated `moveCamera` calls keep bearing and pitch. A move requested before layout is applied once the view has a size.
- `addVectorTileset` draws lines and points as well as polygons, and a second call with the same identifier replaces the tileset.
- Invalid URLs and invalid JSON request bodies produce errors instead of crashing.
- Path parameters are percent-encoded, and `+` in a query value is preserved.
- `TileDriveClient.location` is thread-safe.
- `TileDriveError` reads validation lists and nested error details.

### Added

- `TileDriveConfig(urlString:apiKey:basemapUrlString:timeout:)` and `validate()`.
- `TileDriveError.kind`.
- `TileDriveClient.tilesets()` and `LocationAPI.listElevationDatasets()`.
- `loadStyle(url:)`, `loadStyle(json:)`, `authenticatedURL(_:)`, `loadedStyleURL`, and `onError` on `TileDriveMapView`.
- Custom layers for `addVectorTileset`, and `removeTileset(identifier:)`.
- `enableTerrain(dataset:exaggeration:encoding:completion:)` and `disableTerrain()`.

### Changed

- Requests to a `basemapUrl` on a different origin from `url` no longer carry the token.
- A style assigned directly to `styleURL` is no longer authenticated. Use `loadStyle(url:)`.
- `enableTerrain` draws shaded relief only. It loads asynchronously and no longer tilts the camera.
- A new map view starts with an empty style.
- Responses outside the 2xx range and responses that are not JSON throw `TileDriveError`.
- The minimum deployment target is iOS 15.5, as required by MapLibre Native 7.
- The example uses the `planet` archive on TileDrive Cloud and discovers elevation datasets.

## 0.1.0

Initial official iOS SDK for TileDrive Cloud and self-hosted installations. Map rendering uses MapLibre Native. Location APIs cover geocoding, reverse geocoding, routing, isochrones, distance matrix, route optimization, elevation, IP geolocation, coordinate transformation, and static maps. The SDK is MIT licensed. GitHub Actions builds and tests the package and example application on a macOS runner.
