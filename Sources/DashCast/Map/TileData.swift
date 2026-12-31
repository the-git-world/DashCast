// DashCast — downloaded map data: what an area is, reading pieces of the world map file, and storing them.
// The data is OpenStreetMap's, from Protomaps' free world map file. AGPL-3.0: see NOTICE.

import Foundation
import MapKit
import SQLite3

struct TileID: Hashable {
    let z: Int, x: Int, y: Int
    var key: NSString { "\(z)-\(x)-\(y)" as NSString }
    var parent: TileID? { z > 3 ? TileID(z: z - 1, x: x / 2, y: y / 2) : nil }
}

struct OfflineArea: Codable, Identifiable, Equatable {
    var id = UUID()
    var name: String
    /// The middle and distance in metres, or nil for a rectangle.
    var radius: Double?
    let x: Double, y: Double, width: Double, height: Double // map points
    var bytes = 0
    var date = Date()
    var complete = false
    /// The older download this one takes the place of, once finished.
    var replaces: UUID?

    /// Downloaded maps delete themselves after a month.
    var expires: Date { Calendar.current.date(byAdding: .month, value: 1, to: date) ?? date.addingTimeInterval(30 * 86_400) }
    var daysLeft: Int { max(0, Int((expires.timeIntervalSinceNow / 86_400).rounded(.up))) }

    func renewed() -> OfflineArea {
        var a = self
        (a.id, a.date, a.complete, a.bytes, a.replaces) = (UUID(), Date(), false, 0, id)
        return a
    }

    var rect: MKMapRect { MKMapRect(x: x, y: y, width: width, height: height) }
    var centre: MKMapPoint { MKMapPoint(x: x + width / 2, y: y + height / 2) }

    init(name: String, centre: CLLocationCoordinate2D, radius: Double) {
        let p = MKMapPoint(centre), r = radius * MKMapPointsPerMeterAtLatitude(centre.latitude)
        self.name = name
        self.radius = radius
        (x, y, width, height) = (p.x - r, p.y - r, 2 * r, 2 * r)
    }

    init(name: String, rect: MKMapRect) {
        self.name = name
        (x, y, width, height) = (rect.minX, rect.minY, rect.width, rect.height)
    }

    var sizeText: String {
        if let radius { return "\(Int((radius / 1000).rounded())) km around" }
        let m = MKMetersPerMapPointAtLatitude(centre.coordinate.latitude)
        return "\(Int((width * m / 1000).rounded(.up))) × \(Int((height * m / 1000).rounded(.up))) km"
    }

    /// Street detail is zoom 15; the coarser ones are for a zoomed-out dash and cost little.
    func tiles() -> [TileID] {
        var out: [TileID] = []
        for z in 11...PMTiles.detailZoom {
            let side = pow(2, Double(28 - z)), last = (1 << z) - 1
            let xs = max(0, Int(x / side))...min(last, Int((x + width) / side)), ys = max(0, Int(y / side))...min(last, Int((y + height) / side))
            for ty in ys {
                for tx in xs {
                    if radius != nil { // only tiles that touch the circle
                        let dx = max(Double(tx) * side - centre.x, 0, centre.x - Double(tx + 1) * side)
                        let dy = max(Double(ty) * side - centre.y, 0, centre.y - Double(ty + 1) * side)
                        if hypot(dx, dy) > width / 2 { continue }
                    }
                    out.append(TileID(z: z, x: tx, y: ty))
                }
            }
        }
        return out
    }
}

struct OfflineError: LocalizedError {
    let errorDescription: String?
    init(_ s: String) { errorDescription = s }
}

// MARK: - The world map file (PMTiles version 3)

