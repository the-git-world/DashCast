// DashCast — finds a route on the phone, from the roads in the downloaded maps. AGPL-3.0: see NOTICE.
//
// The map data has roads as lines, not as a network, so each tile's network is worked out here: roads on the ground
// that cross are joined, bridges and tunnels only where they end. One-way streets are in the data. Banned turns are not.

import Foundation
import MapKit

/// The roads of one zoom-15 tile as a network. Positions are whole numbers, 0...4096 across the tile (about 0.3 m).
final class RoadTile: @unchecked Sendable { // immutable after init
    struct P: Hashable { var x: Int32, y: Int32 }
    struct Way { let name: String?; let speed: Double; let rank: Int; let link: Bool; let avoid: Double; let highway: Bool }
    struct Edge { let a: Int, b: Int; let points: [P]; let length: Double; let way: Int; let oneWay: Bool }

    private(set) var nodes: [P] = []
    private(set) var ways: [Way] = []
    private(set) var edges: [Edge] = []
    /// For each node, the edges that can be ridden from it; `back` means from the edge's end to its start.
    private(set) var out: [[(edge: Int, back: Bool)]] = []
    private(set) var border: [Int] = []

    private struct Piece { var points: [P]; let way: Int; let oneWay: Bool; let level: Int; let openStart: Bool, openEnd: Bool }
    static let size: Int32 = 4096

    init(_ data: Data, metresPerUnit: Double) {
        var pieces: [Piece] = []
        var r = ProtoReader(data)
        while r.more { let (n, _, d) = r.field(); if n == 3 { read(d, &pieces) } }
        join(pieces, metresPerUnit)
    }

    private func read(_ d: Data, _ pieces: inout [Piece]) {
        var r = ProtoReader(d), keys: [String] = [], values: [String] = [], features: [Data] = []
        while r.more {
            let (n, _, d) = r.field()
            if n == 1, d != Data("roads".utf8) { return }
            if n == 2 { features.append(d) }
            if n == 3 { keys.append(String(decoding: d, as: UTF8.self)) }
            if n == 4 {
                var q = ProtoReader(d), s = ""
                while q.more { let (k, v, d) = q.field(); s = k == 1 ? String(decoding: d, as: UTF8.self) : String(v) }
                values.append(s)
            }
        }
        for f in features {
            var r = ProtoReader(f), tags: [String: String] = [:], shape = Data()
            while r.more {
                let (n, _, d) = r.field()
                if n == 2 {
                    var q = ProtoReader(d)
                    while q.more { let k = Int(truncatingIfNeeded: q.varint()), v = Int(truncatingIfNeeded: q.varint()); if keys.indices.contains(k), values.indices.contains(v) { tags[keys[k]] = values[v] } }
                }
                if n == 4 { shape = d }
            }
            guard let way = Self.way(tags) else { continue }
            ways.append(way)
            let level = tags["is_bridge"] == "1" ? 1 : tags["is_tunnel"] == "1" ? -1 : 0
            let one = tags["oneway"] ?? ""
            for var line in Self.lines(shape) {
                if one == "-1" { line.reverse() }
                clip(line) { points, openStart, openEnd in
                    pieces.append(Piece(points: points, way: ways.count - 1, oneWay: ["yes", "1", "-1"].contains(one), level: level, openStart: openStart, openEnd: openEnd))
                }
            }
        }
    }

    /// Speeds are what a motorcycle averages in Indian traffic, not limits.
    private static func way(_ t: [String: String]) -> Way? {
        let detail = t["kind_detail"] ?? "", link = detail.hasSuffix("_link")
        let kmh: Double, rank: Int
        switch detail.replacingOccurrences(of: "_link", with: "") {
        case "motorway": (kmh, rank) = (65, 7)
        case "trunk": (kmh, rank) = (52, 6)
        case "primary": (kmh, rank) = (38, 5)
        case "secondary": (kmh, rank) = (33, 4)
        case "tertiary": (kmh, rank) = (28, 3)
        case "unclassified", "road": (kmh, rank) = (24, 2)
        case "residential": (kmh, rank) = (19, 2)
        case "living_street": (kmh, rank) = (14, 1)
        case "service": (kmh, rank) = (11, 0)
        default: return nil // paths, steps, railways, ferries, tracks
        }
        var avoid = rank == 0 ? 1.4 : 1
        if ["private", "no"].contains(t["access"] ?? "") { avoid = 8 } // only as the first or last bit
        let name = t["name:en"] ?? t["name"] ?? t["ref"]
        return Way(name: name, speed: (link ? min(kmh, 32) : kmh) / 3.6, rank: rank, link: link, avoid: avoid, highway: rank >= 6)
    }

