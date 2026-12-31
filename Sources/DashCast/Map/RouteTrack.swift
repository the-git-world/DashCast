// DashCast — a route as a line you can measure along: where am I on it, how far to the next turn. AGPL-3.0: see NOTICE.

import Foundation
import MapKit

struct Maneuver {
    /// Metres from the start of the route to the turn.
    let at: Double
    let text: String
    /// Change of direction at the turn, -180...180 (right is positive).
    let angle: Double
    let isArrival: Bool
    var isStop = false

    var symbol: String {
        let t = text.lowercased()
        if isArrival { return "flag.checkered" }
        if isStop { return "mappin.and.ellipse" }
        if t.contains("circle") || t.contains("roundabout") { return "arrow.triangle.capsulepath" }
        // The words win over the line's shape, which can be nearly straight where a flyover or slip road starts.
        let words = t.components(separatedBy: " onto ")[0].components(separatedBy: " at ")[0]
        let gentle = ["bear", "keep", "slight"].contains { words.contains($0) }
        if words.contains("u-turn") { return angle > 0 ? "arrow.uturn.right" : "arrow.uturn.left" }
        if words.contains("left") { return gentle ? "arrow.up.left" : "arrow.turn.up.left" }
        if words.contains("right") { return gentle ? "arrow.up.right" : "arrow.turn.up.right" }
        switch angle { // other languages, and "Continue"
        case ..<(-150): return "arrow.uturn.left"
        case ..<(-55): return "arrow.turn.up.left"
        case ..<(-20): return "arrow.up.left"
        case ...20: return "arrow.up"
        case ...55: return "arrow.up.right"
        case ...150: return "arrow.turn.up.right"
        default: return "arrow.uturn.right"
        }
    }
}

struct RoutePosition {
    let along: Double          // metres from the start
    let offset: Double         // metres away from the line
    let point: MKMapPoint      // the nearest point on the line
    let bearing: Double
}

final class RouteTrack: @unchecked Sendable { // immutable after init
    let points: [MKMapPoint]
    let cumulative: [Double]
    let maneuvers: [Maneuver]
    let expectedTime: TimeInterval
    /// Where the stops on the way are, in metres from the start.
    let stops: [Double]
    var length: Double { cumulative.last ?? 0 }

    init?(route: MKRoute) {
        let line = route.polyline
        guard line.pointCount > 1 else { return nil }
        let pts = Array(UnsafeBufferPointer(start: line.points(), count: line.pointCount))
        var cum = [0.0]
        for i in 1..<pts.count { cum.append(cum[i - 1] + pts[i - 1].distance(to: pts[i])) }
        points = pts
        cumulative = cum
        expectedTime = route.expectedTravelTime

        // Apple's instruction for a step is the turn at the END of that step (checked on real routes in Chennai).
        let lengths = route.steps.map { step -> Double in
            let p = step.polyline.points(), n = step.polyline.pointCount
            return n > 1 ? (1..<n).reduce(0) { $0 + p[$1 - 1].distance(to: p[$1]) } : 0
        }
        let total = lengths.reduce(0, +)
        let fix = total > 0 ? (cum.last ?? 0) / total : 1
        var end = 0.0
        var found: [Maneuver] = []
        for (i, step) in route.steps.enumerated() {
            end += lengths[i] * fix
            let last = i == route.steps.count - 1
            guard !step.instructions.isEmpty || last else { continue }
            let before = Self.point(pts, cum, at: end - 25), here = Self.point(pts, cum, at: end), after = Self.point(pts, cum, at: end + 25)
            let angle = last ? 0 : Self.angleDifference(Self.bearing(before, here), Self.bearing(here, after))
            found.append(Maneuver(at: end, text: last && step.instructions.isEmpty ? "Arrive" : step.instructions, angle: angle, isArrival: last))
        }
        maneuvers = found
        stops = []
    }

    /// Several legs, one after the other. Each ends at a stop, the last at the destination.
    convenience init(legs: [RouteTrack], names: [String]) {
        var points: [MKMapPoint] = [], turns: [Maneuver] = [], stops: [Double] = []
        var at = 0.0, time = 0.0
        for (i, leg) in legs.enumerated() {
            if let end = points.last, let next = leg.points.first { at += end.distance(to: next) }
            points += leg.points
            let last = i == legs.count - 1
            for m in leg.maneuvers {
                turns.append(m.isArrival && !last ? Maneuver(at: at + m.at, text: "Stop: \(names[i])", angle: 0, isArrival: false, isStop: true)
                                                  : Maneuver(at: at + m.at, text: m.text, angle: m.angle, isArrival: m.isArrival))
            }
            at += leg.length
            time += leg.expectedTime
            if !last { stops.append(at) }
        }
        self.init(points: points, maneuvers: turns, expectedTime: time, stops: stops)
    }

