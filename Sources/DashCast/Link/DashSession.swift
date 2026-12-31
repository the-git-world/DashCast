// DashCast — one connection to the dash, start to finish:
//   1. sockets: commands from UDP :2000, replies on UDP :2002, video (RTP) to 192.168.1.1:5000
//   2. opening burst → the dash sends its RSA key → session key → the dash confirms
//   3. heartbeat every second, the clock, then "navigation mode" (route cards, projection on, nav start)
//   4. the map (or wallpaper) at 6 fps, the route card once a second so the dash keeps the video open
// Sequence and timings follow REau's DashSession.kt (AGPL-3.0). AGPL-3.0: see NOTICE.

import CoreVideo
import Foundation
import SwiftUI
import UIKit

@MainActor
final class DashSession: ObservableObject {
    enum State: String { case idle = "Not connected", waiting = "Waiting for the bike's Wi-Fi", connecting = "Connecting…", loggedIn = "Logged in", streaming = "Live on the dash", failed = "Failed" }

    @Published private(set) var state: State = .idle
    @Published private(set) var lines: [String] = []
    @Published private(set) var stats = "—"

    nonisolated static let dashIP = "192.168.1.1"
    nonisolated static let broadcastIP = "192.168.1.255"
    nonisolated static let controlPort: UInt16 = 2000
    nonisolated static let replyPort: UInt16 = 2002
    nonisolated static let videoPort: UInt16 = 5000
    nonisolated static let hostname = "DashCast"

    private var tx: UDPSocket?
    private var rx: UDPSocket?
    private var rtp: UDPSocket?
    private var commandHost = broadcastIP
    private var commandPort = controlPort
    private var videoHost = dashIP
    private var videoDestPort = videoPort

    /// For testing on the Mac against a pretend dash only: DASHCAST_TEST_DASH="host:commandPort:videoPort".
    private static let testDash: (host: String, command: UInt16, video: UInt16)? = {
        guard let v = ProcessInfo.processInfo.environment["DASHCAST_TEST_DASH"] else { return nil }
        let p = v.split(separator: ":")
        guard p.count == 3, let c = UInt16(p[1]), let vp = UInt16(p[2]) else { return nil }
        return (String(p[0]), c, vp)
    }()
    private var ssid = ""
    private var auth: DashAuth?
    private var authConfirmed = false
    private var running = false
    var isRunning: Bool { running }
    private var lastEncoderStart = Date.distantPast

    private let sendQueue = DispatchQueue(label: "dash.send", qos: .userInteractive)
    private let videoQueue = DispatchQueue(label: "dash.video", qos: .userInitiated)
    private nonisolated(unsafe) var seq: UInt8 = 0
    private nonisolated(unsafe) var sentControl = 0
    private nonisolated(unsafe) var sentRtp = 0
    private var received = 0

    private var timers: [Timer] = []
    private var encoder: DashEncoder?
    private var packetizer = RtpPacketizer()
    private var frame = 0
    /// Called when the bike's Wi-Fi goes away (bike switched off, or you walked off) or you disconnect: where it is parked.
    var onParked: (() -> Void)?
    /// Called when the connection has ended.
    var onEnded: (() -> Void)?
    /// A press of the bike's joystick.
    var onButton: ((UInt8) -> Void)?
    private var wifiLostAt: Date?
    private var lastBroadcast = true

    /// The name on the dash's route card.
    var routeTitle = "DashCast"
    /// When you arrive, while navigating; else the card shows the time.
    var arrival: Date?
    /// The song for the dash's own music screen.
    var song: Song? { didSet { if song != oldValue { sendSong() } } }
    private var songShown = false

    private var routeCard: [UInt8] { card(projectionOn: true) }
    private func card(projectionOn: Bool) -> [UInt8] {
        let t = Calendar.current.dateComponents([.hour, .minute], from: arrival ?? Date())
        return DashCommands.standbyRouteCard(title: routeTitle, projectionOn: projectionOn, pin: UserDefaults.standard.object(forKey: "joystickOnMap") as? Bool ?? false,
                                             clock: String(format: "%02d%02d", t.hour ?? 0, t.minute ?? 0))
    }

    private func sendSong() {
        guard running, state == .streaming else { return }
        if let song {
            DashCommands.music(title: song.title, artist: song.artist, playing: song.playing).forEach(sendControl)
            songShown = true
        } else if songShown {
            sendControl(DashCommands.musicOff)
            songShown = false
        }
    }

    // MARK: By itself

