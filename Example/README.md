# TileDrive iOS example

This example demonstrates basemaps, published maps, layers, 3D buildings, shaded relief, geocoding, routing, and the other Location APIs.

1. Install [XcodeGen](https://github.com/yonaskolb/XcodeGen) on macOS.
2. Run `xcodegen generate` in this folder.
3. Open `TileDriveExample.xcodeproj`.
4. Add environment variables under **Product > Scheme > Edit Scheme > Run > Arguments**.
5. Run the TileDriveExample scheme.

| Variable | Default | Purpose |
| --- | --- | --- |
| `TILEDRIVE_API_TOKEN` | None | REST API token with `services:read` |
| `TILEDRIVE_URL` | `https://app.tiledrive.com` | TileDrive origin |
| `TILEDRIVE_BASEMAP_URL` | `{url}/basemap-svc` | Basemap Server URL |
| `TILEDRIVE_ARCHIVE` | `planet` | Basemap archive |
| `TILEDRIVE_STYLE` | `light` | Basemap style |
| `TILEDRIVE_MAP_ID` | None | Published map to load |
| `TILEDRIVE_TERRAIN` | Discovered | Elevation dataset ID or terrain tileset ID. By default the example uses terrain described by the style, then a dataset that covers the map center. |
| `TILEDRIVE_LAT`, `TILEDRIVE_LON` | `49.6116`, `6.1319` | Starting position |

Without a token or URL, the example uses the public `https://basemaps.tiledrive.com` server and its `austria` archive. That server's elevation data covers Luxembourg only, so shaded relief appears outside the basemap.

The Location API samples use coordinates in Luxembourg. Change them in `ContentView.swift` if your server covers another area.
