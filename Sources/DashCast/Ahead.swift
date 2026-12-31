// DashCast — what is ahead: weather (Open-Meteo), speed limits and cameras (OpenStreetMap). Both are off until the rider turns
// them on, because they send the place, or the next part of the route, to those services. AGPL-3.0: see NOTICE.

import CallKit
import MapKit
import SwiftUI

@MainActor
final class Weather: ObservableObject {
    @AppStorage("weatherAhead") var isOn = false
    @Published private(set) var note: String?
    private(set) var icon = "cloud.rain.fill"
    private var asked = Date.distantPast
    private var key = ""
    private var spots: [(along: Double, what: String, icon: String)] = []

    struct Hour: Decodable {
        let time: [Double]; let precipitation: [Double?]; let weather_code: [Int?]; let wind_gusts_10m: [Double?]
        let wind_direction_10m: [Double?]; let temperature_2m: [Double?]
    }
    private struct Answer: Decodable { let hourly: Hour }

    func clear() { note = nil; spots = []; key = ""; asked = .distantPast }

    func update(track: RouteTrack?, along: Double, here: CLLocationCoordinate2D?) {
        guard isOn else { if note != nil { clear() }; return }
        let k = track.map { "\(ObjectIdentifier($0).hashValue)" } ?? "free"
        if k != key || Date().timeIntervalSince(asked) > 900, Date().timeIntervalSince(asked) > 20, !Internet.shared.isOff, let here {
            if k != key { spots = [] }
            key = k
            asked = Date()
            Task { await load(track, along, here, k) }
        }
        if let s = spots.first(where: { $0.along > along - 1_000 }) {
            icon = s.icon
            let left = s.along - along
            note = left < 2_000 ? s.what : "\(s.what) \(distanceText(left))"
        } else { note = nil }
    }

    private func load(_ track: RouteTrack?, _ along: Double, _ here: CLLocationCoordinate2D, _ k: String) async {
        var places = [(at: along, c: here, course: Double?.none, time: Date())]
        if let track, track.length > 0 {
            for d in [8_000.0, 16_000, 30_000, 50_000, 80_000, 120_000] where along + d < track.length {
                places.append((along + d, track.point(at: along + d).coordinate, track.bearing(at: along + d), Date().addingTimeInterval(track.expectedTime * d / track.length)))
            }
            places.append((track.length, track.point(at: track.length).coordinate, nil, Date().addingTimeInterval(track.expectedTime * (track.length - along) / track.length)))
        }
        // About 1 km is close enough for weather, and says less about where you are.
        func list(_ f: (CLLocationCoordinate2D) -> Double) -> String { places.map { String(format: "%.2f", f($0.c)) }.joined(separator: ",") }
        var u = URLComponents(string: "https://api.open-meteo.com/v1/forecast")!
        u.queryItems = [.init(name: "latitude", value: list(\.latitude)), .init(name: "longitude", value: list(\.longitude)),
                        .init(name: "hourly", value: "precipitation,weather_code,wind_gusts_10m,wind_direction_10m,temperature_2m"),
                        .init(name: "forecast_hours", value: "12"), .init(name: "timeformat", value: "unixtime")]
        guard let (data, _) = try? await URLSession.shared.data(from: u.url!) else { asked = Date().addingTimeInterval(-780); return } // again in 2 minutes
        let answers = (try? JSONDecoder().decode([Answer].self, from: data)) ?? (try? JSONDecoder().decode(Answer.self, from: data)).map { [$0] } ?? []
        guard answers.count == places.count, k == key else { return }
        spots = zip(places, answers).compactMap { p, a in
            guard let i = a.hourly.time.lastIndex(where: { $0 <= p.time.timeIntervalSince1970 }) ?? a.hourly.time.indices.first else { return nil }
            return Self.warning(a.hourly, i, course: p.course).map { (p.at, $0.0, $0.1) }
        }
    }

