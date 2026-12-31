// DashCast — the ride: GPS, route, next turn, voice, wallpaper, and the loop that draws frames for the dash.
// AGPL-3.0: see NOTICE.

import AVFoundation
import CoreLocation
import MapKit
import SwiftUI
import UIKit
import VideoToolbox

/// A route from Apple Maps, or found on the phone.
struct PlannedRoute: Equatable, Identifiable {
    let id = UUID()
    let track: RouteTrack
    let polyline: MKPolyline
    var offline: Bool
    var distance: Double { track.length }
    var expectedTravelTime: TimeInterval { track.expectedTime }
    init(track: RouteTrack, offline: Bool = false) {
        self.track = track
        self.offline = offline
        polyline = MKPolyline(points: track.points, count: track.points.count)
    }
    static func == (a: Self, b: Self) -> Bool { a.id == b.id }
}

/// What the dash shows. On its own, because it changes 6 times a second and the rest of the screen must not (menus lose taps).
@MainActor
final class Picture: ObservableObject { @Published var image: UIImage? }

@MainActor
final class Ride: NSObject, ObservableObject {
    enum IdleScreen: String, CaseIterable { case map = "Map", wallpaper = "Wallpaper" }

    let dash = DashSession()
    let offline = OfflineMaps()
    let music = Music()
    let library = Library()
    let trips = Trips()
    let weather = Weather()
    let roads = Roads()
    private let calls = Calls()
    private let card = LockScreenCard()

    let picture = Picture()
    @Published private(set) var route: PlannedRoute?
    /// The routes to choose from before a ride.
    @Published private(set) var choices: [PlannedRoute] = []
    @Published private(set) var stops: [MKMapItem] = []
    @Published var addingStop = false
    /// Riding a recorded track: no other way is looked for when leaving it.
    @Published private(set) var following = false
    @Published private(set) var destination: MKMapItem?
    @Published private(set) var isNavigating = false
    @Published private(set) var isDemo = false
    @Published var message: String?
    @Published private(set) var wallpaper: UIImage?
    @Published private(set) var needsLocationPermission = false

    struct ParkedBike: Codable, Equatable { let latitude: Double; let longitude: Double; let date: Date }
    @Published private(set) var parked: ParkedBike? = UserDefaults.standard.data(forKey: "parkedBike")
        .flatMap { try? JSONDecoder().decode(ParkedBike.self, from: $0) }

    // Settings
    @AppStorage("idleScreen") var idleScreen: IdleScreen = .map
    @AppStorage("wallpaperClock") var wallpaperClock = true
    @AppStorage("mapLook") var mapLook: MapLook = .auto
    @AppStorage("map3D") var map3D = true
    @AppStorage("bottomRow") var bottomRow: BottomRow = .progress
    @AppStorage("headingUp") var headingUp = true
    @AppStorage("voice") var voice = true
    @AppStorage("voiceID") var voiceID = "" // empty: the phone's own choice
    @AppStorage("voiceSpeed") var voiceSpeed = 1.0
    @AppStorage("avoidHighways") var avoidHighways = false
    @AppStorage("mapZoom") var zoom = 1.0
    @AppStorage("speechLanguage") var speech: Speech = .english
    @AppStorage("trafficReroute") var trafficReroute = false
    @AppStorage("phoneStatus") var phoneStatus = true

    private let manager = CLLocationManager()
    private let renderer = DashRenderer()
    private let queue = DispatchQueue(label: "dash.render", qos: .userInitiated)
    private let speaker = AVSpeechSynthesizer()
    private var rendering = false
    private var timer: Timer?
    private var active = true

    private var fix: (point: MKMapPoint, time: Date)?
    private var heading = 0.0
    private var speed = 0.0
    private var track: RouteTrack? { route?.track }
    private var accuracy = -1.0
    private var trafficChecked = Date.distantPast
    private var warnedCameras = Set<Int>()
    private var reached = 0
    private var overLimit = 0, warnedAt = Date.distantPast
    private var lastPress: (code: UInt8, at: Date)?
    private var along = 0.0
    private var offRouteFixes = 0
    private var rerouting = false
    private var lastReroute = Date.distantPast
    private var spoken = Set<String>()
    private var demoTimer: Timer?
    private var routeRequest = 0

