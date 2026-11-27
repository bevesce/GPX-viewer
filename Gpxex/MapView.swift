import SwiftUI
import MapKit
#if os(macOS)
import AppKit
#else
import UIKit
#endif
import CoreLocation
import Combine

// MARK: - Map layers

enum MapLayer: String, CaseIterable, Identifiable {
    case standard, satellite3D, openTopoMap

    var id: String { rawValue }

    var title: String {
        switch self {
        case .standard:    return "Standard"
        case .satellite3D: return "Satellite 3D"
        case .openTopoMap: return "OpenTopoMap"
        }
    }

    var systemImage: String {
        switch self {
        case .standard:    return "map"
        case .satellite3D: return "globe.europe.africa"
        case .openTopoMap: return "mountain.2"
        }
    }

    /// Attribution required by the tile provider's license, if any.
    var attribution: String? {
        switch self {
        case .openTopoMap: return "© OpenTopoMap (CC-BY-SA) · © OpenStreetMap contributors"
        default:           return nil
        }
    }

    static let storageKey = "mapLayer"
}

/// Raster tiles from OpenTopoMap (contours + hillshading). Drawn by MapKit's own
/// `MKTileOverlayRenderer`, so the GPX polylines on top stay GPU vectors.
/// Tiles go through a dedicated disk-backed URLCache: OpenTopoMap is a donation-run
/// server whose fair-use policy asks clients to cache.
final class OpenTopoMapOverlay: MKTileOverlay {
    private static let session: URLSession = {
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("OpenTopoMapTiles", isDirectory: true)
        let config = URLSessionConfiguration.default
        config.urlCache = URLCache(memoryCapacity: 32 << 20, diskCapacity: 500 << 20, directory: dir)
        config.requestCachePolicy = .returnCacheDataElseLoad
        config.httpMaximumConnectionsPerHost = 2   // be gentle with the server
        return URLSession(configuration: config)
    }()

    init() {
        super.init(urlTemplate: "https://tile.opentopomap.org/{z}/{x}/{y}.png")
        canReplaceMapContent = true
        minimumZ = 1
        maximumZ = 17          // highest zoom OpenTopoMap serves; MapKit upscales beyond
        tileSize = CGSize(width: 256, height: 256)
    }

    override func loadTile(at path: MKTileOverlayPath, result: @escaping (Data?, Error?) -> Void) {
        Self.session.dataTask(with: url(forTilePath: path)) { data, response, error in
            if let http = response as? HTTPURLResponse, http.statusCode != 200 {
                result(nil, error ?? URLError(.badServerResponse))
            } else {
                result(data, error)
            }
        }.resume()
    }
}

// MARK: - HoverableMapView (macOS only)

#if os(macOS)
final class HoverableMapView: MKMapView {
    weak var coordinator: MapViewCoordinator?

    private var mouseDownPoint: CGPoint?
    private var didDrag = false

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach { removeTrackingArea($0) }
        addTrackingArea(NSTrackingArea(
            rect: bounds,
            options: [.activeInKeyWindow, .mouseMoved, .mouseEnteredAndExited, .inVisibleRect],
            owner: self,
            userInfo: nil
        ))
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        let pt = convert(event.locationInWindow, from: nil)
        coordinator?.handleMouseMoved(at: pt, in: self)
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        coordinator?.handleMouseExited()
    }

    override func mouseDown(with event: NSEvent) {
        mouseDownPoint = convert(event.locationInWindow, from: nil)
        didDrag = false
        super.mouseDown(with: event)
    }

    override func mouseDragged(with event: NSEvent) {
        didDrag = true
        super.mouseDragged(with: event)
    }

    override func mouseUp(with event: NSEvent) {
        super.mouseUp(with: event)
        if !didDrag, let pt = mouseDownPoint {
            coordinator?.handleClick(at: pt, in: self, event: event)
        }
        mouseDownPoint = nil
        didDrag = false
    }
}
#endif

// MARK: - Coordinator

final class MapViewCoordinator: NSObject, MKMapViewDelegate, CLLocationManagerDelegate {
    let appState: AppState
    weak var mapView: MKMapView?

    var lastRoutesVersion = -1
    var lastFilterVersion = -1
    var lastSelectedIds: Set<UUID> = []
    var lastHoveredId: UUID? = nil
    var lastShowOnlyVisible = false

    // Route data lookup
    private var routeIndex: [UUID: GPXRoute] = [:]

