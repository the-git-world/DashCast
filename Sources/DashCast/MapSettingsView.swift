// DashCast — Settings › Map: light or dark, 3D, the bottom row, and the saved map pictures. AGPL-3.0: see NOTICE.

import CoreLocation
import SwiftUI

enum MapLook: String, CaseIterable { case auto = "Auto (sunrise/sunset)", light = "Light", dark = "Dark" }
enum BottomRow: String, CaseIterable { case progress = "Route progress", compass = "Compass", plain = "Speed and time" }

enum Sun {
    /// The sun's height above the horizon in degrees (NOAA's short formulas, good to a fraction of a degree).
    static func height(at c: CLLocationCoordinate2D, _ date: Date = Date()) -> Double {
        let r = Double.pi / 180
        let days = date.timeIntervalSince1970 / 86_400 + 2_440_587.5 - 2_451_545
        let mean = (280.460 + 0.9856474 * days) * r, g = (357.528 + 0.9856003 * days) * r
        let long = mean + (1.915 * sin(g) + 0.020 * sin(2 * g)) * r, tilt = (23.439 - 0.0000004 * days) * r
        let ascension = atan2(cos(tilt) * sin(long), cos(long)), declination = asin(sin(tilt) * sin(long))
        let hour = (280.46061837 + 360.98564736629 * days + c.longitude) * r - ascension
        return asin(sin(c.latitude * r) * sin(declination) + cos(c.latitude * r) * cos(declination) * cos(hour)) / r
    }

    /// Up from sunrise to sunset (-0.833: the sun's edge, bent by the air). Without a GPS place: 6 to 18 o'clock.
    static func isUp(at c: CLLocationCoordinate2D?, _ date: Date = Date()) -> Bool {
        guard let c else { return (6..<18).contains(Calendar.current.component(.hour, from: date)) }
        return height(at: c, date) > -0.833
    }
}

struct MapSettingsView: View {
    @ObservedObject var ride: Ride
    @State private var cache: (files: Int, bytes: Int)?
    @State private var asking = false

    var body: some View {
        Form {
            Section {
                Picker("Appearance", selection: ride.$mapLook) { ForEach(MapLook.allCases, id: \.self) { Text($0.rawValue).tag($0) } }
                LabeledContent("Currently", value: ride.isDark ? "Dark" : "Light")
                Toggle("3D map", isOn: ride.$map3D)
                Picker("Bottom row", selection: ride.$bottomRow) { ForEach(BottomRow.allCases, id: \.self) { Text($0.rawValue).tag($0) } }
                Toggle("Turn the map with the bike", isOn: ride.$headingUp)
                Text("Auto follows local sunrise and sunset from your GPS position. 3D tilts the map towards the road ahead, and flattens it when you zoom out or when the map does not turn with the bike. Route progress shows the compass in free ride.")
                    .font(.footnote).foregroundStyle(.secondary)
                Link("Map data © OpenStreetMap contributors", destination: URL(string: "https://www.openstreetmap.org/copyright")!).font(.footnote)
            }
            Section {
                LabeledContent("Cached data") {
                    if let c = cache { Text("\(c.files) files • \(ByteCountFormatter.string(fromByteCount: Int64(c.bytes), countStyle: .file))") } else { ProgressView() }
                }
                Button(role: .destructive) { asking = true } label: { Label("Clear cache", systemImage: "trash") }
                    .disabled((cache?.files ?? 0) == 0)
                    .confirmationDialog("Clear the cached map pictures?", isPresented: $asking, titleVisibility: .visible) {
                        Button("Clear cache", role: .destructive) { Task { await Task.detached { TileStore.clearCache() }.value; await count() } }
                    }
            } header: { Text("Cache") } footer: {
                Text("Map pictures saved while you ride online. Clearing them does not delete your offline maps.")
            }
        }
        .navigationTitle("Map")
        .navigationBarTitleDisplayMode(.inline)
        .task { await count() }
    }

    private func count() async { cache = await Task.detached { TileStore.cacheSize() }.value }
}