    private static func lines(_ d: Data) -> [[P]] {
        var r = ProtoReader(d), out: [[P]] = [], x: Int32 = 0, y: Int32 = 0
        func step(_ v: UInt64) -> Int32 { Int32(truncatingIfNeeded: Int64(bitPattern: v >> 1) ^ -Int64(bitPattern: v & 1)) }
        while r.more {
            let c = r.varint(), command = c & 7
            guard command == 1 || command == 2 else { continue }
            for _ in 0..<(c >> 3) {
                guard r.more else { break }
                x &+= step(r.varint()); y &+= step(r.varint())
                let p = P(x: x, y: y)
                if command == 1 || out.isEmpty { out.append([p]) } else if out[out.count - 1].last != p { out[out.count - 1].append(p) }
            }
        }
        return out.filter { $0.count > 1 }
    }

    /// Tiles overlap a little; each keeps only what is inside it. "Open" ends go on in the next tile.
    private func clip(_ line: [P], _ found: ([P], Bool, Bool) -> Void) {
        let s = Double(Self.size)
        var now: [P] = [], openStart = false
        for i in 1..<line.count {
            let a = line[i - 1], b = line[i]
            let ax = Double(a.x), ay = Double(a.y), dx = Double(b.x) - ax, dy = Double(b.y) - ay
            var t0 = 0.0, t1 = 1.0, outside = false
            for (p, q) in [(-dx, ax), (dx, s - ax), (-dy, ay), (dy, s - ay)] {
                if p == 0 { if q < 0 { outside = true } } else if p < 0 { t0 = max(t0, q / p) } else { t1 = min(t1, q / p) }
            }
            if outside || t0 >= t1 {
                if now.count > 1 { found(now, openStart, true) }
                now = []
                continue
            }
            func at(_ t: Double) -> P { P(x: Int32((ax + t * dx).rounded()), y: Int32((ay + t * dy).rounded())) }
            if now.isEmpty { now = [at(t0)]; openStart = t0 > 0 || i == 1 && Self.onEdge(a) }
            let end = at(t1)
            if end != now.last { now.append(end) }
            if t1 < 1 { if now.count > 1 { found(now, openStart, true) }; now = [] }
        }
        if now.count > 1 { found(now, openStart, Self.onEdge(now.last!)) }
    }

    private static func onEdge(_ p: P) -> Bool { p.x == 0 || p.y == 0 || p.x == size || p.y == size }

    // MARK: Joining lines into a network