    var isDark: Bool { mapLook == .dark || (mapLook == .auto && !Sun.isUp(at: location)) }
    var location: CLLocationCoordinate2D? { fix?.point.coordinate }
    var nextManeuver: Maneuver? { track?.maneuvers.first { $0.at > along + 8 } ?? track?.maneuvers.last }

    override init() {
        super.init()
        wallpaper = (try? Data(contentsOf: Self.wallpaperFile)).flatMap(UIImage.init(data:))
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyBestForNavigation
        manager.activityType = .automotiveNavigation
        manager.pausesLocationUpdatesAutomatically = false
        speaker.delegate = self
        dash.onButton = { [weak self] code in
            guard let self else { return }
            if let l = self.lastPress, l.code == code, Date().timeIntervalSince(l.at) < 0.25 { return } // the same press again
            self.lastPress = (code, Date())
            self.pressed(code)
        }
        UIDevice.current.isBatteryMonitoringEnabled = true
        dash.onParked = { [weak self] in self?.saveParkedPlace() }
        dash.onEnded = { [weak self] in
            guard let self, !self.active else { return }
            self.setActive(false) // nothing left to do in the background
        }
    }

    /// The phone's own last position (a demo ride's is made up).
    private var realFix: (point: MKMapPoint, time: Date)? { manager.location.map { (MKMapPoint($0.coordinate), $0.timestamp) } }

    // MARK: Find my bike

    /// Remembers the last GPS place as the bike's. Not during a demo, whose place is made up.
    @discardableResult
    func saveParkedPlace() -> Bool {
        guard !isDemo, let c = fix?.point.coordinate else { return false }
        let place = ParkedBike(latitude: c.latitude, longitude: c.longitude, date: Date())
        parked = place
        UserDefaults.standard.set(try? JSONEncoder().encode(place), forKey: "parkedBike")
        return true
    }

    func walkToBike() {
        guard let parked else { return }
        let item = MKMapItem(placemark: MKPlacemark(coordinate: .init(latitude: parked.latitude, longitude: parked.longitude)))
        item.name = "My bike"
        item.openInMaps(launchOptions: [MKLaunchOptionsDirectionsModeKey: MKLaunchOptionsDirectionsModeWalking])
    }

