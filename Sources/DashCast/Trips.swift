// DashCast — the trip computer and the rides of the last 30 days. Kept on the phone only. AGPL-3.0: see NOTICE.

import CoreLocation
import MapKit
import SwiftUI

struct Trip: Codable, Identifiable {
    var id = UUID()
    var start = Date()
    var end = Date()
    var distance = 0.0 // metres
    var moving = 0.0   // seconds
    var top = 0.0      // m/s
    var climb = 0.0    // metres
    var points: [[Double]] = [] // latitude, longitude, height, time

    var average: Double { moving > 0 ? distance / moving : 0 }
    var name: String { "Ride " + start.formatted(date: .abbreviated, time: .shortened) }
}

@MainActor
final class Trips: ObservableObject {
    @Published private(set) var current: Trip?
    @Published private(set) var past: [Trip] = []
    /// A ride recorded without the dash or a route.
    @Published var recording = false

    private var last: CLLocation?
    private var height: Double?
    private var savedAt = Date.distantPast
    private static let folder = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("rides", isDirectory: true)

    init() { load() }

    func load() {
        let old = Date().addingTimeInterval(-30 * 86_400)
        let files = (try? FileManager.default.contentsOfDirectory(at: Self.folder, includingPropertiesForKeys: nil)) ?? []
        past = files.compactMap { url in
            guard let t = (try? Data(contentsOf: url)).flatMap({ try? JSONDecoder().decode(Trip.self, from: $0) }) else { return nil }
            if t.id == current?.id { return nil }
            if t.start < old || t.distance < 200 { try? FileManager.default.removeItem(at: url); return nil }
            return t
        }.sorted { $0.start > $1.start }
    }

    /// Every GPS fix comes here. `riding`: connected to the dash, navigating, or recording.
    func add(_ l: CLLocation, riding: Bool) {
        if let c = current, l.timestamp.timeIntervalSince(c.end) > (riding ? 3_600 : 300) { finish() } // a short stop stays one ride
        guard riding, l.horizontalAccuracy < 30 else { return }
        var t = current ?? Trip(start: l.timestamp, end: l.timestamp)
        defer { last = l }
        guard let from = last, current != nil else { current = t; height = nil; return }
        let dt = l.timestamp.timeIntervalSince(from.timestamp), d = l.distance(from: from)
        guard dt > 0, l.speed > 0.8 else { return }
        if dt < 15 { t.moving += dt }
        if d / dt < 80 { t.distance += d } // not a jump of the GPS
        if l.speedAccuracy < 3 { t.top = max(t.top, l.speed) }
        if l.verticalAccuracy > 0, l.verticalAccuracy < 15 {
            let base = height ?? l.altitude
            if l.altitude - base > 5 { t.climb += l.altitude - base; height = l.altitude } else if l.altitude < base - 5 || height == nil { height = l.altitude }
        }
        t.end = l.timestamp
        let p = t.points.last
        if p == nil || CLLocation(latitude: p![0], longitude: p![1]).distance(from: l) > 12 {
            func round(_ v: Double, _ k: Double) -> Double { (v * k).rounded() / k }
            t.points.append([round(l.coordinate.latitude, 1e6), round(l.coordinate.longitude, 1e6), round(l.altitude, 10), l.timestamp.timeIntervalSince1970.rounded()])
        }
        current = t
        if Date().timeIntervalSince(savedAt) > 20 { save(t) } // iOS may end the app at any time
    }

    func finish() {
        if let c = current, c.distance >= 200 { save(c) }
        current = nil
        last = nil
        height = nil
        recording = false
        load()
    }

    /// Before the app may be put to sleep.
    func keep() { if let c = current { save(c) } }

    func delete(_ t: Trip) {
        try? FileManager.default.removeItem(at: file(t))
        past.removeAll { $0.id == t.id }
    }

    private func file(_ t: Trip) -> URL { Self.folder.appendingPathComponent(t.id.uuidString + ".json") }

    private func save(_ t: Trip) {
        savedAt = Date()
        try? FileManager.default.createDirectory(at: Self.folder, withIntermediateDirectories: true)
        try? JSONEncoder().encode(t).write(to: file(t), options: .atomic)
    }
}

struct TripNumbers: View {
    let trip: Trip
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(distanceText(trip.distance)).font(.largeTitle.bold())
            Grid(alignment: .leading, horizontalSpacing: 28, verticalSpacing: 8) {
                GridRow { number("Moving", time(trip.moving)); number("Total", time(trip.end.timeIntervalSince(trip.start))) }
                GridRow { number("Average", speedText(trip.average)); number("Top", speedText(trip.top)) }
                GridRow { number("Climb", "≈ " + (Units.miles ? "\(Int(trip.climb * 3.28084)) ft" : "\(Int(trip.climb)) m")) }
            }
        }
    }
    private func number(_ name: String, _ value: String) -> some View {
        VStack(alignment: .leading) { Text(name).font(.caption).foregroundStyle(.secondary); Text(value).font(.headline) }.accessibilityElement(children: .combine)
    }
    private func time(_ s: Double) -> String { Duration.seconds(max(0, s)).formatted(.time(pattern: .hourMinute)) + " h" }
}