    private func join(_ pieces: [Piece], _ metresPerUnit: Double) {
        struct Seg { let piece: Int, index: Int }
        struct Cut { let at: Double; let node: Int } // at = segment number + how far along it
        let cell: Int32 = 128
        var grid: [Int32: [Seg]] = [:]
        func cells(_ a: P, _ b: P, _ pad: Int32) -> [Int32] {
            var out: [Int32] = []
            for cy in (min(a.y, b.y) - pad) >> 7...(max(a.y, b.y) + pad) >> 7 { for cx in (min(a.x, b.x) - pad) >> 7...(max(a.x, b.x) + pad) >> 7 { out.append(cy * 256 + cx) } }
            return out
        }
        for (p, piece) in pieces.enumerated() {
            for i in 1..<piece.points.count { for c in cells(piece.points[i - 1], piece.points[i], 0) { grid[c, default: []].append(Seg(piece: p, index: i - 1)) } }
        }

        var near: [Int32: [Int]] = [:]
        func node(_ p: P) -> Int { // one node for all points within about 0.7 m
            for c in cells(p, p, 2) { for n in near[c] ?? [] where abs(nodes[n].x - p.x) <= 2 && abs(nodes[n].y - p.y) <= 2 { return n } }
            nodes.append(p)
            near[(p.y >> 7) * 256 + (p.x >> 7), default: []].append(nodes.count - 1)
            return nodes.count - 1
        }

        var cuts = [[Cut]](repeating: [], count: pieces.count)
        for (p, piece) in pieces.enumerated() {
            for (point, at, open) in [(piece.points[0], 0.0, piece.openStart), (piece.points.last!, Double(piece.points.count - 1), piece.openEnd)] {
                let n = node(point)
                cuts[p].append(Cut(at: at, node: n))
                if open { if !border.contains(n) { border.append(n) }; continue }
                // An end that touches the middle of another road at its level is a junction.
                for s in cells(point, point, 3).flatMap({ grid[$0] ?? [] }) where s.piece != p && pieces[s.piece].level == piece.level {
                    let a = pieces[s.piece].points[s.index], b = pieces[s.piece].points[s.index + 1]
                    let dx = Double(b.x - a.x), dy = Double(b.y - a.y), l2 = dx * dx + dy * dy
                    let t = max(0, min(1, (Double(point.x - a.x) * dx + Double(point.y - a.y) * dy) / l2))
                    if hypot(Double(a.x) + t * dx - Double(point.x), Double(a.y) + t * dy - Double(point.y)) <= 2.5 { cuts[s.piece].append(Cut(at: Double(s.index) + t, node: n)) }
                }
            }
        }
        for segs in grid.values {
            for i in segs.indices {
                for j in segs.indices where j > i {
                    let s = segs[i], u = segs[j]
                    if s.piece == u.piece && abs(s.index - u.index) <= 1 { continue }
                    let A = pieces[s.piece], B = pieces[u.piece]
                    guard A.level == B.level else { continue }
                    let a = A.points[s.index], b = A.points[s.index + 1], c = B.points[u.index], d = B.points[u.index + 1]
                    if A.level != 0 { // two bridges that cross may be one above the other; joined only at a shared point
                        for (p, at) in [(a, Double(s.index)), (b, Double(s.index + 1))] {
                            for (q, too) in [(c, Double(u.index)), (d, Double(u.index + 1))] where p == q { let n = node(p); cuts[s.piece].append(Cut(at: at, node: n)); cuts[u.piece].append(Cut(at: too, node: n)) }
                        }
                        continue
                    }
                    let rx = Double(b.x - a.x), ry = Double(b.y - a.y), qx = Double(d.x - c.x), qy = Double(d.y - c.y), k = rx * qy - ry * qx
                    guard k != 0 else { continue }
                    let ex = Double(c.x - a.x), ey = Double(c.y - a.y), t = (ex * qy - ey * qx) / k, v = (ex * ry - ey * rx) / k
                    guard t >= 0, t <= 1, v >= 0, v <= 1 else { continue }
                    let n = node(P(x: a.x + Int32((t * rx).rounded()), y: a.y + Int32((t * ry).rounded())))
                    cuts[s.piece].append(Cut(at: Double(s.index) + t, node: n))
                    cuts[u.piece].append(Cut(at: Double(u.index) + v, node: n))
                }
            }
        }

        out = Array(repeating: [], count: nodes.count)
        for (p, piece) in pieces.enumerated() {
            var last: Cut?
            for c in cuts[p].sorted(by: { $0.at < $1.at }) {
                defer { last = c }
                guard let l = last, l.node != c.node || c.at - l.at > 1 else { continue }
                var line = [nodes[l.node]]
                var i = Int(l.at) + 1
                while Double(i) < c.at { if piece.points[i] != line.last { line.append(piece.points[i]) }; i += 1 }
                if nodes[c.node] != line.last || line.count == 1 { line.append(nodes[c.node]) }
                let length = zip(line, line.dropFirst()).reduce(0) { $0 + hypot(Double($1.0.x - $1.1.x), Double($1.0.y - $1.1.y)) } * metresPerUnit
                edges.append(Edge(a: l.node, b: c.node, points: line, length: max(0.1, length), way: piece.way, oneWay: piece.oneWay))
                out[l.node].append((edges.count - 1, false))
                if !piece.oneWay { out[c.node].append((edges.count - 1, true)) }
            }
        }
    }
}

