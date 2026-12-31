// DashCast — the phone's screen: map, search, the picture on the dash, and settings. AGPL-3.0: see NOTICE.

import AVFoundation
import MapKit
import PhotosUI
import SwiftUI

struct ContentView: View {
    @StateObject private var ride = Ride()
    @Environment(\.scenePhase) private var phase

    var body: some View {
        HomeView(ride: ride, dash: ride.dash, maps: ride.offline, music: ride.music, library: ride.library, weather: ride.weather)
            .onOpenURL { url in
                if url.isFileURL {
                    if let r = ride.library.importGPX(url) { Task { await ride.open(r) } } else { ride.message = ride.library.problem }
                } else if url.host == "go" {
                    if let k = Quick.Kind(rawValue: url.lastPathComponent) { Task { await ride.quick(k) } }
                } else { ride.music.spotify.handle(url) }
            }
            .onReceive(Quick.shared.$wanted) { k in
                guard let k else { return }
                Task { Quick.shared.wanted = nil; await ride.quick(k) }
            }
            .task {
                ride.start()
                ride.dash.watch()
                await runMacTest()
            }
            .onChange(of: phase) { _, now in ride.setActive(now != .background) }
    }

    /// Testing on the Mac only (see README): connect to the pretend dash, and ride a demo to "lat,lon".
    private func runMacTest() async {
        let env = ProcessInfo.processInfo.environment
        if env["DASHCAST_TEST_VOLUME"] != nil { // on the iPhone, with another app in front: one step up or down, and back
            let task = UIApplication.shared.beginBackgroundTask()
            try? await Task.sleep(for: .seconds(9))
            let before = PhoneVolume.now, up = (before ?? 0) < 0.9
            _ = PhoneVolume.step(up: up); try? await Task.sleep(for: .seconds(1))
            let changed = PhoneVolume.now
            _ = PhoneVolume.step(up: !up); try? await Task.sleep(for: .seconds(1))
            print("volume test: in background \(UIApplication.shared.applicationState == .background), \(before ?? -1) → \(changed ?? -1) → \(PhoneVolume.now ?? -1)")
            UIApplication.shared.endBackgroundTask(task)
        }
        if let ssid = env["DASHCAST_TEST_SSID"] { ride.dash.connect(ssid: ssid, broadcast: false) }
        guard let to = env["DASHCAST_TEST_DEMO"]?.split(separator: ",").compactMap({ Double($0) }), to.count == 2 else { return }
        while ride.location == nil { try? await Task.sleep(for: .milliseconds(300)) }
        let item = MKMapItem(placemark: MKPlacemark(coordinate: .init(latitude: to[0], longitude: to[1])))
        item.name = "Test destination"
        await ride.plan(to: item)
        try? await Task.sleep(for: .seconds(3))
        ride.startNavigation(demo: true)
    }
}

private struct HomeView: View {
    @ObservedObject var ride: Ride
    @ObservedObject var dash: DashSession
    @ObservedObject var maps: OfflineMaps
    @ObservedObject var music: Music
    @ObservedObject var library: Library
    @ObservedObject var weather: Weather
    @AppStorage("dashSSID") private var ssid = ""
    @AppStorage("broadcast") private var broadcast = true
    @AppStorage("showDownloaded") private var showDownloaded = false
    @Environment(\.openURL) private var openURL
    @State private var noInternet = Internet.shared.isOff
    @State private var query = ""
    @State private var results: [MKMapItem] = []
    @State private var searching = false
    @State private var searchNote: String?
    @State private var showSettings = false
    @State private var showBike = false
    @State private var showLibrary = false
    @State private var naming = false
    @State private var newName = ""
    @FocusState private var typing: Bool
    private static let columnWidth: CGFloat = 384

