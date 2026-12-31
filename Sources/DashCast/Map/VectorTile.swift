// DashCast — draws a downloaded map tile (Mapbox Vector Tile format, Protomaps layers) as a 256x256 picture on the CPU.
// AGPL-3.0: see NOTICE.

import UIKit

final class VectorTile: @unchecked Sendable {
    private enum Fill { case water, green, sand, area, building }
    private enum Road: Int { case path, rail, service, minor, tertiary, major, highway }
    private struct Shape { let path: CGPath; let box: CGRect }
    private struct Way { let shape: Shape; let road: Road; let rank: Int; let name: String?; let lines: [[CGPoint]] }
    private struct Point { let at: CGPoint; let name: String; let rank: Int; let place: Bool }
    private struct Label { let text: NSAttributedString; let halo: NSAttributedString; let size: CGSize; let at: CGPoint; let angle: Double; let box: CGRect }

    private var fills: [(Fill, Shape)] = []
    private var streams: [Shape] = []
    private var ways: [Way] = []
    private var points: [Point] = []
    private var labels: [String: [Label]] = [:]
    private let lock = NSLock()

    /// All shapes are kept in 0...1 across the tile.
    init(_ data: Data) {
        var r = ProtoReader(data)
        while r.more { let (n, _, d) = r.field(); if n == 3 { layer(d) } }
        let order: [Fill] = [.area, .green, .sand, .water, .building]
        fills = order.flatMap { f in fills.filter { $0.0 == f } }
        ways.sort { ($0.road.rawValue, $0.rank) < ($1.road.rawValue, $1.rank) }
        points.sort { ($0.place ? 0 : 1, -$0.rank) < ($1.place ? 0 : 1, -$1.rank) }
    }

    private func layer(_ d: Data) {
        var r = ProtoReader(d), name = "", extent = 4096.0
        var keys: [String] = [], values: [(text: String?, number: Int)] = [], features: [Data] = []
        while r.more {
            let (n, v, d) = r.field()
            switch n {
            case 1: name = String(decoding: d, as: UTF8.self)
            case 2: features.append(d)
            case 3: keys.append(String(decoding: d, as: UTF8.self))
            case 4:
                var q = ProtoReader(d), value: (String?, Int) = (nil, 0)
                while q.more {
                    let (k, v, d) = q.field()
                    if k == 1 { value.0 = String(decoding: d, as: UTF8.self) }
                    if k == 4 || k == 5 || k == 7 { value.1 = Int(truncatingIfNeeded: v) }
                    if k == 6 { value.1 = Int(Int64(bitPattern: v >> 1) ^ -Int64(bitPattern: v & 1)) }
                }
                values.append(value)
            case 5: extent = Double(max(1, v))
            default: break
            }
        }
        guard ["water", "landuse", "buildings", "roads", "places", "pois"].contains(name) else { return }
        for f in features {
            var r = ProtoReader(f), tags: [String: (text: String?, number: Int)] = [:], kind = 0, shape = Data()
            while r.more {
                let (n, v, d) = r.field()
                if n == 2 {
                    var q = ProtoReader(d)
                    while q.more { let k = Int(truncatingIfNeeded: q.varint()), v = Int(truncatingIfNeeded: q.varint()); if keys.indices.contains(k), values.indices.contains(v) { tags[keys[k]] = values[v] } }
                }
                if n == 3 { kind = Int(truncatingIfNeeded: v) }
                if n == 4 { shape = d }
            }
            add(name, kind, tags, Self.lines(shape, extent))
        }
    }

