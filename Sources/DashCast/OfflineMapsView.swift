// DashCast — the screens for downloading maps: by distance around a place, or by area. AGPL-3.0: see NOTICE.

import CoreLocation
import MapKit
import SwiftUI

struct OfflineMapsView: View {
    @ObservedObject var maps: OfflineMaps
    let here: CLLocationCoordinate2D?
    @State private var picking = false
    @AppStorage("showDownloaded") private var showDownloaded = false

    var body: some View {
        List {
            Section {
                Button { picking = true } label: { Label("Download a map", systemImage: "plus.circle.fill") }
                    .disabled(maps.downloading != nil || maps.checking)
            } footer: {
                Text("Without internet, DashCast finds places and routes on these maps. Each map deletes itself one month after you download it.")
            }
            if !maps.areas.isEmpty {
                Section("On this iPhone") {
                    ForEach(maps.areas) { area in row(area) }
                        .onDelete { $0.map { maps.areas[$0] }.forEach(maps.delete) }
                }
            }
            if !maps.areas.isEmpty {
                Section {
                    Toggle("Show it on the phone too", isOn: $showDownloaded)
                } footer: { Text("The phone changes to the downloaded map by itself when there is no internet.") }
            }
            if let p = maps.problem, !picking { Text(p).foregroundStyle(.red) }
            Section { } footer: { Text("Map data © OpenStreetMap contributors, prepared by Protomaps.") }
        }
        .navigationTitle("Offline maps")
        .sheet(isPresented: $picking) { MapPicker(maps: maps, here: here) }
        .modifier(OfferAlert(maps: maps, active: !picking) {})
    }

    private func row(_ area: OfflineArea) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(area.name).font(.headline)
            if maps.downloading == area.id {
                ProgressView(value: maps.progress)
                HStack {
                    Text("\(Int(maps.progress * 100))% · keep DashCast open").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("Stop") { maps.stop() }.buttonStyle(.bordered).controlSize(.small)
                }
            } else {
                Text("\(area.sizeText) · \(byteText(area.bytes)) · \(area.date.formatted(date: .abbreviated, time: .omitted))")
                    .font(.caption).foregroundStyle(.secondary)
                HStack {
                    Text("Deletes itself on \(area.expires.formatted(date: .abbreviated, time: .omitted))").font(.caption).foregroundStyle(area.daysLeft <= 7 ? .orange : .secondary)
                    if area.complete, area.daysLeft <= 7 {
                        Spacer()
                        if maps.checking { ProgressView() } else {
                            Button("Renew") { maps.check(area.renewed()) }.buttonStyle(.bordered).controlSize(.small).disabled(maps.downloading != nil)
                        }
                    }
                }
                if !area.complete {
                    HStack {
                        Text("Not finished").font(.caption).foregroundStyle(.orange)
                        Spacer()
                        if maps.checking { ProgressView() } else {
                            Button("Continue") { maps.check(area) }.buttonStyle(.bordered).controlSize(.small).disabled(maps.downloading != nil)
                        }
                    }
                }
            }
        }
        .deleteDisabled(maps.downloading == area.id)
    }
}

private func byteText(_ n: Int) -> String { ByteCountFormatter.string(fromByteCount: Int64(n), countStyle: .file) }

/// "Download 11 MB?" — the size is exact, so it is asked before anything big is fetched.
private struct OfferAlert: ViewModifier {
    @ObservedObject var maps: OfflineMaps
    let active: Bool
    let accepted: () -> Void

    func body(content: Content) -> some View {
        content.alert(maps.offer?.area.name ?? "", isPresented: .init(get: { active && maps.offer != nil }, set: { _ in }), presenting: maps.offer) { offer in
            Button("Download") { maps.download(offer); accepted() }
            Button("Cancel", role: .cancel) { maps.decline() }
        } message: { offer in
            Text("\(offer.area.sizeText)\nDownload size: \(byteText(offer.bytes))")
        }
    }
}

