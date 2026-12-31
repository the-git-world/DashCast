// DashCast — OpenStreetMap tiles, kept in memory and on disk. Drawn on the CPU, so the map also works with the phone
// locked. Downloaded maps (OfflineMaps.swift) come first; OSM tiles fill in the rest. Loads only what is on the dash (OSM's tile policy forbids bulk downloads). AGPL-3.0: see NOTICE.

import Foundation
import UIKit

final class TileStore: @unchecked Sendable {
    private let memory = NSCache<NSString, UIImage>()
    private let lock = NSLock()
    private var loading = Set<TileID>()
    private var retryAfter: [TileID: Date] = [:]
    private let queue = DispatchQueue(label: "tiles", qos: .userInitiated, attributes: .concurrent)
    private static let folder = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("tiles")
    private static let cleared = Notification.Name("TilesCleared")
    private var folder: URL { Self.folder }
    private let session: URLSession
    private let vectors = NSCache<NSString, VectorTile>()

    init() {
        memory.countLimit = 160
        try? FileManager.default.createDirectory(at: Self.folder, withIntermediateDirectories: true)
        let c = URLSessionConfiguration.default
        c.httpMaximumConnectionsPerHost = 2
        c.timeoutIntervalForRequest = 15
        c.httpAdditionalHeaders = ["User-Agent": "DashCast/1.0 (personal iOS navigation app)"]
        session = URLSession(configuration: c)
        vectors.countLimit = 24
        NotificationCenter.default.addObserver(forName: OfflineTiles.changed, object: nil, queue: nil) { [weak self] _ in
            self?.vectors.removeAllObjects()
            self?.memory.removeAllObjects()
        }
        NotificationCenter.default.addObserver(forName: Self.cleared, object: nil, queue: nil) { [weak self] _ in self?.memory.removeAllObjects() }
    }

    static func cacheSize() -> (files: Int, bytes: Int) {
        let all = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        return (all.count, all.reduce(0) { $0 + ((try? $1.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0) })
    }

    /// Only the pictures loaded while riding. Downloaded maps are kept elsewhere.
    static func clearCache() {
        for f in (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [] { try? FileManager.default.removeItem(at: f) }
        NotificationCenter.default.post(name: cleared, object: nil)
    }

    /// The tile if it is ready; otherwise nil, and it starts loading.
    func image(_ id: TileID, dark: Bool, load: Bool = true) -> UIImage? {
        let key = (dark ? "d" : "l") + (id.key as String) as NSString
        if let hit = memory.object(forKey: key) { return hit }
        guard load else { return nil }
        lock.lock()
        let wait = loading.contains(id) || (retryAfter[id].map { $0 > Date() } ?? false)
        if !wait { loading.insert(id) }
        lock.unlock()
        if !wait { queue.async { self.fetch(id, dark: dark, key: key) } }
        return nil
    }

    /// From a downloaded map. Past its street detail (zoom 15), the same tile is drawn bigger.
    func offline(_ id: TileID, dark: Bool, scale: CGFloat = 1) -> UIImage? {
        let up = max(0, id.z - PMTiles.detailZoom)
        let own = TileID(z: id.z - up, x: id.x >> up, y: id.y >> up)
        if let v = vectors.object(forKey: own.key) { return v.image(id, own: own, dark: dark, scale: scale) }
        guard let zipped = OfflineTiles.shared.data(own), let raw = zipped.isEmpty ? zipped : gunzip(zipped) else { return nil }
        let v = VectorTile(raw)
        vectors.setObject(v, forKey: own.key)
        return v.image(id, own: own, dark: dark, scale: scale)
    }

    private func fetch(_ id: TileID, dark: Bool, key: NSString) {
        if let image = offline(id, dark: dark) {
            memory.setObject(image, forKey: key)
            finish(id, failed: false)
            return
        }
        if Internet.shared.isOff, !FileManager.default.fileExists(atPath: folder.appendingPathComponent("\(id.key).png").path) { finish(id, failed: true); return }
        let file = folder.appendingPathComponent("\(id.key).png")
        let saved = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.modificationDate] as? Date
        if let data = try? Data(contentsOf: file) {
            let ok = keep(data, dark: dark, key: key)
            if ok, let saved, Date().timeIntervalSince(saved) < 14 * 86_400 { finish(id, failed: false); return }
        }
        let url = URL(string: "https://tile.openstreetmap.org/\(id.z)/\(id.x)/\(id.y).png")!
        session.dataTask(with: url) { [self] data, response, _ in
            var ok = false
            if let data, (response as? HTTPURLResponse)?.statusCode == 200 {
                ok = keep(data, dark: dark, key: key)
                if ok { try? data.write(to: file, options: [.atomic, .noFileProtection]) } // readable while locked
            }
            finish(id, failed: !ok)
        }.resume()
    }

    private func keep(_ data: Data, dark: Bool, key: NSString) -> Bool {
        guard let image = UIImage(data: data) else { return false }
        memory.setObject(dark ? Self.darkened(image) : Self.redrawn(image), forKey: key)
        return true
    }

    private func finish(_ id: TileID, failed: Bool) {
        lock.lock()
        loading.remove(id)
        retryAfter[id] = failed ? Date().addingTimeInterval(8) : nil
        lock.unlock()
    }

    /// Decoded once here instead of on every frame.
    private static func redrawn(_ image: UIImage, _ more: (CGContext, CGRect) -> Void = { _, _ in }) -> UIImage {
        let rect = CGRect(x: 0, y: 0, width: 256, height: 256)
        guard let ctx = CGContext(data: nil, width: 256, height: 256, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue),
              let cg = image.cgImage else { return image }
        ctx.draw(cg, in: rect)
        more(ctx, rect)
        return ctx.makeImage().map { UIImage(cgImage: $0) } ?? image
    }

    /// Night colours: the tile inverted, mostly grey, and a little dimmer.
    private static func darkened(_ image: UIImage) -> UIImage {
        redrawn(image) { ctx, rect in
            ctx.setBlendMode(.difference); ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1)); ctx.fill(rect)
            ctx.setBlendMode(.saturation); ctx.setFillColor(CGColor(red: 0.5, green: 0.5, blue: 0.5, alpha: 0.8)); ctx.fill(rect)
            ctx.setBlendMode(.screen); ctx.setFillColor(CGColor(red: 0.05, green: 0.07, blue: 0.11, alpha: 1)); ctx.fill(rect)
        }
    }
}