/// Reads single pieces of a very large map file over the internet.
actor PMTiles {
    static let detailZoom = 15

    struct Entry { let id: UInt64, run: UInt64, length: Int, offset: Int }
    struct Piece { let tiles: [TileID]; let offset: Int; let length: Int }

    private let url: URL
    private let session: URLSession
    private let root: [Entry]
    private let leafStart: Int, dataStart: Int
    private var leaves: [Int: [Entry]] = [:]

    private init(url: URL, session: URLSession, start: Data) throws {
        let b = [UInt8](start)
        func number(_ at: Int) -> Int { (0..<8).reduce(0) { $0 | Int(b[at + $1]) << (8 * $1) } }
        guard b.count > 127, Array(b[0..<7]) == Array("PMTiles".utf8), b[7] == 3, b[97] == 2, b[98] == 2, b[99] == 1, Int(b[101]) >= Self.detailZoom,
              number(8) + number(16) <= b.count else { throw OfflineError("The map file has an unknown format.") }
        self.url = url
        self.session = session
        root = try Self.directory(start.subdata(in: number(8)..<number(8) + number(16)))
        leafStart = number(40)
        dataStart = number(56)
    }

    /// The newest daily file. Protomaps keeps about a week of them.
    static func open() async throws -> PMTiles {
        let c = URLSessionConfiguration.ephemeral
        c.httpMaximumConnectionsPerHost = 4
        c.timeoutIntervalForRequest = 30
        c.httpAdditionalHeaders = ["User-Agent": "DashCast/1.0 (personal iOS navigation app)"]
        let session = URLSession(configuration: c)
        let day = DateFormatter()
        day.locale = Locale(identifier: "en_US_POSIX")
        day.timeZone = TimeZone(identifier: "UTC")
        day.dateFormat = "yyyyMMdd"
        for back in 0..<8 {
            let url = URL(string: "https://build.protomaps.com/\(day.string(from: Date().addingTimeInterval(-86_400 * Double(back)))).pmtiles")!
            guard let start = try await load(url, session, 0, 16_384, missingIsNil: true) else { continue }
            return try PMTiles(url: url, session: session, start: start)
        }
        throw OfflineError("The map file could not be found. Try again later.")
    }

    private static func load(_ url: URL, _ session: URLSession, _ offset: Int, _ length: Int, missingIsNil: Bool = false) async throws -> Data? {
        var request = URLRequest(url: url)
        request.setValue("bytes=\(offset)-\(offset + length - 1)", forHTTPHeaderField: "Range")
        for attempt in 0... {
            do {
                // The body is only read after the status is known: without range support it would be the whole world.
                let (stream, response) = try await session.bytes(for: request)
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                if status == 206, response.expectedContentLength == Int64(length) {
                    var data = Data(capacity: length)
                    for try await byte in stream { data.append(byte) }
                    guard data.count == length else { throw URLError(.networkConnectionLost) }
                    return data
                }
                stream.task.cancel()
                if missingIsNil, status == 404 || status == 403 { return nil }
                throw OfflineError("The map server answered \(status).")
            } catch {
                if attempt >= 3 || Task.isCancelled { throw error }
                try await Task.sleep(for: .seconds(pow(2, Double(attempt))))
            }
        }
        return nil
    }

    nonisolated func data(_ offset: Int, _ length: Int) async throws -> Data {
        try await Self.load(url, session, dataStart + offset, length) ?? Data()
    }

    /// Where each tile is in the file. Tiles that do not exist come back with length 0.
    func locate(_ tiles: [TileID]) async throws -> [Piece] {
        let wanted = tiles.map { (Self.number($0), $0) }
        var missing = Set<Int>()
        var lengths: [Int: Int] = [:]
        for (id, _) in wanted { if let e = Self.find(id, root), e.run == 0, leaves[e.offset] == nil { missing.insert(e.offset); lengths[e.offset] = e.length } }
        for offset in missing.sorted() {
            try Task.checkCancellation()
            guard let raw = try await Self.load(url, session, leafStart + offset, lengths[offset]!) else { continue }
            leaves[offset] = try Self.directory(raw)
        }
        var found: [Int: (length: Int, tiles: [TileID])] = [:]
        var none: [TileID] = []
        for (id, tile) in wanted {
            var e = Self.find(id, root)
            if let leaf = e, leaf.run == 0 { e = leaves[leaf.offset].flatMap { Self.find(id, $0) } }
            if let e, e.run > 0, id < e.id + e.run { found[e.offset, default: (e.length, [])].tiles.append(tile) } else { none.append(tile) }
        }
        var pieces = found.map { Piece(tiles: $0.value.tiles, offset: $0.key, length: $0.value.length) }.sorted { $0.offset < $1.offset }
        if !none.isEmpty { pieces.append(Piece(tiles: none, offset: 0, length: 0)) }
        return pieces
    }

    private static func find(_ id: UInt64, _ entries: [Entry]) -> Entry? {
        var lo = 0, hi = entries.count
        while lo < hi { let mid = (lo + hi) / 2; if entries[mid].id <= id { lo = mid + 1 } else { hi = mid } }
        return lo > 0 ? entries[lo - 1] : nil
    }

    private static func directory(_ zipped: Data) throws -> [Entry] {
        guard let raw = gunzip(zipped) else { throw OfflineError("The map file's index could not be read.") }
        var r = ProtoReader(raw)
        let n = Int(r.varint())
        guard n > 0, n < 1_000_000 else { throw OfflineError("The map file's index could not be read.") }
        var ids: [UInt64] = [], id: UInt64 = 0
        for _ in 0..<n { id &+= r.varint(); ids.append(id) }
        let runs = (0..<n).map { _ in r.varint() }
        let lengths = (0..<n).map { _ in Int(truncatingIfNeeded: r.varint()) }
        var out: [Entry] = []
        out.reserveCapacity(n)
        for i in 0..<n {
            let v = Int(truncatingIfNeeded: r.varint())
            let offset = v == 0 && i > 0 ? out[i - 1].offset + out[i - 1].length : v - 1
            out.append(Entry(id: ids[i], run: runs[i], length: lengths[i], offset: offset))
        }
        guard !r.failed else { throw OfflineError("The map file's index could not be read.") }
        return out
    }

    /// The tile's place on the Hilbert curve that orders the file.
    static func number(_ t: TileID) -> UInt64 {
        var x = t.x, y = t.y, d: UInt64 = 0
        let n = 1 << t.z
        var s = n / 2
        while s > 0 {
            let rx = x & s > 0 ? 1 : 0, ry = y & s > 0 ? 1 : 0
            d += UInt64(s) * UInt64(s) * UInt64((3 * rx) ^ ry)
            if ry == 0 {
                if rx == 1 { x = n - 1 - x; y = n - 1 - y }
                swap(&x, &y)
            }
            s /= 2
        }
        return ((UInt64(1) << UInt64(2 * t.z)) - 1) / 3 + d
    }
}

