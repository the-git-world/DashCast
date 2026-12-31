// DashCast — finding places and routes without internet, from the downloaded maps. AGPL-3.0: see NOTICE.

import Foundation
import MapKit
import Network
import SQLite3

/// Whether the phone has internet at all. (The bike's Wi-Fi alone may look like internet, so requests also time out.)
final class Internet: @unchecked Sendable {
    static let shared = Internet()
    static let changed = Notification.Name("InternetChanged")
    private let monitor = NWPathMonitor()
    private let forcedOff = ProcessInfo.processInfo.environment["DASHCAST_TEST_NO_INTERNET"] != nil
    private let lock = NSLock()
    private var gone = false
    var isOff: Bool { lock.lock(); defer { lock.unlock() }; return forcedOff || gone }

    private init() {
        monitor.pathUpdateHandler = { [self] path in
            lock.lock(); gone = path.status != .satisfied; lock.unlock()
            NotificationCenter.default.post(name: Self.changed, object: nil)
        }
        monitor.start(queue: DispatchQueue(label: "internet"))
    }
}

struct FoundPlace {
    let name: String, detail: String
    let point: MKMapPoint
    var mapItem: MKMapItem {
        let item = MKMapItem(placemark: MKPlacemark(coordinate: point.coordinate, addressDictionary: ["Street": detail]))
        item.name = name
        return item
    }
}

extension OfflineFile {
    private static let copy = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    /// Lists the names on the map once, so that searching is quick.
    func indexNames(_ area: OfflineArea) {
        guard !run("SELECT 1 FROM names LIMIT 1") else { return }
        var rows: [(String, String, Int, Int)] = []
        for id in area.tiles() where id.z == PMTiles.detailZoom {
            guard let zipped = tile(id), !zipped.isEmpty, let raw = gunzip(zipped) else { continue }
            for n in Self.names(raw) { rows.append((n.name, n.kind, id.x * 8192 + n.x * 2, id.y * 8192 + n.y * 2)) }
        }
        write { db in
            guard sqlite3_exec(db, "CREATE TABLE names(name TEXT, kind TEXT, x INTEGER, y INTEGER)", nil, nil, nil) == SQLITE_OK else { return false }
            var s: OpaquePointer?
            guard sqlite3_prepare_v2(db, "INSERT INTO names VALUES(?,?,?,?)", -1, &s, nil) == SQLITE_OK else { return false }
            defer { sqlite3_finalize(s) }
            for r in rows {
                sqlite3_bind_text(s, 1, r.0, -1, Self.copy); sqlite3_bind_text(s, 2, r.1, -1, Self.copy)
                sqlite3_bind_int64(s, 3, Int64(r.2)); sqlite3_bind_int64(s, 4, Int64(r.3))
                guard sqlite3_step(s) == SQLITE_DONE else { return false }
                sqlite3_reset(s)
            }
            return true
        }
    }

    func search(_ words: [String]) -> [FoundPlace] {
        read("SELECT name, kind, x, y FROM names WHERE " + words.map { _ in "name LIKE ?" }.joined(separator: " AND ") + " LIMIT 3000") { s in
            for (i, w) in words.enumerated() { sqlite3_bind_text(s, Int32(i + 1), "%\(w)%", -1, Self.copy) }
        }
    }

    func names(near p: MKMapPoint, within d: Double) -> [FoundPlace] {
        read("SELECT name, kind, x, y FROM names WHERE x BETWEEN ? AND ? AND y BETWEEN ? AND ?") { s in
            for (i, v) in [p.x - d, p.x + d, p.y - d, p.y + d].enumerated() { sqlite3_bind_double(s, Int32(i + 1), v) }
        }
    }