    static func warning(_ h: Hour, _ i: Int, course: Double?) -> (String, String)? {
        func value(_ a: [Double?]) -> Double? { i < a.count ? a[i] : nil }
        let code = i < h.weather_code.count ? h.weather_code[i] ?? 0 : 0
        let gust = value(h.wind_gusts_10m) ?? 0, warm = value(h.temperature_2m) ?? 20
        switch code {
        case 95...99: return ("Storm", "cloud.bolt.rain.fill")
        case 56, 57, 66, 67: return ("Ice", "snowflake")
        case 71...77, 85, 86: return ("Snow", "cloud.snow.fill")
        default: break
        }
        if (value(h.precipitation) ?? 0) >= 0.2 { return ("Rain", "cloud.rain.fill") }
        if gust >= 55 { return ("Strong gusts", "wind") }
        if gust >= 40, let course, let from = value(h.wind_direction_10m), abs(sin((from - course) * .pi / 180)) > 0.7 { return ("Crosswind", "wind") }
        if code == 45 || code == 48 { return ("Fog", "cloud.fog.fill") }
        if warm <= 2 { return ("Frost risk", "thermometer.snowflake") }
        return nil
    }
}

/// Speed limits and speed cameras near the bike, or along the next part of the route.
@MainActor
final class Roads: ObservableObject {
    @AppStorage("speedLimits") var limitsOn = false
    @AppStorage("speedCameras") var camerasOn = false
    @AppStorage("limitVoice") var limitVoice = false
    @Published private(set) var limit: Double? // km/h

    struct Road { let points: [MKMapPoint]; let limit: Double }
    struct Camera: Equatable { let id: Int; let point: MKMapPoint; static func == (a: Self, b: Self) -> Bool { a.id == b.id } }
    private(set) var cameras: [Camera] = []
    /// The next camera ahead, and how far.
    private(set) var next: (camera: Camera, metres: Double)?
    private var roads: [Road] = []
    private var loading = false
    private var tried = Date.distantPast
    private var centre: MKMapPoint?
    private var covered: (track: ObjectIdentifier, to: Double)?

    var isOn: Bool { limitsOn || camerasOn }

    func update(_ p: MKMapPoint, course: Double, moving: Bool, track: RouteTrack?, along: Double) {
        guard isOn else { limit = nil; next = nil; cameras = []; roads = []; centre = nil; covered = nil; return }
        let need: Bool
        if let track { need = covered?.track != ObjectIdentifier(track) || (covered!.to < track.length && covered!.to - along < 2_500) } else { need = centre == nil || centre!.distance(to: p) > 1_200 }
        if need, !loading, Date().timeIntervalSince(tried) > 25, !Internet.shared.isOff {
            loading = true
            tried = Date()
            Task { await load(p, track, along); loading = false }
        }
        limit = limitsOn && moving ? limit(at: p, course: course) ?? nil : limitsOn ? limit : nil
        next = camerasOn ? nextCamera(p, course, track, along) : nil
    }

    /// The road under the bike: near enough, and going the same way.
    private func limit(at p: MKMapPoint, course: Double) -> Double? {
        let m = MKMetersPerMapPointAtLatitude(p.coordinate.latitude)
        var best = (d: 18.0, limit: Double?.none)
        for r in roads {
            for i in r.points.indices.dropFirst() {
                let a = r.points[i - 1], b = r.points[i], dx = b.x - a.x, dy = b.y - a.y, l = dx * dx + dy * dy
                let t = l > 0 ? max(0, min(1, ((p.x - a.x) * dx + (p.y - a.y) * dy) / l)) : 0
                let d = hypot(a.x + t * dx - p.x, a.y + t * dy - p.y) * m
                guard d < best.d else { continue }
                let turn = abs(RouteTrack.angleDifference(RouteTrack.bearing(a, b), course))
                if min(turn, 180 - turn) < 30 { best = (d, r.limit) }
            }
        }
        return best.limit
    }

    private func nextCamera(_ p: MKMapPoint, _ course: Double, _ track: RouteTrack?, _ along: Double) -> (Camera, Double)? {
        cameras.compactMap { c -> (Camera, Double)? in
            if let track {
                let at = track.locate(c.point, near: along + 250)
                return at.offset < 40 && at.along > along && at.along - along < 1_500 ? (c, at.along - along) : nil
            }
            let d = p.distance(to: c.point)
            return d < 700 && abs(RouteTrack.angleDifference(course, RouteTrack.bearing(p, c.point))) < 35 ? (c, d) : nil
        }.min { $0.1 < $1.1 }
    }

    private struct Answer: Decodable {
        struct Point: Decodable { let lat: Double, lon: Double }
        struct Element: Decodable { let type: String; let id: Int; let lat: Double?; let lon: Double?; let geometry: [Point]?; let tags: [String: String]? }
        let elements: [Element]
    }

