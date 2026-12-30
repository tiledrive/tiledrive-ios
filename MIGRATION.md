# Migration

## From 0.1.0 to 0.2.0

Version 0.1.1 was not released separately. Its changes are part of 0.2.0. Set the package requirement to `from: "0.2.0"`, because Swift Package Manager does not move from 0.1.x to 0.2.0 on its own.

### Credentials

- The API token now goes only to the origin of `TileDriveConfig.url`. Version 0.1.0 could send it to every host a map contacted. If your app loaded styles that reference third-party hosts, revoke and replace that token.
- A `basemapUrl` on a different origin no longer receives the token. Serve Basemap Server from the same origin when it needs authentication.

### Private tilesets

If you added the `X-Spatial-Token` header yourself through `MLNNetworkConfiguration` or a custom `URLSession`, remove it and register each token with the client:

```swift
try client.setTilesetToken(accessToken, for: "42")
```

A header in the shared session configuration reaches every host the map contacts. Rotate any access token that was used that way.

### Loading styles

- Replace assignments to `styleURL` and `styleJSON` with `loadStyle(url:)` and `loadStyle(json:)`. Direct assignment bypasses authentication, renewal, and error reporting.
- Read `loadedStyleURL` to find the requested style.
- Wrap URLs for sources you add yourself with `authenticatedURL(_:)`.
- `loadPublishedMap(id:)` now moves to the camera saved with the map. Call `loadPublishedMap(id:applySavedCamera: false)` to keep your own camera.
- `TileDriveMapView` takes over the delegate of the shared `MLNNetworkConfiguration`. See [Shared network delegate](README.md#shared-network-delegate).

### Shaded relief and overlays

- `enableTerrain` draws flat shaded relief, loads asynchronously, and no longer tilts the camera. Use the overload with a completion handler to learn when it finishes. For a terrain tileset, call `enableTerrain(tilesetId:)`.
- A second `addVectorTileset` call with the same identifier replaces the tileset.
- Prefer `addRasterTileset(identifier:tilesetId:)` over `addRasterTiles(identifier:tileURL:)` for TileDrive tilesets.

### Errors and requirements

- Responses outside the 2xx range and responses that are not JSON throw `TileDriveError`. Check `kind` and `status`.
- The minimum deployment target is iOS 15.5.