    // Overlay titles identify the overlay kind in the renderer factory
    private static let groupPrefix = "g"
    private static let trackTitle = "rec"

    // P4: one MKMultiPolyline per color slot for inactive routes (vector-rendered by MapKit)
    private var groupOverlays: [Int: MKMultiPolyline] = [:]
    private var groupMemberIds: [Int: [UUID]] = [:]
    // P3: cached group renderers — populated by mapView(_:rendererFor:)
    private var groupRenderers: [Int: MKMultiPolylineRenderer] = [:]

    // P4: individual overlays for active (hovered/selected) routes — added on top of groups
    private var activePolylines: [UUID: MKPolyline] = [:]
    private var activeRenderers: [UUID: MKPolylineRenderer] = [:]

    // Currently active route IDs (hovered OR selected)
    private var activeIds: Set<UUID> = []
    // Subset of activeIds that are selected (drawn above hover-only routes)
    private var selectedActiveIds: Set<UUID> = []

    // P1: last rendered span — skip renderer refresh when span is unchanged (pure pan)
    private var currentSpan: Double = 0.05

    // Background map layer
    private var currentLayer: MapLayer?
    private var tileOverlay: MKTileOverlay?

    // Recording mode (iOS)
    private var recordingMode = false
    #if os(iOS)
    private var trackChunks: [RecordedTrack.ChunkKey: (polyline: MKPolyline, count: Int)] = [:]
    private var trackRenderers: [ObjectIdentifier: MKPolylineRenderer] = [:]
    private var trackSubscription: AnyCancellable?
    #endif

    private static let inactiveBaseWidth: CGFloat = 3.0
    private static let activeBaseWidth: CGFloat = 5.5
    private static let recordingRouteColor = routeColorPalette[1]   // orange

    // Location
    private lazy var locationManager: CLLocationManager = {
        let mgr = CLLocationManager()
        mgr.delegate = self
        return mgr
    }()