    private func load(_ p: MKMapPoint, _ track: RouteTrack?, _ along: Double) async {
        var near: String, wide: String
        var end = 0.0
        func text(_ q: MKMapPoint) -> String { String(format: "%.4f,%.4f", q.coordinate.latitude, q.coordinate.longitude) }
        if let track {
            end = min(track.length, along + 10_000)
            let line = stride(from: max(0, along - 100), through: end, by: 120).map { text(track.point(at: $0)) }.joined(separator: ",")
            (near, wide) = ("around:35,\(line)", "around:45,\(line)")
        } else { (near, wide) = ("around:1800,\(text(p))", "around:2500,\(text(p))") }
        var query = "[out:json][timeout:20];("
        if limitsOn { query += "way(\(near))[highway][maxspeed];" }
        if camerasOn { query += "node(\(wide))[highway=speed_camera];" }
        query += ");out tags geom 1500;"
        var request = URLRequest(url: URL(string: "https://overpass-api.de/api/interpreter")!, timeoutInterval: 25)
        request.httpMethod = "POST"
        var body = URLComponents()
        body.queryItems = [.init(name: "data", value: query)]
        request.httpBody = body.percentEncodedQuery.map { Data($0.utf8) }
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        guard let (data, answer) = try? await URLSession.shared.data(for: request), (answer as? HTTPURLResponse)?.statusCode == 200,
              let found = try? JSONDecoder().decode(Answer.self, from: data) else { tried = Date().addingTimeInterval(35); return } // busy: wait a minute
        roads = found.elements.compactMap { e in
            guard let g = e.geometry, let v = e.tags?["maxspeed"].flatMap(Self.kmh) else { return nil }
            return Road(points: g.map { MKMapPoint(CLLocationCoordinate2D(latitude: $0.lat, longitude: $0.lon)) }, limit: v)
        }
        cameras = found.elements.compactMap { e in
            guard e.type == "node", let a = e.lat, let b = e.lon else { return nil }
            return Camera(id: e.id, point: MKMapPoint(CLLocationCoordinate2D(latitude: a, longitude: b)))
        }
        centre = p
        covered = track.map { (ObjectIdentifier($0), end) }
    }

    /// "40", "40 km/h" or "30 mph". Anything else ("signals", "IN:urban") is not a number to show.
    static func kmh(_ s: String) -> Double? {
        let p = s.split(separator: " ")
        guard let n = p.first.flatMap({ Double($0) }), n > 0, n < 200 else { return nil }
        return p.count > 1 && p[1] == "mph" ? n * 1.609344 : n
    }
}

/// Whether the phone is ringing. iOS does not tell apps who is calling.
@MainActor
final class Calls: NSObject, CXCallObserverDelegate {
    private(set) var ringing = false
    private let observer = CXCallObserver()
    override init() { super.init(); observer.setDelegate(self, queue: .main) }
    nonisolated func callObserver(_ o: CXCallObserver, callChanged call: CXCall) {
        let now = o.calls.contains { !$0.isOutgoing && !$0.hasConnected && !$0.hasEnded }
        MainActor.assumeIsolated { ringing = now }
    }
}

struct AheadView: View {
    @ObservedObject var weather: Weather
    @ObservedObject var roads: Roads

    var body: some View {
        Form {
            Section {
                Toggle("Weather ahead", isOn: weather.$isOn)
                Link("Weather data by Open-Meteo.com", destination: URL(string: "https://open-meteo.com/")!).font(.footnote)
            } footer: { Text("Rain, storms, snow, ice, frost, gusts, crosswind and fog on your route, with how far away they are. Places on your route, to about 1 km, are sent to Open-Meteo.") }
            Section {
                Toggle("Speed limit sign", isOn: roads.$limitsOn)
                Toggle("Say when I am over the limit", isOn: roads.$limitVoice).disabled(!roads.limitsOn)
                Toggle("Speed cameras", isOn: roads.$camerasOn)
                Link("Data © OpenStreetMap contributors", destination: URL(string: "https://www.openstreetmap.org/copyright")!).font(.footnote)
            } footer: { Text("Volunteers map these, so many roads and cameras are missing. The sign on the road always counts. Your place, or the next 10 km of your route, is sent to OpenStreetMap's Overpass service.") }
        }
        .navigationTitle("Alerts")
        .navigationBarTitleDisplayMode(.inline)
    }
}
