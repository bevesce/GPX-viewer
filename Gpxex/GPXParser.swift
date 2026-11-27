import Foundation
import CoreLocation

struct ParsedGPX {
    let coordinates: [CLLocationCoordinate2D]
    let simplified: [CLLocationCoordinate2D]
    let startTime: Date?
    let endTime: Date?
    let totalDistance: Double  // metres
}

class GPXParser: NSObject, XMLParserDelegate {
    private var coordinates: [CLLocationCoordinate2D] = []
    private var firstTime: Date?
    private var lastTime: Date?

    private var isInTrackPoint = false
    private var isInTime = false
    private var timeBuffer = ""

    private static let isoFull: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private static let isoBasic: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    // MARK: - Public API

    /// Parse with cache: returns a cached result if the source file is unchanged,
    /// otherwise parses from scratch and writes a new cache entry.
    static func cachedParse(url: URL) -> ParsedGPX? {
        guard let modDate = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?
                .contentModificationDate
        else { return parse(url: url) }

        let cachePath = cacheDir.appendingPathComponent(cacheKey(for: url) + ".cache")

        if let cached = readCache(at: cachePath, expectedModDate: modDate) {
            return cached
        }

        guard let result = parse(url: url) else { return nil }
        writeCache(result, to: cachePath, modDate: modDate)
        return result
    }

    static func parse(url: URL) -> ParsedGPX? {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }

        // Fast byte scanner first; fall back to XMLParser for anything it can't read
        // (e.g. UTF-16 files, unusual markup).
        var scan = FastScanResult()
        data.withUnsafeBytes { scan = fastScan($0) }
        var coordinates = scan.coordinates
        var startTime = scan.firstTime.flatMap(parseDate)
        var endTime = scan.lastTime.flatMap(parseDate)

        if coordinates.isEmpty {
            let instance = GPXParser()
            let xmlParser = XMLParser(data: data)
            xmlParser.delegate = instance
            guard xmlParser.parse(), !instance.coordinates.isEmpty else { return nil }
            coordinates = instance.coordinates
            startTime = instance.firstTime
            endTime = instance.lastTime
        }

        // Reuse the previous CLLocation — one allocation per point instead of two
        var dist = 0.0
        var prev = CLLocation(latitude: coordinates[0].latitude, longitude: coordinates[0].longitude)
        for c in coordinates.dropFirst() {
            let loc = CLLocation(latitude: c.latitude, longitude: c.longitude)
            dist += prev.distance(from: loc)
            prev = loc
        }

        let simplified = douglasPeucker(coordinates, tolerance: 0.0001,
                                        x: { $0.longitude }, y: { $0.latitude })