struct OfflineRoute {
    let points: [MKMapPoint]
    let maneuvers: [Maneuver]
    let time: TimeInterval
    let distance: Double
}

final class OfflineRouter {
    enum Failure: Error { case outsideMap, noRoad, noRoute }

    private let source: (TileID) -> Data?
    private var index: [TileID: Int] = [:]
    private var tiles: [RoadTile?] = []
    private var places: [TileID] = []
    private(set) var visited = 0
    private static let z = PMTiles.detailZoom, unit = 2.0 // map points per tile unit

    /// `source` gives a tile's stored data: nil outside the downloaded maps.
    init(source: @escaping (TileID) -> Data?) { self.source = source }

    var tileCount: Int { tiles.count }

    private func tile(_ x: Int, _ y: Int) -> Int? {
        let id = TileID(z: Self.z, x: x, y: y)
        if let i = index[id] { return tiles[i] == nil ? nil : i }
        var made: RoadTile?
        if let zipped = source(id) {
            let raw = zipped.isEmpty ? zipped : gunzip(zipped) ?? Data()
            let middle = MKMapPoint(x: (Double(x) + 0.5) * 8192, y: (Double(y) + 0.5) * 8192)
            made = RoadTile(raw, metresPerUnit: MKMetersPerMapPointAtLatitude(middle.coordinate.latitude) * Self.unit)
        }
        index[id] = tiles.count
        tiles.append(made)
        places.append(id)
        return made == nil ? nil : tiles.count - 1
    }

    // MARK: Search. A state is "riding along this edge in this direction, now at its end".

    private struct State: Hashable { let tile: Int32; let edge: Int32; let back: Bool }
    private struct Touch { let state: State; let part: Double; let extra: Double } // part: how far along the state's direction, 0...1
    private struct Item { let f: Double, g: Double; let state: State; let from: State?; let goal: Touch? }

    private struct Heap {
        var a: [Item] = []
        mutating func push(_ x: Item) {
            a.append(x)
            var i = a.count - 1
            while i > 0, a[(i - 1) / 2].f > a[i].f { a.swapAt(i, (i - 1) / 2); i = (i - 1) / 2 }
        }
        mutating func pop() -> Item? {
            guard let top = a.first else { return nil }
            let last = a.removeLast()
            if !a.isEmpty {
                a[0] = last
                var i = 0
                while true {
                    var m = i
                    for c in [2 * i + 1, 2 * i + 2] where c < a.count && a[c].f < a[m].f { m = c }
                    if m == i { break }
                    a.swapAt(i, m); i = m
                }
            }
            return top
        }
    }