func gunzip(_ data: Data) -> Data? {
    let b = [UInt8](data)
    guard b.count > 18, b[0] == 0x1f, b[1] == 0x8b, b[2] == 8 else { return nil }
    var at = 10
    if b[3] & 4 != 0 { at += 2 + Int(b[10]) + Int(b[11]) << 8 }
    for flag in [UInt8(8), 16] where b[3] & flag != 0 { while at < b.count, b[at] != 0 { at += 1 }; at += 1 }
    if b[3] & 2 != 0 { at += 2 }
    guard at < b.count - 8 else { return nil }
    return try? (Data(b[at..<b.count - 8]) as NSData).decompressed(using: .zlib) as Data
}

// MARK: - Storage: one small database per area

final class OfflineFile: @unchecked Sendable {
    private var db: OpaquePointer?
    private var select: OpaquePointer?
    private let lock = NSLock()

    init?(_ url: URL) {
        guard sqlite3_open(url.path, &db) == SQLITE_OK,
              sqlite3_exec(db, "CREATE TABLE IF NOT EXISTS tiles(id INTEGER PRIMARY KEY, data BLOB NOT NULL)", nil, nil, nil) == SQLITE_OK,
              sqlite3_prepare_v2(db, "SELECT data FROM tiles WHERE id=?", -1, &select, nil) == SQLITE_OK else { sqlite3_close(db); return nil }
    }

    deinit { sqlite3_finalize(select); sqlite3_close(db) }

    /// nil: not in this area. Empty: in the area, with nothing on it.
    func tile(_ id: TileID) -> Data? {
        lock.lock()
        defer { sqlite3_reset(select); lock.unlock() }
        sqlite3_bind_int64(select, 1, Int64(PMTiles.number(id)))
        guard sqlite3_step(select) == SQLITE_ROW else { return nil }
        let n = Int(sqlite3_column_bytes(select, 0))
        return sqlite3_column_blob(select, 0).map { Data(bytes: $0, count: n) } ?? Data()
    }

    /// True if the query works and gives a row.
    func run(_ sql: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        var s: OpaquePointer?
        defer { sqlite3_finalize(s) }
        return sqlite3_prepare_v2(db, sql, -1, &s, nil) == SQLITE_OK && sqlite3_step(s) == SQLITE_ROW
    }