    var body: some View {
        GeometryReader { geo in
            // A wide screen (an open iPhone Duo, or a phone on its side) has the controls in a column on the left, clear of
            // the Duo's fold. The map stays the same view, so it keeps its place when the phone is opened or closed.
            let wide = geo.size.width >= 700
            ZStack(alignment: .topLeading) {
                RideMap(route: ride.route, others: ride.choices.filter { $0.id != ride.route?.id }, stops: ride.stops, destination: ride.destination,
                        parked: dash.isRunning ? nil : ride.parked.map { .init(latitude: $0.latitude, longitude: $0.longitude) },
                        downloaded: !maps.areas.isEmpty && (noInternet || showDownloaded),
                        column: wide ? geo.safeAreaInsets.leading + Self.columnWidth : 0) { place in
                    guard !ride.isNavigating || ride.addingStop else { return }
                    typing = false
                    results = []
                    Task { await ride.plan(to: place) }
                }
                .ignoresSafeArea()
                VStack(spacing: 12) {
                    searchArea
                    if !wide { Spacer(minLength: 0) }
                    if !typing {
                        ViewThatFits(in: .vertical) {
                            panel
                            ScrollView { panel }.scrollBounceBehavior(.basedOnSize)
                        }
                    }
                }
                .frame(width: wide ? Self.columnWidth : nil)
                .padding(.top, max(0, 10 - geo.safeAreaInsets.top)) // the Duo has no bar along the top
                .padding(.bottom, max(0, 10 - geo.safeAreaInsets.bottom))
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: Internet.changed).receive(on: RunLoop.main)) { _ in noInternet = Internet.shared.isOff }
        .sheet(isPresented: $showLibrary) { LibraryView(ride: ride, library: library, trips: ride.trips) }
        .alert("Save this route", isPresented: $naming) {
            TextField("Name", text: $newName)
            Button("Save") {
                guard let d = ride.destination else { return }
                library.content.routes.insert(SavedRoute(name: newName.isEmpty ? d.name ?? "Route" : newName, stops: (ride.stops + [d]).map(Place.init)), at: 0)
            }
            Button("Cancel", role: .cancel) {}
        }
        .sheet(isPresented: $showBike) { FindBikeView(ride: ride).presentationDetents([.medium, .large]) }
        .sheet(isPresented: $showSettings) { SettingsView(ride: ride, dash: dash, ssid: $ssid, broadcast: $broadcast) }
    }

    // MARK: Search

