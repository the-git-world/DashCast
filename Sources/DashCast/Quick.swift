// DashCast — one-tap rides from the widget, Siri and Shortcuts, and the Lock Screen card. AGPL-3.0: see NOTICE.

import ActivityKit
import AppIntents
import SwiftUI

@MainActor
final class Quick: ObservableObject {
    enum Kind: String { case home, work, fuel, stop, connect }
    static let shared = Quick()
    @Published var wanted: Kind?
}

struct RideHome: AppIntent {
    static let title: LocalizedStringResource = "Ride home"
    static let openAppWhenRun = true
    @MainActor func perform() async throws -> some IntentResult { Quick.shared.wanted = .home; return .result() }
}
struct RideToWork: AppIntent {
    static let title: LocalizedStringResource = "Ride to work"
    static let openAppWhenRun = true
    @MainActor func perform() async throws -> some IntentResult { Quick.shared.wanted = .work; return .result() }
}
struct RideToFuel: AppIntent {
    static let title: LocalizedStringResource = "Ride to fuel"
    static let openAppWhenRun = true
    @MainActor func perform() async throws -> some IntentResult { Quick.shared.wanted = .fuel; return .result() }
}
struct ConnectBike: AppIntent {
    static let title: LocalizedStringResource = "Connect to bike"
    static let description = IntentDescription("Use it in an automation: when the iPhone joins the bike's Wi-Fi.")
    static let openAppWhenRun = true
    @MainActor func perform() async throws -> some IntentResult { Quick.shared.wanted = .connect; return .result() }
}
struct StopRide: AppIntent {
    static let title: LocalizedStringResource = "Stop navigation"
    static let openAppWhenRun = true
    @MainActor func perform() async throws -> some IntentResult { Quick.shared.wanted = .stop; return .result() }
}

struct DashCastShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(intent: RideHome(), phrases: ["Ride home with \(.applicationName)"], shortTitle: "Ride home", systemImageName: "house.fill")
        AppShortcut(intent: RideToWork(), phrases: ["Ride to work with \(.applicationName)"], shortTitle: "Ride to work", systemImageName: "briefcase.fill")
        AppShortcut(intent: RideToFuel(), phrases: ["Find fuel with \(.applicationName)"], shortTitle: "Fuel", systemImageName: "fuelpump.fill")
        AppShortcut(intent: ConnectBike(), phrases: ["Connect to my bike with \(.applicationName)"], shortTitle: "Connect to bike", systemImageName: "motorcycle.fill")
        AppShortcut(intent: StopRide(), phrases: ["Stop navigation in \(.applicationName)"], shortTitle: "Stop", systemImageName: "stop.fill")
    }
}

/// The card on the Lock Screen. It can only be started while the app is on screen.
@MainActor
final class LockScreenCard {
    private var card: Activity<RideActivity>?
    private var shown: RideActivity.ContentState?
    private var at = Date.distantPast

    init() { Task { for old in Activity<RideActivity>.activities { await old.end(nil, dismissalPolicy: .immediate) } } }

    func show(_ destination: String, _ s: RideActivity.ContentState) {
        guard let card else {
            guard at.timeIntervalSinceNow < -30, ActivityAuthorizationInfo().areActivitiesEnabled else { return }
            at = Date()
            self.card = try? Activity.request(attributes: RideActivity(destination: destination), content: .init(state: s, staleDate: nil))
            shown = s
            return
        }
        // A new turn at once; otherwise every few seconds.
        guard s != shown, s.text != shown?.text || Date().timeIntervalSince(at) > 5 else { return }
        shown = s
        at = Date()
        Task { await card.update(.init(state: s, staleDate: Date().addingTimeInterval(600))) }
    }

    func end() {
        guard let card else { return }
        self.card = nil
        shown = nil
        at = .distantPast
        Task { await card.end(nil, dismissalPolicy: .immediate) }
    }
}
