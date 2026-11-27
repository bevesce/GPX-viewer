import Foundation
#if os(macOS)
import AppKit
#endif
import Combine

class AppState: ObservableObject {
    @Published var routes: [GPXRoute] = [] { didSet { routesDidChange() } }
    @Published var selectedRouteIds: Set<UUID> = []
    @Published var hoveredRouteId: UUID? = nil
    @Published var loadingProgress: Double? = nil  // nil = idle, 0–1 = loading
    @Published var distanceFilterLow: Double = 0 {
        didSet { if distanceFilterLow != oldValue { recomputeFilter() } }
    }
    @Published var distanceFilterHigh: Double = 0 {
        didSet { if distanceFilterHigh != oldValue { recomputeFilter() } }
    }
    @Published var showOnlyVisibleRoutes = false
    @Published var visibleBBox: RouteBoundingBox? = nil
    #if !os(macOS)
    @Published var longPressedRoute: GPXRoute? = nil
    #endif

    // Derived state, recomputed only when routes or the distance filter change — these used
    // to be computed properties evaluated on every SwiftUI update and every mouse move.
    private(set) var maxRouteDistance: Double = 0
    /// Routes sorted newest first (list order).
    private(set) var sortedRoutes: [GPXRoute] = []
    private(set) var filteredRouteIds: Set<UUID> = []
    /// Bumped whenever `routes` changes; lets the map skip O(n) array comparisons.
    private(set) var routesVersion = 0
    /// Bumped whenever `filteredRouteIds` actually changes.
    private(set) var filterVersion = 0

    private func routesDidChange() {
        routesVersion &+= 1
        let oldMax = maxRouteDistance
        let wasFiltered = oldMax > 0 && (distanceFilterLow > 1 || distanceFilterHigh < oldMax - 1)
        maxRouteDistance = routes.map(\.totalDistance).max() ?? 0
        // Keep the upper bound pinned to the longest route unless the user narrowed it.
        // (Used to live in RouteListView.onChange, so the map showed nothing until the
        // list had rendered.) Assigning here triggers recomputeFilter via didSet.
        if maxRouteDistance > 0 && (distanceFilterHigh < 1 || (!wasFiltered && maxRouteDistance != distanceFilterHigh)) {
            distanceFilterHigh = maxRouteDistance
        }
        sortedRoutes = routes.sorted { lhs, rhs in
            switch (lhs.startTime, rhs.startTime) {
            case (let a?, let b?): return a > b
            case (nil, _?): return false
            case (_?, nil): return true
            case (nil, nil): return false
            }
        }
        recomputeFilter()
    }

    private func recomputeFilter() {
        let maxDist = maxRouteDistance
        let newIds: Set<UUID>
        if maxDist > 0, distanceFilterLow > 1 || distanceFilterHigh < maxDist - 1 {
            newIds = Set(routes.lazy.filter {
                $0.totalDistance >= self.distanceFilterLow && $0.totalDistance <= self.distanceFilterHigh
            }.map(\.id))
        } else {
            newIds = Set(routes.map(\.id))
        }
        if newIds != filteredRouteIds {
            filteredRouteIds = newIds
            filterVersion &+= 1
        }
    }

    #if !os(macOS)
    @Published var showingFilePicker = false
    #endif

    // Anchor for shift-click range selection — not published (no re-render needed)
    var lastClickedRouteId: UUID? = nil
    // URLs currently being parsed (main-thread only) — prevents duplicates when loadURLs is called twice before the first finishes
    private var loadingURLs: Set<URL> = []

    private let loadQueue = DispatchQueue(label: "gpx.load", qos: .userInitiated)
    #if !os(macOS)
    // macOS session is stored in "savedSessionTabs" ([[String]]) by persistRouteURLs()
    // iOS uses per-file security-scoped bookmarks plus per-folder bookmarks
    private static let savedBookmarksKey = "savedRouteBookmarks"
    private static let savedFolderBookmarksKey = "savedFolderBookmarks"
    @Published var showingFolderPicker = false
    #endif

    // Only the first AppState ever created restores routes from UserDefaults.
    // Subsequent instances (new tabs) start empty unless given pending routes.
    static var firstInstanceCreated = false

    // Set to true when the instance is pre-loaded with routes (new tab from selection).
    // ContentView reads this once on appear to trigger a fit, then clears it.
    var fitOnAppear = false