    private var searchArea: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                HStack {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField(ride.addingStop ? "Add which stop?" : "Where to?", text: $query)
                        .focused($typing)
                        .submitLabel(.search)
                        .onSubmit { Task { await search() } }
                    if searching { ProgressView() }
                    if !query.isEmpty || typing {
                        Button { query = ""; results = []; searchNote = nil; typing = false } label: { Image(systemName: "xmark.circle.fill") }
                            .foregroundStyle(.secondary).accessibilityLabel("Clear search")
                    }
                }
                .padding(14)
                .background(.regularMaterial, in: .rect(cornerRadius: 16))
                Button { showLibrary = true } label: { Image(systemName: "bookmark.fill").font(.title3).frame(width: 46, height: 50) }
                    .background(.regularMaterial, in: .rect(cornerRadius: 16)).accessibilityLabel("Routes and rides")
                Button { showBike = true } label: { Image(systemName: "motorcycle.fill").font(.title3).frame(width: 46, height: 50) }
                    .background(.regularMaterial, in: .rect(cornerRadius: 16)).accessibilityLabel("Find my bike")
                Button { showSettings = true } label: { Image(systemName: "gearshape.fill").font(.title3).frame(width: 46, height: 50) }
                    .background(.regularMaterial, in: .rect(cornerRadius: 16)).accessibilityLabel("Settings")
            }
            if ride.addingStop {
                HStack { Text("Search, or press and hold the map.").font(.callout); Button("Cancel") { ride.addingStop = false }.font(.callout.bold()) }
                    .padding(10).background(.regularMaterial, in: .capsule)
            } else if typing, query.isEmpty { Text("Or press and hold the map, or paste a map link.").font(.callout).padding(10).background(.regularMaterial, in: .capsule) }
            if results.isEmpty, typing && query.isEmpty { shortcuts }
            if let searchNote { Text(searchNote).font(.callout).padding(10).background(.regularMaterial, in: .capsule) }
            if !results.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(results, id: \.self) { item in
                            Button { choose(item) } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(item.name ?? "Place").font(.headline)
                                    Text(item.placemark.title ?? "").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading).padding(12).contentShape(.rect)
                            }
                            .buttonStyle(.plain)
                            Divider()
                        }
                    }
                }
                .frame(height: min(300, CGFloat(results.count) * 64))
                .background(.regularMaterial, in: .rect(cornerRadius: 16))
            }
        }
        .padding(.horizontal)
    }

    /// Home, work, fuel, then favourites and the last places.
    private var shortcuts: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                shortcut("Home", "house.fill", library.content.home)
                shortcut("Work", "briefcase.fill", library.content.work)
                Button { query = "Petrol pump"; Task { await search() } } label: { chip("Fuel", "fuelpump.fill") }
            }
            let places = library.content.favourites.map { ($0, "star.fill") } + library.content.recent.filter { r in !library.content.favourites.contains(r) }.map { ($0, "clock") }
            if !places.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(places.enumerated()), id: \.offset) { _, p in
                            Button { choose(p.0.mapItem) } label: {
                                Label(p.0.name, systemImage: p.1).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading).padding(12).contentShape(.rect)
                            }
                            .buttonStyle(.plain)
                            Divider()
                        }
                    }
                }
                .frame(height: min(220, CGFloat(places.count) * 46))
                .background(.regularMaterial, in: .rect(cornerRadius: 16))
            }
        }
    }

    private func shortcut(_ name: String, _ icon: String, _ p: Place?) -> some View {
        Button { if let p { choose(p.mapItem) } else { searchNote = "Find your \(name.lowercased()) first, then tap the star to save it." } } label: { chip(name, icon) }
    }

    private func chip(_ name: String, _ icon: String) -> some View {
        Label(name, systemImage: icon).font(.subheadline.bold()).frame(maxWidth: .infinity, minHeight: 44).background(.regularMaterial, in: .rect(cornerRadius: 14))
    }

    private func search() async {
        var words = query.trimmingCharacters(in: .whitespaces)
        guard !words.isEmpty else { return }
        searching = true
        searchNote = nil
        defer { searching = false }
        if let link = MapLink.link(in: words) {
            switch await MapLink.read(link) {
            case let .place(c)?: query = ""; typing = false; await ride.plan(to: c); return
            case let .words(w)?: words = w
            case nil: searchNote = "That map link could not be read."; return
            }
        }
        var found: [MKMapItem] = []
        if !Internet.shared.isOff {
            let request = MKLocalSearch.Request()
            request.naturalLanguageQuery = words
            if let here = ride.location { request.region = MKCoordinateRegion(center: here, latitudinalMeters: 50_000, longitudinalMeters: 50_000) }
            let search = MKLocalSearch(request: request)
            let limit = Task { try await Task.sleep(for: .seconds(maps.areas.isEmpty ? 30 : 8)); search.cancel() }
            found = Array(((try? await search.start().mapItems) ?? []).prefix(12))
            limit.cancel()
        }
        if found.isEmpty { found = await OfflineFinder.shared.search(words, near: ride.location).map(\.mapItem) }
        results = found
        if results.isEmpty { searchNote = Internet.shared.isOff ? "Nothing found on your downloaded maps. Check the spelling." : "Nothing found. Check the spelling and your mobile data." }
    }

    private func choose(_ item: MKMapItem) {
        results = []
        query = ""
        typing = false
        Task { await ride.plan(to: item) }
    }

    // MARK: Bottom panel

    private var panel: some View {
        VStack(spacing: 12) {
            HStack(spacing: 14) {
                DashPreview(picture: ride.picture).frame(width: 168)
                VStack(alignment: .leading, spacing: 8) {
                    Label(dash.state.rawValue, systemImage: "circle.fill").font(.subheadline.bold()).foregroundStyle(color).fixedSize(horizontal: false, vertical: true)
                    if dash.state == .idle || dash.state == .failed {
                        Button { ssid.isEmpty ? (showSettings = true) : dash.connectWhenReady() } label: {
                            Text("Connect to bike").frame(maxWidth: .infinity, minHeight: 34)
                        }
                        .buttonStyle(.borderedProminent).tint(.orange)
                    } else {
                        Button(role: .destructive) { dash.disconnect() } label: { Text(dash.state == .waiting ? "Cancel" : "Disconnect").frame(maxWidth: .infinity, minHeight: 34) }
                            .buttonStyle(.bordered)
                    }
                    HStack {
                        zoomButton("minus", 1 / 1.3, "Zoom out")
                        zoomButton("plus", 1.3, "Zoom in")
                    }
                }
            }
            if dash.state == .waiting {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Turn on the bike. If the iPhone does not join \(ssid) by itself, choose it in Wi-Fi settings. DashCast then connects.").font(.footnote).foregroundStyle(.secondary)
                    Button("Open Wi-Fi settings") {
                        openURL(URL(string: "App-prefs:WIFI")!) { if !$0 { ride.message = "Open the Settings app, then Wi-Fi." } }
                    }.buttonStyle(.bordered)
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            if music.song != nil || music.spotify.isSetUp { MusicRow(music: music) }
            if ride.needsLocationPermission {
                Text("DashCast needs your location: Settings › Privacy & Security › Location Services › DashCast.").font(.callout).foregroundStyle(.red)
            }
            if let n = maps.note {
                HStack { Text(n).font(.callout).foregroundStyle(.orange); Button("OK") { maps.clearNote() }.buttonStyle(.bordered) }
            } else if let a = maps.areas.first(where: { $0.complete && $0.daysLeft <= 3 }) {
                Text("The \(a.name) map deletes itself \(a.daysLeft <= 1 ? "within a day" : "in \(a.daysLeft) days"). Renew it in Settings › Offline maps.").font(.callout).foregroundStyle(.orange)
            }
            if let m = ride.message { Text(m).font(.callout).foregroundStyle(.secondary) }
            if let route = ride.route { routeRow(route) }
        }
        .padding()
        .background(.regularMaterial, in: .rect(cornerRadius: 24))
        .padding(.horizontal, 10)
    }

    private func zoomButton(_ icon: String, _ by: Double, _ label: String) -> some View {
        Button { ride.zoom = min(3, max(0.35, ride.zoom * by)) } label: { Image(systemName: icon).frame(maxWidth: .infinity, minHeight: 28) }
            .buttonStyle(.bordered).accessibilityLabel(label + " on the dash")
    }

    @ViewBuilder private func routeRow(_ route: PlannedRoute) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                VStack(alignment: .leading) {
                    Text(ride.destination?.name ?? "Destination").font(.headline).lineLimit(1)
                    Text("\(distanceText(route.distance)) · \(Duration.seconds(route.expectedTravelTime).formatted(.units(allowed: [.hours, .minutes], width: .abbreviated)))")
                        .font(.subheadline).foregroundStyle(.secondary)
                    if route.offline { Text("Offline route, without traffic. Follow no-entry and no-turn signs.").font(.caption).foregroundStyle(.orange).lineLimit(3).fixedSize(horizontal: false, vertical: true) }
                }
                Spacer()
                if !ride.following { saveMenu }
                Button { ride.clearRoute() } label: { Image(systemName: "xmark").frame(width: 36, height: 36) }
                    .buttonStyle(.bordered).accessibilityLabel("Clear route")
            }
            if let w = weather.note { Label(w, systemImage: weather.icon).font(.subheadline).foregroundStyle(.orange) }
            if let d = ride.darkNote { Label(d + ", before you arrive", systemImage: "sunset.fill").font(.subheadline).foregroundStyle(.orange) }
            if ride.choices.count > 1 {
                HStack(spacing: 8) {
                    ForEach(ride.choices.prefix(3)) { c in
                        Button { ride.choose(c) } label: {
                            VStack {
                                Text("\(Int((c.expectedTravelTime / 60).rounded())) min").font(.subheadline.bold())
                                Text(distanceText(c.distance)).font(.caption)
                            }
                            .frame(maxWidth: .infinity, minHeight: 40)
                        }
                        .buttonStyle(.bordered).tint(c.id == route.id ? .blue : .gray)
                        .accessibilityAddTraits(c.id == route.id ? .isSelected : [])
                    }
                }
            }
            ForEach(Array(ride.stops.enumerated()), id: \.offset) { i, stop in
                HStack {
                    Label("Stop \(i + 1): \(stop.name ?? "Place")", systemImage: "mappin.circle.fill").font(.subheadline).lineLimit(1)
                    Spacer()
                    Button { Task { await ride.removeStop(at: i) } } label: { Image(systemName: "minus.circle.fill").foregroundStyle(.red).frame(width: 36, height: 28) }
                        .accessibilityLabel("Remove stop \(i + 1)")
                }
            }
            if ride.isNavigating {
                Button(role: .destructive) { ride.stopNavigation() } label: {
                    Text(ride.isDemo ? "Stop demo ride" : "Stop navigation").bold().frame(maxWidth: .infinity, minHeight: 40)
                }
                .buttonStyle(.borderedProminent)
            } else {
                HStack {
                    Button { ride.startNavigation(demo: false) } label: { Text("Start").bold().frame(maxWidth: .infinity, minHeight: 40) }
                        .buttonStyle(.borderedProminent)
                    Button { ride.startNavigation(demo: true) } label: { Text("Demo ride").frame(maxWidth: .infinity, minHeight: 40) }
                        .buttonStyle(.bordered)
                }
            }
        }
    }

    private var saveMenu: some View {
        Menu {
            if !ride.isDemo { Button { ride.addingStop = true } label: { Label("Add a stop", systemImage: "plus") } }
            if let d = ride.destination {
                Button { library.content.home = Place(d) } label: { Label("Set as home", systemImage: "house") }
                Button { library.content.work = Place(d) } label: { Label("Set as work", systemImage: "briefcase") }
                Button { if !library.content.favourites.contains(Place(d)) { library.content.favourites.append(Place(d)) } } label: { Label("Add to favourites", systemImage: "star") }
                Button { newName = d.name ?? ""; naming = true } label: { Label("Save this route", systemImage: "bookmark") }
            }
        } label: { Image(systemName: "star").frame(width: 36, height: 36) }
            .buttonStyle(.bordered).accessibilityLabel("Save, or add a stop")
    }

    private var color: Color {
        switch dash.state {
        case .idle: .secondary
        case .waiting, .connecting: .orange
        case .loggedIn: .blue
        case .streaming: .green
        case .failed: .red
        }
    }
}