    /// A route found on the phone (OfflineRouter).
    init(points: [MKMapPoint], maneuvers: [Maneuver], expectedTime: TimeInterval, stops: [Double] = []) {
        var cum = [0.0]
        for i in points.indices.dropFirst() { cum.append(cum[i - 1] + points[i - 1].distance(to: points[i])) }
        self.points = points
        cumulative = cum
        self.maneuvers = maneuvers
        self.expectedTime = expectedTime
        self.stops = stops
    }

    func point(at metres: Double) -> MKMapPoint { Self.point(points, cumulative, at: metres) }

    func bearing(at metres: Double) -> Double {
        let a = max(0, min(metres, length - 10))
        return Self.bearing(point(at: a), point(at: a + 10))
    }

    /// First point index at or after `metres`.
    func index(at metres: Double) -> Int { Self.index(cumulative, metres) }

    /// Where `p` is on the route. Looks near `last` first, so a route that crosses itself does not jump.
    /// `course` (when moving) keeps it on the right leg where the route goes out and back along one road.
    func locate(_ p: MKMapPoint, near last: Double?, course: Double? = nil) -> RoutePosition {
        if let last {
            let near = nearest(p, from: index(at: last - 100), to: index(at: last + 600), last: last, course: course)
            if near.offset < 60 { return near }
        }
        return nearest(p, from: 0, to: points.count - 1, last: nil, course: course)
    }

    private func nearest(_ p: MKMapPoint, from: Int, to: Int, last: Double?, course: Double?) -> RoutePosition {
        let metres = MKMetersPerMapPointAtLatitude(p.coordinate.latitude)
        let lo = max(1, min(from, points.count - 1)), hi = max(lo, min(to, points.count - 1))
        var best = (d: Double.infinity, i: lo, t: 0.0, q: points[lo])
        for i in lo...hi {
            let a = points[i - 1], b = points[i]
            let dx = b.x - a.x, dy = b.y - a.y, l2 = dx * dx + dy * dy
            let t = l2 > 0 ? max(0, min(1, ((p.x - a.x) * dx + (p.y - a.y) * dy) / l2)) : 0
            let q = MKMapPoint(x: a.x + t * dx, y: a.y + t * dy)
            // Metres off the line, plus a penalty for riding against it and for being far from the last place.
            var d = hypot(q.x - p.x, q.y - p.y) * metres
            if let course, abs(Self.angleDifference(course, Self.bearing(a, b))) > 100 { d += 40 }
            if let last { d += abs(cumulative[i - 1] + t * (cumulative[i] - cumulative[i - 1]) - last) * 0.05 }
            if d < best.d { best = (d, i, t, q) }
        }
        let along = cumulative[best.i - 1] + best.t * (cumulative[best.i] - cumulative[best.i - 1])
        return RoutePosition(along: along, offset: best.q.distance(to: p), point: best.q,
                             bearing: Self.bearing(points[best.i - 1], points[best.i]))
    }

    static func bearing(_ a: MKMapPoint, _ b: MKMapPoint) -> Double {
        let d = atan2(b.x - a.x, a.y - b.y) * 180 / .pi
        return d < 0 ? d + 360 : d
    }

    static func angleDifference(_ from: Double, _ to: Double) -> Double {
        var d = (to - from).truncatingRemainder(dividingBy: 360)
        if d > 180 { d -= 360 }
        if d < -180 { d += 360 }
        return d
    }

    private static func index(_ cum: [Double], _ m: Double) -> Int {
        var lo = 0, hi = cum.count - 1
        while lo < hi { let mid = (lo + hi) / 2; if cum[mid] < m { lo = mid + 1 } else { hi = mid } }
        return lo
    }

    private static func point(_ pts: [MKMapPoint], _ cum: [Double], at m: Double) -> MKMapPoint {
        let i = index(cum, m)
        guard i > 0, m > 0 else { return pts[0] }
        guard m < cum[i] else { return pts[i] }
        let span = cum[i] - cum[i - 1], t = span > 0 ? (m - cum[i - 1]) / span : 0
        return MKMapPoint(x: pts[i - 1].x + t * (pts[i].x - pts[i - 1].x), y: pts[i - 1].y + t * (pts[i].y - pts[i - 1].y))
    }
}