    init() {
        AppStateRegistry.shared.register(self)

        // Path 1: new tab opened from selection (routes already parsed)
        if let pending = PendingTabRoutes.shared.dequeue() {
            routes = pending
            routesDidChange()   // didSet doesn't fire for assignments inside init
            fitOnAppear = true
            return
        }

        // Path 2: session restore for non-first tab
        if let pendingURLs = PendingTabRoutes.shared.dequeueURLs() {
            loadURLs(pendingURLs)
            fitOnAppear = true
            return
        }

        guard !AppState.firstInstanceCreated else { return }
        AppState.firstInstanceCreated = true

        #if os(macOS)
        // If launched via "Open With", load those files instead of restoring session
        if AppLaunchState.shared.openedWithFiles {
            let urls = AppLaunchState.shared.filesToOpen
            AppLaunchState.shared.filesToOpen = []
            if !urls.isEmpty { loadURLs(urls) }
            return
        }
        // Restore saved session: first tab loads directly; remaining tabs are enqueued
        if let tabArrays = UserDefaults.standard.array(forKey: "savedSessionTabs") as? [[String]] {
            let allTabURLs = tabArrays.map { $0.compactMap { URL(string: $0) } }
            if let firstTab = allTabURLs.first, !firstTab.isEmpty {
                loadURLs(firstTab)
            }
            for tab in allTabURLs.dropFirst() where !tab.isEmpty {
                PendingTabRoutes.shared.enqueueURLs(tab)
            }
        }
        #else
        func resolveBookmarks(key: String) -> [URL] {
            (UserDefaults.standard.array(forKey: key) as? [Data] ?? []).compactMap { data -> URL? in
                var isStale = false
                return try? URL(resolvingBookmarkData: data, options: .withoutUI, relativeTo: nil, bookmarkDataIsStale: &isStale)
            }
        }
        // Load folder URLs first so their files appear before individually-opened files;
        // loadURLs deduplicates by URL so overlap between the two lists is handled correctly.
        let allURLs = resolveBookmarks(key: Self.savedFolderBookmarksKey)
                    + resolveBookmarks(key: Self.savedBookmarksKey)
        if !allURLs.isEmpty { loadURLs(allURLs) }
        #endif
    }

    deinit {
        AppStateRegistry.shared.unregister(self)
    }

