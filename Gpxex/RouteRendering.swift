import Foundation
import MapKit
import CoreLocation

// MARK: - Douglas-Peucker (iterative, no array slicing)

/// Iterative Douglas-Peucker. `x`/`y` project a point onto a plane; tolerance is in the
/// same units. Avoids the recursive version's O(n log n) array copies.
@inline(__always)
func douglasPeucker<P>(_ pts: [P], tolerance: Double,
                       x: (P) -> Double, y: (P) -> Double) -> [P] {
    let n = pts.count
    guard n > 2 else { return pts }
    let tol2 = tolerance * tolerance
    var keep = [Bool](repeating: false, count: n)
    keep[0] = true
    keep[n - 1] = true
    var stack: [(Int, Int)] = [(0, n - 1)]
    stack.reserveCapacity(64)

    while let (first, last) = stack.popLast() {
        guard last - first > 1 else { continue }
        let ax = x(pts[first]), ay = y(pts[first])
        let dx = x(pts[last]) - ax, dy = y(pts[last]) - ay
        let len2 = dx * dx + dy * dy
        var maxD2 = 0.0
        var maxIdx = first
        for i in (first + 1)..<last {
            let px = x(pts[i]) - ax, py = y(pts[i]) - ay
            var ex = px, ey = py
            if len2 > 0 {
                let t = max(0, min(1, (px * dx + py * dy) / len2))
                ex = px - t * dx
                ey = py - t * dy
            }
            let d2 = ex * ex + ey * ey
            if d2 > maxD2 { maxD2 = d2; maxIdx = i }
        }
        if maxD2 > tol2 {
            keep[maxIdx] = true
            stack.append((first, maxIdx))
            stack.append((maxIdx, last))
        }
    }

    var out: [P] = []
    out.reserveCapacity(n / 4)
    for i in 0..<n where keep[i] { out.append(pts[i]) }
    return out
}

// MARK: - RouteGeometry

/// Immutable per-route map geometry, built off the main thread during loading.
///
/// Rendering uses MapKit's own vector renderers (`MKMultiPolylineRenderer` /
/// `MKPolylineRenderer`), which stay sharp at every zoom level. Custom `draw()`-based
/// renderers are rasterized into tiles by MapKit and look blurry when zoomed — don't use them.
///
/// The chunked MKMapPoint copy is used for fast hit-testing: only chunks whose bounding
/// rect is near the tap/cursor are examined.
final class RouteGeometry {
    struct Chunk {
        let start: Int      // index of first point
        let end: Int        // index of last point (inclusive; shared with next chunk)
        let rect: MKMapRect
    }

    static let chunkSize = 128

    let points: [MKMapPoint]
    let chunks: [Chunk]
    let mapRect: MKMapRect
    /// Child polyline for this route's color-group MKMultiPolyline.
    let polyline: MKPolyline

    init(coordinates: [CLLocationCoordinate2D]) {
        let points = coordinates.map(MKMapPoint.init)
        var chunks: [Chunk] = []
        if !points.isEmpty {
            var start = 0
            repeat {
                let end = min(start + Self.chunkSize, points.count - 1)
                var minX = Double.infinity, minY = Double.infinity
                var maxX = -Double.infinity, maxY = -Double.infinity
                for i in start...end {
                    let p = points[i]
                    if p.x < minX { minX = p.x }
                    if p.x > maxX { maxX = p.x }
                    if p.y < minY { minY = p.y }
                    if p.y > maxY { maxY = p.y }
                }
                // Pad by 1 map point so perfectly straight segments don't produce
                // zero-area rects (which never "intersect").
                chunks.append(Chunk(start: start, end: end,
                                    rect: MKMapRect(x: minX - 1, y: minY - 1,
                                                    width: maxX - minX + 2,
                                                    height: maxY - minY + 2)))
                start = end
            } while start < points.count - 1
        }
        self.points = points
        self.chunks = chunks
        self.mapRect = chunks.reduce(MKMapRect.null) { $0.union($1.rect) }
        self.polyline = MKPolyline(coordinates: coordinates, count: coordinates.count)
    }

    /// Smallest distance (map points) from `p` to the route, considering only chunks within `probe`.
    func distance(to p: MKMapPoint, probe: MKMapRect) -> Double {
        if points.count == 1 {
            let q = points[0]
            return hypot(p.x - q.x, p.y - q.y)
        }
        var best = Double.infinity
        points.withUnsafeBufferPointer { pts in
            for chunk in chunks where chunk.rect.intersects(probe) {
                for i in chunk.start..<chunk.end {
                    let a = pts[i], b = pts[i + 1]
                    let dx = b.x - a.x, dy = b.y - a.y
                    let len2 = dx * dx + dy * dy
                    var t = 0.0
                    if len2 > 0 { t = max(0, min(1, ((p.x - a.x) * dx + (p.y - a.y) * dy) / len2)) }
                    let d = hypot(p.x - (a.x + t * dx), p.y - (a.y + t * dy))
                    if d < best { best = d }
                }
            }
        }
        return best
    }
}

// MARK: - Recorded track (live, growing)

/// Points of the route being recorded, split into segments (a new segment starts after the
/// app was not running). Main-thread only.
///
/// The map draws it as fixed-size MKPolyline chunks (`chunks()`); when a point arrives only
/// the last chunk changes, so only one small overlay is replaced per update.
final class RecordedTrack {
    struct ChunkKey: Hashable {
        let segment: Int
        let start: Int
    }

    static let chunkSize = 100

    private(set) var segments: [[CLLocationCoordinate2D]] = []

    func reset(_ newSegments: [[CLLocationCoordinate2D]]) {
        segments = newSegments
    }

    func startSegment() {
        if segments.last?.isEmpty != true { segments.append([]) }
    }

    func append(_ c: CLLocationCoordinate2D) {
        if segments.isEmpty { segments.append([]) }
        segments[segments.count - 1].append(c)
    }

    /// Chunks of up to `chunkSize` points, overlapping by one point so they join up.
    /// Each entry's `count` changes only while it is the growing tail.
    func chunks() -> [(key: ChunkKey, count: Int)] {
        var out: [(ChunkKey, Int)] = []
        for (s, seg) in segments.enumerated() where !seg.isEmpty {
            var start = 0
            repeat {
                let end = min(start + Self.chunkSize - 1, seg.count - 1)
                out.append((ChunkKey(segment: s, start: start), end - start + 1))
                start = end
            } while start < seg.count - 1
        }
        return out
    }

    func coordinates(for key: ChunkKey, count: Int) -> [CLLocationCoordinate2D] {
        Array(segments[key.segment][key.start..<(key.start + count)])
    }
}