    func start() {
        if manager.authorizationStatus == .notDetermined { manager.requestWhenInUseAuthorization() }
        manager.startUpdatingLocation()
        guard timer == nil else { return }
        music.setWanted(true)
        timer = Timer.scheduledTimer(withTimeInterval: 1.0 / Double(DashVideo.fps), repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
    }

    /// Off screen, GPS keeps running only when it is needed: connected to the dash, or navigating.
    func setActive(_ now: Bool) {
        active = now
        dash.onScreen(now)
        let busy = dash.isRunning || isNavigating || trips.recording
        if !now { trips.keep() }
        if manager.authorizationStatus == .authorizedWhenInUse || manager.authorizationStatus == .authorizedAlways {
            manager.allowsBackgroundLocationUpdates = busy
            manager.showsBackgroundLocationIndicator = busy
        }
        music.setWanted(now || busy)
        if now, !busy { offline.deleteOld() } // never in the middle of a ride
        if now || busy { manager.startUpdatingLocation() } else { manager.stopUpdatingLocation() }
    }

    // MARK: Frames

    private func tick() {
        guard !rendering, active || dash.state == .streaming else { return }
        rendering = true
        let scene = makeScene()
        let renderer = renderer
        let wantPreview = active
        queue.async { [weak self] in
            let buffer = renderer.render(scene)
            var image: UIImage?
            if wantPreview, let buffer {
                var cg: CGImage?
                VTCreateCGImageFromCVPixelBuffer(buffer, options: nil, imageOut: &cg)
                image = cg.map { UIImage(cgImage: $0) }
            }
            let frame = Frame(buffer: buffer, image: image)
            DispatchQueue.main.async {
                guard let self else { return }
                self.rendering = false
                if let i = frame.image { self.picture.image = i }
                if let b = frame.buffer { self.dash.show(b) }
            }
        }
    }

    private struct Frame: @unchecked Sendable { let buffer: CVPixelBuffer?; let image: UIImage? }

    private func makeScene() -> DashScene {
        var s = DashScene()
        if !isNavigating && idleScreen == .wallpaper { s.wallpaper = wallpaper }
        s.showClock = wallpaperClock
        dash.song = music.onDash ? music.song : nil
        dash.arrival = isNavigating ? track.map(arrival) : nil
        s.dark = isDark
        s.tilted = map3D
        s.bottomRow = bottomRow
        s.headingUp = headingUp
        s.zoom = zoom
        s.heading = heading
        s.speed = speed
        s.limit = roads.limit
        s.cameras = roads.cameras.map(\.point)
        s.ringing = calls.ringing
        if let p = pressNote, p.until > Date() { s.alert = (p.icon, p.text) } else if let c = roads.next { s.alert = ("camera.fill", "Camera \(distanceText(c.metres))") } else if let w = weather.note { s.alert = (weather.icon, w) } else if let d = darkNote { s.alert = ("sunset.fill", d) }
        if phoneStatus {
            let b = UIDevice.current.batteryLevel
            s.battery = b >= 0 ? Int((b * 100).rounded()) : nil
            s.gps = isDemo || (accuracy >= 0 && accuracy < 25 && Date().timeIntervalSince(fix?.time ?? .distantPast) < 15)
        }
        if let fix {
            // Between fixes, carry on at the last speed (for at most 1.5 s).
            let ahead = speed * min(1.5, Date().timeIntervalSince(fix.time))
            s.metresPerPoint = MKMetersPerMapPointAtLatitude(fix.point.coordinate.latitude)
            if let track, isNavigating, offRouteFixes == 0 {
                s.position = track.point(at: min(track.length, along + ahead))
            } else {
                let d = ahead / s.metresPerPoint, r = heading * .pi / 180
                s.position = MKMapPoint(x: fix.point.x + sin(r) * d, y: fix.point.y - cos(r) * d)
            }
        }
        if isNavigating {
            s.track = track
            s.along = along
            s.next = nextManeuver
            if rerouting { s.notice = "Finding a new route…" } else if offRouteFixes > 0 { s.notice = following ? "Off the track" : "Off the route" }
        }
        return s
    }

    // MARK: Wallpaper

    private static let wallpaperFile = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("wallpaper.jpg")

    func setWallpaper(_ data: Data) {
        guard let image = UIImage(data: data), image.size.width > 0, image.size.height > 0 else { message = "That photo could not be opened."; return }
        // Cropped to the dash's shape once, at the dash's size.
        let size = CGSize(width: DashVideo.width, height: DashVideo.height)
        let k = max(size.width / image.size.width, size.height / image.size.height)
        let w = image.size.width * k, h = image.size.height * k
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let small = UIGraphicsImageRenderer(size: size, format: format).image { _ in
            image.draw(in: CGRect(x: (size.width - w) / 2, y: (size.height - h) / 2, width: w, height: h))
        }
        do { try small.jpegData(compressionQuality: 0.92)?.write(to: Self.wallpaperFile, options: .atomic) } catch { message = "The wallpaper could not be saved." }
        wallpaper = small
        idleScreen = .wallpaper
        objectWillChange.send()
    }

    func removeWallpaper() {
        try? FileManager.default.removeItem(at: Self.wallpaperFile)
        wallpaper = nil
        idleScreen = .map
        objectWillChange.send()
    }

    // MARK: Route

    func plan(to item: MKMapItem) async {
        if addingStop { await addStop(item); return }
        clearRoute()
        destination = item
        library.remember(item)
        await findRoute()
    }

    /// A place chosen by holding the map.
    func plan(to c: CLLocationCoordinate2D) async {
        var name: String?
        if !Internet.shared.isOff {
            let coder = CLGeocoder()
            let limit = Task { try await Task.sleep(for: .seconds(4)); coder.cancelGeocode() }
            let p = try? await coder.reverseGeocodeLocation(CLLocation(latitude: c.latitude, longitude: c.longitude)).first
            limit.cancel()
            name = p?.name ?? p?.locality
        }
        if name == nil { name = await OfflineFinder.shared.name(at: c) }
        let item = MKMapItem(placemark: MKPlacemark(coordinate: c))
        item.name = name ?? "Chosen place"
        await plan(to: item)
    }

    func clearRoute() {
        stopNavigation()
        routeRequest += 1 // an answer still on its way is ignored
        destination = nil
        route = nil
        choices = []
        stops = []
        addingStop = false
        following = false
        reached = 0
        message = nil
    }

    /// The next place chosen becomes a stop on the way, also during a ride.
    func addStop(_ item: MKMapItem) async {
        addingStop = false
        guard destination != nil, !following else { return }
        let old = stops
        stops.append(item)
        if !(await findRoute()) { stops = old }
    }

    func removeStop(at i: Int) async {
        guard stops.indices.contains(i) else { return }
        stops.remove(at: i)
        if i < reached { reached -= 1 }
        await findRoute()
    }

    /// A saved route: with stops, or a track to follow as it was recorded.
    func open(_ r: SavedRoute) async {
        clearRoute()
        if r.track.count > 1 {
            let points = r.track.map { MKMapPoint(CLLocationCoordinate2D(latitude: $0[0], longitude: $0[1])) }
            let length = zip(points, points.dropFirst()).reduce(0) { $0 + $1.0.distance(to: $1.1) }
            let end = Maneuver(at: length, text: "End of the track", angle: 0, isArrival: true)
            let t = RouteTrack(points: points, maneuvers: [end], expectedTime: length / 11) // about 40 km/h
            following = true
            destination = MKMapItem(placemark: MKPlacemark(coordinate: points.last!.coordinate))
            destination?.name = r.name
            use(PlannedRoute(track: t))
            if let fix, t.locate(fix.point, near: nil).offset > 200 { message = "You are \(distanceText(t.locate(fix.point, near: nil).offset)) from this track. Ride to it first." }
        } else if let last = r.stops.last {
            destination = last.mapItem
            stops = r.stops.dropLast().map(\.mapItem)
            await findRoute()
        }
    }

    /// Another of the routes offered.
    func choose(_ r: PlannedRoute) { if !isNavigating { use(r) } }

    private func use(_ r: PlannedRoute) {
        route = r
        along = 0
        offRouteFixes = 0
        spoken = []
        message = nil
    }

    @discardableResult
    private func findRoute() async -> Bool {
        guard let destination else { return false }
        guard let here = fix?.point.coordinate else { message = "Waiting for GPS. Try again in a moment."; return false }
        routeRequest += 1
        let mine = routeRequest
        message = isNavigating ? nil : "Finding a route…"
        if reached > 0 { stops.removeFirst(min(reached, stops.count)); reached = 0 }
        let places = stops + [destination]
        var from = here
        var legs: [PlannedRoute] = []
        for (i, place) in places.enumerated() {
            let (found, problem) = await leg(from: from, to: place, course: i == 0 && speed > 1.5 ? heading : nil, others: places.count == 1 && !isNavigating)
            guard mine == routeRequest else { return false }
            guard let best = found.first else { message = problem; return false }
            if places.count == 1 {
                choices = found
                use(best)
                return true
            }
            legs.append(best)
            from = place.placemark.coordinate
        }
        choices = []
        use(PlannedRoute(track: RouteTrack(legs: legs.map(\.track), names: places.map { $0.name ?? "Stop" }), offline: legs.contains(where: \.offline)))
        return true
    }

    private func online(from: CLLocationCoordinate2D, to place: MKMapItem, others: Bool, wait: Double) async throws -> [PlannedRoute] {
        let request = MKDirections.Request()
        request.source = MKMapItem(placemark: MKPlacemark(coordinate: from))
        request.destination = place
        request.transportType = .automobile
        request.highwayPreference = avoidHighways ? .avoid : .any
        request.requestsAlternateRoutes = others
        let directions = MKDirections(request: request)
        let limit = Task { try await Task.sleep(for: .seconds(wait)); directions.cancel() }
        defer { limit.cancel() }
        return try await directions.calculate().routes.compactMap { r in RouteTrack(route: r).map { PlannedRoute(track: $0) } }
            .sorted { $0.expectedTravelTime < $1.expectedTravelTime }
    }

    private func leg(from: CLLocationCoordinate2D, to place: MKMapItem, course: Double?, others: Bool) async -> ([PlannedRoute], String) {
        var problem = "No route found."
        if !Internet.shared.isOff {
            // Weak signal, or only the bike's Wi-Fi: do not wait long when the phone can find the way itself.
            do {
                let found = try await online(from: from, to: place, others: others, wait: offline.areas.isEmpty ? 30 : 8)
                if !found.isEmpty { return (found, "") }
            } catch { problem = "No route: \(error.localizedDescription)" }
        } else { problem = "No internet, and no downloaded map for this trip." }
        if !offline.areas.isEmpty {
            do {
                let r = try await OfflineFinder.shared.route(from: from, to: place.placemark.coordinate, course: course, avoidHighways: avoidHighways)
                return ([PlannedRoute(track: RouteTrack(points: r.points, maneuvers: r.maneuvers, expectedTime: r.time), offline: true)], "")
            } catch OfflineRouter.Failure.outsideMap {
                if Internet.shared.isOff { problem = "No internet, and your downloaded maps do not cover this trip." }
            } catch { if Internet.shared.isOff { problem = "No route found on your downloaded maps." } }
        }
        return ([], problem)
    }

    /// Every 5 minutes: is another way at least 2 minutes faster in the traffic now?
    private func checkTraffic(_ track: RouteTrack) {
        guard trafficReroute, !isDemo, !following, !rerouting, stops.isEmpty, route?.offline == false, track.length - along > 3_000, !Internet.shared.isOff,
              Date().timeIntervalSince(trafficChecked) > 300, let destination, let here = fix?.point.coordinate else { return }
        trafficChecked = Date()
        let mine = routeRequest
        Task {
            guard let found = try? await online(from: here, to: destination, others: true, wait: 20), let best = found.first,
                  mine == routeRequest, isNavigating, let now = self.track else { return }
            // The answer that follows the road we are on tells how long our own way takes in today's traffic.
            let done = along
            func same(_ r: PlannedRoute) -> Bool {
                (1...20).filter { let p = now.locate(r.track.point(at: r.distance * Double($0) / 21), near: nil); return p.offset < 40 && p.along > done - 100 }.count >= 18
            }
            guard !same(best), let ours = found.first(where: same), best.expectedTravelTime + 120 < ours.expectedTravelTime else { return }
            routeRequest += 1
            use(best)
            say(speech.say(.faster))
        }
    }

    // MARK: One tap: widget, Siri, joystick

    func quick(_ kind: Quick.Kind) async {
        if kind == .stop { stopNavigation(); return }
        if kind == .connect { dash.connectWhenReady(); return }
        for _ in 0..<50 where fix == nil { try? await Task.sleep(for: .milliseconds(300)) }
        var item: MKMapItem?
        switch kind {
        case .home: item = library.content.home?.mapItem; if item == nil { message = "Set your home first: find it on the map, then tap the star." }
        case .work: item = library.content.work?.mapItem; if item == nil { message = "Set your work place first: find it on the map, then tap the star." }
        default:
            item = await nearestFuel()
            if item == nil { message = "No fuel station found near you." }
        }
        guard let item else { return }
        await plan(to: item)
        if route != nil { startNavigation(demo: false) }
    }

    private func nearestFuel() async -> MKMapItem? {
        guard let here = location else { return nil }
        if !Internet.shared.isOff {
            let request = MKLocalPointsOfInterestRequest(center: here, radius: 15_000)
            request.pointOfInterestFilter = MKPointOfInterestFilter(including: [.gasStation])
            let at = MKMapPoint(here)
            if let best = try? await MKLocalSearch(request: request).start().mapItems
                .min(by: { MKMapPoint($0.placemark.coordinate).distance(to: at) < MKMapPoint($1.placemark.coordinate).distance(to: at) }) { return best }
        }
        return await OfflineFinder.shared.search("petrol", near: here).first?.mapItem
    }

    enum ButtonJob: String, CaseIterable { case none = "Nothing", zoomIn = "Zoom in", zoomOut = "Zoom out", playPause = "Play or pause", next = "Next song", previous = "Previous song", volumeUp = "Volume up", volumeDown = "Volume down" }
    /// The dash has two sets of buttons: on its map, and on its music screen (press the middle to get there).
    static let mapButtons = [("14", "Left"), ("13", "Right"), ("15", "Down")]
    static let musicButtons = [("0A", "Left"), ("09", "Right"), ("06", "Up"), ("07", "Down"), ("05", "Middle")]
    private static let usual: [String: ButtonJob] = ["14": .previous, "13": .next, "15": .playPause, "0A": .previous, "09": .next, "06": .volumeUp, "07": .volumeDown, "05": .playPause]
    private static let dashsOwn: Set<String> = ["12", "18", "0B"] // leaving the map, the middle, and "open navigation"
    @AppStorage("joystick") private var joystickText = ""
    var joystick: [String: String] {
        get { Self.usual.mapValues(\.rawValue).merging(chosen) { $1 } }
        set {
            let changed = newValue.filter { Self.usual[$0.key]?.rawValue != $0.value }
            joystickText = (try? JSONEncoder().encode(changed)).flatMap { String(data: $0, encoding: .utf8) } ?? ""
            objectWillChange.send()
        }
    }
    private var chosen: [String: String] { (try? JSONDecoder().decode([String: String].self, from: Data(joystickText.utf8))) ?? [:] }
    /// What the last press did, on the dash for a moment.
    private var pressNote: (icon: String, text: String, until: Date)?
    private func note(_ icon: String, _ text: String) { pressNote = (icon, text, Date().addingTimeInterval(2)) }

    private func pressed(_ code: UInt8) {
        let key = String(format: "%02X", code)
        guard !Self.dashsOwn.contains(key) else { return }
        guard let job = joystick[key].flatMap(ButtonJob.init(rawValue:)) else { if joystick[key] == nil { joystick[key] = ButtonJob.none.rawValue }; return }
        switch job {
        case .none: break
        case .zoomIn: zoom = min(3, zoom * 1.3)
        case .zoomOut: zoom = max(0.35, zoom / 1.3)
        case .playPause, .next, .previous:
            guard let song = music.song else { note("music.note", "No music to control"); return }
            switch job {
            case .next: note("forward.fill", "Next song"); music.skip()
            case .previous: note("backward.fill", "Previous song"); music.back()
            default: note(song.playing ? "pause.fill" : "play.fill", song.playing ? "Pause" : "Play"); music.playPause()
            }
        case .volumeUp, .volumeDown:
            let v = PhoneVolume.step(up: job == .volumeUp)
            note(v == 0 ? "speaker.slash.fill" : "speaker.wave.2.fill", v.map { "Volume \(Int(($0 * 100).rounded()))%" } ?? "Volume not available")
        }
    }

    func startNavigation(demo: Bool) {
        guard let track else { return }
        isNavigating = true
        isDemo = demo
        choices = []
        trafficChecked = Date()
        along = following && !demo ? fix.map { track.locate($0.point, near: nil).along } ?? 0 : 0
        spoken = []
        dash.routeTitle = destination?.name ?? "Navigation"
        guard demo else { return }
        var at = 0.0
        demoTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                at += 12.5 // 45 km/h
                guard let track = self.track else { return }
                self.update(point: track.point(at: at), course: track.bearing(at: at), speed: 12.5)
            }
        }
    }

    func stopNavigation() {
        demoTimer?.invalidate()
        demoTimer = nil
        if isDemo { speed = 0; fix = realFix }
        isNavigating = false
        isDemo = false
        rerouting = false
        offRouteFixes = 0
        dash.routeTitle = "DashCast"
        card.end()
        speaker.stopSpeaking(at: .immediate)
    }

    private func update(point: MKMapPoint, course: Double?, speed: Double) {
        fix = (point, Date())
        self.speed = speed
        if let course { heading = course }
        if let c = fix?.point.coordinate { weather.update(track: isNavigating || route != nil ? track : nil, along: along, here: c) }
        roads.update(point, course: heading, moving: speed > 2, track: isNavigating ? track : nil, along: along)
        warn()
        guard isNavigating, let track else { return }

        let place = track.locate(point, near: along, course: course)
        if place.offset < 40 {
            offRouteFixes = 0
            along = place.along
            if speed > 1.5 { heading = place.bearing }
        } else {
            offRouteFixes += 1
            if offRouteFixes >= 4, !following, !rerouting, Date().timeIntervalSince(lastReroute) > 10 {
                rerouting = true
                lastReroute = Date()
                Task {
                    if await findRoute() { say(speech.say(.newRoute)) }
                    rerouting = false
                }
            }
            return
        }
        // Past a stop: the next route does not go back to it.
        if stops.count == track.stops.count, let i = track.stops.firstIndex(where: { $0 - 30 < along && spoken.insert("stop\($0)").inserted }) {
            reached = max(reached, i + 1)
            say(speech.say(.stop))
        }
        if track.length - along < 25 {
            say(speech.say(.arrived))
            let wasDemo = isDemo
            stopNavigationKeepingVoice()
            message = wasDemo ? "Demo ride finished." : "You have arrived."
            return
        }
        announce(track)
        showCard(track)
        checkTraffic(track)
    }

    private func stopNavigationKeepingVoice() {
        demoTimer?.invalidate()
        demoTimer = nil
        if isDemo { speed = 0; fix = realFix }
        isNavigating = false
        isDemo = false
        dash.routeTitle = "DashCast"
        card.end()
    }

    private func showCard(_ track: RouteTrack) {
        guard let next = nextManeuver, track.length > 0 else { return }
        let left = track.length - along
        card.show(destination?.name ?? "Ride", .init(symbol: next.symbol, distance: distanceText(next.at - along), text: next.text,
                                                    arrival: arrival(track), left: distanceText(left)))
    }

    private func arrival(_ track: RouteTrack) -> Date {
        // To the minute, so that the card does not change with every fix.
        let t = Date().addingTimeInterval(track.expectedTime * (track.length - along) / max(1, track.length)).timeIntervalSince1970
        return Date(timeIntervalSince1970: (t / 60).rounded() * 60)
    }

    /// "Dark on arrival", in daylight before a ride that ends after sunset.
    var darkNote: String? {
        guard let track, let here = location, let end = track.points.last?.coordinate, Sun.isUp(at: here), !Sun.isUp(at: end, arrival(track)) else { return nil }
        var t = Date()
        while Sun.isUp(at: end, t), t < arrival(track) { t.addTimeInterval(60) }
        return "Sunset " + t.formatted(date: .omitted, time: .shortened)
    }

    /// Speed cameras, and riding over the limit.
    private func warn() {
        if let c = roads.next, c.metres < 500, warnedCameras.insert(c.camera.id).inserted { say(speech.say(.camera)) }
        if roads.next == nil { warnedCameras = [] }
        guard roads.limitVoice, let limit = roads.limit else { overLimit = 0; return }
        overLimit = speed * 3.6 > limit + 5 ? overLimit + 1 : 0
        if overLimit >= 3, Date().timeIntervalSince(warnedAt) > 60 { warnedAt = Date(); say(speech.say(.overLimit)) }
    }

    // MARK: Voice

    private func announce(_ track: RouteTrack) {
        guard let next = nextManeuver else { return }
        let left = next.at - along
        let soon = max(60, speed * 6), early = max(300, speed * 25)
        if left < soon {
            guard spoken.insert("\(next.at)-now").inserted else { return }
            spoken.insert("\(next.at)-early")
            say(speech.turn(next))
        } else if left < early, spoken.insert("\(next.at)-early").inserted {
            say(speech.turn(next, in: left))
        }
    }

    private func say(_ line: String) {
        guard voice else { return }
        speak(line)
    }

    /// Lets the rider hear the chosen voice, even with spoken turns off.
    func sampleVoice() {
        speaker.stopSpeaking(at: .immediate)
        speak(speech.turn(Maneuver(at: 0, text: "turn left onto Mount Road", angle: -90, isArrival: false), in: 300))
    }

    private func speak(_ line: String) {
        let audio = AVAudioSession.sharedInstance()
        try? audio.setCategory(.playback, mode: .voicePrompt, options: [.duckOthers, .interruptSpokenAudioAndMixWithOthers])
        try? audio.setActive(true)
        let utterance = AVSpeechUtterance(string: line)
        // A voice removed from the phone gives nil here, which means the phone's own choice again.
        if !voiceID.isEmpty { utterance.voice = AVSpeechSynthesisVoice(identifier: voiceID) }
        if utterance.voice?.language.hasPrefix(speech.rawValue) != true, let code = speech.code { utterance.voice = AVSpeechSynthesisVoice(language: code) }
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate * Float(voiceSpeed)
        speaker.speak(utterance)
    }
}

extension Ride: CLLocationManagerDelegate {
    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let l = locations.last, l.horizontalAccuracy >= 0, l.horizontalAccuracy < 100 else { return }
        MainActor.assumeIsolated {
            guard !isDemo else { return }
            accuracy = l.horizontalAccuracy
            trips.add(l, riding: isNavigating || dash.isRunning || trips.recording)
            let moving = l.speed > 1.5 && l.course >= 0
            update(point: MKMapPoint(l.coordinate), course: moving ? l.course : nil, speed: max(0, l.speed))
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {}

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        MainActor.assumeIsolated {
            needsLocationPermission = status == .denied || status == .restricted
            if status == .authorizedWhenInUse || status == .authorizedAlways { self.manager.startUpdatingLocation() }
        }
    }
}

extension Ride: AVSpeechSynthesizerDelegate {
    nonisolated func speechSynthesizer(_ s: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        if !s.isSpeaking { try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation) } // music back up
    }
}