private struct MapPicker: View {
    @ObservedObject var maps: OfflineMaps
    let here: CLLocationCoordinate2D?
    private enum Mode: String, CaseIterable { case distance = "Distance", area = "Area" }
    @State private var mode = Mode.distance
    @State private var km = 25.0
    @State private var camera: MapCameraPosition = .automatic
    @State private var centre: CLLocationCoordinate2D?
    @State private var frame: MKMapRect?
    @State private var query = ""
    @State private var note: String?
    @State private var naming = false
    @Environment(\.dismiss) private var dismiss
    private let inset: CGFloat = 28

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                HStack {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("Go to a city or place", text: $query).submitLabel(.search).onSubmit { Task { await search() } }
                }
                .padding(12).background(.quaternary, in: .rect(cornerRadius: 12)).padding([.horizontal, .bottom])
                GeometryReader { box in
                    MapReader { proxy in
                        Map(position: $camera, interactionModes: [.pan, .zoom]) {
                            UserAnnotation()
                            ForEach(maps.areas) { a in
                                if a.radius != nil { MapCircle(center: a.centre.coordinate, radius: a.radius!).foregroundStyle(.green.opacity(0.18)) }
                                else { MapPolygon(points: Self.corners(a.rect)).foregroundStyle(.green.opacity(0.18)) }
                            }
                            if mode == .distance, let centre {
                                MapCircle(center: centre, radius: km * 1000).foregroundStyle(.blue.opacity(0.15)).stroke(.blue, lineWidth: 2)
                            }
                        }
                        .onMapCameraChange(frequency: .continuous) { context in
                            centre = context.region.center
                            note = nil
                            let a = CGPoint(x: inset, y: inset), b = CGPoint(x: box.size.width - inset, y: box.size.height - inset)
                            if let p = proxy.convert(a, from: .local).map(MKMapPoint.init), let q = proxy.convert(b, from: .local).map(MKMapPoint.init) {
                                frame = MKMapRect(x: min(p.x, q.x), y: min(p.y, q.y), width: abs(q.x - p.x), height: abs(q.y - p.y))
                            }
                        }
                    }
                    .overlay {
                        Group {
                            if mode == .area { Rectangle().stroke(.blue, lineWidth: 3).padding(inset) } else { Image(systemName: "plus").font(.title2.bold()).foregroundStyle(.blue) }
                        }
                        .allowsHitTesting(false)
                    }
                }
                controls
            }
            .navigationTitle("Download a map")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { maps.stop(); dismiss() } } }
            .onAppear { if let here { centre = here; show(here) } }
            .onChange(of: km) { if let centre { show(centre) } }
            .onChange(of: mode) { note = nil; if mode == .distance, let centre { show(centre) } }
            .modifier(OfferAlert(maps: maps, active: true) { dismiss() })
        }
        .interactiveDismissDisabled(maps.checking)
    }

    private var controls: some View {
        VStack(spacing: 12) {
            Picker("Choose by", selection: $mode) { ForEach(Mode.allCases, id: \.self) { Text($0.rawValue).tag($0) } }.pickerStyle(.segmented)
            if mode == .distance {
                Picker("Distance", selection: $km) { ForEach([5.0, 10, 25, 50, 100], id: \.self) { Text("\(Int($0)) km").tag($0) } }.pickerStyle(.segmented)
                Text("Move the map to put the + in the middle.").font(.caption).foregroundStyle(.secondary)
            } else {
                Text(frame.map { "\(OfflineArea(name: "", rect: $0).sizeText). Move and zoom the map to fit the area in the frame." } ?? "Move and zoom the map to fit the area in the frame.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let n = note ?? maps.problem { Text(n).font(.callout).foregroundStyle(.red) }
            Button { Task { await next() } } label: {
                Group { if maps.checking || naming { ProgressView() } else { Text("Check size and download").bold() } }.frame(maxWidth: .infinity, minHeight: 36)
            }
            .buttonStyle(.borderedProminent).tint(.orange)
            .disabled(maps.checking || naming || (mode == .distance ? centre == nil : frame == nil))
        }
        .padding()
    }

    private static func corners(_ r: MKMapRect) -> [MKMapPoint] {
        [MKMapPoint(x: r.minX, y: r.minY), MKMapPoint(x: r.maxX, y: r.minY), MKMapPoint(x: r.maxX, y: r.maxY), MKMapPoint(x: r.minX, y: r.maxY)]
    }

    private func show(_ c: CLLocationCoordinate2D) {
        withAnimation { camera = .region(MKCoordinateRegion(center: c, latitudinalMeters: km * 2_400, longitudinalMeters: km * 2_400)) }
    }

    private func search() async {
        let r = MKLocalSearch.Request()
        r.naturalLanguageQuery = query
        guard let item = try? await MKLocalSearch(request: r).start().mapItems.first else { note = "That place was not found."; return }
        centre = item.placemark.coordinate
        show(item.placemark.coordinate)
    }

    private func next() async {
        var area: OfflineArea
        if mode == .distance {
            guard let centre else { return }
            area = OfflineArea(name: "", centre: centre, radius: km * 1000)
        } else {
            guard let frame else { return }
            area = OfflineArea(name: "", rect: frame)
            let m = MKMetersPerMapPointAtLatitude(area.centre.coordinate.latitude)
            if max(frame.width, frame.height) * m > 300_000 { note = "That area is too big. Zoom in to 300 km or less."; return }
        }
        naming = true
        let c = area.centre.coordinate
        let place = try? await CLGeocoder().reverseGeocodeLocation(CLLocation(latitude: c.latitude, longitude: c.longitude)).first
        area.name = place?.locality ?? place?.administrativeArea ?? "Map \(maps.areas.count + 1)"
        naming = false
        maps.check(area)
    }
}
