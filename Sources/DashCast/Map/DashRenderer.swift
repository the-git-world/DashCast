// DashCast — draws what the dash shows, 528x304: the moving map with the next turn, or the wallpaper.
// Everything is Core Graphics on the CPU, which iOS allows while the phone is locked. AGPL-3.0: see NOTICE.

import CoreVideo
import MapKit
import UIKit

/// All one frame needs, copied from the ride on the main thread.
struct DashScene {
    var wallpaper: UIImage?
    var showClock = true
    var dark = false
    var headingUp = true
    var tilted = true
    var bottomRow = BottomRow.progress
    var zoom = 1.0                    // 1 = automatic, bigger = closer
    var position: MKMapPoint?
    var metresPerPoint = 0.15
    var heading = 0.0
    var speed = 0.0                   // m/s
    var track: RouteTrack?
    var along = 0.0
    var next: Maneuver?
    var notice: String?
    var limit: Double?                // km/h
    var cameras: [MKMapPoint] = []
    var alert: (icon: String, text: String)?
    var ringing = false
    var battery: Int?
    var gps: Bool?
}

/// Used from one queue only (it remembers the last position to glide between GPS fixes).
final class DashRenderer: @unchecked Sendable {
    private let tiles = TileStore()
    private var shown: (p: MKMapPoint, heading: Double, metresPerPixel: Double)?
    private var tilt = 0.0 // degrees, glides
    private var ground: CGContext? // the flat map that is then tilted
    private let size = CGSize(width: DashVideo.width, height: DashVideo.height)
    private let accent = UIColor(red: 1, green: 0.48, blue: 0.1, alpha: 1)