/// What the dash gets. The round edge is an estimate: the real one may cut a little more or less.
private struct DashPreview: View {
    @ObservedObject var picture: Picture
    var body: some View {
        ZStack {
            Color.black
            if let image = picture.image { Image(uiImage: image).resizable().scaledToFit() }
        }
        .aspectRatio(1, contentMode: .fit)
        .clipShape(.circle)
        .overlay(Circle().stroke(.gray.opacity(0.6), lineWidth: 3))
        .accessibilityLabel("Picture on the dash")
    }
}

private struct FindBikeView: View {
    @ObservedObject var ride: Ride
    @State private var note: String?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL

    var body: some View {
        NavigationStack {
            Form {
                if let note { Text(note).foregroundStyle(.orange) }
                Section {
                    if let p = ride.parked {
                        LabeledContent("Parked", value: p.date.formatted(.relative(presentation: .named)))
                        Button { ride.walkToBike() } label: { Label("Walk to my bike", systemImage: "figure.walk") }
                    } else {
                        Text("No parking place saved yet.").foregroundStyle(.secondary)
                    }
                    Button { note = ride.saveParkedPlace() ? "Saved." : "No GPS position to save yet." } label: {
                        Label("My bike is here now", systemImage: "mappin.and.ellipse")
                    }
                } header: { Text("Where I parked") } footer: {
                    Text("Saved by itself when the bike's Wi-Fi switches off. It does not follow the bike if someone moves it; the tag does.")
                }
                Section {
                    Button {
                        openURL(URL(string: "findmy://items")!) { ok in if !ok { note = "Find My could not be opened from here. Open the Find My app and tap Items." } }
                    } label: { Label("Open Find My", systemImage: "location.circle") }
                } header: { Text("Tag on the bike") } footer: {
                    Text("Apple does not let other apps read a tag's position, so it is shown in Apple's Find My app under Items.")
                }
            }
            .navigationTitle("Find my bike")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }
}

private struct SettingsView: View {
    @ObservedObject var ride: Ride
    @ObservedObject var dash: DashSession
    @Binding var ssid: String
    @Binding var broadcast: Bool
    @State private var photo: PhotosPickerItem?
    @AppStorage("miles") private var miles = false
    @AppStorage("autoConnect") private var autoConnect = true
    @AppStorage("joystickOnMap") private var joystickOnMap = false
    @Environment(\.dismiss) private var dismiss