struct PastTripView: View {
    let trip: Trip
    @ObservedObject var trips: Trips
    @ObservedObject var library: Library
    @State private var saved = false
    @State private var file: URL?
    @State private var asking = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        List {
            Section {
                Map(interactionModes: [.pan, .zoom]) {
                    MapPolyline(coordinates: trip.points.map { .init(latitude: $0[0], longitude: $0[1]) }).stroke(.orange, lineWidth: 5)
                }
                .frame(height: 260).listRowInsets(EdgeInsets())
            }
            Section { TripNumbers(trip: trip) }
            Section {
                Button { library.content.routes.insert(SavedRoute(name: trip.name, track: trip.points.map { [$0[0], $0[1]] }), at: 0); saved = true } label: {
                    Label(saved ? "Saved in your routes" : "Save as a route", systemImage: saved ? "checkmark" : "bookmark")
                }
                .disabled(saved || trip.points.count < 2)
                if let file { ShareLink(item: file) { Label("Export GPX", systemImage: "square.and.arrow.up") } }
                Button(role: .destructive) { asking = true } label: { Label("Delete this ride", systemImage: "trash") }
                    .confirmationDialog("Delete this ride?", isPresented: $asking, titleVisibility: .visible) {
                        Button("Delete", role: .destructive) { trips.delete(trip); dismiss() }
                    }
            }
        }
        .navigationTitle(trip.start.formatted(date: .abbreviated, time: .shortened))
        .navigationBarTitleDisplayMode(.inline)
        .task { file = GPX.write(name: trip.name, points: trip.points) }
    }
}

/// Saved places and routes, this ride, and past rides.
struct LibraryView: View {
    @ObservedObject var ride: Ride
    @ObservedObject var library: Library
    @ObservedObject var trips: Trips
    @State private var importing = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if let p = library.problem { Text(p).foregroundStyle(.orange) }
                Section {
                    if let t = trips.current {
                        TripNumbers(trip: t)
                        Button("Finish this ride") { trips.finish(); ride.setActive(true) }.disabled(ride.isNavigating || ride.dash.isRunning)
                    } else {
                        Button { trips.recording.toggle(); ride.setActive(true) } label: {
                            Label(trips.recording ? "Waiting for GPS… Tap to cancel" : "Record a ride", systemImage: "record.circle")
                        }
                    }
                } header: { Text("This ride") } footer: {
                    Text("Rides are recorded by themselves while you navigate or are connected to the bike.")
                }
                Section {
                    ForEach(library.content.routes) { r in
                        Button { dismiss(); Task { await ride.open(r) } } label: {
                            Label {
                                VStack(alignment: .leading) {
                                    Text(r.name).foregroundStyle(Color.primary)
                                    Text(r.track.isEmpty ? "\(r.stops.count) stop\(r.stops.count == 1 ? "" : "s")" : "Track, ridden as recorded").font(.caption).foregroundStyle(.secondary)
                                }
                            } icon: { Image(systemName: r.track.isEmpty ? "point.topleft.down.to.point.bottomright.curvepath" : "scribble.variable") }
                        }
                    }
                    .onDelete { library.content.routes.remove(atOffsets: $0) }
                    Button { importing = true } label: { Label("Import a GPX file", systemImage: "square.and.arrow.down") }
                } header: { Text("Saved routes") } footer: { Text("Swipe a row to delete it.") }
                Section("Places") {
                    place("Home", "house.fill", library.content.home) { library.content.home = nil }
                    place("Work", "briefcase.fill", library.content.work) { library.content.work = nil }
                    ForEach(library.content.favourites, id: \.self) { p in
                        Button { go(p) } label: { Label { Text(p.name).foregroundStyle(Color.primary) } icon: { Image(systemName: "star.fill") } }
                    }
                    .onDelete { library.content.favourites.remove(atOffsets: $0) }
                }
                Section {
                    if trips.past.isEmpty { Text("No rides yet.").foregroundStyle(.secondary) }
                    ForEach(trips.past) { t in
                        NavigationLink { PastTripView(trip: t, trips: trips, library: library) } label: {
                            LabeledContent(t.start.formatted(date: .abbreviated, time: .shortened), value: distanceText(t.distance))
                        }
                    }
                } header: { Text("Rides of the last 30 days") } footer: { Text("Kept on this iPhone only.") }
            }
            .navigationTitle("Routes and rides")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .fileImporter(isPresented: $importing, allowedContentTypes: [GPX.type, .xml]) { if case let .success(url) = $0 { _ = library.importGPX(url) } }
            .onAppear { trips.load() }
        }
    }

    private func go(_ p: Place) { dismiss(); Task { await ride.plan(to: p.mapItem) } }

    @ViewBuilder private func place(_ name: String, _ icon: String, _ p: Place?, _ clear: @escaping () -> Void) -> some View {
        if let p {
            Button { go(p) } label: { Label { Text("\(name): \(p.name)").foregroundStyle(Color.primary) } icon: { Image(systemName: icon) } }
                .swipeActions { Button("Delete", role: .destructive, action: clear) }
        } else {
            Label("\(name): not set. Find the place, then tap the star.", systemImage: icon).foregroundStyle(.secondary)
        }
    }
}
