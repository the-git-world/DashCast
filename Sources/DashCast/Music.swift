// DashCast — music on the dash: Apple Music, Spotify (see Spotify.swift), and which of the two to show. AGPL-3.0: see NOTICE.

import Combine
import MediaPlayer
import SwiftUI

struct Song: Equatable {
    enum App { case spotify, apple }
    var app: App
    var title: String
    var artist: String
    var playing: Bool
    var uri = ""
    var canGoBack = true
    var canSkip = true
}

/// Both music apps. The one that is playing is shown; when both are paused, the one that played last.
@MainActor
final class Music: ObservableObject {
    let spotify = Spotify()
    let apple = AppleMusic()
    @AppStorage("spotifyOnDash") var onDash = true
    private var last = Song.App.spotify
    private var watching: [AnyCancellable] = []

    init() {
        spotify.$song.sink { [weak self] in if $0?.playing == true { self?.last = .spotify } }.store(in: &watching)
        apple.$song.sink { [weak self] in if $0?.playing == true { self?.last = .apple } }.store(in: &watching)
        spotify.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }.store(in: &watching)
        apple.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }.store(in: &watching)
    }

    var song: Song? {
        let songs = [spotify.song, apple.song].compactMap { $0 }
        let playing = songs.filter(\.playing)
        return (playing.isEmpty ? songs : playing).max { a, _ in a.app != last }
    }

    func setWanted(_ now: Bool) { spotify.setWanted(now); apple.setWanted(now) }
    func playPause() {
        guard let app = song?.app else { return }
        last = app // stay on the one just used
        app == .apple ? apple.playPause() : spotify.playPause()
    }
    func skip() { song?.app == .apple ? apple.skip() : spotify.skip() }
    func back() { song?.app == .apple ? apple.back() : spotify.back() }
}

/// The phone's volume. iOS has no official way to change it from an app; the Music player's old "volume" property still does, also with the
/// phone locked. It is asked for by name, and nothing happens if a later iOS drops it. It is the same volume for every music app.
@MainActor
enum PhoneVolume {
    private static let player: NSObject? = {
        let p = MPMusicPlayerController.systemMusicPlayer
        return p.responds(to: NSSelectorFromString("volume")) && p.responds(to: NSSelectorFromString("setVolume:")) ? p : nil
    }()

    static var now: Float? { (player?.value(forKey: "volume") as? NSNumber)?.floatValue }

    /// One step, as the phone's own buttons (a sixteenth). The new volume, or nil if iOS did not allow it.
    static func step(up: Bool) -> Float? {
        guard let player, let before = now else { return nil }
        let new = min(1, max(0, before + (up ? 1 : -1) / 16))
        player.setValue(new, forKey: "volume")
        return new
    }
}

/// The song in Apple's Music app, through iOS itself. Off until the user turns it on, because iOS then asks for permission.
@MainActor
final class AppleMusic: ObservableObject {
    @Published private(set) var song: Song?
    @Published private(set) var problem: String?
    @AppStorage("appleMusic") private(set) var isOn = false

    private var player: MPMusicPlayerController?
    private var watching: [AnyCancellable] = []
    private var wanted = false
    private let testing: Bool

    init() {
        // Testing on the Mac only: the Simulator has no Music app. "Title|Artist"
        let test = ProcessInfo.processInfo.environment["DASHCAST_TEST_APPLE_SONG"]?.split(separator: "|").map(String.init)
        testing = test != nil
        if let test, let title = test.first { song = Song(app: .apple, title: title, artist: test.count > 1 ? test[1] : "", playing: true) }
    }

    func setOn(_ on: Bool) {
        isOn = on
        problem = nil
        guard on else { stop(); return }
        MPMediaLibrary.requestAuthorization { [weak self] _ in DispatchQueue.main.async { self?.begin() } }
    }

    func setWanted(_ now: Bool) {
        wanted = now
        now ? begin() : stop()
    }

    private func begin() {
        guard isOn, wanted, !testing else { return }
        guard MPMediaLibrary.authorizationStatus() == .authorized else {
            problem = "Allow it in iPhone Settings › Apps › DashCast › Media & Apple Music."
            return
        }
        problem = nil
        guard player == nil else { read(); return }
        let p = MPMusicPlayerController.systemMusicPlayer
        player = p
        p.beginGeneratingPlaybackNotifications()
        let center = NotificationCenter.default
        for name in [Notification.Name.MPMusicPlayerControllerNowPlayingItemDidChange, .MPMusicPlayerControllerPlaybackStateDidChange] {
            center.publisher(for: name, object: p).receive(on: RunLoop.main).sink { [weak self] _ in self?.read() }.store(in: &watching)
        }
        // iOS sometimes leaves a change out.
        Timer.publish(every: 3, on: .main, in: .common).autoconnect().sink { [weak self] _ in self?.read() }.store(in: &watching)
        read()
    }