    private func button(_ name: String, _ key: String) -> some View {
        Picker(name, selection: Binding { Ride.ButtonJob(rawValue: ride.joystick[key] ?? "") ?? .none } set: { ride.joystick[key] = $0.rawValue }) {
            ForEach(Ride.ButtonJob.allCases, id: \.self) { Text($0.rawValue).tag($0) }
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack { Spacer(); DashPreview(picture: ride.picture).frame(width: 200); Spacer() }.listRowBackground(Color.clear)
                    let hasWallpaper = ride.wallpaper != nil
                    PhotosPicker(selection: $photo, matching: .images) {
                        Label(!hasWallpaper ? "Choose a wallpaper photo" : "Change the wallpaper", systemImage: "photo")
                    }
                    if ride.wallpaper != nil {
                        Picker("When not navigating, show", selection: ride.$idleScreen) {
                            ForEach(Ride.IdleScreen.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                        }
                        Toggle("Clock on the wallpaper", isOn: ride.$wallpaperClock)
                        Button("Remove wallpaper", role: .destructive) { ride.removeWallpaper() }
                    }
                } header: { Text("Wallpaper") } footer: {
                    Text("Shown on the dash while DashCast is connected. The map takes over when you start navigation.")
                }

                Section("Map and guidance") {
                    NavigationLink("Offline maps") { OfflineMapsView(maps: ride.offline, here: ride.location) }
                    NavigationLink { MapSettingsView(ride: ride) } label: { LabeledContent("Map", value: ride.isDark ? "Dark" : "Light") }
                    Toggle("Spoken turns", isOn: ride.$voice)
                    NavigationLink { VoiceView(ride: ride) } label: {
                        LabeledContent("Voice", value: ride.speech.name + (AVSpeechSynthesisVoice(identifier: ride.voiceID).map { ", " + $0.name } ?? ""))
                    }
                    Toggle("Avoid highways", isOn: ride.$avoidHighways)
                    Toggle("Switch to a faster route in traffic", isOn: ride.$trafficReroute)
                    NavigationLink("Weather, limits and cameras") { AheadView(weather: ride.weather, roads: ride.roads) }
                    Toggle("Battery and GPS on the dash", isOn: ride.$phoneStatus)
                    Picker("Distances", selection: $miles) { Text("Kilometres").tag(false); Text("Miles").tag(true) }
                }

                MusicSettings(music: ride.music)

                Section {
                    TextField("RE_XXXX_XXXXXX", text: $ssid)
                        .textInputAutocapitalization(.characters).autocorrectionDisabled().font(.body.monospaced())
                    Toggle("Connect by itself", isOn: $autoConnect)
                    Picker("Send commands to", selection: $broadcast) {
                        Text("Broadcast .255").tag(true)
                        Text("Dash .1").tag(false)
                    }
                } header: { Text("Bike Wi-Fi") } footer: {
                    Text("The exact name of the bike's network. Join it once in iPhone Settings › Wi-Fi and leave Auto-Join on: after that, DashCast connects when the iPhone is on it.")
                }

                Section {
                    ForEach(Ride.musicButtons, id: \.0) { button($0.1, $0.0) }
                } header: { Text("Bike joystick: music screen") } footer: {
                    Text("Press the middle of the joystick once to get here.")
                }

                Section {
                    Toggle("Joystick on the map, with the round pin", isOn: $joystickOnMap)
                    if joystickOnMap { ForEach(Ride.mapButtons, id: \.0) { button($0.1, $0.0) } }
                } header: { Text("Bike joystick: map") } footer: {
                    Text("The dash draws the pin itself and only passes these buttons on while it shows. Off: no pin, and the music screen's buttons still work.")
                }

                let known = Set((Ride.mapButtons + Ride.musicButtons).map(\.0)), others = ride.joystick.keys.filter { !known.contains($0) }.sorted()
                if !others.isEmpty { Section("Other buttons seen") { ForEach(others, id: \.self) { button("Button \($0)", $0) } } }

                Section("Connection log") {
                    Text(dash.stats).font(.caption).foregroundStyle(.secondary)
                    ForEach(Array(dash.lines.enumerated().reversed()), id: \.offset) { _, line in
                        Text(line).font(.caption.monospaced()).textSelection(.enabled)
                    }
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .onChange(of: photo) { _, item in
                guard let item else { return }
                Task {
                    if let data = try? await item.loadTransferable(type: Data.self) { ride.setWallpaper(data) }
                    photo = nil
                }
            }
        }
    }
}

/// Voices of the language the directions are spoken in. Indian ones come first.
private struct VoiceView: View {
    @ObservedObject var ride: Ride
    @State private var groups: [(accent: String, voices: [AVSpeechSynthesisVoice])] = []