    private static func names(_ tile: Data) -> [(name: String, kind: String, x: Int, y: Int)] {
        var out: [(name: String, kind: String, x: Int, y: Int)] = [], roads = Set<String>()
        var r = ProtoReader(tile)
        while r.more {
            let (n, _, d) = r.field()
            guard n == 3 else { continue }
            var l = ProtoReader(d), layer = "", keys: [String] = [], values: [String] = [], features: [Data] = []
            while l.more {
                let (n, _, d) = l.field()
                if n == 1 { layer = String(decoding: d, as: UTF8.self) }
                if n == 2 { features.append(d) }
                if n == 3 { keys.append(String(decoding: d, as: UTF8.self)) }
                if n == 4 { var q = ProtoReader(d), s = ""; while q.more { let (k, _, d) = q.field(); if k == 1 { s = String(decoding: d, as: UTF8.self) } }; values.append(s) }
            }
            guard ["roads", "places", "pois"].contains(layer) else { continue }
            for f in features {
                var q = ProtoReader(f), tags: [String: String] = [:], at: (Int, Int)?
                while q.more {
                    let (n, _, d) = q.field()
                    var t = ProtoReader(d)
                    if n == 2 { while t.more { let k = Int(truncatingIfNeeded: t.varint()), v = Int(truncatingIfNeeded: t.varint()); if keys.indices.contains(k), values.indices.contains(v) { tags[keys[k]] = values[v] } } }
                    if n == 4 {
                        // The first point; for a road, the middle one of its first line.
                        func step(_ v: UInt64) -> Int { Int(Int64(bitPattern: v >> 1) ^ -Int64(bitPattern: v & 1)) }
                        _ = t.varint()
                        var x = step(t.varint()), y = step(t.varint())
                        if layer == "roads", t.more { let c = t.varint() >> 3; for _ in 0..<(c + 1) / 2 where t.more { x += step(t.varint()); y += step(t.varint()) } }
                        at = (x, y)
                    }
                }
                guard let name = tags["name:en"] ?? tags["name"], !name.isEmpty, let (x, y) = at, (0..<4096).contains(x), (0..<4096).contains(y) else { continue }
                if layer == "roads", !roads.insert(name).inserted { continue }
                let kind = layer == "roads" ? "road" : tags["kind_detail"].flatMap { layer == "places" ? $0 : nil } ?? tags["kind"] ?? ""
                out.append((name, kind, x, y))
                if let local = tags["name"], local != name { out.append((local, kind, x, y)) }
            }
        }
        return out
    }
}

/// Keeps the road network of recent searches, so that a new route on the way is quick.
actor OfflineFinder {
    static let shared = OfflineFinder()
    private var router = OfflineRouter { OfflineTiles.shared.data($0) }
    private var version = -1

    func route(from: CLLocationCoordinate2D, to: CLLocationCoordinate2D, course: Double?, avoidHighways: Bool) throws -> OfflineRoute {
        let now = OfflineTiles.shared.version
        if version != now || router.tileCount > 2_500 { router = OfflineRouter { OfflineTiles.shared.data($0) }; version = now }
        return try router.route(from: MKMapPoint(from), to: MKMapPoint(to), course: course, avoidHighways: avoidHighways, isCancelled: { Task.isCancelled })
    }

    func search(_ text: String, near: CLLocationCoordinate2D?) -> [FoundPlace] {
        let whole = text.lowercased().trimmingCharacters(in: .whitespaces)
        let words = whole.replacingOccurrences(of: "%", with: "").replacingOccurrences(of: "_", with: " ").split(separator: " ").map(String.init)
        guard !words.isEmpty else { return [] }
        let here = near.map(MKMapPoint.init)
        func score(_ p: FoundPlace) -> Double {
            let n = p.name.lowercased()
            let match = n == whole ? 0.0 : n.hasPrefix(whole) ? 1 : n.contains(" " + whole) ? 2 : 4
            let away = here.map { p.point.distance(to: $0) / 1000 } ?? 0
            return match * 10 + min(away, 60) * 0.5 + (p.detail.hasPrefix("Road") ? 3 : 0)
        }
        var out: [FoundPlace] = []
        for (_, p) in OfflineTiles.shared.all.flatMap({ $0.search(words) }).map({ (score($0), $0) }).sorted(by: { $0.0 < $1.0 }) {
            if out.contains(where: { $0.name == p.name && $0.point.distance(to: p.point) < 2_000 }) { continue }
            out.append(p)
            if out.count == 12 { break }
        }
        return out
    }

    func name(at c: CLLocationCoordinate2D) -> String? {
        let p = MKMapPoint(c)
        return OfflineTiles.shared.all.flatMap { $0.names(near: p, within: 2_800) }.min { $0.point.distance(to: p) < $1.point.distance(to: p) }.map { "Near \($0.name)" }
    }
}
