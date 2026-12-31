// DashCast — saved places and routes, GPX files, and links from map apps. All kept on the phone. AGPL-3.0: see NOTICE.

import MapKit
import SwiftUI
import UniformTypeIdentifiers

struct Place: Codable, Hashable {
    var name: String
    var latitude: Double
    var longitude: Double

    init(_ item: MKMapItem) {
        name = item.name ?? "Place"
        latitude = item.placemark.coordinate.latitude
        longitude = item.placemark.coordinate.longitude
    }
    init(name: String, _ c: CLLocationCoordinate2D) { self.name = name; latitude = c.latitude; longitude = c.longitude }

    var mapItem: MKMapItem {
        let i = MKMapItem(placemark: MKPlacemark(coordinate: .init(latitude: latitude, longitude: longitude)))
        i.name = name
        return i
    }
}

/// A trip with its stops, or a track to ride exactly as recorded.
struct SavedRoute: Codable, Identifiable {
    var id = UUID()
    var name: String
    var stops: [Place] = []
    var track: [[Double]] = [] // latitude, longitude
}

@MainActor
final class Library: ObservableObject {
    struct Content: Codable { var home: Place?; var work: Place?; var favourites: [Place] = []; var recent: [Place] = []; var routes: [SavedRoute] = [] }
    @Published var content: Content { didSet { save() } }
    @Published var problem: String?

    private static let file = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("library.json")

    init() { content = (try? Data(contentsOf: Self.file)).flatMap { try? JSONDecoder().decode(Content.self, from: $0) } ?? Content() }

    private func save() {
        do { try JSONEncoder().encode(content).write(to: Self.file, options: .atomic) } catch { problem = "Your places could not be saved." }
    }

    func remember(_ item: MKMapItem) {
        let p = Place(item)
        content.recent = Array(([p] + content.recent.filter { $0.name != p.name }).prefix(8))
    }

    func importGPX(_ url: URL) -> SavedRoute? {
        let open = url.startAccessingSecurityScopedResource()
        defer { if open { url.stopAccessingSecurityScopedResource() } }
        guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size < 30_000_000, let data = try? Data(contentsOf: url),
              let route = GPX.read(data, name: url.deletingPathExtension().lastPathComponent) else {
            problem = "That file has no route or track that DashCast can read."
            return nil
        }
        problem = nil
        content.routes.insert(route, at: 0)
        return route
    }
}

enum GPX {
    static let type = UTType("com.topografix.gpx") ?? UTType(filenameExtension: "gpx") ?? .xml

    /// A track is followed as recorded. A file with only a few route points or waypoints becomes a trip with stops.
    static func read(_ data: Data, name: String) -> SavedRoute? {
        let reader = Reader(), parser = XMLParser(data: data)
        parser.delegate = reader
        _ = parser.parse() // a file cut off at the end still gives its first part
        let title = reader.title ?? name
        if reader.track.count > 1 { return SavedRoute(name: title, track: thinned(reader.track)) }
        if reader.route.count > 25 { return SavedRoute(name: title, track: thinned(reader.route.map { [$0.latitude, $0.longitude] })) }
        let stops = reader.route.isEmpty ? reader.waypoints : reader.route
        guard !stops.isEmpty, stops.count <= 25 else { return nil }
        return SavedRoute(name: title, stops: stops)
    }

    static func write(name: String, points: [[Double]]) -> URL? {
        let clean = name.map { "&<>\"'".contains($0) ? " " : String($0) }.joined()
        let time = ISO8601DateFormatter()
        var s = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<gpx version=\"1.1\" creator=\"DashCast\" xmlns=\"http://www.topografix.com/GPX/1/1\"><trk><name>\(clean)</name><trkseg>\n"
        for p in points {
            s += "<trkpt lat=\"\(p[0])\" lon=\"\(p[1])\">"
            if p.count > 3 { s += "<ele>\(p[2])</ele><time>\(time.string(from: Date(timeIntervalSince1970: p[3])))</time>" }
            s += "</trkpt>\n"
        }
        s += "</trkseg></trk></gpx>\n"
        let file = clean.components(separatedBy: CharacterSet(charactersIn: "/:\\")).joined(separator: "-")
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(file + ".gpx")
        return (try? Data(s.utf8).write(to: url, options: .atomic)) == nil ? nil : url
    }

    /// Leaves out points less than 5 m from the last kept one.
    private static func thinned(_ all: [[Double]]) -> [[Double]] {
        var out: [[Double]] = []
        var last: MKMapPoint?
        for p in all {
            let m = MKMapPoint(CLLocationCoordinate2D(latitude: p[0], longitude: p[1]))
            if let last, m.distance(to: last) < 5 { continue }
            last = m
            out.append(p)
        }
        return out
    }