    // Apple lets an app join a Wi-Fi network only with a paid developer account. So iOS joins the bike's network (Auto-Join), and
    // DashCast connects as soon as the phone is on it.
    private var watcher: Timer?
    private var wasOnNetwork = false
    private var waitingSince = Date.distantPast
    private var leftScreen: Date?
    private var quiet = false // started by itself: another Wi-Fi with the same addresses (many homes) is no failure

    private static var saved: (ssid: String, broadcast: Bool) {
        let d = UserDefaults.standard
        return (d.string(forKey: "dashSSID") ?? "", d.object(forKey: "broadcast") as? Bool ?? true)
    }

    /// The Connect button: now, or as soon as the phone is on the bike's Wi-Fi.
    func connectWhenReady() {
        guard !running else { return }
        if Self.isOnDashNetwork { connect(ssid: Self.saved.ssid, broadcast: Self.saved.broadcast); return }
        waitingSince = Date()
        state = .waiting
        say("Waiting for the phone to join the bike's Wi-Fi.")
    }

    func watch() {
        guard watcher == nil else { return }
        look()
        watcher = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.look() } }
    }

    /// Back after a while away: the bike may have been off and on again meanwhile.
    func onScreen(_ now: Bool) {
        if !now { leftScreen = Date() } else if let left = leftScreen {
            leftScreen = nil
            if Date().timeIntervalSince(left) > 120, !running { wasOnNetwork = false }
        }
    }

    private func look() {
        guard !running else { wasOnNetwork = true; return }
        let on = Self.isOnDashNetwork
        defer { wasOnNetwork = on }
        if state == .waiting {
            if on { connect(ssid: Self.saved.ssid, broadcast: Self.saved.broadcast) }
            else if Date().timeIntervalSince(waitingSince) > 300 { say("The phone did not join the bike's Wi-Fi."); state = .idle }
            return
        }
        guard on, !wasOnNetwork, !Self.saved.ssid.isEmpty, UserDefaults.standard.object(forKey: "autoConnect") as? Bool ?? true else { return }
        connect(ssid: Self.saved.ssid, broadcast: Self.saved.broadcast, quiet: true)
    }

    // MARK: Start / stop

    func connect(ssid: String, broadcast: Bool, quiet: Bool = false) {
        guard !running else { return }
        self.quiet = quiet
        self.ssid = ssid.trimmingCharacters(in: .whitespaces)
        lines = []
        guard !self.ssid.isEmpty else { say("Type the dash's Wi-Fi name first (it starts with RE_)."); return }
        commandHost = broadcast ? Self.broadcastIP : Self.dashIP
        commandPort = Self.controlPort
        videoHost = Self.dashIP
        videoDestPort = Self.videoPort
        if let test = Self.testDash {
            (commandHost, commandPort, videoHost, videoDestPort) = (test.host, test.command, test.host, test.video)
            say("TEST MODE: pretend dash at \(test.host)")
        }
        lastBroadcast = broadcast
        wifiLostAt = nil
        received = 0; sentControl = 0; sentRtp = 0; frame = 0
        authConfirmed = false
        auth = DashAuth(ssid: self.ssid)
        state = .connecting
        say("Commands to \(commandHost):\(commandPort), replies on :\(Self.replyPort), video to \(videoHost):\(videoDestPort)")

        do {
            tx = try UDPSocket(bindPort: Self.controlPort, broadcast: true)
            rx = try UDPSocket(bindPort: Self.replyPort, broadcast: true)
            rtp = try UDPSocket(bindPort: 0)
        } catch {
            fail("Could not open the network: \(error)")
            return
        }
        running = true
        UIApplication.shared.isIdleTimerDisabled = true
        UIDevice.current.isBatteryMonitoringEnabled = true

        for sock in [rx, tx].compactMap({ $0 }) { startReceiving(on: sock) }
        Task { await logIn() }
        timers.append(Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.everySecond() }
        })
    }

    func disconnect() {
        guard running else { if state == .waiting { state = .idle }; return }
        if authConfirmed {
            if wifiLostAt == nil, Self.testDash == nil { onParked?() }
            sendControl(DashCommands.projectionStop)
            sendControl(DashCommands.projectionOff)
        }
        running = false
        songShown = false
        timers.forEach { $0.invalidate() }
        timers = []
        encoder = nil
        sendQueue.asyncAfter(deadline: .now() + 0.3) { [tx, rx, rtp] in _ = (tx, rx, rtp) } // keep sockets until the last sends left
        tx = nil; rx = nil; rtp = nil
        UIApplication.shared.isIdleTimerDisabled = false
        state = .idle
        say("Disconnected.")
        onEnded?()
    }

    // MARK: Login

    private func logIn() async {
        say("Sending the opening burst…")
        let deadline = Date().addingTimeInterval(quiet ? 8 : 20)
        let switchAt = Date().addingTimeInterval(9)
        var nextBurst = Date()
        while running, !authConfirmed, Date() < deadline {
            if received == 0, Date() > switchAt, commandHost == Self.broadcastIP {
                commandHost = Self.dashIP
                say("No answer to broadcast, trying \(Self.dashIP) directly")
            }
            if Date() >= nextBurst {
                for pkt in DashCommands.initialBurst(hostname: Self.hostname) {
                    sendControl(pkt)
                    try? await Task.sleep(nanoseconds: 20_000_000)
                }
                nextBurst = Date().addingTimeInterval(3)
            }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        guard running else { return }
        guard authConfirmed else {
            if quiet, received == 0 { say("No dash on this Wi-Fi."); disconnect(); return }
            fail(received == 0
                 ? "No answer from the dash in 20 s. Is the phone on the dash's Wi-Fi, and is DashCast allowed in Settings › Privacy & Security › Local Network?"
                 : "The dash answered but did not accept the login. Check the Wi-Fi name is exactly the dash's.")
            return
        }
        state = .loggedIn
        say("Logged in ✓  Entering navigation mode…")
        await enterNavMode()
        guard running else { return }
        startVideo()
    }

    private func enterNavMode() async {
        let ms: (UInt64) async -> Void = { try? await Task.sleep(nanoseconds: $0 * 1_000_000) }
        sendControl(DashCommands.navContext); await ms(40)
        sendControl(DashCommands.emptyLists); await ms(40)
        for i in 0..<4 {
            sendControl(card(projectionOn: false))
            await ms(i < 1 ? 100 : 500)
        }
        sendControl(DashCommands.projectionFrame); await ms(60)
        sendControl(DashCommands.navPlaceholder); await ms(10)
        sendControl(DashCommands.navStart); await ms(40)
        sendControl(routeCard)
    }

    // MARK: Video

    private func startVideo() {
        packetizer = RtpPacketizer()
        guard makeEncoder() else { return }
        state = .streaming
        say("Sending the picture at \(DashVideo.fps) fps.")
    }

    private func makeEncoder() -> Bool {
        lastEncoderStart = Date()
        do {
            encoder = try DashEncoder(
                onUnit: { [weak self] unit, end in self?.sendVideoUnit(unit, endOfFrame: end) },
                log: { [weak self] line in Task { @MainActor in self?.say(line) } },
                onBroken: { [weak self] in Task { @MainActor in self?.encoder = nil } })
            frame = 0
            return true
        } catch {
            encoder = nil
            say("Video encoder: \(error)")
            return false
        }
    }

    /// Sends one frame, if the dash is ready for pictures.
    func show(_ pixels: CVPixelBuffer) {
        guard running, state == .streaming else { return }
        if encoder == nil {
            guard Date().timeIntervalSince(lastEncoderStart) > 1, makeEncoder() else { return }
        }
        guard let encoder else { return }
        frame += 1
        let n = frame
        nonisolated(unsafe) let picture = pixels
        videoQueue.async { encoder.encode(picture, frame: n, forceKeyframe: n == 1) }
    }

    private nonisolated func sendVideoUnit(_ unit: [UInt8], endOfFrame: Bool) {
        Task { @MainActor in
            guard let rtp = self.rtp else { return }
            let (host, port) = (self.videoHost, self.videoDestPort)
            for pkt in self.packetizer.packets(for: unit, endOfFrame: endOfFrame) {
                self.sendQueue.async {
                    do { try rtp.send(pkt, to: host, port: port); self.sentRtp += 1 } catch {}
                    usleep(2_000) // 2 ms between any two packets
                }
            }
        }
    }

    // MARK: Every second

    private func everySecond() {
        guard running, checkWifi() else { return }
        let level = UIDevice.current.batteryLevel
        sendControl(DashCommands.heartbeat(batteryPercent: level >= 0 ? Int(level * 100) : nil, volume: PhoneVolume.now))
        if authConfirmed {
            sendControl(DashCommands.timeSync())
            if state == .streaming { sendControl(routeCard); sendSong() }
        }
        stats = "sent \(sentControl) commands · \(sentRtp) video packets · received \(received)"
    }

    /// Watches for the dash's network going away once logged in. False when this connection is over.
    private func checkWifi() -> Bool {
        guard authConfirmed, Self.testDash == nil else { return true }
        if Self.isOnDashNetwork {
            guard let lost = wifiLostAt else { return true }
            wifiLostAt = nil
            if Date().timeIntervalSince(lost) < 3 { return true }
            say("The bike's Wi-Fi is back, connecting again")
            let log = lines
            authConfirmed = false // the bike is not parked: do not save the place
            disconnect()
            connect(ssid: ssid, broadcast: lastBroadcast)
            lines = log + lines
            return false
        }
        if wifiLostAt == nil {
            wifiLostAt = Date()
            say("The bike's Wi-Fi is gone. Parking place saved.")
            onParked?()
        } else if let lost = wifiLostAt, Date().timeIntervalSince(lost) > 120 {
            say("No Wi-Fi from the bike for 2 minutes.")
            disconnect()
            return false
        }
        return true
    }

    private static let testStart = Date()
    /// Whether the phone has an address on the dash's network (192.168.1.x on Wi-Fi).
    private static var isOnDashNetwork: Bool {
        // Testing on the Mac only: the pretend dash's Wi-Fi appears after so many seconds.
        if testDash != nil { return Date().timeIntervalSince(testStart) > Double(ProcessInfo.processInfo.environment["DASHCAST_TEST_WIFI_AFTER"] ?? "0") ?? 0 }
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return true }
        defer { freeifaddrs(list) }
        var item = list
        while let i = item {
            item = i.pointee.ifa_next
            guard String(cString: i.pointee.ifa_name) == "en0", let a = i.pointee.ifa_addr, a.pointee.sa_family == sa_family_t(AF_INET) else { continue }
            let ip = a.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
            if ip >> 8 == 0xC0A801 { return true }
        }
        return false
    }

    // MARK: Sending

    private func sendControl(_ pkt: [UInt8]) {
        guard let tx else { return }
        let host = commandHost
        let port = commandPort
        sendQueue.async { [weak self] in
            guard let self else { return }
            let numbered = K1G.patchSeq(pkt, seq: self.seq)
            self.seq &+= 1
            do {
                try tx.send(numbered, to: host, port: port)
                self.sentControl += 1
            } catch {
                let reason = "\(error)"
                Task { @MainActor in self.say("Send failed: \(reason)") }
            }
            usleep(2_000)
        }
    }

    // MARK: Receiving

    private func startReceiving(on sock: UDPSocket) {
        Thread.detachNewThread { [weak self] in
            while true {
                guard let self else { return }
                let alive = DispatchQueue.main.sync { self.running }
                guard alive else { return }
                guard let (data, from) = sock.receive() else { continue }
                DispatchQueue.main.async { self.handle(data, from: from) }
            }
        }
    }

    private func handle(_ data: [UInt8], from: String) {
        guard running else { return }
        received += 1
        let tlvs = K1G.parse(data)
        if received <= 5 {
            say("From \(from): " + tlvs.map { String(format: "%02X %02X", $0.type, $0.sub) }.joined(separator: ", "))
        }
        for tlv in tlvs {
            switch (tlv.type, tlv.sub) {
            case (0x07, _):
                switch auth?.ingest(tlv) ?? .none {
                case let .sendKey(pkt):
                    say("Got the dash's key → sending ours")
                    sendControl(pkt)
                case .confirmed:
                    authConfirmed = true
                case .rejected:
                    say("The dash refused the key, trying again")
                    auth?.reset()
                    sendControl(DashCommands.authRequest)
                case .none:
                    break
                }
            case (0x09, 0x06) where tlv.value.first == 0x55:
                sendControl(DashCommands.frameDecodedIdr)
                say("The dash says it is showing the picture ✓")
            case (0x09, 0x04) where tlv.value.first == 0x55:
                sendControl(DashCommands.frameDecodedP)
            case (0x09, 0x00):
                if let code = tlv.value.last {
                    sendControl(DashCommands.buttonAck(code))
                    say(String(format: "Joystick button 0x%02X", code))
                    onButton?(code)
                }
            default:
                break
            }
        }
    }

    // MARK: Log

    private func say(_ line: String) {
        let t = DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .medium)
        lines.append("\(t)  \(line)")
        Self.keep("\(t)  \(line)\n")
        if lines.count > 200 { lines.removeFirst(lines.count - 200) }
    }

    /// The log is also in a file, so that a ride's log is still there when the app has been closed.
    private static let logFile = URL.documentsDirectory.appending(path: "connection-log.txt")
    private static func keep(_ line: String) {
        if let size = try? logFile.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > 200_000 { try? FileManager.default.removeItem(at: logFile) }
        if let f = try? FileHandle(forWritingTo: logFile) { _ = try? f.seekToEnd(); try? f.write(contentsOf: Data(line.utf8)); try? f.close() } else { try? Data(line.utf8).write(to: logFile) }
    }

    private func fail(_ line: String) {
        say(line)
        disconnect()
        state = .failed
    }
}