    init(appState: AppState) {
        self.appState = appState
        super.init()
        #if os(iOS)
        trackSubscription = RouteRecorder.shared.trackChanged
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in self?.syncTrackOverlays() }
        #endif
    }

    // MARK: Overlay management

    /// Brings group + active overlays in line with appState.routes / filteredRouteIds.
    /// Only color slots whose member list actually changed are rebuilt.
    func syncOverlays(on mapView: MKMapView) {
        if appState.routesVersion != lastRoutesVersion {
            var index: [UUID: GPXRoute] = [:]
            index.reserveCapacity(appState.routes.count)
            for route in appState.routes { index[route.id] = route }
            routeIndex = index
        }

        let filtered = appState.filteredRouteIds
        var slotMembers: [Int: [UUID]] = [:]
        for route in appState.routes where filtered.contains(route.id) {
            slotMembers[route.colorIndex % routeColorPalette.count, default: []].append(route.id)
        }

        for slot in 0..<routeColorPalette.count {
            let ids = slotMembers[slot] ?? []
            guard ids != (groupMemberIds[slot] ?? []) else { continue }

            if let old = groupOverlays.removeValue(forKey: slot) {
                mapView.removeOverlay(old)
            }
            groupRenderers.removeValue(forKey: slot)
            groupMemberIds[slot] = ids
            guard !ids.isEmpty else { continue }

            let multi = MKMultiPolyline(ids.compactMap { routeIndex[$0]?.geometry.polyline })
            multi.title = Self.groupPrefix + String(slot)
            groupOverlays[slot] = multi
            insertGroupOverlay(multi, on: mapView)
        }

        // Drop active overlays for routes that were removed or filtered out
        for id in activeIds where routeIndex[id] == nil || !filtered.contains(id) {
            activeIds.remove(id)
            if let o = activePolylines.removeValue(forKey: id) { mapView.removeOverlay(o) }
            activeRenderers.removeValue(forKey: id)
        }

        lastRoutesVersion = appState.routesVersion
        lastFilterVersion = appState.filterVersion
    }

    private func isGroupOverlay(_ overlay: MKOverlay) -> Bool {
        (overlay as? MKMultiPolyline)?.title?.hasPrefix(Self.groupPrefix) == true
    }

    /// Groups always sit above the tile layer and below active routes and the recorded track.
    private func insertGroupOverlay(_ overlay: MKMultiPolyline, on mapView: MKMapView) {
        if let lowestNonGroup = mapView.overlays(in: .aboveRoads)
            .first(where: { !isGroupOverlay($0) && !($0 is MKTileOverlay) }) {
            mapView.insertOverlay(overlay, below: lowestNonGroup)
        } else {
            mapView.addOverlay(overlay, level: .aboveRoads)
        }
    }

    // MARK: Active state (hover / selection)

    func updateActiveState(on mapView: MKMapView) {
        let hoveredSet: Set<UUID> = appState.hoveredRouteId.map { [$0] } ?? []
        let newActiveIds = appState.selectedRouteIds.union(hoveredSet)
            .filter { routeIndex[$0] != nil && appState.filteredRouteIds.contains($0) }
        let newSelectedActive = newActiveIds.intersection(appState.selectedRouteIds)
        defer {
            lastSelectedIds = appState.selectedRouteIds
            lastHoveredId   = appState.hoveredRouteId
        }
        guard newActiveIds != activeIds || newSelectedActive != selectedActiveIds else { return }

        let becameActive   = newActiveIds.subtracting(activeIds)
        let becameInactive = activeIds.subtracting(newActiveIds)
        // Still active but selection flipped (e.g. clicking the hovered route):
        // re-add so it gets the right color and z-position
        let flipped = newActiveIds.intersection(activeIds)
            .filter { newSelectedActive.contains($0) != selectedActiveIds.contains($0) }
        activeIds = newActiveIds
        selectedActiveIds = newSelectedActive

        for id in becameInactive.union(flipped) {
            if let o = activePolylines.removeValue(forKey: id) { mapView.removeOverlay(o) }
            activeRenderers.removeValue(forKey: id)
        }

        for id in becameActive.union(flipped) {
            guard let route = routeIndex[id] else { continue }
            let poly = MKPolyline(coordinates: route.simplified, count: route.simplified.count)
            poly.title = id.uuidString
            activePolylines[id] = poly
            insertActiveOverlay(poly, selected: newSelectedActive.contains(id), on: mapView)
        }
    }

    /// Z-order (bottom → top): tiles, color groups, hovered routes, selected routes, recorded track.
    private func insertActiveOverlay(_ poly: MKPolyline, selected: Bool, on mapView: MKMapView) {
        let stack = mapView.overlays(in: .aboveRoads)
        let ceiling: MKOverlay?
        if selected {
            ceiling = stack.first(where: { $0.title == Self.trackTitle })
        } else {
            ceiling = stack.first(where: { overlay in
                if overlay.title == Self.trackTitle { return true }
                guard let id = UUID(uuidString: (overlay.title ?? "") ?? "") else { return false }
                return selectedActiveIds.contains(id) && activePolylines[id] !== poly
            })
        }
        if let ceiling {
            mapView.insertOverlay(poly, below: ceiling)
        } else {
            mapView.addOverlay(poly, level: .aboveRoads)
        }
    }

    // MARK: Background layer

    func applyLayer(_ layer: MapLayer, on mapView: MKMapView) {
        guard layer != currentLayer else { return }
        currentLayer = layer

        if let old = tileOverlay {
            mapView.removeOverlay(old)
            tileOverlay = nil
        }

        switch layer {
        case .standard:
            mapView.preferredConfiguration = MKStandardMapConfiguration()
        case .satellite3D:
            mapView.preferredConfiguration = MKHybridMapConfiguration(elevationStyle: .realistic)
        case .openTopoMap:
            mapView.preferredConfiguration = MKStandardMapConfiguration()
            let tiles = OpenTopoMapOverlay()
            tileOverlay = tiles
            // Index 0 = below every route overlay
            mapView.insertOverlay(tiles, at: 0, level: .aboveRoads)
        }
        restyleRouteRenderers()
    }

    /// Re-applies route colors to the cached renderers (layer or recording mode changed).
    private func restyleRouteRenderers() {
        for (slot, renderer) in groupRenderers {
            renderer.strokeColor = groupColor(slot: slot)
            renderer.setNeedsDisplay()
        }
        for (id, renderer) in activeRenderers {
            guard let route = routeIndex[id] else { continue }
            renderer.strokeColor = activeColor(route: route, id: id)
            renderer.setNeedsDisplay()
        }
    }

    // MARK: Styling

    /// On the busy topo map, every file route is drawn in opaque magenta for contrast.
    private var usesTopoRouteColor: Bool { currentLayer == .openTopoMap }

    /// On topo: selected routes are system blue, hover-only routes stay magenta.
    private func activeColor(route: GPXRoute, id: UUID) -> PlatformColor {
        guard usesTopoRouteColor else { return route.color.native }
        return selectedActiveIds.contains(id) ? .systemBlue : .magenta
    }

    private func groupColor(slot: Int) -> PlatformColor {
        if usesTopoRouteColor { return .magenta }
        let base = recordingMode ? Self.recordingRouteColor : routeColorPalette[slot % routeColorPalette.count]
        return base.native.withAlphaComponent(0.65)
    }

    private func scaledLineWidth(base: CGFloat) -> CGFloat {
        let logFactor = log10(max(currentSpan, 0.01) / 0.01)
        return base * CGFloat(1.0 + logFactor * 0.5)
    }

    // MARK: MKMapViewDelegate — renderer factory

    func mapView(_ mapView: MKMapView, rendererFor overlay: MKOverlay) -> MKOverlayRenderer {
        if let tiles = overlay as? MKTileOverlay {
            return MKTileOverlayRenderer(tileOverlay: tiles)
        }

        // Inactive color group
        if let multi = overlay as? MKMultiPolyline,
           let title = multi.title, title.hasPrefix(Self.groupPrefix),
           let slot = Int(title.dropFirst(Self.groupPrefix.count)) {
            let renderer = MKMultiPolylineRenderer(multiPolyline: multi)
            renderer.strokeColor = groupColor(slot: slot)
            renderer.lineWidth   = scaledLineWidth(base: Self.inactiveBaseWidth)
            renderer.lineCap     = .round
            renderer.lineJoin    = .round
            groupRenderers[slot] = renderer  // P3: cache
            return renderer
        }

        if let polyline = overlay as? MKPolyline {
            // Active individual route
            if let routeId = UUID(uuidString: polyline.title ?? ""), let route = routeIndex[routeId] {
                let renderer = MKPolylineRenderer(polyline: polyline)
                renderer.strokeColor = activeColor(route: route, id: routeId)
                renderer.lineWidth   = scaledLineWidth(base: Self.activeBaseWidth)
                renderer.lineCap     = .round
                renderer.lineJoin    = .round
                activeRenderers[routeId] = renderer  // P3: cache
                return renderer
            }

            #if os(iOS)
            // Recorded track chunk
            if polyline.title == Self.trackTitle {
                let renderer = MKPolylineRenderer(polyline: polyline)
                renderer.strokeColor = .systemBlue
                renderer.lineWidth   = scaledLineWidth(base: Self.activeBaseWidth)
                renderer.lineCap     = .round
                renderer.lineJoin    = .round
                trackRenderers[ObjectIdentifier(polyline)] = renderer
                return renderer
            }
            #endif
        }

        return MKOverlayRenderer(overlay: overlay)
    }

    // MARK: Recording mode (iOS)

    #if os(iOS)
    func syncRecording(on mapView: MKMapView) {
        let recorder = RouteRecorder.shared
        if recorder.isRecording != recordingMode {
            recordingMode = recorder.isRecording
            if recordingMode {
                mapView.showsUserLocation = true
            } else if mapView.userTrackingMode != .none {
                mapView.setUserTrackingMode(.none, animated: false)
            }
            syncTrackOverlays()
            // All file routes turn orange while recording; restore palette afterwards
            restyleRouteRenderers()
        }

        guard recordingMode else { return }
        let desired: MKUserTrackingMode = recorder.followsUser ? .follow : .none
        if mapView.userTrackingMode != desired {
            if desired == .follow,
               mapView.region.span.latitudeDelta > 0.03,
               let loc = mapView.userLocation.location {
                // Following from a country-wide view isn't useful — zoom to street level first
                mapView.setRegion(MKCoordinateRegion(center: loc.coordinate,
                                                     latitudinalMeters: 800, longitudinalMeters: 800),
                                  animated: false)
            }
            mapView.setUserTrackingMode(desired, animated: true)
        }
    }

    /// Diffs the recorded track's chunks against the overlays on the map. While recording,
    /// only the growing tail chunk changes, so one small polyline is replaced per new point.
    private func syncTrackOverlays() {
        guard let mapView else { return }
        let track = RouteRecorder.shared.track
        let wanted = recordingMode ? track.chunks() : []
        let wantedKeys = Set(wanted.map(\.key))

        for (key, entry) in trackChunks where !wantedKeys.contains(key) {
            mapView.removeOverlay(entry.polyline)
            trackRenderers.removeValue(forKey: ObjectIdentifier(entry.polyline))
            trackChunks.removeValue(forKey: key)
        }

        for (key, count) in wanted {
            if let existing = trackChunks[key] {
                guard existing.count != count else { continue }
                mapView.removeOverlay(existing.polyline)
                trackRenderers.removeValue(forKey: ObjectIdentifier(existing.polyline))
            }
            let coords = track.coordinates(for: key, count: count)
            let poly = MKPolyline(coordinates: coords, count: coords.count)
            poly.title = Self.trackTitle
            trackChunks[key] = (poly, count)
            mapView.addOverlay(poly, level: .aboveRoads)   // on top of everything
        }
    }

    /// True while one of MapKit's own pan/pinch/rotate gestures is driving the region change.
    private func regionChangeIsFromUser(_ mapView: MKMapView) -> Bool {
        guard let recognizers = mapView.subviews.first?.gestureRecognizers else { return false }
        return recognizers.contains { $0.state == .began || $0.state == .changed || $0.state == .ended }
    }

    func mapView(_ mapView: MKMapView, regionWillChangeAnimated animated: Bool) {
        // Any manual pan or zoom unpins the map from the current location
        if recordingMode, mapView.userTrackingMode != .none, regionChangeIsFromUser(mapView) {
            mapView.setUserTrackingMode(.none, animated: false)
        }
    }

    func mapView(_ mapView: MKMapView, didChange mode: MKUserTrackingMode, animated: Bool) {
        guard recordingMode, mode == .none else { return }
        DispatchQueue.main.async {
            if RouteRecorder.shared.followsUser { RouteRecorder.shared.followsUser = false }
        }
    }
    #endif

    // MARK: Region changes

    func mapView(_ mapView: MKMapView, regionDidChangeAnimated animated: Bool) {
        // Always update visible bbox (cheap) so the "visible on map" filter stays accurate
        if appState.showOnlyVisibleRoutes {
            let r = mapView.region
            let bbox = RouteBoundingBox(
                minLat: r.center.latitude  - r.span.latitudeDelta  / 2,
                maxLat: r.center.latitude  + r.span.latitudeDelta  / 2,
                minLon: r.center.longitude - r.span.longitudeDelta / 2,
                maxLon: r.center.longitude + r.span.longitudeDelta / 2
            )
            DispatchQueue.main.async { [weak self] in self?.appState.visibleBBox = bbox }
        }

        let newSpan = mapView.region.span.latitudeDelta

        // P1: Skip entirely on pure pan — only proceed when zoom level changed (>1%)
        guard abs(newSpan - currentSpan) / max(currentSpan, 1e-9) > 0.01 else { return }
        currentSpan = newSpan

        let visible = mapView.visibleMapRect
        let inactiveWidth = scaledLineWidth(base: Self.inactiveBaseWidth)
        let activeWidth   = scaledLineWidth(base: Self.activeBaseWidth)

        // P2: only refresh group renderers that have something on screen
        for (slot, renderer) in groupRenderers {
            renderer.lineWidth = inactiveWidth
            guard let ids = groupMemberIds[slot],
                  ids.contains(where: { routeIndex[$0]?.geometry.mapRect.intersects(visible) == true })
            else { continue }
            renderer.setNeedsDisplay()
        }

        // Active renderers are always few; refresh unconditionally
        for renderer in activeRenderers.values {
            renderer.lineWidth = activeWidth
            renderer.setNeedsDisplay()
        }

        #if os(iOS)
        for renderer in trackRenderers.values {
            renderer.lineWidth = activeWidth
            renderer.setNeedsDisplay()
        }
        #endif
    }

    // MARK: Hit testing

    #if os(macOS)
    func handleMouseMoved(at point: CGPoint, in mapView: MKMapView) {
        let routeId = nearestRoute(to: point, in: mapView, threshold: 10)
        if routeId != appState.hoveredRouteId {
            DispatchQueue.main.async { [weak self] in
                self?.appState.hoveredRouteId = routeId
            }
        }
    }

    func handleMouseExited() {
        if appState.hoveredRouteId != nil {
            DispatchQueue.main.async { [weak self] in
                self?.appState.hoveredRouteId = nil
            }
        }
    }

    func handleClick(at point: CGPoint, in mapView: MKMapView, event: NSEvent) {
        let routeId = nearestRoute(to: point, in: mapView, threshold: 12)
        let mods = event.modifierFlags
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if let routeId {
                if mods.contains(.command) {
                    if self.appState.selectedRouteIds.contains(routeId) {
                        self.appState.selectedRouteIds.remove(routeId)
                    } else {
                        self.appState.selectedRouteIds.insert(routeId)
                        self.appState.lastClickedRouteId = routeId
                    }
                } else {
                    if self.appState.selectedRouteIds == [routeId] {
                        self.appState.selectedRouteIds = []
                    } else {
                        self.appState.selectedRouteIds = [routeId]
                        self.appState.lastClickedRouteId = routeId
                    }
                }
                if !self.appState.selectedRouteIds.isEmpty {
                    NotificationCenter.default.post(name: .scrollToRoute, object: routeId)
                }
            } else if !mods.contains(.command) {
                self.appState.selectedRouteIds = []
            }
        }
    }
    #else
    @objc func handleLongPress(_ gesture: UILongPressGestureRecognizer) {
        guard gesture.state == .began, let mapView else { return }
        let point = gesture.location(in: mapView)
        let routeId = nearestRoute(to: point, in: mapView, threshold: 22)
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if let routeId, let route = self.routeIndex[routeId] {
                self.appState.longPressedRoute = route
            }
        }
    }

    @objc func handleTap(_ gesture: UITapGestureRecognizer) {
        guard let mapView else { return }
        let point = gesture.location(in: mapView)
        let routeId = nearestRoute(to: point, in: mapView, threshold: 22)
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if let routeId {
                if self.appState.selectedRouteIds == [routeId] {
                    self.appState.selectedRouteIds = []
                } else {
                    self.appState.selectedRouteIds = [routeId]
                    self.appState.lastClickedRouteId = routeId
                    NotificationCenter.default.post(name: .scrollToRoute, object: routeId)
                }
            } else {
                self.appState.selectedRouteIds = []
            }
        }
    }
    #endif

    /// Hit-test in MKMapPoint space against the precomputed route geometry: no per-point
    /// `convert(_:toPointTo:)` calls, and only chunks near the probe are examined.
    private func nearestRoute(to point: CGPoint, in mapView: MKMapView, threshold: CGFloat) -> UUID? {
        guard !recordingMode else { return nil }
        let target = MKMapPoint(mapView.convert(point, toCoordinateFrom: mapView))
        let mapPointsPerPoint = mapView.visibleMapRect.width / Double(max(1, mapView.bounds.width))
        let tolerance = Double(threshold) * mapPointsPerPoint
        let probe = MKMapRect(x: target.x - tolerance, y: target.y - tolerance,
                              width: tolerance * 2, height: tolerance * 2)

        var best: (id: UUID, dist: Double)? = nil
        let filtered = appState.filteredRouteIds

        for (routeId, route) in routeIndex where filtered.contains(routeId) {
            guard route.geometry.mapRect.intersects(probe) else { continue }
            let d = route.geometry.distance(to: target, probe: probe)
            if d < tolerance && (best == nil || d < best!.dist) {
                best = (routeId, d)
            }
        }
        return best?.id
    }

    // MARK: Map fitting

    /// Notifications can arrive in the same main-queue turn that changed appState.routes,
    /// before SwiftUI has called updateUIView — sync first so routeIndex isn't stale.
    private func syncIfStale(_ mapView: MKMapView) {
        if appState.routesVersion != lastRoutesVersion || appState.filterVersion != lastFilterVersion {
            syncOverlays(on: mapView)
            updateActiveState(on: mapView)
        }
    }

    @objc func handleFitAll(_ notification: Notification) {
        guard let mapView else { return }
        // The automatic fit after loading files must not yank the map away from the
        // followed location while recording (e.g. when a recording resumes at launch).
        if recordingMode, notification.userInfo?[Notification.automaticFitKey] as? Bool == true { return }
        syncIfStale(mapView)
        guard !routeIndex.isEmpty else { return }
        var minLat =  Double.infinity, maxLat = -Double.infinity
        var minLon =  Double.infinity, maxLon = -Double.infinity
        for route in routeIndex.values {
            let b = route.boundingBox
            if b.minLat < minLat { minLat = b.minLat }
            if b.maxLat > maxLat { maxLat = b.maxLat }
            if b.minLon < minLon { minLon = b.minLon }
            if b.maxLon > maxLon { maxLon = b.maxLon }
        }
        applyRegion(mapView, minLat: minLat, maxLat: maxLat, minLon: minLon, maxLon: maxLon)
    }

    @objc func handleZoomToRoute(_ notification: Notification) {
        guard let routeId = notification.object as? UUID, let mapView else { return }
        syncIfStale(mapView)
        guard let route = routeIndex[routeId] else { return }
        let b = route.boundingBox
        applyRegion(mapView, minLat: b.minLat, maxLat: b.maxLat, minLon: b.minLon, maxLon: b.maxLon)
    }

    @objc func handleZoomToRoutes(_ notification: Notification) {
        guard let ids = notification.object as? [UUID], let mapView else { return }
        syncIfStale(mapView)
        let routes = ids.compactMap { routeIndex[$0] }
        guard !routes.isEmpty else { return }
        var minLat =  Double.infinity, maxLat = -Double.infinity
        var minLon =  Double.infinity, maxLon = -Double.infinity
        for route in routes {
            let b = route.boundingBox
            if b.minLat < minLat { minLat = b.minLat }
            if b.maxLat > maxLat { maxLat = b.maxLat }
            if b.minLon < minLon { minLon = b.minLon }
            if b.maxLon > maxLon { maxLon = b.maxLon }
        }
        applyRegion(mapView, minLat: minLat, maxLat: maxLat, minLon: minLon, maxLon: maxLon)
    }

    private func isLocationAuthorized(_ status: CLAuthorizationStatus) -> Bool {
        #if os(macOS)
        return status == .authorized || status == .authorizedAlways
        #else
        return status == .authorizedWhenInUse || status == .authorizedAlways
        #endif
    }

    @objc func handleZoomToUserLocation() {
        guard let mapView else { return }
        let status = locationManager.authorizationStatus
        print(status == .notDetermined)
        if status == .notDetermined {
            locationManager.requestWhenInUseAuthorization()
        } else if isLocationAuthorized(status) {
            mapView.showsUserLocation = true
            if let location = mapView.userLocation.location {
                let region = MKCoordinateRegion(
                    center: location.coordinate,
                    span: MKCoordinateSpan(latitudeDelta: 0.05, longitudeDelta: 0.05)
                )
                mapView.setRegion(region, animated: true)
            }
        }
    }

    // MARK: CLLocationManagerDelegate

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        let authorized = isLocationAuthorized(status)
        if authorized {
            mapView?.showsUserLocation = true
            if let location = mapView?.userLocation.location {
                let region = MKCoordinateRegion(
                    center: location.coordinate,
                    span: MKCoordinateSpan(latitudeDelta: 0.05, longitudeDelta: 0.05)
                )
                mapView?.setRegion(region, animated: true)
            }
        }
    }

    private func applyRegion(_ mapView: MKMapView,
                              minLat: Double, maxLat: Double,
                              minLon: Double, maxLon: Double) {
        let center = CLLocationCoordinate2D(
            latitude:  (minLat + maxLat) / 2,
            longitude: (minLon + maxLon) / 2
        )
        let region = MKCoordinateRegion(
            center: center,
            span: MKCoordinateSpan(
                latitudeDelta:  max((maxLat - minLat) * 1.4, 0.005),
                longitudeDelta: max((maxLon - minLon) * 1.4, 0.005)
            )
        )
        mapView.setRegion(region, animated: true)
    }
}