    #if !os(macOS)
    func loadFolder(_ url: URL) {
        // Persist a security-scoped bookmark for the folder so it survives app restarts.
        _ = url.startAccessingSecurityScopedResource()
        if let bookmark = try? url.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil) {
            var saved = UserDefaults.standard.array(forKey: Self.savedFolderBookmarksKey) as? [Data] ?? []
            saved.append(bookmark)
            UserDefaults.standard.set(saved, forKey: Self.savedFolderBookmarksKey)
        }
        url.stopAccessingSecurityScopedResource()
        loadURLs([url])
    }
    #endif

    #if os(macOS)
    private func persistRouteURLs() {
        // Save the full session (all tabs) so every write is complete
        let allTabs = AppStateRegistry.shared.states.map { state in
            state.routes.map { $0.fileURL.absoluteString }
        }
        UserDefaults.standard.set(allTabs, forKey: "savedSessionTabs")
    }
    #else
    private func persistRouteBookmarks() {
        // Creating bookmark data involves file I/O — do it off the main thread
        let routesToSave = routes
        DispatchQueue.global(qos: .utility).async {
            let bookmarks = routesToSave.compactMap { route -> Data? in
                _ = route.fileURL.startAccessingSecurityScopedResource()
                defer { route.fileURL.stopAccessingSecurityScopedResource() }
                return try? route.fileURL.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil)
            }
            UserDefaults.standard.set(bookmarks, forKey: Self.savedBookmarksKey)
        }
    }
    #endif

    /// Loads GPX files/folders. When `completion` is given it receives the newly loaded
    /// routes and the automatic fit-all is skipped.
    func loadURLs(_ urls: [URL], completion: (([GPXRoute]) -> Void)? = nil) {
        // Snapshot on main thread before going to background; include URLs already in-flight
        let existingURLs = Set(routes.map { $0.fileURL }).union(loadingURLs)
        let initialColorIndex = routes.count

        // Show indicator immediately — directory scanning (especially iCloud) can be slow
        loadingProgress = 0.0

        loadQueue.async { [weak self] in
            guard let self else { return }

            #if !os(macOS)
            // Start security-scoped access before any file system operations — required for
            // iCloud Drive files, which live outside the app sandbox.
            for url in urls { _ = url.startAccessingSecurityScopedResource() }
            defer { urls.forEach { $0.stopAccessingSecurityScopedResource() } }
            #endif

            // Collect all GPX file URLs
            var allURLs: [URL] = []
            for url in urls {
                var isDir: ObjCBool = false
                guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else { continue }
                if isDir.boolValue {
                    if let contents = try? FileManager.default.contentsOfDirectory(
                        at: url,
                        includingPropertiesForKeys: [.isDirectoryKey],
                        options: [.skipsHiddenFiles]
                    ) {
                        allURLs += contents
                            .filter { $0.pathExtension.lowercased() == "gpx" }
                            .sorted { $0.lastPathComponent < $1.lastPathComponent }
                    }
                } else if url.pathExtension.lowercased() == "gpx" {
                    allURLs.append(url)
                }
            }

            // Deduplicate within the batch — folder expansion + individual file bookmarks
            // can produce the same URL multiple times in a single loadURLs call.
            var seenInBatch = Set<URL>()
            allURLs = allURLs.filter { seenInBatch.insert($0).inserted }

            let newURLs = allURLs.filter { !existingURLs.contains($0) }
            guard !newURLs.isEmpty else {
                DispatchQueue.main.async { [weak self] in
                    self?.loadingProgress = nil
                    completion?([])
                }
                return
            }

            // Track these URLs as in-flight on the main thread so a second loadURLs call
            // that arrives before the first finishes won't enqueue them again
            DispatchQueue.main.sync { [weak self] in self?.loadingURLs.formUnion(newURLs) }

            let totalCount = newURLs.count

            // Parse all files concurrently; results keyed by original index to preserve order
            var results = [Int: GPXRoute]()
            var completed = 0
            var lastReportedFraction = 0.0
            let lock = NSLock()

            DispatchQueue.concurrentPerform(iterations: totalCount) { i in
                let url = newURLs[i]
                var route: GPXRoute? = nil
                if let parsed = GPXParser.cachedParse(url: url) {
                    route = GPXRoute(
                        fileName: url.deletingPathExtension().lastPathComponent,
                        coordinates: parsed.coordinates,
                        simplified: parsed.simplified,
                        colorIndex: initialColorIndex + i,
                        fileURL: url,
                        startTime: parsed.startTime,
                        endTime: parsed.endTime,
                        totalDistance: parsed.totalDistance
                    )
                }

                lock.lock()
                if let route { results[i] = route }
                completed += 1
                let fraction = Double(completed) / Double(totalCount)
                // Report progress at most every 5% to avoid flooding the main queue
                let shouldReport = fraction - lastReportedFraction >= 0.05 || completed == totalCount
                if shouldReport { lastReportedFraction = fraction }
                lock.unlock()

                if shouldReport {
                    let f = fraction
                    DispatchQueue.main.async { [weak self] in self?.loadingProgress = f }
                }
            }

            // Collect routes in original URL order
            let ordered = (0..<totalCount).compactMap { results[$0] }

            // Single main-thread append: one SwiftUI update and one map overlay rebuild,
            // instead of N/40 rebuilds of every color group while the batches trickle in.
            let loadedURLs = newURLs
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                let existing = Set(self.routes.map(\.fileURL))
                var seenURLs = existing
                let fresh = ordered.filter { seenURLs.insert($0.fileURL).inserted }
                // Deduplicate routes array — heals state that was corrupted by the
                // folder-bookmark + file-bookmark double-loading bug on previous runs.
                if existing.count != self.routes.count {
                    var seen = Set<URL>()
                    self.routes = self.routes.filter { seen.insert($0.fileURL).inserted } + fresh
                } else if !fresh.isEmpty {
                    self.routes.append(contentsOf: fresh)
                }
                self.loadingProgress = nil
                self.loadingURLs.subtract(loadedURLs)
                #if os(macOS)
                self.persistRouteURLs()
                #else
                self.persistRouteBookmarks()
                #endif
                if let completion {
                    completion(fresh)
                } else {
                    NotificationCenter.default.post(name: .fitAllRoutes, object: self,
                                                    userInfo: [Notification.automaticFitKey: true])
                }
            }
        }
    }

    func removeRoute(id: UUID) {
        routes.removeAll { $0.id == id }
        selectedRouteIds.remove(id)
        if lastClickedRouteId == id { lastClickedRouteId = nil }
        if hoveredRouteId == id { hoveredRouteId = nil }
        #if os(macOS)
        persistRouteURLs()
        #else
        persistRouteBookmarks()
        #endif
    }

    func removeAllRoutes() {
        routes = []
        selectedRouteIds = []
        lastClickedRouteId = nil
        hoveredRouteId = nil
        #if os(macOS)
        persistRouteURLs()
        #else
        persistRouteBookmarks()
        #endif
    }

    func removeSelectedRoutes() {
        let ids = selectedRouteIds
        routes.removeAll { ids.contains($0.id) }
        selectedRouteIds = []
        lastClickedRouteId = nil
        if let h = hoveredRouteId, ids.contains(h) { hoveredRouteId = nil }
        #if os(macOS)
        persistRouteURLs()
        #else
        persistRouteBookmarks()
        #endif
    }

    #if os(macOS)
    func handleListTap(route: GPXRoute, modifiers: NSEvent.ModifierFlags, visibleRoutes: [GPXRoute]) {
        if modifiers.contains(.shift) {
            guard let anchor = lastClickedRouteId,
                  let anchorIdx = visibleRoutes.firstIndex(where: { $0.id == anchor }),
                  let currentIdx = visibleRoutes.firstIndex(where: { $0.id == route.id }) else {
                selectedRouteIds = [route.id]
                lastClickedRouteId = route.id
                return
            }
            let lo = min(anchorIdx, currentIdx)
            let hi = max(anchorIdx, currentIdx)
            selectedRouteIds = Set(visibleRoutes[lo...hi].map { $0.id })
            // Don't update lastClickedRouteId on shift-click
        } else if modifiers.contains(.command) {
            if selectedRouteIds.contains(route.id) {
                selectedRouteIds.remove(route.id)
            } else {
                selectedRouteIds.insert(route.id)
            }
            lastClickedRouteId = route.id
        } else {
            // Plain click: select only this route, or deselect if it's the only one selected
            if selectedRouteIds == [route.id] {
                selectedRouteIds = []
                lastClickedRouteId = nil  // no anchor when nothing is selected
            } else {
                selectedRouteIds = [route.id]
                lastClickedRouteId = route.id
            }
        }
    }
    #else
    func handleListTap(route: GPXRoute, visibleRoutes: [GPXRoute]) {
        if selectedRouteIds == [route.id] {
            selectedRouteIds = []
        } else {
            selectedRouteIds = [route.id]
        }
        lastClickedRouteId = route.id
    }
    #endif

    #if os(macOS)
    func renameRoute(id: UUID, newName: String) throws {
        guard let idx = routes.firstIndex(where: { $0.id == id }) else { return }
        let route = routes[idx]
        let newURL = route.fileURL
            .deletingLastPathComponent()
            .appendingPathComponent(newName)
            .appendingPathExtension(route.fileURL.pathExtension)
        try FileManager.default.moveItem(at: route.fileURL, to: newURL)
        routes[idx].fileName = newName
        routes[idx].fileURL = newURL
        persistRouteURLs()
    }
    #endif

    func openFilePicker() {
        #if os(macOS)
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.title = "Open"
        panel.message = "Select GPX files or a folder containing GPX files"
        if panel.runModal() == .OK {
            loadURLs(panel.urls)
        }
        #else
        showingFilePicker = true
        #endif
    }
}

