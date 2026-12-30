# Changelog

## 0.2.0

This is the first release after 0.1.0. It includes the work prepared as 0.1.1, which was not released separately.

### Security

- Each private tileset token is sent only to the delivery routes of its own tileset on the configured origin. It is dropped when a redirect leaves that origin, is never sent with a signed delivery URL, and is removed from error messages.
- The API token is sent only to the origin (scheme, host, and port) of `TileDriveConfig.url`. Version 0.1.0 put the token in MapLibre's shared session headers, where every host a map contacted could receive it. If a 0.1.0 app loaded styles that reference third-party hosts, revoke and replace its token.
- Each `TileDriveMapView` keeps its own credentials. Other map views cannot inherit them.
- The token is dropped when a redirect leaves the trusted origin and is not restored later in the same redirect chain.
- The token is hidden in descriptions and debug output and removed from error messages.
- When a server embeds the API token in the URLs inside styles, TileJSON, and tileset listings, the SDK removes it from those URLs, so it does not reach MapLibre logs, the map cache, or API responses. These URLs work when requested through the SDK.
- Signed delivery tokens are kept out of MapLibre, SDK logs, and error messages.
- Request paths cannot leave the configured origin or contain relative segments.

### Fixed

- Community tilesets on TileDrive Cloud load with an API token.
- Signed delivery URLs from TileDrive Cloud are renewed before they expire and after an HTTP 401, so maps keep loading in long-running and backgrounded apps. Renewal keeps the camera, overlays, authentication, and public map usage attribution.
- `loadPublishedMap(id:)` applies the camera saved with the map. Pass `applySavedCamera: false` to keep the current camera.
- `enable3DBuildings()` finds the building source in the current style, so it works on published maps.
- `onError` also reports styles that fail to load from the TileDrive origin.
- Map requests are authenticated even when MapLibre has already created its network session.
- `enableTerrain` reads the dataset's terrain encoding and supports Terrarium and Mapbox. It also applies the dataset's zoom range, bounds, and attribution, switches datasets, and reports unknown datasets.
- Animated `moveCamera` calls keep bearing and pitch. A move requested before layout is applied once the view has a size.
- `addVectorTileset` draws lines and points as well as polygons, and a second call with the same identifier replaces the tileset.
- Invalid URLs and invalid JSON request bodies produce errors instead of crashing.
- Path parameters are percent-encoded, and `+` in a query value is preserved.
- `TileDriveClient.location` is thread-safe.
- `TileDriveError` reads validation lists and nested error details.

### Added

- `TileDriveClient.setTilesetToken(_:for:)` and `removeTilesetToken(for:)` for private tilesets that require the `X-Spatial-Token` header. They work with styles, vector and raster overlays, and shaded relief, with or without an API token.
- `TileDriveConfig(urlString:apiKey:basemapUrlString:timeout:)` and `validate()`.
- `TileDriveError.kind`.
- `TileDriveClient.tilesets()` and `LocationAPI.listElevationDatasets()`.
- `loadStyle(url:)`, `loadStyle(json:)`, `authenticatedURL(_:)`, `loadedStyleURL`, and `onError` on `TileDriveMapView`.
- Custom layers for `addVectorTileset`, and `removeTileset(identifier:)`.
- `enableTerrain(dataset:exaggeration:encoding:completion:)` and `disableTerrain()`.
- `enableTerrain(tilesetId:)` for terrain tilesets and `enableStyleTerrain()` for terrain described by a style. Both honor the advertised encoding and tile size.
- `addRasterTileset(identifier:tilesetId:completion:)` adds a raster overlay by tileset ID with its advertised URLs, tile size, zoom limits, bounds, and attribution.
- `onTileError` and `TileLoadError` report tile loading failures.

### Changed

- Requests to a `basemapUrl` on a different origin from `url` no longer carry the token.
- A style assigned directly to `styleURL` is no longer authenticated. Use `loadStyle(url:)`.
- `enableTerrain` draws shaded relief only. It loads asynchronously and no longer tilts the camera.
- A new map view starts with an empty style.
- Map views without an API token also route TileDrive requests through the SDK, so `authenticatedURL(_:)` returns a per-map URL for them too.
- A numeric dataset ID passed to `enableTerrain(dataset:)` falls back to the terrain tileset with that ID when Basemap Server does not know it.
- Responses outside the 2xx range and responses that are not JSON throw `TileDriveError`.
- The minimum deployment target is iOS 15.5, as required by MapLibre Native 7.
- The example uses the `planet` archive on TileDrive Cloud and discovers elevation datasets.

## 0.1.0

Initial official iOS SDK for TileDrive Cloud and self-hosted installations. Map rendering uses MapLibre Native. Location APIs cover geocoding, reverse geocoding, routing, isochrones, distance matrix, route optimization, elevation, IP geolocation, coordinate transformation, and static maps. The SDK is MIT licensed. GitHub Actions builds and tests the package and example application on a macOS runner.