    private static func lines(_ d: Data, _ extent: Double) -> [[CGPoint]] {
        var r = ProtoReader(d), out: [[CGPoint]] = [], x = 0, y = 0
        func step(_ v: UInt64) -> Int { Int(Int64(bitPattern: v >> 1) ^ -Int64(bitPattern: v & 1)) }
        while r.more {
            let c = r.varint(), command = c & 7
            guard command == 1 || command == 2 else { continue } // 7 closes a ring; filling does that anyway
            for _ in 0..<(c >> 3) {
                guard r.more else { break }
                x &+= step(r.varint()); y &+= step(r.varint())
                let p = CGPoint(x: Double(x) / extent, y: Double(y) / extent)
                if command == 1 || out.isEmpty { out.append([p]) } else { out[out.count - 1].append(p) }
            }
        }
        return out
    }

    private func add(_ layer: String, _ kind: Int, _ tags: [String: (text: String?, number: Int)], _ lines: [[CGPoint]]) {
        let what = tags["kind"]?.text ?? "", detail = tags["kind_detail"]?.text ?? ""
        let name = tags["name:en"]?.text ?? tags["name"]?.text
        if kind == 1 {
            guard let name, let p = lines.first?.first, p.x >= 0, p.y >= 0, p.x < 1, p.y < 1 else { return }
            if layer == "places" { points.append(Point(at: p, name: name, rank: tags["population_rank"]?.number ?? 0, place: true)) }
            if layer == "pois", ["hospital", "station", "fuel", "aerodrome"].contains(what) { points.append(Point(at: p, name: name, rank: what == "fuel" ? 2 : 1, place: false)) }
            return
        }
        let path = CGMutablePath()
        for l in lines where l.count > 1 { path.addLines(between: l); if kind == 3 { path.closeSubpath() } }
        guard !path.isEmpty else { return }
        let shape = Shape(path: path, box: path.boundingBox)
        switch layer {
        case "water": kind == 3 ? fills.append((.water, shape)) : streams.append(shape)
        case "buildings": if kind == 3 { fills.append((.building, shape)) }
        case "landuse" where kind == 3:
            switch what {
            case "park", "garden", "forest", "wood", "grass", "meadow", "golf_course", "pitch", "nature_reserve", "national_park", "protected_area",
                 "cemetery", "recreation_ground", "orchard", "scrub", "wetland", "farmland", "zoo", "playground": fills.append((.green, shape))
            case "beach", "sand": fills.append((.sand, shape))
            case "aerodrome", "hospital", "school", "university", "college", "industrial", "railway", "military", "commercial": fills.append((.area, shape))
            default: break
            }
        case "roads" where kind == 2:
            let road: Road
            switch (what, detail) {
            case ("highway", _): road = .highway
            case ("major_road", "tertiary"), ("major_road", "tertiary_link"): road = .tertiary
            case ("major_road", _): road = .major
            case ("minor_road", "service"): road = .service
            case ("minor_road", _), ("other", "living_street"): road = .minor
            case ("rail", _): road = .rail
            case ("path", _): road = .path
            default: return
            }
            ways.append(Way(shape: shape, road: road, rank: tags["sort_rank"]?.number ?? 0, name: road.rawValue >= Road.service.rawValue ? name ?? tags["ref"]?.text : nil, lines: lines))
        default: break
        }
    }

    // MARK: Drawing

