#if os(iOS)
import Foundation
import CoreLocation
import MapKit
import Combine

/// Records the user's walk on iOS.
///
/// Durability: every accepted location is appended to a journal file in Application Support
/// the moment it arrives (a `write(2)` survives app crashes and jetsam kills). The journal's
/// presence means "a recording is in progress": on the next launch — by the user, or by the
/// system relaunching the app in the background for location — `restoreIfNeeded()` reloads the
/// points and resumes recording in a new track segment.
///
/// Background: `CLBackgroundActivitySession` + `CLLocationUpdate.liveUpdates` keep updates
/// flowing with the screen locked under "When In Use" authorization, and let iOS relaunch the
/// app to continue if it was terminated by the system (not after a user force-quit).
/// Main-thread only.
final class RouteRecorder: ObservableObject {
    static let shared = RouteRecorder()

    struct Point {
        let latitude: Double
        let longitude: Double
        let elevation: Double?
        let time: Date
    }

    @Published private(set) var isRecording = false
    @Published private(set) var startDate: Date?
    @Published private(set) var distance: Double = 0   // metres, excluding gaps between segments
    @Published private(set) var pointCount = 0
    @Published var followsUser = true
    @Published private(set) var statusMessage: String?

    /// Recorded points for the map; mutated in place as points arrive.
    let track = RecordedTrack()
    /// Emits after the track changed (point added, reset, or cleared).
    let trackChanged = PassthroughSubject<Void, Never>()

    private var segments: [[Point]] = []
    private var journal: FileHandle?
    private var updatesTask: Task<Void, Never>?
    private var backgroundSession: CLBackgroundActivitySession?
    private var serviceSession: CLServiceSession?
    private var lastLocation: CLLocation?

    // MARK: Drift filtering
    // 1. Fixes worse than `maxAccuracy` are dropped.
    // 2. Fixes are dropped while Core Location reports the device as stationary.
    // 3. Minimum step adapts to accuracy: max(minStep, accuracyStepFactor × accuracy),
    //    so a poor fix can't add zigzag smaller than its own error.
    // 4. Speed gate: a fix implying a speed above the limit is treated as a spike. The limit
    //    is the largest of `maxSpeed`, 1.5× the GPS Doppler speed (when valid), and
    //    2× the median speed over the last `recentSpeedWindow` kept steps + `speedMargin`
    //    — so it stays strict on foot and opens up within seconds on a bike or in a car,
    //    even when the GPS doesn't report speed. After `speedRejectLimit` consecutive
    //    rejections the movement is accepted as real anyway.
    // Rejected fixes are still written to the journal as "R" lines (ignored on restore),
    // so raw data is available for tuning or a later save-time cleanup.
    private let maxAccuracy: CLLocationAccuracy = 30
    private let minStep: CLLocationDistance = 3
    private let accuracyStepFactor = 0.5
    private let maxSpeed: CLLocationSpeed = 10          // m/s, comfortably above running pace
    private let speedRejectLimit = 5
    private let recentSpeedWindow = 10
    private let speedMargin: CLLocationSpeed = 3
    private var consecutiveSpeedRejects = 0
    /// Speeds (m/s) of the most recent kept steps, oldest first.
    private var recentSpeeds: [CLLocationSpeed] = []

