# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Build & Install

```bash
./build/install.sh        # Build Release + install to /Applications/Gpxex.app
```

Manual build:
```bash
xcodebuild -project Gpxex.xcodeproj -scheme Gpxex -configuration Release -destination 'platform=macOS'
```

No test suite is configured. No external dependencies — pure Swift + Foundation + MapKit.

## Architecture

A cross-platform (macOS 13+, iOS 18+) GPX track viewer built in SwiftUI + MapKit. Performance-optimized to handle 400+ GPX files.

### Data flow

1. User drops/opens `.gpx` files → `AppState` loads them concurrently on a background queue
2. `GPXParser` parses XML (SAX-style), simplifies coordinates (Douglas-Peucker ε=0.0001°), and writes a binary cache keyed by file mod-date
3. Parsed `GPXRoute` structs (with full + simplified coords, bounding box, `RouteGeometry` (prebuilt `MKPolyline` + hit-test chunks), metadata) are appended to the main thread in a single update
4. `MapView` renders routes as 10 `MKMultiPolyline` color-group overlays for inactive routes plus individual `MKPolyline` overlays for hovered/selected routes

### Key files

| File | Role |
|------|------|
| `AppState.swift` | Central `@StateObject`; manages routes array, selection set, loading progress, file persistence |
| `GPXParser.swift` | Fast byte-scanner GPX parsing (XMLParser fallback), Douglas-Peucker decimation, binary cache read/write (keyed by full path) |
| `RouteRendering.swift` | Iterative Douglas-Peucker, `RouteGeometry` (prebuilt `MKPolyline` + chunked MKMapPoints for hit-testing), `RecordedTrack` (live recording, drawn as 100-point `MKPolyline` chunks) |
| `RouteRecorder.swift` | iOS record mode: `CLLocationUpdate.liveUpdates` + `CLBackgroundActivitySession`, crash-safe journal in Application Support, GPX export to Documents |
| `GPXRoute.swift` | Route data model; 10-color palette, bounding box, distance/duration |
| `MapView.swift` | `MKMapView` wrapper, coordinator (delegate), overlay management, renderer caching |
| `ContentView.swift` | Top-level layout: `NavigationSplitView` (macOS) / sheet drawer (iOS) |
| `RouteListView.swift` | Filterable/sortable sidebar list with shift-click multi-select |

### Performance model

`plan.md` tracks the optimization roadmap. The main structural optimization is **P4** (grouping): 10 color-group overlays for inactive routes + individual overlays for active routes, reducing MapKit overlay count from O(n) to O(12). **Keep MapKit's built-in `MKPolyline`/`MKMultiPolyline` renderers**: MapKit draws them as GPU vectors. A custom `MKOverlayRenderer.draw()` gets rasterized into low-res tiles (blurry when zoomed in, and zoom-scale-based LOD then picks coarse geometry → long straight lines); this was tried and reverted. Only color groups whose member list changed are rebuilt. Hit-testing works in MKMapPoint space against chunk rects. `AppState` caches `sortedRoutes`/`filteredRouteIds`/`maxRouteDistance` and exposes `routesVersion`/`filterVersion` so `updateUIView` avoids O(n) comparisons; list rows are `Equatable` and don't observe `AppState`. Other: renderer caching (P3), pan detection to skip redraws (P1), parallel parsing with `concurrentPerform`, and binary parse cache.

### Map layers

`MapLayer` (in `MapView.swift`, persisted via `@AppStorage("mapLayer")`) selects the background: Standard, Satellite 3D (`MKHybridMapConfiguration(elevationStyle: .realistic)`), or OpenTopoMap (`OpenTopoMapOverlay`, an `MKTileOverlay` with `canReplaceMapContent`, inserted at index 0 of `.aboveRoads` so route overlays stay above it; tiles cached on disk in `Caches/OpenTopoMapTiles`, max z17). Raster tiles via `MKTileOverlayRenderer` are fine for the background; the GPX tracks stay vector. Attribution label is mandatory when OpenTopoMap is shown. On OpenTopoMap all file routes (groups + hovered, also while recording) render opaque magenta and selected routes `systemBlue`. Active overlay z-order (all layers): groups < hover-only < selected < recorded track (`insertActiveOverlay`); `restyleRouteRenderers()` recolors cached renderers on layer/recording changes.

### iOS record mode

Red-dot tile above the map controls. While recording, file routes render orange and the recorded track blue; the map follows the user until a pan/zoom gesture (detected in `regionWillChangeAnimated`) unpins it. GPS drift is filtered live in `RouteRecorder.rejectionReason` (accuracy ≤30 m, Core Location `stationary`, accuracy-adaptive min step, speed gate with escape after 5 consecutive rejects); rejected fixes are journaled as `R` lines with a reason code. Every accepted fix is appended as a `P` line to `Application Support/Recording/current.track`; if that file exists at launch (`GpxexApp.init`), the recording is restored and resumed in a new segment. Stopping offers save (`Documents/YYYY-MM-DD-HH-mm <name>.gpx`, visible in Files) or discard.

### Platform conditionals

Heavy use of `#if os(macOS)` / `#if os(iOS)` throughout. macOS uses `HoverableMapView` (custom `MKMapView` subclass for mouse tracking) and `NSNotification`-based commands (`fitAllRoutes`, `zoomToRoute`, etc.). iOS uses security-scoped bookmarks for file persistence.

### macOS keyboard shortcuts

- `Cmd+O` — open files
- `Cmd+Shift+F` — fit all routes
- `Cmd+Delete` — remove selected routes