    /// `course`: the direction of travel, when moving, so a new route does not start with a U-turn.
    func route(from: MKMapPoint, to: MKMapPoint, course: Double? = nil, avoidHighways: Bool = false, isCancelled: () -> Bool = { false }) throws -> OfflineRoute {
        visited = 0
        let starts = try touches(from), goals = try touches(to)
        let metre = MKMetersPerMapPointAtLatitude((from.coordinate.latitude + to.coordinate.latitude) / 2)
        func cost(_ e: RoadTile.Edge, _ w: RoadTile.Way) -> Double { e.length / w.speed * w.avoid * (avoidHighways && w.highway ? 5 : 1) }

        var goalAt: [State: Touch] = [:]
        for g in goals { goalAt[g.state] = g }
        var heap = Heap(), best: [State: Double] = [:], parent: [State: State] = [:], startPart: [State: Double] = [:]
        func guess(_ s: State) -> Double {
            let p = end(s)
            return hypot(p.x - to.x, p.y - to.y) * metre / 21
        }
        for s in starts {
            let (e, w) = edge(s.state)
            var g = s.extra
            if let course { let a = abs(RouteTrack.angleDifference(course, direction(s.state, atEnd: false))); if a > 100 { g += 90 } }
            startPart[s.state] = s.part
            if let goal = goalAt[s.state], goal.part >= s.part {
                let total = g + cost(e, w) * (goal.part - s.part) + goal.extra
                heap.push(Item(f: total, g: total, state: s.state, from: nil, goal: goal))
            }
            g += cost(e, w) * (1 - s.part)
            if g < best[s.state] ?? .infinity { best[s.state] = g; heap.push(Item(f: g + guess(s.state), g: g, state: s.state, from: nil, goal: nil)) }
        }

        while let item = heap.pop() {
            if let goal = item.goal { // done
                var path: [State] = item.from == nil ? [goal.state] : [goal.state, item.from!]
                if item.from != nil { while let p = parent[path.last!] { path.append(p) } }
                path.reverse()
                return build(path, startPart[path[0]] ?? 0, goal.part)
            }
            guard item.g <= best[item.state] ?? .infinity else { continue }
            visited += 1
            if visited % 2_000 == 0, isCancelled() { throw CancellationError() }
            if visited > 1_500_000 { throw Failure.noRoute }
            let here = end(item.state), inward = direction(item.state, atEnd: true)
            // Far from both ends, only through roads.
            let far = min(hypot(here.x - from.x, here.y - from.y), hypot(here.x - to.x, here.y - to.y)) * metre
            let least = far > 12_000 ? 3 : far > 5_000 ? 2 : 0
            for (next, seam) in following(item.state) {
                let (e, w) = edge(next)
                if w.rank < least { continue }
                var g = item.g
                if !seam {
                    let turn = RouteTrack.angleDifference(inward, direction(next, atEnd: false))
                    if abs(turn) > 155 { g += 40 } else if turn > 50 { g += 8 } else if turn < -50 { g += 4 } // left-hand traffic: right turns cross it
                }
                if let goal = goalAt[next] {
                    let total = g + cost(e, w) * goal.part + goal.extra
                    heap.push(Item(f: total, g: total, state: next, from: item.state, goal: goal))
                }
                g += cost(e, w)
                if g < best[next] ?? .infinity {
                    best[next] = g
                    parent[next] = item.state
                    heap.push(Item(f: g + guess(next), g: g, state: next, from: nil, goal: nil))
                }
            }
        }
        throw Failure.noRoute
    }

    private func edge(_ s: State) -> (RoadTile.Edge, RoadTile.Way) { let t = tiles[Int(s.tile)]!, e = t.edges[Int(s.edge)]; return (e, t.ways[e.way]) }

    private func world(_ p: RoadTile.P, _ tile: Int32) -> MKMapPoint {
        let id = places[Int(tile)]
        return MKMapPoint(x: Double(id.x) * 8192 + Double(p.x) * Self.unit, y: Double(id.y) * 8192 + Double(p.y) * Self.unit)
    }

    private func end(_ s: State) -> MKMapPoint { let e = edge(s).0; return world(s.back ? e.points[0] : e.points.last!, s.tile) }

    /// Compass direction over the first or last few metres.
    private func direction(_ s: State, atEnd: Bool) -> Double {
        let p = edge(s).0.points, fromLast = s.back != atEnd
        let base = fromLast ? p.last! : p[0]
        var other = fromLast ? p[0] : p.last!
        for q in fromLast ? AnySequence(p.dropLast().reversed()) : AnySequence(p.dropFirst()) where abs(q.x - base.x) + abs(q.y - base.y) > 30 { other = q; break }
        let a = world(base, s.tile), b = world(other, s.tile)
        return atEnd ? RouteTrack.bearing(b, a) : RouteTrack.bearing(a, b)
    }