/// Passes a set of routes from "Open Selected in New Tab" to the next AppState init.
/// Also holds URL sets for session restore of non-first tabs.
/// All access is on the main thread (UI actions → window creation), so no locking needed.
class PendingTabRoutes {
    static let shared = PendingTabRoutes()
    private var routeQueue: [[GPXRoute]] = []
    private var urlQueue: [[URL]] = []

    func enqueue(_ routes: [GPXRoute]) { routeQueue.append(routes) }
    func dequeue() -> [GPXRoute]? { routeQueue.isEmpty ? nil : routeQueue.removeFirst() }

    func enqueueURLs(_ urls: [URL]) { urlQueue.append(urls) }
    func dequeueURLs() -> [URL]? { urlQueue.isEmpty ? nil : urlQueue.removeFirst() }

    var pendingURLTabCount: Int { urlQueue.count }
}

/// Tracks all live AppState instances in creation order (main-thread only).
class AppStateRegistry {
    static let shared = AppStateRegistry()
    private(set) var states: [AppState] = []

    func register(_ state: AppState) { states.append(state) }
    func unregister(_ state: AppState) { states.removeAll { $0 === state } }
}

#if os(macOS)
/// Set by AppDelegate before any AppState is created when launched via "Open With".
class AppLaunchState {
    static let shared = AppLaunchState()
    var openedWithFiles = false
    var filesToOpen: [URL] = []
}
#endif