    func render(_ scene: DashScene) -> CVPixelBuffer? {
        var pb: CVPixelBuffer?
        let attrs = [kCVPixelBufferCGImageCompatibilityKey: true, kCVPixelBufferCGBitmapContextCompatibilityKey: true,
                     kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary] as CFDictionary
        guard CVPixelBufferCreate(nil, DashVideo.width, DashVideo.height, kCVPixelFormatType_32BGRA, attrs, &pb) == kCVReturnSuccess,
              let buffer = pb else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let ctx = CGContext(
            data: CVPixelBufferGetBaseAddress(buffer), width: DashVideo.width, height: DashVideo.height, bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
        ctx.translateBy(x: 0, y: size.height)
        ctx.scaleBy(x: 1, y: -1)
        UIGraphicsPushContext(ctx)
        defer { UIGraphicsPopContext() }

        if let wallpaper = scene.wallpaper {
            drawWallpaper(wallpaper, scene)
        } else if let position = scene.position {
            drawMap(ctx, buffer, position, scene)
            drawPanels(scene)
        } else {
            UIColor(white: 0.07, alpha: 1).setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
            text("Waiting for GPS…", 26, .semibold, .white, center: CGPoint(x: 264, y: 150))
        }
        if scene.ringing { drawCall() }
        if let notice = scene.notice { pill(notice, y: 214) }
        return buffer
    }

    // MARK: Wallpaper

    private func drawWallpaper(_ image: UIImage, _ scene: DashScene) {
        let k = max(size.width / image.size.width, size.height / image.size.height)
        let w = image.size.width * k, h = image.size.height * k
        image.draw(in: CGRect(x: (size.width - w) / 2, y: (size.height - h) / 2, width: w, height: h))
        guard scene.showClock, let ctx = UIGraphicsGetCurrentContext() else { return }
        ctx.saveGState()
        ctx.setShadow(offset: .zero, blur: 10, color: UIColor(white: 0, alpha: 0.85).cgColor)
        text(Self.clock.string(from: Date()), 60, .bold, .white, center: CGPoint(x: 264, y: 236))
        ctx.restoreGState()
    }

    // MARK: Map

    private func drawMap(_ ctx: CGContext, _ buffer: CVPixelBuffer, _ position: MKMapPoint, _ scene: DashScene) {
        // Zoom out with speed; glide toward the newest fix, or jump if it is far away.
        let kmh = scene.speed * 3.6
        let auto = kmh < 30 ? 0.9 : kmh < 60 ? 1.4 : 2.2
        let wantedMpp = auto / scene.zoom
        let wantedHeading = scene.headingUp ? scene.heading : 0
        var s = shown ?? (position, wantedHeading, wantedMpp)
        if s.p.distance(to: position) > 300 { s = (position, wantedHeading, wantedMpp) }
        s.p.x += (position.x - s.p.x) * 0.35
        s.p.y += (position.y - s.p.y) * 0.35
        s.heading += RouteTrack.angleDifference(s.heading, wantedHeading) * 0.25
        s.metresPerPixel += (wantedMpp - s.metresPerPixel) * 0.12
        shown = s

        let anchor = CGPoint(x: 264, y: scene.headingUp ? 200 : 165)
        let k = scene.metresPerPoint / s.metresPerPixel // pixels per map point
        // 3D looks along the road ahead, so only when the map turns with the bike; flat again when zoomed out.
        let wantedTilt = scene.tilted && scene.headingUp ? 48 * max(0, min(1, (scene.zoom - 0.45) / 0.3)) : 0
        tilt += (wantedTilt - tilt) * 0.2
        if abs(wantedTilt - tilt) < 0.5 { tilt = wantedTilt }

        if tilt > 0 {
            let view = Tilt(degrees: tilt, anchor: anchor, size: size)
            if let flat = groundContext(view) {
                drawGround(flat, s, k, view.area, scene)
                view.copy(from: flat, to: buffer)
            }
        } else {
            ctx.saveGState()
            ctx.translateBy(x: anchor.x, y: anchor.y)
            drawGround(ctx, s, k, CGRect(x: -anchor.x, y: -anchor.y, width: size.width, height: size.height), scene)
            ctx.restoreGState()
        }

        // The rider's arrow.
        ctx.saveGState()
        ctx.translateBy(x: anchor.x, y: anchor.y)
        ctx.scaleBy(x: 1, y: 0.35 + 0.65 * cos(tilt * .pi / 180))
        ctx.rotate(by: (scene.heading - s.heading) * .pi / 180)
        let puck = CGMutablePath()
        puck.addLines(between: [CGPoint(x: 0, y: -19), CGPoint(x: 14, y: 15), CGPoint(x: 0, y: 7), CGPoint(x: -14, y: 15)])
        puck.closeSubpath()
        ctx.addPath(puck); ctx.setFillColor(accent.cgColor); ctx.setStrokeColor(UIColor.white.cgColor); ctx.setLineWidth(4)
        ctx.setLineJoin(.round); ctx.strokePath()
        ctx.addPath(puck); ctx.fillPath()
        ctx.restoreGState()
    }

    /// A camera leaning forward over the map. `area` is the part of the flat map it sees, around the rider.
    private struct Tilt {
        let c: Double, s: Double, anchor: CGPoint, size: CGSize, area: CGRect
        static let f = 480.0

        init(degrees: Double, anchor: CGPoint, size: CGSize) {
            (c, s) = (cos(degrees * .pi / 180), sin(degrees * .pi / 180))
            self.anchor = anchor
            self.size = size
            let top = Self.ahead(anchor.y, c, s), bottom = Self.ahead(anchor.y - size.height, c, s)
            let half = (size.width / 2 * (1 + top * s / Self.f)).rounded(.up) + 1
            area = CGRect(x: -half, y: -top.rounded(.up) - 1, width: half * 2, height: (top - bottom).rounded(.up) + 3)
        }

        /// How far ahead on the flat map a height above the rider on the screen is.
        static func ahead(_ y: Double, _ c: Double, _ s: Double) -> Double { f * y / (f * c - y * s) }

        /// Every screen row is one row of the flat map, shrunk; far rows average several of its pixels.
        func copy(from flat: CGContext, to buffer: CVPixelBuffer) {
            guard let src = flat.data?.assumingMemoryBound(to: UInt8.self), let dst = CVPixelBufferGetBaseAddress(buffer)?.assumingMemoryBound(to: UInt8.self) else { return }
            let sw = flat.width, sh = flat.height, sRow = flat.bytesPerRow, dRow = CVPixelBufferGetBytesPerRow(buffer), w = Int(size.width), h = Int(size.height)
            for y in 0..<h {
                let up = anchor.y - Double(y) - 0.5, v = Self.ahead(up, c, s), shrink = 1 + v * s / Self.f
                let depth = abs(Self.ahead(up + 0.5, c, s) - Self.ahead(up - 0.5, c, s)) // flat rows in this screen row
                let rows = max(1, min(4, Int(depth.rounded()))), cols = max(1, min(4, Int(shrink.rounded())))
                let total = Int32(rows * cols * 256)
                for x in 0..<w {
                    let u = (Double(x) + 0.5 - anchor.x) * shrink - area.minX
                    var b: Int32 = 0, g: Int32 = 0, r: Int32 = 0
                    for j in 0..<rows {
                        let fy = -v - area.minY + ((Double(j) + 0.5) / Double(rows) - 0.5) * depth - 0.5
                        for i in 0..<cols {
                            let fx = u + ((Double(i) + 0.5) / Double(cols) - 0.5) * shrink - 0.5
                            let ix = max(0, min(sw - 2, Int(fx))), iy = max(0, min(sh - 2, Int(fy)))
                            let ax = Int32(max(0, min(1, fx - Double(ix))) * 16), ay = Int32(max(0, min(1, fy - Double(iy))) * 16)
                            let p = src + iy * sRow + ix * 4, q = p + sRow
                            let k0 = (16 - ax) * (16 - ay), k1 = ax * (16 - ay), k2 = (16 - ax) * ay, k3 = ax * ay
                            b += Int32(p[0]) * k0 + Int32(p[4]) * k1 + Int32(q[0]) * k2 + Int32(q[4]) * k3
                            g += Int32(p[1]) * k0 + Int32(p[5]) * k1 + Int32(q[1]) * k2 + Int32(q[5]) * k3
                            r += Int32(p[2]) * k0 + Int32(p[6]) * k1 + Int32(q[2]) * k2 + Int32(q[6]) * k3
                        }
                    }
                    let o = dst + y * dRow + x * 4
                    o[0] = UInt8(b / total); o[1] = UInt8(g / total); o[2] = UInt8(r / total); o[3] = 255
                }
            }
        }
    }

    private func groundContext(_ view: Tilt) -> CGContext? {
        let w = Int(view.area.width), h = Int(view.area.height)
        if ground?.width != w || ground?.height != h {
            ground = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                               bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
            ground?.translateBy(x: -view.area.minX, y: CGFloat(h) + view.area.minY)
            ground?.scaleBy(x: 1, y: -1)
        }
        return ground
    }

    /// The map and route from above, with the rider at (0, 0). `area` is what will be seen.
    private func drawGround(_ ctx: CGContext, _ s: (p: MKMapPoint, heading: Double, metresPerPixel: Double), _ k: Double, _ area: CGRect, _ scene: DashScene) {
        UIGraphicsPushContext(ctx)
        ctx.saveGState()
        defer { ctx.restoreGState(); UIGraphicsPopContext() }
        (scene.dark ? UIColor(white: 0.11, alpha: 1) : UIColor(red: 0.93, green: 0.92, blue: 0.89, alpha: 1)).setFill()
        ctx.fill(area)
        ctx.rotate(by: -s.heading * .pi / 180)
        let turn = CGAffineTransform(rotationAngle: -s.heading * .pi / 180)

        // Tiles: MapKit's map points are the same Mercator square as OSM tiles, 2^28 points wide.
        let z = max(3, min(18, Int((20 + log2(k)).rounded(.up))))
        let side = pow(2, Double(28 - z))
        let reach = hypot(max(-area.minX, area.maxX), max(-area.minY, area.maxY)) / k // the farthest corner
        let limit = 1 << z
        var ready: [(TileID, UIImage)] = []
        var stand = Set<TileID>()
        for ty in Int((s.p.y - reach) / side)...Int((s.p.y + reach) / side) {
            for tx in Int((s.p.x - reach) / side)...Int((s.p.x + reach) / side) where ty >= 0 && ty < limit && tx >= 0 && tx < limit {
                // Skip tiles whose circle does not touch what is seen.
                let cx = (Double(tx) + 0.5) * side - s.p.x, cy = (Double(ty) + 0.5) * side - s.p.y
                let round = side * 0.71 * k
                if !area.insetBy(dx: -round, dy: -round).contains(CGPoint(x: cx * k, y: cy * k).applying(turn)) { continue }
                let id = TileID(z: z, x: tx, y: ty)
                if let image = tiles.image(id, dark: scene.dark) { ready.append((id, image)); continue }
                var up = id.parent
                for _ in 0..<4 { // meanwhile, a coarser tile that is already here
                    guard let p = up else { break }
                    if tiles.image(p, dark: scene.dark, load: false) != nil { stand.insert(p); break }
                    up = p.parent
                }
            }
        }
        ctx.interpolationQuality = .medium
        let coarse = stand.sorted { $0.z < $1.z }.compactMap { id in tiles.image(id, dark: scene.dark, load: false).map { (id, $0) } }
        for (id, image) in coarse + ready {
            let t = pow(2, Double(28 - id.z))
            image.draw(in: CGRect(x: (Double(id.x) * t - s.p.x) * k, y: (Double(id.y) * t - s.p.y) * k, width: t * k + 0.6, height: t * k + 0.6))
        }

        if let track = scene.track {
            let from = max(0, track.index(at: scene.along - 400) - 1), to = track.index(at: scene.along + 6_000)
            if to > from {
                let path = CGMutablePath()
                for i in from...to {
                    let q = CGPoint(x: (track.points[i].x - s.p.x) * k, y: (track.points[i].y - s.p.y) * k)
                    i == from ? path.move(to: q) : path.addLine(to: q)
                }
                ctx.setLineJoin(.round); ctx.setLineCap(.round)
                for (width, color) in [(13.0, UIColor.white), (9.0, UIColor(red: 0.1, green: 0.42, blue: 1, alpha: 1))] {
                    ctx.addPath(path); ctx.setLineWidth(width); ctx.setStrokeColor(color.cgColor); ctx.strokePath()
                }
            }
            if let next = scene.next {
                for stop in track.stops { mark("mappin.circle.fill", track.point(at: stop), .systemBlue, ctx, s, k) }
                let p = track.point(at: next.at)
                let r = CGRect(x: (p.x - s.p.x) * k - 7, y: (p.y - s.p.y) * k - 7, width: 14, height: 14)
                ctx.setFillColor(UIColor.white.cgColor); ctx.fillEllipse(in: r)
                ctx.setStrokeColor(accent.cgColor); ctx.setLineWidth(4); ctx.strokeEllipse(in: r)
            }
        }
        for c in scene.cameras { mark("camera.fill", c, .systemRed, ctx, s, k) }
    }

    /// A round symbol on the map that stays upright.
    private func mark(_ symbol: String, _ p: MKMapPoint, _ color: UIColor, _ ctx: CGContext, _ s: (p: MKMapPoint, heading: Double, metresPerPixel: Double), _ k: Double) {
        let q = CGPoint(x: (p.x - s.p.x) * k, y: (p.y - s.p.y) * k)
        guard hypot(q.x, q.y) < 1_200 else { return }
        ctx.saveGState()
        ctx.translateBy(x: q.x, y: q.y)
        ctx.rotate(by: s.heading * .pi / 180)
        ctx.setFillColor(UIColor.white.cgColor); ctx.fillEllipse(in: CGRect(x: -16, y: -16, width: 32, height: 32))
        if let i = UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 18, weight: .bold))?.withTintColor(color, renderingMode: .alwaysOriginal) {
            i.draw(at: CGPoint(x: -i.size.width / 2, y: -i.size.height / 2))
        }
        ctx.restoreGState()
    }

    private func drawCall() {
        UIColor(red: 0.1, green: 0.6, blue: 0.25, alpha: 1).setFill()
        UIBezierPath(roundedRect: CGRect(x: 124, y: 10, width: 280, height: 62), cornerRadius: 18).fill()
        if let i = UIImage(systemName: "phone.fill", withConfiguration: UIImage.SymbolConfiguration(pointSize: 26, weight: .bold))?.withTintColor(.white, renderingMode: .alwaysOriginal) {
            i.draw(at: CGPoint(x: 160 - i.size.width / 2, y: 41 - i.size.height / 2))
        }
        text("Incoming call", 25, .bold, .white, center: CGPoint(x: 280, y: 41))
    }

    /// Speed limit on the right, the phone's battery and GPS on the left, a warning under the next turn.
    private func drawStatus(_ scene: DashScene, _ ink: UIColor) {
        if let limit = scene.limit {
            let over = scene.speed * 3.6 > limit + 5, c = CGPoint(x: 462, y: 130)
            (over ? UIColor.systemRed : .white).setFill()
            UIBezierPath(ovalIn: CGRect(x: c.x - 27, y: c.y - 27, width: 54, height: 54)).fill()
            UIColor.systemRed.setStroke()
            let ring = UIBezierPath(ovalIn: CGRect(x: c.x - 23, y: c.y - 23, width: 46, height: 46))
            ring.lineWidth = 7
            ring.stroke()
            text("\(Units.speed(limit / 3.6))", 22, .heavy, over ? .white : .black, center: c)
        }
        if let gps = scene.gps {
            // One small line: the battery, and a dot that is green with a good GPS position and red without.
            let w: CGFloat = scene.battery == nil ? 18 : 50, box = CGRect(x: 38, y: 118, width: w, height: 18)
            ink.setFill()
            UIBezierPath(roundedRect: box, cornerRadius: 9).fill()
            (gps ? UIColor.systemGreen : .systemRed).setFill()
            UIBezierPath(ovalIn: CGRect(x: box.minX + 6, y: box.midY - 3, width: 6, height: 6)).fill()
            if let b = scene.battery { text("\(b)%", 12, .bold, b <= 20 ? .systemRed : .white, center: CGPoint(x: box.minX + 30, y: box.midY)) }
        }
        if let alert = scene.alert {
            let font = UIFont.systemFont(ofSize: 17, weight: .bold)
            let w = min(260, (alert.text as NSString).size(withAttributes: [.font: font]).width.rounded(.up) + 1), y: CGFloat = scene.next == nil ? 26 : 90
            ink.setFill()
            UIBezierPath(roundedRect: CGRect(x: 264 - (w + 48) / 2, y: y - 14, width: w + 48, height: 28), cornerRadius: 14).fill()
            if let i = UIImage(systemName: alert.icon, withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .bold))?.withTintColor(accent, renderingMode: .alwaysOriginal) {
                i.draw(at: CGPoint(x: 264 - (w + 48) / 2 + 20 - i.size.width / 2, y: y - i.size.height / 2))
            }
            text(alert.text, 17, .bold, .white, in: CGRect(x: 264 - (w + 48) / 2 + 36, y: y - 10.5, width: w, height: 22))
        }
    }

    // MARK: Panels. Kept near the middle: the dash is round, so the corners may be cut off.

    private func drawPanels(_ scene: DashScene) {
        let ink = UIColor(white: 0.04, alpha: 0.86)
        if let next = scene.next {
            let box = CGRect(x: 84, y: 10, width: 360, height: 62)
            ink.setFill()
            UIBezierPath(roundedRect: box, cornerRadius: 18).fill()
            let config = UIImage.SymbolConfiguration(pointSize: 32, weight: .bold)
            if let icon = UIImage(systemName: next.symbol, withConfiguration: config)?.withTintColor(accent, renderingMode: .alwaysOriginal) {
                icon.draw(at: CGPoint(x: 120 - icon.size.width / 2, y: 41 - icon.size.height / 2))
            }
            text(distanceText(next.at - scene.along), 27, .bold, .white, in: CGRect(x: 152, y: 13, width: 282, height: 33))
            text(next.text, 17, .medium, UIColor(white: 0.85, alpha: 1), in: CGRect(x: 152, y: 45, width: 282, height: 23))
        }

        drawStatus(scene, ink)

        let compass = scene.bottomRow == .compass || (scene.bottomRow == .progress && scene.track == nil)
        let speed = speedText(scene.speed)
        if compass {
            drawCompass(scene, speed, ink)
        } else {
            var parts = [speed]
            var done: Double?
            if let track = scene.track {
                let left = max(0, track.length - scene.along)
                parts.append(distanceText(left))
                let seconds = track.length > 0 ? track.expectedTime * left / track.length : 0
                parts.append("ETA " + Self.clock.string(from: Date().addingTimeInterval(seconds)))
                if scene.bottomRow == .progress, track.length > 0 { done = max(0, min(1, scene.along / track.length)) }
            } else {
                parts.append(Self.clock.string(from: Date()))
            }
            ink.setFill()
            let width: CGFloat = scene.track == nil ? 210 : 316
            UIBezierPath(roundedRect: CGRect(x: 264 - width / 2, y: done == nil ? 252 : 244, width: width, height: done == nil ? 32 : 40), cornerRadius: 16).fill()
            text(parts.joined(separator: "  ·  "), 18, .semibold, .white, center: CGPoint(x: 264, y: done == nil ? 268 : 259))
            if let done {
                let bar = CGRect(x: 126, y: 272, width: 276, height: 6)
                UIColor(white: 1, alpha: 0.25).setFill()
                UIBezierPath(roundedRect: bar, cornerRadius: 3).fill()
                accent.setFill()
                UIBezierPath(roundedRect: CGRect(x: bar.minX, y: bar.minY, width: max(6, bar.width * done), height: 6), cornerRadius: 3).fill()
                UIColor.white.setFill()
                UIBezierPath(ovalIn: CGRect(x: bar.minX + bar.width * done - 5, y: bar.midY - 5, width: 10, height: 10)).fill()
            }
        }
        text("© OpenStreetMap", 9, .regular, scene.dark ? .lightGray : .darkGray, center: CGPoint(x: 264, y: 293))
    }

    /// Speed, a strip of compass directions with the bike's in the middle, and the time.
    private func drawCompass(_ scene: DashScene, _ speed: String, _ ink: UIColor) {
        guard let ctx = UIGraphicsGetCurrentContext() else { return }
        ink.setFill()
        UIBezierPath(roundedRect: CGRect(x: 104, y: 246, width: 320, height: 38), cornerRadius: 18).fill()
        text(speed, 16, .semibold, .white, center: CGPoint(x: 144, y: 265))
        text(Self.clock.string(from: Date()), 16, .semibold, .white, center: CGPoint(x: 383, y: 265))
        let strip = CGRect(x: 186, y: 246, width: 156, height: 38), perDegree = 1.3
        ctx.saveGState()
        ctx.clip(to: strip)
        for (i, name) in ["N", "NE", "E", "SE", "S", "SW", "W", "NW"].enumerated() {
            for step in 0..<3 {
                let x = 264 + RouteTrack.angleDifference(scene.heading, Double(i * 45 + step * 15)) * perDegree
                guard abs(x - 264) < 95 else { continue }
                if step == 0 {
                    text(name, name.count == 1 ? 18 : 13, .bold, name == "N" ? accent : .white, center: CGPoint(x: x, y: 268))
                } else {
                    UIColor(white: 1, alpha: 0.45).setFill()
                    ctx.fill(CGRect(x: x - 0.75, y: 264, width: 1.5, height: 8))
                }
            }
        }
        ctx.restoreGState()
        accent.setFill()
        let mark = UIBezierPath()
        mark.move(to: CGPoint(x: 258, y: 247)); mark.addLine(to: CGPoint(x: 270, y: 247)); mark.addLine(to: CGPoint(x: 264, y: 255))
        mark.close()
        mark.fill()
    }

    private func pill(_ line: String, y: CGFloat) {
        accent.setFill()
        UIBezierPath(roundedRect: CGRect(x: 134, y: y, width: 260, height: 32), cornerRadius: 16).fill()
        text(line, 17, .bold, .black, center: CGPoint(x: 264, y: y + 16))
    }

    // MARK: Text

    private static let clock: DateFormatter = {
        let f = DateFormatter()
        f.timeStyle = .short
        return f
    }()

    private func attributes(_ size: CGFloat, _ weight: UIFont.Weight, _ color: UIColor) -> [NSAttributedString.Key: Any] {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        return [.font: UIFont.systemFont(ofSize: size, weight: weight), .foregroundColor: color, .paragraphStyle: style]
    }

    private func text(_ s: String, _ size: CGFloat, _ weight: UIFont.Weight, _ color: UIColor, in rect: CGRect) {
        (s as NSString).draw(with: rect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: attributes(size, weight, color), context: nil)
    }

    private func text(_ s: String, _ size: CGFloat, _ weight: UIFont.Weight, _ color: UIColor, center: CGPoint) {
        let a = attributes(size, weight, color), b = (s as NSString).size(withAttributes: a)
        (s as NSString).draw(at: CGPoint(x: center.x - b.width / 2, y: center.y - b.height / 2), withAttributes: a)
    }
}