// MARK: - SwiftUI wrapper

#if os(macOS)
struct MapView: NSViewRepresentable {
    @ObservedObject var appState: AppState
    var mapLayer: MapLayer = .standard

    func makeCoordinator() -> MapViewCoordinator {
        MapViewCoordinator(appState: appState)
    }

    func makeNSView(context: Context) -> HoverableMapView {
        let mapView = HoverableMapView()
        mapView.coordinator = context.coordinator
        context.coordinator.mapView = mapView
        mapView.delegate = context.coordinator
        mapView.showsCompass = true
        mapView.showsScale = true

        NotificationCenter.default.addObserver(
            context.coordinator,
            selector: #selector(MapViewCoordinator.handleFitAll(_:)),
            name: .fitAllRoutes,
            object: appState
        )
        NotificationCenter.default.addObserver(
            context.coordinator,
            selector: #selector(MapViewCoordinator.handleZoomToRoute(_:)),
            name: .zoomToRoute,
            object: nil
        )
        NotificationCenter.default.addObserver(
            context.coordinator,
            selector: #selector(MapViewCoordinator.handleZoomToRoutes(_:)),
            name: .zoomToRoutes,
            object: nil
        )
        NotificationCenter.default.addObserver(
            context.coordinator,
            selector: #selector(MapViewCoordinator.handleZoomToUserLocation),
            name: .zoomToUserLocation,
            object: appState
        )
        return mapView
    }