    var body: some View {
        List {
            Section {
                Picker("Language", selection: ride.$speech) { ForEach(Speech.allCases, id: \.self) { Text($0.name).tag($0) } }.pickerStyle(.segmented)
            } header: { Text("Language") } footer: {
                if ride.speech != .english { Text("Says the distance and the turn, without road names. The words on the screens stay in English.") }
            }
            Section("Speed") {
                Picker("Speed", selection: ride.$voiceSpeed) {
                    Text("Slow").tag(0.85)
                    Text("Normal").tag(1.0)
                    Text("Fast").tag(1.1)
                }
                .pickerStyle(.segmented)
            }
            Section {
                row("Automatic", detail: nil, id: "")
            } footer: {
                Text("Tap a voice to choose it and hear it. For more natural voices, download an Enhanced or Premium one in iPhone Settings › Accessibility › Read & Speak › Voices. It then appears here.")
                if groups.isEmpty { Text("This iPhone has no \(ride.speech.name) voice yet. Download one there first.").foregroundStyle(.orange) }
            }
            ForEach(groups, id: \.accent) { group in
                Section(group.accent) {
                    ForEach(group.voices, id: \.identifier) { v in
                        row(v.name, detail: v.quality == .premium ? "Premium" : v.quality == .enhanced ? "Enhanced" : nil, id: v.identifier)
                    }
                }
            }
        }
        .navigationTitle("Voice")
        .onAppear(perform: load)
        .onReceive(NotificationCenter.default.publisher(for: AVSpeechSynthesizer.availableVoicesDidChangeNotification).receive(on: RunLoop.main)) { _ in load() }
        .onChange(of: ride.speech) { ride.voiceID = ""; load(); ride.sampleVoice() }
        .onChange(of: ride.voiceSpeed) { ride.sampleVoice() }
    }

    private func row(_ name: String, detail: String?, id: String) -> some View {
        Button {
            ride.voiceID = id
            ride.sampleVoice()
        } label: {
            HStack {
                Text(name).foregroundStyle(Color.primary)
                if let detail { Text(detail).font(.caption).foregroundStyle(.secondary) }
                Spacer()
                if ride.voiceID == id { Image(systemName: "checkmark").foregroundStyle(.tint) }
            }
            .contentShape(Rectangle())
        }
        .accessibilityAddTraits(ride.voiceID == id ? .isSelected : [])
    }

    private func load() {
        let english = AVSpeechSynthesisVoice.speechVoices().filter { $0.language.hasPrefix(ride.speech.rawValue) && !$0.voiceTraits.contains(.isNoveltyVoice) }
        groups = Dictionary(grouping: english, by: \.language)
            .sorted { ($0.key.hasSuffix("-IN") ? "" : $0.key) < ($1.key.hasSuffix("-IN") ? "" : $1.key) }
            .map { code, voices in
                (Locale.current.localizedString(forIdentifier: code) ?? code,
                 voices.sorted { ($1.quality.rawValue, $0.name) < ($0.quality.rawValue, $1.name) })
            }
    }
}