    private static let directory: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Recording", isDirectory: true)
    }()
    private static let journalURL = directory.appendingPathComponent("current.track")

    private init() {}

    // MARK: Lifecycle

    /// Call at app launch. Resumes an interrupted recording if a journal exists.
    func restoreIfNeeded() {
        guard !isRecording,
              let data = try? Data(contentsOf: Self.journalURL),
              let text = String(data: data, encoding: .utf8)
        else { return }

        var start: Date?
        var segs: [[Point]] = []
        // Only complete lines — a crash mid-write can leave a partial last line
        var lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        if !text.hasSuffix("\n") { lines.removeLast() }

        for line in lines {
            let f = line.split(separator: " ")
            guard let tag = f.first else { continue }
            switch tag {
            case "B":
                if f.count >= 2, let t = Double(f[1]) { start = Date(timeIntervalSince1970: t) }
            case "S":
                segs.append([])
            case "P":
                guard f.count >= 5,
                      let lat = Double(f[1]), let lon = Double(f[2]),
                      let t = Double(f[4]) else { continue }
                if segs.isEmpty { segs.append([]) }
                segs[segs.count - 1].append(Point(latitude: lat, longitude: lon,
                                                  elevation: f[3] == "-" ? nil : Double(f[3]),
                                                  time: Date(timeIntervalSince1970: t)))
            default:
                continue
            }
        }

        segments = segs.filter { !$0.isEmpty }
        startDate = start ?? segments.first?.first?.time ?? Date()
        recomputeStats()
        track.reset(segments.map { $0.map { CLLocationCoordinate2D(latitude: $0.latitude, longitude: $0.longitude) } })

        guard openJournal() else { return }
        // The app was not running for a while — start a new segment so the gap isn't drawn as a line
        writeJournal("S\n")
        segments.append([])
        track.startSegment()
        lastLocation = nil
        recentSpeeds = []

        isRecording = true
        followsUser = true
        trackChanged.send(())
        startLocationUpdates()
    }

    func start() {
        guard !isRecording else { return }
        try? FileManager.default.createDirectory(at: Self.directory, withIntermediateDirectories: true)
        let now = Date()
        let header = "B \(now.timeIntervalSince1970)\nS\n"
        // Must stay writable while the phone is locked (background recording)
        guard FileManager.default.createFile(
            atPath: Self.journalURL.path,
            contents: Data(header.utf8),
            attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
        ), openJournal() else {
            statusMessage = "Couldn't create recording file"
            return
        }

        segments = [[]]
        startDate = now
        distance = 0
        pointCount = 0
        lastLocation = nil
        consecutiveSpeedRejects = 0
        recentSpeeds = []
        statusMessage = nil
        track.reset([[]])
        isRecording = true
        followsUser = true
        trackChanged.send(())
        startLocationUpdates()
    }

    /// Stops recording, writes the GPX file to the app's Documents folder and removes the journal.
    /// Returns the written file's URL.
    func finishAndSave(name: String) throws -> URL {
        // If writing fails, recording simply continues and nothing is lost
        let url = try writeGPX(name: name)
        stopLocationUpdates()
        // Only drop the journal once the GPX is safely on disk
        clearRecording()
        return url
    }

    func discard() {
        stopLocationUpdates()
        clearRecording()
    }

    /// File name that `finishAndSave(name:)` would use (without collision suffix).
    func proposedFileName(name: String) -> String {
        Self.fileName(start: startDate ?? Date(), name: name)
    }

    // MARK: Location

    private func startLocationUpdates() {
        updatesTask?.cancel()
        backgroundSession = CLBackgroundActivitySession()
        serviceSession = CLServiceSession(authorization: .whenInUse)
        updatesTask = Task { @MainActor [weak self] in
            do {
                for try await update in CLLocationUpdate.liveUpdates(.fitness) {
                    guard let self, !Task.isCancelled else { break }
                    self.handle(update)
                }
            } catch {
                self?.statusMessage = "Location updates stopped"
            }
        }
    }

    private func stopLocationUpdates() {
        updatesTask?.cancel()
        updatesTask = nil
        backgroundSession?.invalidate()
        backgroundSession = nil
        serviceSession?.invalidate()
        serviceSession = nil
    }

    private func handle(_ update: CLLocationUpdate) {
        if update.authorizationDenied || update.authorizationDeniedGlobally {
            statusMessage = "Location access denied"
        } else if update.authorizationRestricted {
            statusMessage = "Location access restricted"
        } else if update.accuracyLimited {
            statusMessage = "Precise location is off"
        } else if update.locationUnavailable {
            statusMessage = "Waiting for GPS…"
        } else if update.location != nil {
            statusMessage = nil
        }

        guard let loc = update.location,
              abs(loc.timestamp.timeIntervalSinceNow) < 60
        else { return }

        if let reason = rejectionReason(for: loc, stationary: update.stationary) {
            logRejected(loc, reason: reason)
            return
        }

        if let last = lastLocation {
            let step = loc.distance(from: last)
            distance += step
            let dt = loc.timestamp.timeIntervalSince(last.timestamp)
            if dt > 0 {
                recentSpeeds.append(step / dt)
                if recentSpeeds.count > recentSpeedWindow { recentSpeeds.removeFirst() }
            }
        }
        lastLocation = loc
        consecutiveSpeedRejects = 0

        let point = Point(latitude: loc.coordinate.latitude,
                          longitude: loc.coordinate.longitude,
                          elevation: loc.verticalAccuracy > 0 ? loc.altitude : nil,
                          time: loc.timestamp)
        if segments.isEmpty { segments.append([]) }
        segments[segments.count - 1].append(point)
        pointCount += 1

        let ele = point.elevation.map { String(format: "%.1f", $0) } ?? "-"
        writeJournal(String(format: "P %.7f %.7f ", point.latitude, point.longitude)
                     + ele + " \(point.time.timeIntervalSince1970)\n")

        track.append(loc.coordinate)
        trackChanged.send(())
    }

    /// Returns why a fix should be dropped, or nil to keep it.
    private func rejectionReason(for loc: CLLocation, stationary: Bool) -> String? {
        let acc = loc.horizontalAccuracy
        guard acc >= 0, acc <= maxAccuracy else { return "acc" }
        guard let last = lastLocation else { return nil }   // first fix of a segment
        if stationary { return "stat" }

        let step = loc.distance(from: last)
        if step < max(minStep, accuracyStepFactor * acc) { return "step" }

        let dt = loc.timestamp.timeIntervalSince(last.timestamp)
        if dt > 0 {
            // Give the fix the benefit of its own error radius before judging the speed
            let impliedSpeed = max(0, step - acc) / dt
            var limit = maxSpeed
            if loc.speed >= 0, loc.speedAccuracy >= 0 { limit = max(limit, loc.speed * 1.5) }
            if !recentSpeeds.isEmpty {
                let sorted = recentSpeeds.sorted()
                let median = sorted[sorted.count / 2]
                limit = max(limit, 2 * median + speedMargin)
            }
            if impliedSpeed > limit {
                consecutiveSpeedRejects += 1
                if consecutiveSpeedRejects < speedRejectLimit { return "speed" }
                // Sustained: this is real movement, not a spike
            }
        }
        return nil
    }

    private func logRejected(_ loc: CLLocation, reason: String) {
        let ele = loc.verticalAccuracy > 0 ? String(format: "%.1f", loc.altitude) : "-"
        writeJournal(String(format: "R %.7f %.7f ", loc.coordinate.latitude, loc.coordinate.longitude)
                     + ele + " \(loc.timestamp.timeIntervalSince1970) "
                     + String(format: "%.1f ", loc.horizontalAccuracy) + reason + "\n")
    }

    // MARK: Journal

    private func openJournal() -> Bool {
        journal?.closeFile()
        guard let handle = try? FileHandle(forWritingTo: Self.journalURL) else { return false }
        _ = try? handle.seekToEnd()
        journal = handle
        return true
    }

    private func writeJournal(_ line: String) {
        try? journal?.write(contentsOf: Data(line.utf8))
    }

    private func clearRecording() {
        try? journal?.close()
        journal = nil
        try? FileManager.default.removeItem(at: Self.journalURL)
        segments = []
        track.reset([])
        isRecording = false
        startDate = nil
        distance = 0
        pointCount = 0
        lastLocation = nil
        consecutiveSpeedRejects = 0
        recentSpeeds = []
        statusMessage = nil
        trackChanged.send(())
    }

    private func recomputeStats() {
        var d = 0.0
        for seg in segments {
            for (a, b) in zip(seg, seg.dropFirst()) {
                d += CLLocation(latitude: a.latitude, longitude: a.longitude)
                    .distance(from: CLLocation(latitude: b.latitude, longitude: b.longitude))
            }
        }
        distance = d
        pointCount = segments.reduce(0) { $0 + $1.count }
    }

    // MARK: GPX export

    private static func fileName(start: Date, name: String) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd-HH-mm"
        let cleaned = sanitized(name)
        return f.string(from: start) + (cleaned.isEmpty ? "" : " " + cleaned) + ".gpx"
    }

    private static func sanitized(_ name: String) -> String {
        let bad = CharacterSet(charactersIn: "/\\:?%*|\"<>").union(.newlines).union(.controlCharacters)
        return name.components(separatedBy: bad).joined(separator: "-")
            .trimmingCharacters(in: .whitespaces)
    }

    private func writeGPX(name: String) throws -> URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let start = startDate ?? Date()
        let fileName = Self.fileName(start: start, name: name)
        let stem = (fileName as NSString).deletingPathExtension
        var url = docs.appendingPathComponent(fileName)
        var n = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = docs.appendingPathComponent("\(stem) \(n).gpx")
            n += 1
        }

        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]
        let title = xmlEscape(url.deletingPathExtension().lastPathComponent)

        var gpx = """
        <?xml version="1.0" encoding="UTF-8"?>
        <gpx version="1.1" creator="Gpxex" xmlns="http://www.topografix.com/GPX/1/1">
          <metadata><name>\(title)</name><time>\(iso.string(from: start))</time></metadata>
          <trk>
            <name>\(title)</name>

        """
        for seg in segments where !seg.isEmpty {
            gpx += "    <trkseg>\n"
            for p in seg {
                gpx += String(format: "      <trkpt lat=\"%.7f\" lon=\"%.7f\">", p.latitude, p.longitude)
                if let e = p.elevation { gpx += String(format: "<ele>%.1f</ele>", e) }
                gpx += "<time>\(iso.string(from: p.time))</time></trkpt>\n"
            }
            gpx += "    </trkseg>\n"
        }
        gpx += "  </trk>\n</gpx>\n"

        try Data(gpx.utf8).write(to: url, options: .atomic)
        return url
    }

    private func xmlEscape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }
}
#endif