    private func stop() {
        guard !testing else { return }
        watching = []
        player?.endGeneratingPlaybackNotifications()
        player = nil
        song = nil
    }

    private func read() {
        guard let player else { return }
        var new: Song?
        if let item = player.nowPlayingItem {
            new = Song(app: .apple, title: item.title ?? "Apple Music", artist: item.artist ?? "", playing: player.playbackState == .playing, uri: "music://")
        }
        if new != song { song = new }
    }

    func playPause() {
        if testing { song?.playing.toggle(); return }
        song?.playing == true ? player?.pause() : player?.play()
    }
    func skip() { player?.skipToNextItem() }
    func back() { player?.skipToPreviousItem() }
}

/// The song and its buttons on the home screen.
struct MusicRow: View {
    @ObservedObject var music: Music
    @Environment(\.openURL) private var openURL

    var body: some View {
        let spotify = music.spotify
        if let song = music.song {
            HStack(spacing: 8) {
                Button { if let link = URL(string: song.uri) { openURL(link) } } label: {
                    words(song.app, song.title, song.app == .spotify ? spotify.problem : nil, song.artist).contentShape(.rect)
                }
                .buttonStyle(.plain).accessibilityHint(song.app == .spotify ? "Opens Spotify" : "Opens Apple Music")
                Spacer(minLength: 0)
                button("backward.fill", "Previous song") { music.back() }.disabled(!song.canGoBack)
                button(song.playing ? "pause.fill" : "play.fill", song.playing ? "Pause" : "Play") { music.playPause() }
                button("forward.fill", "Next song") { music.skip() }.disabled(!song.canSkip)
            }
        } else if spotify.isSetUp {
            HStack(spacing: 8) {
                words(.spotify, "Spotify", spotify.problem, spotify.connected ? "Connected" : "Not connected")
                Spacer(minLength: 0)
                if !spotify.connected { Button("Connect") { spotify.allow() }.buttonStyle(.bordered).accessibilityLabel("Connect to Spotify") }
            }
        }
    }

    private func words(_ app: Song.App, _ title: String, _ problem: String?, _ line: String) -> some View {
        HStack(spacing: 10) {
            if app == .spotify { // its rules ask for its own icon next to its songs, in black or white
                Image("SpotifyIcon").resizable().renderingMode(.template).scaledToFit().frame(width: 24, height: 24).accessibilityLabel("Spotify")
            } else {
                Image(systemName: "music.note").font(.title3).frame(width: 24).accessibilityLabel("Apple Music")
            }
            VStack(alignment: .leading) {
                Text(title).font(.subheadline.bold()).lineLimit(2)
                if !line.isEmpty || problem != nil {
                    Text(problem ?? line).font(.caption).foregroundStyle(problem == nil ? Color.secondary : .orange).lineLimit(problem == nil ? 1 : 2)
                }
            }
        }
    }

    private func button(_ icon: String, _ label: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: icon).frame(width: 24, height: 28) }.buttonStyle(.bordered).accessibilityLabel(label)
    }
}

/// The Music part of Settings.
struct MusicSettings: View {
    @ObservedObject var music: Music

    var body: some View {
        Section {
            Toggle("Apple Music", isOn: Binding { music.apple.isOn } set: { music.apple.setOn($0) })
            if music.apple.isOn, let p = music.apple.problem { Text(p).font(.callout).foregroundStyle(.orange) }
            #if canImport(SpotifyiOS)
            NavigationLink { SpotifyView(spotify: music.spotify) } label: {
                LabeledContent("Spotify", value: music.spotify.connected ? "Connected" : music.spotify.isSetUp ? "Not connected" : "Not set up")
            }
            #endif
            Toggle("Song in the bike's music bar", isOn: music.$onDash)
        } header: { Text("Music") } footer: {
            #if canImport(SpotifyiOS)
            Text("With both on, DashCast shows the one that is playing.")
            #endif
        }
    }
}