    func write(_ work: (OpaquePointer?) -> Bool) {
        lock.lock(); defer { lock.unlock() }
        guard sqlite3_exec(db, "BEGIN", nil, nil, nil) == SQLITE_OK else { return }
        if !work(db) || sqlite3_exec(db, "COMMIT", nil, nil, nil) != SQLITE_OK { sqlite3_exec(db, "ROLLBACK", nil, nil, nil) }
    }

    func read(_ sql: String, _ bind: (OpaquePointer?) -> Void) -> [FoundPlace] {
        lock.lock(); defer { lock.unlock() }
        var s: OpaquePointer?, out: [FoundPlace] = []
        defer { sqlite3_finalize(s) }
        guard sqlite3_prepare_v2(db, sql, -1, &s, nil) == SQLITE_OK else { return [] }
        bind(s)
        while sqlite3_step(s) == SQLITE_ROW {
            guard let n = sqlite3_column_text(s, 0), let k = sqlite3_column_text(s, 1) else { continue }
            out.append(FoundPlace(name: String(cString: n), detail: String(cString: k).replacingOccurrences(of: "_", with: " ").capitalized,
                                  point: MKMapPoint(x: sqlite3_column_double(s, 2), y: sqlite3_column_double(s, 3))))
        }
        return out
    }

    func ids() -> Set<UInt64> {
        lock.lock(); defer { lock.unlock() }
        var out = Set<UInt64>(), s: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT id FROM tiles", -1, &s, nil) == SQLITE_OK else { return out }
        while sqlite3_step(s) == SQLITE_ROW { out.insert(UInt64(sqlite3_column_int64(s, 0))) }
        sqlite3_finalize(s)
        return out
    }

    func save(_ tiles: [(TileID, Data)]) throws {
        lock.lock(); defer { lock.unlock() }
        var s: OpaquePointer?
        var ok = sqlite3_exec(db, "BEGIN", nil, nil, nil) == SQLITE_OK
            && sqlite3_prepare_v2(db, "INSERT OR REPLACE INTO tiles VALUES(?,?)", -1, &s, nil) == SQLITE_OK
        for (id, data) in tiles where ok {
            sqlite3_bind_int64(s, 1, Int64(PMTiles.number(id)))
            ok = data.withUnsafeBytes { p in
                (data.isEmpty ? sqlite3_bind_zeroblob(s, 2, 0) : sqlite3_bind_blob(s, 2, p.baseAddress, Int32(data.count), nil)) == SQLITE_OK
                    && sqlite3_step(s) == SQLITE_DONE
            }
            sqlite3_reset(s)
        }
        sqlite3_finalize(s)
        if ok { ok = sqlite3_exec(db, "COMMIT", nil, nil, nil) == SQLITE_OK }
        if !ok { sqlite3_exec(db, "ROLLBACK", nil, nil, nil); throw OfflineError("The map could not be saved. Is the phone's storage full?") }
    }
}

struct ProtoReader {
    private let b: [UInt8]
    private(set) var at = 0
    private(set) var failed = false
    init(_ d: Data) { b = [UInt8](d) }
    var more: Bool { !failed && at < b.count }

    mutating func varint() -> UInt64 {
        var r: UInt64 = 0, s: UInt64 = 0
        while at < b.count, s < 64 {
            let c = b[at]; at += 1
            r |= UInt64(c & 127) << s
            if c < 128 { return r }
            s += 7
        }
        failed = true
        return 0
    }

    mutating func bytes(_ n: Int) -> Data {
        guard n >= 0, n <= b.count - at else { failed = true; return Data() }
        defer { at += n }
        return Data(b[at..<at + n])
    }

    /// The next field's number, with its value as a number or as bytes.
    mutating func field() -> (Int, UInt64, Data) {
        let k = varint()
        switch k & 7 {
        case 0: return (Int(k >> 3), varint(), Data())
        case 1: return (Int(k >> 3), 0, bytes(8))
        case 2: return (Int(k >> 3), 0, bytes(Int(truncatingIfNeeded: varint())))
        case 5: return (Int(k >> 3), 0, bytes(4))
        default: failed = true; return (0, 0, Data())
        }
    }
}