    func updateNSView(_ mapView: HoverableMapView, context: Context) {
        let coord = context.coordinator
        coord.applyLayer(mapLayer, on: mapView)

        // Version counters instead of O(n) array/set comparisons on every SwiftUI update
        let overlaysChanged = appState.routesVersion != coord.lastRoutesVersion
                           || appState.filterVersion != coord.lastFilterVersion
        if overlaysChanged {
            coord.syncOverlays(on: mapView)
        }
        if overlaysChanged
            || appState.selectedRouteIds != coord.lastSelectedIds
            || appState.hoveredRouteId != coord.lastHoveredId {
            coord.updateActiveState(on: mapView)
        }
    }
}
#else
struct MapView: UIViewRepresentable {
    @ObservedObject var appState: AppState
    var mapLayer: MapLayer = .standard
    @ObservedObject var recorder = RouteRecorder.shared

    func makeCoordinator() -> MapViewCoordinator {
        MapViewCoordinator(appState: appState)
    }

    func makeUIView(context: Context) -> MKMapView {
        let mapView = MKMapView()
        context.coordinator.mapView = mapView
        mapView.delegate = context.coordinator
        mapView.showsCompass = true
        mapView.showsScale = true

        let tap = UITapGestureRecognizer(
            target: context.coordinator,
            action: #selector(MapViewCoordinator.handleTap(_:))
        )
        mapView.addGestureRecognizer(tap)

        let longPress = UILongPressGestureRecognizer(
            target: context.coordinator,
            action: #selector(MapViewCoordinator.handleLongPress(_:))
        )
        longPress.minimumPressDuration = 0.5
        mapView.addGestureRecognizer(longPress)

        NotificationCenter.default.addObserver(
            context.coordinator,
            selector: #selector(MapViewCoordinator.handleFitAll(_:)),
            name: .fitAllRoutes,
            object: appState
        )
        NotificationCenter.default.addObserver(
            context.coordinator,
            selector: #selector(MapViewCoordinator.handleZoomToRoute(_:)),
            name: .zoomToRoute,
            object: nil
        )
        NotificationCenter.default.addObserver(
            context.coordinator,
            selector: #selector(MapViewCoordinator.handleZoomToRoutes(_:)),
            name: .zoomToRoutes,
            object: nil
        )
        NotificationCenter.default.addObserver(
            context.coordinator,
            selector: #selector(MapViewCoordinator.handleZoomToUserLocation),
            name: .zoomToUserLocation,
            object: appState
        )
        return mapView
    }

