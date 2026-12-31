// DashCast — maps kept on the phone: choose a place and distance, or an area, download it, and ride without internet.
// The data is OpenStreetMap's, cut out of Protomaps' free world map file (docs.protomaps.com/basemaps/downloads) with
// range requests, as their own "extract" tool does. AGPL-3.0: see NOTICE.

import Foundation
import MapKit
import UIKit

/// What the drawing side reads, from any thread.
final class OfflineTiles: @unchecked Sendable {
    static let shared = OfflineTiles()
    static let changed = Notification.Name("OfflineTilesChanged")
    private let lock = NSLock()
    private var files: [UUID: OfflineFile] = [:]
    private var changes = 0
    /// Goes up when a map is added or deleted.
    var version: Int { lock.lock(); defer { lock.unlock() }; return changes }
    var all: [OfflineFile] { lock.lock(); defer { lock.unlock() }; return Array(files.values) }

    func set(_ file: OfflineFile?, for id: UUID) {
        lock.lock(); files[id] = file; changes += 1; lock.unlock()
        NotificationCenter.default.post(name: Self.changed, object: nil)
    }

    func data(_ id: TileID) -> Data? {
        for f in all { if let d = f.tile(id) { return d } }
        return nil
    }
}

// MARK: - The list of maps, and the download

@MainActor
final class OfflineMaps: ObservableObject {
    @Published private(set) var areas: [OfflineArea] = []
    @Published private(set) var downloading: UUID?
    @Published private(set) var progress = 0.0
    @Published private(set) var checking = false
    @Published var problem: String?
    @Published private(set) var note: String?
    @Published var offer: Offer?

    /// A download that is ready to start, with its exact size.
    struct Offer { let area: OfflineArea; let source: PMTiles; let pieces: [PMTiles.Piece]; let bytes: Int }

    private var job: Task<Void, Never>?
    private let folder: URL
    private var list: URL { folder.appendingPathComponent("areas.json") }

    init() {
        folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("offline")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var f = folder, v = URLResourceValues()
        v.isExcludedFromBackup = true
        try? f.setResourceValues(v)
        areas = (try? Data(contentsOf: list)).flatMap { try? JSONDecoder().decode([OfflineArea].self, from: $0) } ?? []
        deleteOld()
        for a in areas {
            let f = OfflineFile(file(a.id))
            OfflineTiles.shared.set(f, for: a.id)
            if a.complete, let f { Task.detached(priority: .utility) { f.indexNames(a) } } // maps from before there was a search
        }
    }

    /// Deletes maps older than a month. iOS does not run a closed app, so this happens when DashCast is next opened.
    func deleteOld() {
        let old = areas.filter { $0.expires <= Date() && $0.id != downloading }
        guard !old.isEmpty else { return }
        old.forEach(delete)
        note = "Deleted after one month: \(old.map(\.name).joined(separator: ", ")). Download it again in Settings › Offline maps."
    }

    func clearNote() { note = nil }

    private func file(_ id: UUID) -> URL { folder.appendingPathComponent("\(id.uuidString).sqlite") }
    private func store() { try? JSONEncoder().encode(areas).write(to: list, options: .atomic) }

    /// Finds out how big the download is. Ends with `offer` or `problem`.
    func check(_ area: OfflineArea) {
        guard !checking, downloading == nil else { return }
        checking = true
        problem = nil
        job = Task {
            defer { checking = false }
            do {
                let have = OfflineFile(file(area.id))?.ids() ?? []
                let source = try await PMTiles.open()
                let wanted = await Task.detached { area.tiles().filter { !have.contains(PMTiles.number($0)) } }.value
                let pieces = try await source.locate(wanted)
                try Task.checkCancellation()
                offer = Offer(area: area, source: source, pieces: pieces, bytes: pieces.reduce(0) { $0 + $1.length })
            } catch { report(error) }
            if offer == nil, !areas.contains(where: { $0.id == area.id }) { try? FileManager.default.removeItem(at: file(area.id)) }
        }
    }

    func decline() {
        if let a = offer?.area, !areas.contains(where: { $0.id == a.id }) { try? FileManager.default.removeItem(at: file(a.id)) }
        offer = nil
    }

    func download(_ offer: Offer) {
        self.offer = nil
        guard downloading == nil, let target = OfflineFile(file(offer.area.id)) else { problem = "The map could not be saved."; return }
        let id = offer.area.id
        if !areas.contains(where: { $0.id == id }) { areas.append(offer.area); store() }
        downloading = id
        progress = 0
        UIApplication.shared.isIdleTimerDisabled = true
        let background = UIApplication.shared.beginBackgroundTask(withName: "map download") { [weak self] in
            MainActor.assumeIsolated { self?.job?.cancel() }
        }
        job = Task {
            do {
                try target.save(offer.pieces.filter { $0.length == 0 }.flatMap(\.tiles).map { ($0, Data()) })
                let batches = Self.batches(offer.pieces.filter { $0.length > 0 })
                var done = 0
                try await withThrowingTaskGroup(of: Int.self) { group in
                    var next = 0
                    func add() {
                        guard next < batches.count else { return }
                        let batch = batches[next]
                        next += 1
                        group.addTask {
                            let start = batch[0].offset, end = batch.last!.offset + batch.last!.length
                            let data = try await offer.source.data(start, end - start)
                            try target.save(batch.flatMap { p in
                                let bytes = data.subdata(in: p.offset - start..<p.offset - start + p.length)
                                return p.tiles.map { ($0, bytes) }
                            })
                            return batch.reduce(0) { $0 + $1.length }
                        }
                    }
                    for _ in 0..<4 { add() }
                    while let n = try await group.next() {
                        done += n
                        progress = Double(done) / Double(max(1, offer.bytes))
                        add()
                    }
                }
                await Task.detached { target.indexNames(offer.area) }.value
                finish(id, complete: true)
                if let old = areas.first(where: { $0.id == offer.area.replaces }) { delete(old) }
            } catch {
                report(error)
                finish(id, complete: false)
            }
            OfflineTiles.shared.set(areas.contains { $0.id == id } ? target : nil, for: id)
            UIApplication.shared.endBackgroundTask(background)
        }
    }

    /// Neighbouring tiles are fetched together: up to 512 KB at a time, reading over small gaps.
    private static func batches(_ pieces: [PMTiles.Piece]) -> [[PMTiles.Piece]] {
        var out: [[PMTiles.Piece]] = []
        for p in pieces {
            if let last = out.last?.last, p.offset - (last.offset + last.length) < 65_536, p.offset + p.length - out.last![0].offset < 524_288 {
                out[out.count - 1].append(p)
            } else { out.append([p]) }
        }
        return out
    }

    private func finish(_ id: UUID, complete: Bool) {
        downloading = nil
        UIApplication.shared.isIdleTimerDisabled = false
        guard let i = areas.firstIndex(where: { $0.id == id }) else { return }
        areas[i].complete = complete
        areas[i].bytes = ((try? FileManager.default.attributesOfItem(atPath: file(id).path))?[.size] as? Int) ?? 0
        store()
    }

    private func report(_ error: Error) {
        if error is CancellationError || (error as? URLError)?.code == .cancelled { return }
        problem = (error as? URLError)?.code == .notConnectedToInternet ? "No internet. Connect to Wi-Fi and try again." : error.localizedDescription
    }

    func stop() { job?.cancel() }

    func delete(_ area: OfflineArea) {
        guard downloading != area.id else { return }
        areas.removeAll { $0.id == area.id }
        store()
        OfflineTiles.shared.set(nil, for: area.id)
        try? FileManager.default.removeItem(at: file(area.id))
    }
}