        return ParsedGPX(
            coordinates: coordinates,
            simplified: simplified,
            startTime: startTime,
            endTime: endTime,
            totalDistance: dist
        )
    }

    private static func parseDate(_ raw: String) -> Date? {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return isoFull.date(from: s) ?? isoBasic.date(from: s)
    }

    // MARK: - Fast scanner

    private struct FastScanResult {
        var coordinates: [CLLocationCoordinate2D] = []
        var firstTime: String?
        var lastTime: String?
    }

    /// Minimal GPX scanner: extracts lat/lon of <trkpt>/<rtept> (any namespace prefix)
    /// and the raw text of the first and last <time> inside a point. Only two dates are
    /// ever parsed per file, which is where most XMLParser time used to go.
    private static func fastScan(_ buf: UnsafeRawBufferPointer) -> FastScanResult {
        var result = FastScanResult()
        guard let base = buf.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return result }
        let n = buf.count
        var i = 0
        var inPoint = false
        var pendingFirstTime = true
        var lastTimeRange: Range<Int>? = nil

        @inline(__always) func isSpace(_ c: UInt8) -> Bool { c == 0x20 || c == 0x09 || c == 0x0A || c == 0x0D }
        @inline(__always) func string(_ r: Range<Int>) -> String {
            String(decoding: UnsafeBufferPointer(start: base + r.lowerBound, count: r.count), as: UTF8.self)
        }
        /// Advances past the next occurrence of `pattern`; returns false if not found.
        func skip(past pattern: [UInt8]) -> Bool {
            let m = pattern.count
            while i + m <= n {
                if base[i] == pattern[0] {
                    var k = 1
                    while k < m && base[i + k] == pattern[k] { k += 1 }
                    if k == m { i += m; return true }
                }
                i += 1
            }
            i = n
            return false
        }
        /// Local-name equality ignoring any "prefix:".
        func localNameEquals(_ r: Range<Int>, _ name: StaticString) -> Bool {
            var start = r.lowerBound
            for k in r where base[k] == 0x3A { start = k + 1 }   // ':'
            let len = r.upperBound - start
            guard len == name.utf8CodeUnitCount else { return false }
            let p = name.utf8Start
            for k in 0..<len where base[start + k] != p[k] { return false }
            return true
        }

        result.coordinates.reserveCapacity(max(16, n / 120))

        while i < n {
            // Find next '<'
            guard let lt = memchr(base + i, 0x3C, n - i) else { break }
            i = base.distance(to: UnsafeRawPointer(lt).assumingMemoryBound(to: UInt8.self)) + 1
            guard i < n else { break }

            let c = base[i]
            if c == 0x21 {  // '!'
                if i + 2 < n && base[i + 1] == 0x2D && base[i + 2] == 0x2D {
                    _ = skip(past: Array("-->".utf8))
                } else if i + 7 < n && base[i + 1] == 0x5B {   // "![CDATA["
                    _ = skip(past: Array("]]>".utf8))
                } else {
                    _ = skip(past: [0x3E])
                }
                continue
            }
            if c == 0x3F { _ = skip(past: Array("?>".utf8)); continue }   // '?'

            let closing = c == 0x2F   // '/'
            if closing { i += 1 }
            let nameStart = i
            while i < n, !isSpace(base[i]), base[i] != 0x3E, base[i] != 0x2F { i += 1 }
            let name = nameStart..<i

            if closing {
                if localNameEquals(name, "trkpt") || localNameEquals(name, "rtept") { inPoint = false }
                _ = skip(past: [0x3E])
                continue
            }

            let isPoint = localNameEquals(name, "trkpt") || localNameEquals(name, "rtept")
            var lat: Double? = nil, lon: Double? = nil
            var selfClosing = false

            // Walk attributes (respecting quotes) up to the end of the tag
            while i < n {
                let b = base[i]
                if b == 0x3E { i += 1; break }                                   // '>'
                if b == 0x2F { selfClosing = true; i += 1; continue }           // '/'
                if isSpace(b) { i += 1; continue }
                selfClosing = false
                let attrStart = i
                while i < n, base[i] != 0x3D, !isSpace(base[i]), base[i] != 0x3E, base[i] != 0x2F { i += 1 }
                let attr = attrStart..<i
                while i < n, isSpace(base[i]) { i += 1 }
                guard i < n, base[i] == 0x3D else { continue }                  // '='
                i += 1
                while i < n, isSpace(base[i]) { i += 1 }
                guard i < n, base[i] == 0x22 || base[i] == 0x27 else { continue }  // quote
                let quote = base[i]
                i += 1
                let valStart = i
                while i < n, base[i] != quote { i += 1 }
                let val = valStart..<i
                i += 1
                if isPoint {
                    if localNameEquals(attr, "lat") { lat = Double(string(val)) }
                    else if localNameEquals(attr, "lon") { lon = Double(string(val)) }
                }
            }

            if isPoint {
                if let lat, let lon {
                    result.coordinates.append(CLLocationCoordinate2D(latitude: lat, longitude: lon))
                }
                inPoint = !selfClosing
            } else if inPoint && !selfClosing && localNameEquals(name, "time") {
                let textStart = i
                guard let next = memchr(base + i, 0x3C, n - i) else { break }
                i = base.distance(to: UnsafeRawPointer(next).assumingMemoryBound(to: UInt8.self))
                if pendingFirstTime {
                    let s = string(textStart..<i)
                    if parseDate(s) != nil {
                        result.firstTime = s
                        pendingFirstTime = false
                    }
                }
                lastTimeRange = textStart..<i
            }
        }

        if let r = lastTimeRange { result.lastTime = string(r) }
        return result
    }

    // MARK: - Cache key

    /// Stable key from the full path (FNV-1a 64) so same-named files in different folders
    /// don't overwrite each other's cache entries.
    private static func cacheKey(for url: URL) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in url.standardizedFileURL.path.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x100000001b3
        }
        return url.lastPathComponent + "-" + String(hash, radix: 16)
    }

    // MARK: - Cache

    private static let cacheDir: URL = {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("Gpxex", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // One-time cleanup of entries keyed by file name only (pre path-hash keys)
        if let old = try? FileManager.default.contentsOfDirectory(atPath: dir.path) {
            for name in old where name.hasSuffix(".gpx.cache") {
                try? FileManager.default.removeItem(at: dir.appendingPathComponent(name))
            }
        }
        return dir
    }()

    // Binary cache format (little-endian):
    //   4 bytes  magic "GPXC"
    //   1 byte   version (1)
    //   8 bytes  modDate (Double, timeIntervalSinceReferenceDate)
    //   8 bytes  totalDistance (Double)
    //   1 byte   hasStartTime flag
    //   8 bytes  startTime if flag == 1
    //   1 byte   hasEndTime flag
    //   8 bytes  endTime if flag == 1
    //   4 bytes  simplified point count (UInt32)
    //   N×16     simplified CLLocationCoordinate2D (lat Double, lon Double)
    //   4 bytes  full point count (UInt32)
    //   N×16     full CLLocationCoordinate2D

    private static let magic: UInt32 = 0x43585047  // "GPXC" little-endian

    private static func writeCache(_ result: ParsedGPX, to path: URL, modDate: Date) {
        var data = Data()

        func appendValue<T>(_ value: T) {
            var v = value
            withUnsafeBytes(of: &v) { data.append(contentsOf: $0) }
        }

        appendValue(magic)
        appendValue(UInt8(1))  // version
        appendValue(modDate.timeIntervalSinceReferenceDate)
        appendValue(result.totalDistance)

        if let t = result.startTime {
            appendValue(UInt8(1))
            appendValue(t.timeIntervalSinceReferenceDate)
        } else {
            appendValue(UInt8(0))
        }
        if let t = result.endTime {
            appendValue(UInt8(1))
            appendValue(t.timeIntervalSinceReferenceDate)
        } else {
            appendValue(UInt8(0))
        }

        appendCoords(result.simplified, into: &data)
        appendCoords(result.coordinates, into: &data)

        try? data.write(to: path, options: .atomic)
    }

    private static func appendCoords(_ coords: [CLLocationCoordinate2D], into data: inout Data) {
        var count = UInt32(coords.count)
        withUnsafeBytes(of: &count) { data.append(contentsOf: $0) }
        coords.withUnsafeBytes { data.append(contentsOf: $0) }
    }

    private static func readCache(at path: URL, expectedModDate: Date) -> ParsedGPX? {
        guard let data = try? Data(contentsOf: path, options: .mappedIfSafe),
              data.count > 22
        else { return nil }

        var offset = 0

        func read<T: FixedWidthInteger>(_ type: T.Type) -> T? {
            let size = MemoryLayout<T>.size
            guard offset + size <= data.count else { return nil }
            let val = data[offset..<offset + size].withUnsafeBytes { $0.loadUnaligned(as: T.self) }
            offset += size
            return val
        }
        func readDouble() -> Double? {
            guard offset + 8 <= data.count else { return nil }
            let val = data[offset..<offset + 8].withUnsafeBytes { $0.loadUnaligned(as: Double.self) }
            offset += 8
            return val
        }
        func readOptionalDate() -> Date? {
            guard let flag = read(UInt8.self) else { return nil }
            guard flag == 1 else { return nil }
            guard let t = readDouble() else { return nil }
            return Date(timeIntervalSinceReferenceDate: t)
        }
        func readCoords() -> [CLLocationCoordinate2D]? {
            guard let count = read(UInt32.self) else { return nil }
            let byteCount = Int(count) * MemoryLayout<CLLocationCoordinate2D>.stride
            guard offset + byteCount <= data.count else { return nil }
            let coords = data[offset..<offset + byteCount].withUnsafeBytes {
                Array($0.bindMemory(to: CLLocationCoordinate2D.self))
            }
            offset += byteCount
            return coords
        }

        guard read(UInt32.self) == magic,
              read(UInt8.self) == 1,
              let storedInterval = readDouble(),
              Date(timeIntervalSinceReferenceDate: storedInterval) == expectedModDate,
              let dist      = readDouble()
        else { return nil }

        let startTime = readOptionalDate()
        let endTime   = readOptionalDate()

        guard let simplified = readCoords(),
              let full       = readCoords()
        else { return nil }

        return ParsedGPX(
            coordinates: full,
            simplified: simplified,
            startTime: startTime,
            endTime: endTime,
            totalDistance: dist
        )
    }

    // MARK: - XMLParserDelegate

    func parser(_ parser: XMLParser,
                didStartElement elementName: String,
                namespaceURI: String?,
                qualifiedName qName: String?,
                attributes attributeDict: [String: String] = [:]) {
        if elementName == "trkpt" || elementName == "rtept" {
            isInTrackPoint = true
            if let latStr = attributeDict["lat"], let lonStr = attributeDict["lon"],
               let lat = Double(latStr), let lon = Double(lonStr) {
                coordinates.append(CLLocationCoordinate2D(latitude: lat, longitude: lon))
            }
        } else if elementName == "time" && isInTrackPoint {
            isInTime = true
            timeBuffer = ""
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if isInTime { timeBuffer += string }
    }

    func parser(_ parser: XMLParser,
                didEndElement elementName: String,
                namespaceURI: String?,
                qualifiedName qName: String?) {
        if elementName == "trkpt" || elementName == "rtept" {
            isInTrackPoint = false
        } else if elementName == "time" && isInTime {
            let raw = timeBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
            if let date = Self.isoFull.date(from: raw) ?? Self.isoBasic.date(from: raw) {
                if firstTime == nil { firstTime = date }
                lastTime = date
            }
            isInTime = false
        }
    }
}