    /// Where one can go at the end of an edge. A U-turn only where the road ends.
    private func following(_ s: State) -> [(State, seam: Bool)] {
        let t = tiles[Int(s.tile)]!, e = t.edges[Int(s.edge)], node = s.back ? e.a : e.b
        var found: [(State, seam: Bool)] = []
        for o in t.out[node] where o.edge != Int(s.edge) || (e.a == e.b && o.back == s.back) { found.append((State(tile: s.tile, edge: Int32(o.edge), back: o.back), false)) }
        if t.border.contains(node) {
            let p = t.nodes[node], id = places[Int(s.tile)], size = RoadTile.size
            for (dx, dy, hit) in [(-1, 0, p.x == 0), (1, 0, p.x == size), (0, -1, p.y == 0), (0, 1, p.y == size)] where hit {
                guard let j = tile(id.x + dx, id.y + dy), let n = tiles[j] else { continue }
                let want = RoadTile.P(x: p.x - Int32(dx) * size, y: p.y - Int32(dy) * size)
                let match = n.border.map { ($0, abs(n.nodes[$0].x - want.x) + abs(n.nodes[$0].y - want.y)) }.min { $0.1 < $1.1 }
                if let match, match.1 <= 6 { for o in n.out[match.0] { found.append((State(tile: Int32(j), edge: Int32(o.edge), back: o.back), true)) } }
            }
        }
        if found.isEmpty, !e.oneWay, !t.border.contains(node) { found.append((State(tile: s.tile, edge: s.edge, back: !s.back), false)) }
        return found
    }

    /// The roads near a place: the nearest one and any almost as near, in case the nearest leads nowhere.
    private func touches(_ p: MKMapPoint) throws -> [Touch] {
        let tx = Int(p.x / 8192), ty = Int(p.y / 8192), metre = MKMetersPerMapPointAtLatitude(p.coordinate.latitude)
        guard tile(tx, ty) != nil else { throw Failure.outsideMap }
        var all: [(d: Double, tile: Int, edge: Int, part: Double)] = []
        for y in ty - 1...ty + 1 {
            for x in tx - 1...tx + 1 {
                guard let i = tile(x, y), let t = tiles[i] else { continue }
                let px = (p.x - Double(x) * 8192) / Self.unit, py = (p.y - Double(y) * 8192) / Self.unit
                for (n, e) in t.edges.enumerated() {
                    var bestD = Double.infinity, bestAt = 0.0, along = 0.0
                    for (a, b) in zip(e.points, e.points.dropFirst()) {
                        let dx = Double(b.x - a.x), dy = Double(b.y - a.y), l = hypot(dx, dy)
                        let k = l > 0 ? max(0, min(1, ((px - Double(a.x)) * dx + (py - Double(a.y)) * dy) / (l * l))) : 0
                        let d = hypot(Double(a.x) + k * dx - px, Double(a.y) + k * dy - py)
                        if d < bestD { bestD = d; bestAt = along + k * l }
                        along += l
                    }
                    all.append((bestD * Self.unit * metre, i, n, along > 0 ? bestAt / along : 0))
                }
            }
        }
        all.sort { $0.d < $1.d }
        guard let first = all.first, first.d < 1_500 else { throw Failure.noRoad }
        var found: [Touch] = []
        for c in all.prefix(12) where c.d < first.d + 60 {
            let extra = (c.d - first.d) / 1.2, one = tiles[c.tile]!.edges[c.edge].oneWay
            found.append(Touch(state: State(tile: Int32(c.tile), edge: Int32(c.edge), back: false), part: c.part, extra: extra))
            if !one { found.append(Touch(state: State(tile: Int32(c.tile), edge: Int32(c.edge), back: true), part: 1 - c.part, extra: extra)) }
        }
        return found
    }

    // MARK: The route's line and its turns