    private final class Reader: NSObject, XMLParserDelegate {
        var title: String?
        var track: [[Double]] = [], route: [Place] = [], waypoints: [Place] = []
        private var path: [String] = [], text = ""

        func parser(_ p: XMLParser, didStartElement e: String, namespaceURI: String?, qualifiedName: String?, attributes a: [String: String]) {
            path.append(e)
            text = ""
            guard let lat = a["lat"].flatMap(Double.init), let lon = a["lon"].flatMap(Double.init), abs(lat) <= 85, abs(lon) <= 180 else { return }
            let c = CLLocationCoordinate2D(latitude: lat, longitude: lon)
            switch e {
            case "trkpt": track.append([lat, lon])
            case "rtept": route.append(Place(name: "Stop \(route.count + 1)", c))
            case "wpt": waypoints.append(Place(name: "Stop \(waypoints.count + 1)", c))
            default: break
            }
        }
        func parser(_ p: XMLParser, foundCharacters s: String) { text += s }
        func parser(_ p: XMLParser, didEndElement e: String, namespaceURI: String?, qualifiedName: String?) {
            _ = path.popLast()
            let words = text.trimmingCharacters(in: .whitespacesAndNewlines)
            text = ""
            guard e == "name", !words.isEmpty else { return }
            switch path.last {
            case "rtept": route[max(0, route.count - 1)].name = words
            case "wpt": waypoints[max(0, waypoints.count - 1)].name = words
            case "trk", "rte", "metadata": if title == nil { title = String(words.prefix(60)) }
            default: break
            }
        }
    }
}

/// A link copied from Google Maps or Apple Maps.
enum MapLink {
    enum Found { case place(CLLocationCoordinate2D), words(String) }

    static func link(in text: String) -> URL? {
        guard let r = text.range(of: "https://\\S+", options: .regularExpression), let u = URL(string: String(text[r])), known(u) else { return nil }
        return u
    }

    /// Only map sites are ever opened.
    private static func known(_ u: URL) -> Bool {
        guard u.scheme == "https", let h = u.host?.lowercased() else { return false }
        if ["maps.app.goo.gl", "goo.gl", "maps.apple.com", "maps.apple", "maps.google.com"].contains(h) { return true }
        return h.range(of: "^(www\\.|maps\\.)?google\\.(com|co)(\\.[a-z]{2})?$|^(www\\.|maps\\.)?google\\.[a-z]{2}$", options: .regularExpression) != nil
    }

    static func read(_ url: URL) async -> Found? {
        if let f = parse(url) { return f }
        // A short link: see where it leads.
        var request = URLRequest(url: url, timeoutInterval: 12)
        request.httpMethod = "GET"
        guard let (_, answer) = try? await URLSession.shared.data(for: request), let end = answer.url else { return nil }
        return parse(end)
    }

    static func parse(_ url: URL) -> Found? {
        let s = url.absoluteString.removingPercentEncoding ?? url.absoluteString
        // The place itself (!3d…!4d…) comes before the middle of the map (@…).
        for pattern in ["!3d(-?\\d+\\.\\d+)!4d(-?\\d+\\.\\d+)", "[?&](?:q|query|ll|daddr|destination|coordinate|center)=(?:loc:)?(-?\\d+\\.\\d+),\\+?\\s*(-?\\d+\\.\\d+)",
                        "/(?:search|dir|place)/(?:[^@]*/)?(-?\\d+\\.\\d+),\\+?\\s*(-?\\d+\\.\\d+)", "@(-?\\d+\\.\\d+),(-?\\d+\\.\\d+)"] {
            guard let m = try? NSRegularExpression(pattern: pattern).firstMatch(in: s, range: NSRange(s.startIndex..., in: s)),
                  let a = Range(m.range(at: 1), in: s), let b = Range(m.range(at: 2), in: s), let lat = Double(s[a]), let lon = Double(s[b]),
                  abs(lat) <= 85, abs(lon) <= 180 else { continue }
            return .place(.init(latitude: lat, longitude: lon))
        }
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        if let w = items.first(where: { ["q", "query", "daddr", "destination", "address"].contains($0.name) })?.value, !w.isEmpty { return .words(w.replacingOccurrences(of: "+", with: " ")) }
        let parts = url.pathComponents
        if let i = parts.firstIndex(of: "place"), i + 1 < parts.count { return .words(parts[i + 1].replacingOccurrences(of: "+", with: " ")) }
        return nil
    }
}
