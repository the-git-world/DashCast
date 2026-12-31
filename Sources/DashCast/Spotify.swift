// DashCast — the song playing in the Spotify app, and play, pause and skip, through Spotify's own iOS SDK.
// Settings › Spotify is here too. AGPL-3.0: see NOTICE.
// Spotify's SDK is optional: without Frameworks/SpotifyiOS.xcframework in the project, DashCast is built without Spotify (see the end).

#if canImport(SpotifyiOS)
import Security
import SpotifyiOS
import SwiftUI

@MainActor
final class Spotify: NSObject, ObservableObject {
    nonisolated static let redirect = "dashcast://spotify-callback" // the scheme is also in Info.plist

    @Published private(set) var song: Song?
    @Published private(set) var connected = false
    @Published private(set) var problem: String?
    @AppStorage("spotifyClientID") private(set) var clientID = ""

    private var remote: SPTAppRemote?
    private var attempt: Date?      // a connection attempt on its way
    private var wanted = false      // on screen, or on a ride
    private var timer: Timer?
    private let testing: Bool

    var isSetUp: Bool { !clientID.isEmpty || testing }
    var isAllowed: Bool { Token.load() != nil }
    override init() {
        // Testing on the Mac only: Spotify's app does not exist for the Simulator. "Title|Artist"
        let test = ProcessInfo.processInfo.environment["DASHCAST_TEST_SONG"]?.split(separator: "|").map(String.init)
        testing = test != nil
        super.init()
        if let test, let title = test.first {
            song = Song(app: .spotify, title: title, artist: test.count > 1 ? test[1] : "", playing: true)
            connected = true
        }
    }

    /// The Client ID from Spotify's developer site: 32 letters a-f and digits. It is not a password.
    static func isClientID(_ s: String) -> Bool { s.count == 32 && s.allSatisfy { $0.isASCII && $0.isHexDigit } }

    func setClientID(_ s: String) {
        guard s != clientID else { return }
        forget()
        clientID = s
    }

    /// Opens the Spotify app, which asks once whether DashCast may control it, then comes back. It also starts the music.
    func allow() {
        guard !testing, let remote = makeRemote() else { return }
        problem = nil
        remote.authorizeAndPlayURI("") { [weak self] installed in
            DispatchQueue.main.async { if !installed { self?.problem = "The Spotify app was not found on this iPhone." } }
        }
    }

    /// The Spotify app's answer. False: the link was not for us.
    @discardableResult
    func handle(_ url: URL) -> Bool {
        guard url.scheme == URL(string: Self.redirect)?.scheme, let remote = makeRemote(), let answer = remote.authorizationParameters(from: url) else { return false }
        if let token = answer[SPTAppRemoteAccessTokenKey] {
            Token.save(token)
            remote.connectionParameters.accessToken = token
            problem = nil
            attempt = nil
            connect()
        } else {
            problem = "Spotify did not allow it: \(answer[SPTAppRemoteErrorDescriptionKey] ?? "no reason given")"
        }
        return true
    }

    /// Spotify asks apps to let go when they are not needed. While they are, keep trying: it only answers while it plays.
    func setWanted(_ now: Bool) {
        guard !testing else { return }
        wanted = now
        timer?.invalidate()
        timer = nil
        guard now else { drop(); return }
        timer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.connect() }
        }
        Task { try? await Task.sleep(for: .seconds(1)); connect() } // a fresh answer from Spotify comes first
    }

    func forget() {
        drop()
        remote = nil
        Token.delete()
        problem = nil
    }

    func playPause() {
        guard let song else { return }
        if testing { self.song?.playing.toggle(); return }
        song.playing ? remote?.playerAPI?.pause(failed) : remote?.playerAPI?.resume(failed)
    }
    func skip() { remote?.playerAPI?.skip(toNext: failed) }
    func back() { remote?.playerAPI?.skip(toPrevious: failed) }

    private var failed: SPTAppRemoteCallback {
        { [weak self] _, error in
            guard error != nil else { return }
            DispatchQueue.main.async { self?.problem = "Spotify did not do that. Try again." }
        }
    }

    private func makeRemote() -> SPTAppRemote? {
        guard !clientID.isEmpty else { return nil }
        if let remote { return remote }
        let r = SPTAppRemote(configuration: SPTConfiguration(clientID: clientID, redirectURL: URL(string: Self.redirect)!), logLevel: .none)
        r.connectionParameters.accessToken = Token.load()
        r.delegate = self
        remote = r
        return r
    }

    private func connect() {
        guard wanted, let remote = makeRemote(), !remote.isConnected, remote.connectionParameters.accessToken != nil else { return }
        if let attempt, Date().timeIntervalSince(attempt) < 20 { return }
        attempt = Date()
        remote.connect()
    }

    private func drop() {
        if remote?.isConnected == true { remote?.disconnect() }
        ended()
    }

    private func ended() {
        attempt = nil
        connected = false
        song = nil
    }

    private func show(_ s: SPTAppRemotePlayerState) {
        problem = nil
        let new = Song(app: .spotify, title: s.track.name, artist: s.track.artist.name, playing: !s.isPaused, uri: s.track.uri.isEmpty ? "spotify:" : s.track.uri,
                       canGoBack: s.playbackRestrictions.canSkipPrevious, canSkip: s.playbackRestrictions.canSkipNext)
        if new != song { song = new }
    }
}