    private func build(_ path: [State], _ startPart: Double, _ goalPart: Double) -> OfflineRoute {
        var points: [MKMapPoint] = [], time = 0.0
        struct Joint { let index: Int; let state: Int } // at points[index], from path[state - 1] to path[state]
        var joints: [Joint] = []
        for (i, s) in path.enumerated() {
            let (e, w) = edge(s)
            var line = (s.back ? e.points.reversed() : e.points).map { world($0, s.tile) }
            let from = i == 0 ? startPart : 0, to = i == path.count - 1 ? goalPart : 1
            if from > 0 || to < 1 { line = Self.part(line, from, to) }
            time += e.length / w.speed * max(0, to - from)
            if i > 0 { joints.append(Joint(index: points.count - 1, state: i)) }
            for p in line where points.last.map({ hypot($0.x - p.x, $0.y - p.y) > 0.5 }) ?? true { points.append(p) }
        }
        if points.count == 1 { points.append(points[0]) }
        let track = RouteTrack(points: points, maneuvers: [], expectedTime: 0)

        struct Turn { var at: Double; var end: Double; var angle: Double; var keep: Double?; var name: String? }
        var turns: [Turn] = []
        for j in joints {
            let before = path[j.state - 1], after = path[j.state]
            guard before.tile == after.tile else { continue }
            let w = edge(after).1, old = edge(before).1
            let others = following(before).filter { $0.0 != after }.map(\.0)
            guard !others.isEmpty else { continue }
            let at = track.cumulative[max(0, j.index)]
            let here = track.point(at: at), angle = RouteTrack.angleDifference(RouteTrack.bearing(track.point(at: max(0, at - 14)), here), RouteTrack.bearing(here, track.point(at: min(track.length, at + 14))))
            let strong = others.contains { edge($0).1.rank >= w.rank }
            let name = w.name ?? nextName(path, j.state)
            if abs(angle) < 32 || (abs(angle) < 50 && !strong && w.rank >= old.rank) {
                // Straight on, but say which side where the road forks.
                let inward = direction(before, atEnd: true)
                let rivals = others.filter { edge($0).1.rank >= min(w.rank, 3) || edge($0).1.link }.map { RouteTrack.angleDifference(inward, direction($0, atEnd: false)) }
                if let r = rivals.min(by: { abs($0) < abs($1) }), abs(r) < 40, abs(r - angle) > 6, w.link || old.rank >= 3, w.rank != old.rank || w.link || w.name != old.name || abs(angle) > abs(r) {
                    turns.append(Turn(at: at, end: at, angle: angle, keep: angle - r, name: name))
                }
                continue
            }
            // Two turns a few metres apart (a divided road, a small offset) are one to the rider.
            if let l = turns.last, l.keep == nil, at - l.end < 28 {
                let sum = l.angle + angle
                turns.removeLast()
                if abs(sum) >= 32 { turns.append(Turn(at: l.at, end: at, angle: max(-180, min(180, sum)), keep: nil, name: name)) }
                continue
            }
            turns.append(Turn(at: at, end: at, angle: angle, keep: nil, name: name))
        }
        time += Double(turns.count) * 5
        var maneuvers = turns.filter { $0.at > 5 }.map { t -> Maneuver in
            let what: String
            if let k = t.keep { what = k < 0 ? "Keep left" : "Keep right" } else {
                let side = t.angle < 0 ? "left" : "right"
                what = abs(t.angle) > 150 ? "Make a U-turn" : abs(t.angle) < 55 ? "Bear \(side)" : "Turn \(side)"
            }
            return Maneuver(at: t.at, text: t.name.map { "\(what) onto \($0)" } ?? what, angle: t.angle, isArrival: false)
        }
        maneuvers.append(Maneuver(at: track.length, text: "Arrive", angle: 0, isArrival: true))
        return OfflineRoute(points: points, maneuvers: maneuvers, time: time, distance: track.length)
    }

    /// Slip roads have no name; the road they lead to does.
    private func nextName(_ path: [State], _ from: Int) -> String? {
        var gone = 0.0
        for s in path[from...] {
            let (e, w) = edge(s)
            if let n = w.name { return n }
            gone += e.length
            if gone > 400 || !w.link { return nil }
        }
        return nil
    }

    private static func part(_ line: [MKMapPoint], _ from: Double, _ to: Double) -> [MKMapPoint] {
        let lengths = zip(line, line.dropFirst()).map { hypot($0.x - $1.x, $0.y - $1.y) }, total = lengths.reduce(0, +)
        let a = from * total, b = max(a, to * total)
        var out: [MKMapPoint] = [], at = 0.0
        for (i, l) in lengths.enumerated() where l > 0 {
            func p(_ m: Double) -> MKMapPoint { let k = (m - at) / l; return MKMapPoint(x: line[i].x + k * (line[i + 1].x - line[i].x), y: line[i].y + k * (line[i + 1].y - line[i].y)) }
            if out.isEmpty, a <= at + l { out.append(p(max(a, at))) }
            if !out.isEmpty { if b <= at + l { out.append(p(b)); break }; out.append(line[i + 1]) }
            at += l
        }
        return out.isEmpty ? [line[0]] : out
    }
}