    func updateUIView(_ mapView: MKMapView, context: Context) {
        let coord = context.coordinator
        _ = recorder.isRecording   // observed: drives recording-mode sync below
        coord.applyLayer(mapLayer, on: mapView)

        // When "visible on map" filter is turned on, seed the bbox immediately
        if appState.showOnlyVisibleRoutes != coord.lastShowOnlyVisible {
            coord.lastShowOnlyVisible = appState.showOnlyVisibleRoutes
            if appState.showOnlyVisibleRoutes {
                let r = mapView.region
                appState.visibleBBox = RouteBoundingBox(
                    minLat: r.center.latitude  - r.span.latitudeDelta  / 2,
                    maxLat: r.center.latitude  + r.span.latitudeDelta  / 2,
                    minLon: r.center.longitude - r.span.longitudeDelta / 2,
                    maxLon: r.center.longitude + r.span.longitudeDelta / 2
                )
            }
        }

        let overlaysChanged = appState.routesVersion != coord.lastRoutesVersion
                           || appState.filterVersion != coord.lastFilterVersion
        if overlaysChanged {
            coord.syncOverlays(on: mapView)
        }
        if overlaysChanged
            || appState.selectedRouteIds != coord.lastSelectedIds
            || appState.hoveredRouteId != coord.lastHoveredId {
            coord.updateActiveState(on: mapView)
        }
        coord.syncRecording(on: mapView)
    }
}
#endif