// Spotify calls these on the main thread.
extension Spotify: SPTAppRemoteDelegate, SPTAppRemotePlayerStateDelegate {
    nonisolated func appRemoteDidEstablishConnection(_ appRemote: SPTAppRemote) {
        MainActor.assumeIsolated {
            guard wanted else { appRemote.disconnect(); return }
            attempt = nil
            connected = true
            problem = nil
            appRemote.playerAPI?.delegate = self
            appRemote.playerAPI?.subscribe(toPlayerState: { [weak self] state, _ in
                guard let state = state as? SPTAppRemotePlayerState else { return }
                MainActor.assumeIsolated { self?.show(state) }
            })
        }
    }

    nonisolated func appRemote(_ appRemote: SPTAppRemote, didFailConnectionAttemptWithError error: Error?) {
        MainActor.assumeIsolated { ended() }
    }

    nonisolated func appRemote(_ appRemote: SPTAppRemote, didDisconnectWithError error: Error?) {
        MainActor.assumeIsolated { ended() }
    }

    nonisolated func playerStateDidChange(_ playerState: SPTAppRemotePlayerState) {
        MainActor.assumeIsolated { show(playerState) }
    }
}

/// Spotify's permission, in the iPhone's keychain. Readable while locked, for a ride with the phone in a pocket.
private enum Token {
    private static let item: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: "DashCast Spotify", kSecAttrAccount: "token"]

    static func save(_ token: String) {
        delete()
        var new = item
        new[kSecValueData] = Data(token.utf8)
        new[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(new as CFDictionary, nil)
    }

    static func load() -> String? {
        var ask = item
        ask[kSecReturnData] = true
        var found: CFTypeRef?
        guard SecItemCopyMatching(ask as CFDictionary, &found) == errSecSuccess, let data = found as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func delete() { SecItemDelete(item as CFDictionary) }
}

struct SpotifyView: View {
    @ObservedObject var spotify: Spotify
    @State private var typed = ""
    private let bundle = Bundle.main.bundleIdentifier ?? ""

    var body: some View {
        Form {
            Section {
                LabeledContent("Status", value: spotify.connected ? "Connected" : !spotify.isSetUp ? "Not set up" : "Not connected")
                if let song = spotify.song {
                    VStack(alignment: .leading) { Text(song.title); Text(song.artist).font(.callout).foregroundStyle(.secondary) } // in full
                }
                if let p = spotify.problem { Text(p).foregroundStyle(.orange) }
                if spotify.isSetUp, !spotify.connected { Button("Connect to Spotify") { spotify.allow() } }
                if spotify.isAllowed { Button("Disconnect and forget", role: .destructive) { spotify.forget() } }
            } footer: {
                Text("Connecting opens the Spotify app for a moment and starts the music. Spotify only answers other apps while it is playing, so after a long pause, press play in Spotify and DashCast finds it again. If it does not, tap Connect.")
            }
            Section {
                Link("Open Spotify's developer site", destination: URL(string: "https://developer.spotify.com/dashboard")!)
                copyRow("Redirect URI", Spotify.redirect)
                copyRow("iOS app bundle ID", bundle)
                TextField("Client ID", text: $typed)
                    .textInputAutocapitalization(.never).autocorrectionDisabled().font(.body.monospaced())
                    .onChange(of: typed) { _, new in
                        let id = new.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                        if Spotify.isClientID(id) { spotify.setClientID(id) }
                    }
                if !typed.isEmpty, !Spotify.isClientID(typed.trimmingCharacters(in: .whitespacesAndNewlines)) {
                    Text("A Client ID has 32 characters: digits and the letters a to f.").font(.footnote).foregroundStyle(.orange)
                }
            } header: { Text("Set up once") } footer: {
                Text("Log in there with your Spotify Premium account and choose Create app. Its name must not contain “Spotify”. Paste the Redirect URI, tick iOS, and save. Add the bundle ID in the app's settings, then copy its Client ID here. DashCast never needs the Client secret.")
            }
        }
        .navigationTitle("Spotify")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { typed = spotify.clientID }
    }

    private func copyRow(_ name: String, _ value: String) -> some View {
        HStack {
            VStack(alignment: .leading) {
                Text(name)
                Text(value).font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
            }
            Spacer()
            Button { UIPasteboard.general.string = value } label: { Image(systemName: "doc.on.doc") }.buttonStyle(.borderless).accessibilityLabel("Copy the \(name)")
        }
    }
}

#else
import SwiftUI

/// Without Spotify's SDK: never set up, never a song.
@MainActor
final class Spotify: ObservableObject {
    @Published private(set) var song: Song?
    let connected = false, isSetUp = false
    let problem: String? = nil
    func allow() {}
    func handle(_ url: URL) {}
    func setWanted(_ now: Bool) {}
    func playPause() {}
    func skip() {}
    func back() {}
}
#endif