    /// Draws tile `id`, which is this tile or lies inside it (`own` is this tile's own number).
    func image(_ id: TileID, own: TileID, dark: Bool, scale: CGFloat = 1) -> UIImage? {
        let deeper = id.z - own.z, parts = CGFloat(1 << deeper), side = 256 * parts
        let corner = CGPoint(x: CGFloat(id.x - own.x << deeper) * 256, y: CGFloat(id.y - own.y << deeper) * 256)
        guard let ctx = CGContext(data: nil, width: Int(256 * scale), height: Int(256 * scale), bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
        func c(_ light: UInt32, _ night: UInt32) -> CGColor {
            let v = dark ? night : light
            return CGColor(red: CGFloat(v >> 16) / 255, green: CGFloat(v >> 8 & 255) / 255, blue: CGFloat(v & 255) / 255, alpha: 1)
        }
        ctx.scaleBy(x: scale, y: scale)
        ctx.setFillColor(c(0xF1EEE7, 0x1B1E24)); ctx.fill(CGRect(x: 0, y: 0, width: 256, height: 256))
        ctx.translateBy(x: 0, y: 256); ctx.scaleBy(x: 1, y: -1)
        ctx.translateBy(x: -corner.x, y: -corner.y)

        let seen = CGRect(x: corner.x / side, y: corner.y / side, width: 1 / parts, height: 1 / parts).insetBy(dx: -24 / side, dy: -24 / side)
        ctx.saveGState()
        ctx.scaleBy(x: side, y: side)
        for (kind, s) in fills where s.box.intersects(seen) {
            switch kind {
            case .water: ctx.setFillColor(c(0x9CCBE3, 0x16344A))
            case .green: ctx.setFillColor(c(0xCBE5B8, 0x1D3226))
            case .sand: ctx.setFillColor(c(0xF3E5B5, 0x35311F))
            case .area: ctx.setFillColor(c(0xE8E4DD, 0x22262D))
            case .building: ctx.setFillColor(c(0xDFD8CD, 0x282C34))
            }
            ctx.addPath(s.path); ctx.fillPath(using: .evenOdd)
        }
        ctx.setLineCap(.round); ctx.setLineJoin(.round)
        ctx.setStrokeColor(c(0x9CCBE3, 0x16344A)); ctx.setLineWidth(3 / side)
        for s in streams where s.box.insetBy(dx: -0.001, dy: -0.001).intersects(seen) { ctx.addPath(s.path); ctx.strokePath() }

        let grow = pow(1.4, Double(id.z - 16))
        let visible = ways.filter { $0.shape.box.insetBy(dx: -0.001, dy: -0.001).intersects(seen) }
        func width(_ r: Road) -> CGFloat {
            let w: Double = switch r { case .path: 1.3; case .rail: 1.6; case .service: 3; case .minor: 5.5; case .tertiary: 7.5; case .major: 9; case .highway: 11 }
            return w * grow
        }
        for w in visible where w.road.rawValue >= Road.service.rawValue { // edges first, so crossings stay open
            ctx.setStrokeColor(c(w.road.rawValue >= Road.major.rawValue ? 0xC98B2E : 0xBDB6AA, 0x0E1014))
            ctx.setLineWidth((width(w.road) + 2) / side)
            ctx.addPath(w.shape.path); ctx.strokePath()
        }
        for w in visible {
            switch w.road {
            case .path: ctx.setStrokeColor(c(0xC9A98F, 0x4A4640))
            case .rail: ctx.setStrokeColor(c(0x8E8E96, 0x5A5E68))
            case .service, .minor: ctx.setStrokeColor(c(0xFFFFFF, 0x4A505C))
            case .tertiary: ctx.setStrokeColor(c(0xFFF3B8, 0x626A78))
            case .major: ctx.setStrokeColor(c(0xFFD56B, 0x8A7340))
            case .highway: ctx.setStrokeColor(c(0xFF9F45, 0xB0702E))
            }
            ctx.setLineWidth(width(w.road) / side)
            ctx.addPath(w.shape.path); ctx.strokePath()
        }
        ctx.restoreGState()

        UIGraphicsPushContext(ctx)
        let part = CGRect(origin: corner, size: CGSize(width: 256, height: 256))
        for l in labels(side, dark) where l.box.intersects(part) {
            ctx.saveGState()
            ctx.translateBy(x: l.at.x, y: l.at.y)
            ctx.rotate(by: l.angle)
            let p = CGPoint(x: -l.size.width / 2, y: -l.size.height / 2)
            l.halo.draw(at: p)
            l.text.draw(at: p)
            ctx.restoreGState()
        }
        UIGraphicsPopContext()
        return ctx.makeImage().map { UIImage(cgImage: $0) }
    }

    /// Names, placed once for the whole tile so that neighbouring parts agree. None may overlap or cross the tile's edge.
    private func labels(_ side: CGFloat, _ dark: Bool) -> [Label] {
        lock.lock(); defer { lock.unlock() }
        let key = "\(Int(side))\(dark)"
        if let done = labels[key] { return done }
        var out: [Label] = [], used: [String: [CGPoint]] = [:]
        let whole = CGRect(x: 0, y: 0, width: side, height: side)

        func place(_ s: String, _ font: UIFont, _ ink: UIColor, at p: CGPoint, angle: Double) {
            if used[s]?.contains(where: { hypot($0.x - p.x, $0.y - p.y) < 320 }) == true { return }
            let halo = dark ? UIColor(white: 0.05, alpha: 1) : .white
            let text = NSAttributedString(string: s, attributes: [.font: font, .foregroundColor: ink])
            let size = text.size()
            let w = abs(cos(angle)) * size.width + abs(sin(angle)) * size.height, h = abs(sin(angle)) * size.width + abs(cos(angle)) * size.height
            let box = CGRect(x: p.x - w / 2, y: p.y - h / 2, width: w, height: h).insetBy(dx: -3, dy: -3)
            guard whole.contains(box), !out.contains(where: { $0.box.intersects(box) }) else { return }
            out.append(Label(text: text, halo: NSAttributedString(string: s, attributes: [.font: font, .foregroundColor: halo, .strokeColor: halo, .strokeWidth: 22]),
                             size: size, at: p, angle: angle, box: box))
            used[s, default: []].append(p)
        }

        let ink = dark ? UIColor(white: 0.86, alpha: 1) : UIColor(white: 0.2, alpha: 1)
        for p in points {
            let color = p.place ? ink : dark ? UIColor(red: 0.95, green: 0.6, blue: 0.6, alpha: 1) : UIColor(red: 0.7, green: 0.1, blue: 0.2, alpha: 1)
            place(p.name, .systemFont(ofSize: p.place ? 20 : 15, weight: p.place ? .bold : .semibold), color, at: CGPoint(x: p.at.x * side, y: p.at.y * side), angle: 0)
        }
        for w in ways.reversed() { // the biggest roads first
            guard let name = w.name, w.road != .service || side >= 1024 else { continue }
            let font = UIFont.systemFont(ofSize: w.road.rawValue >= Road.major.rawValue ? 17 : 15, weight: .semibold)
            let need = (name as NSString).size(withAttributes: [.font: font]).width + 6
            for l in w.lines { if let (p, angle) = Self.straight(l.map { CGPoint(x: $0.x * side, y: $0.y * side) }, need) { place(name, font, ink, at: p, angle: angle) } }
        }
        labels[key] = out
        return out
    }

    /// The middle and direction of a nearly straight stretch at least `need` long.
    private static func straight(_ l: [CGPoint], _ need: CGFloat) -> (CGPoint, Double)? {
        var from = 0, best: (CGFloat, Int, Int)?
        guard l.count > 1 else { return nil }
        for i in 1..<l.count {
            while from < i - 1 { // drop the start until everything between lies close to the straight line
                let a = l[from], b = l[i], d = max(0.001, hypot(b.x - a.x, b.y - a.y))
                if (from + 1..<i).allSatisfy({ abs((b.x - a.x) * (a.y - l[$0].y) - (a.x - l[$0].x) * (b.y - a.y)) / d < 5 }) { break }
                from += 1
            }
            let d = hypot(l[i].x - l[from].x, l[i].y - l[from].y)
            if d > best?.0 ?? 0 { best = (d, from, i) }
        }
        guard let (d, a, b) = best, d >= need else { return nil }
        var angle = atan2(l[b].y - l[a].y, l[b].x - l[a].x)
        if angle > .pi / 2 { angle -= .pi } else if angle <= -.pi / 2 { angle += .pi } // never upside down
        return (CGPoint(x: (l[a].x + l[b].x) / 2, y: (l[a].y + l[b].y) / 2), angle)
    }
}
