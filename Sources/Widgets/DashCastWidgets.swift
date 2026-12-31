// DashCast — the Lock Screen card, the Dynamic Island, and the home-screen widget. AGPL-3.0: see NOTICE.

import ActivityKit
import SwiftUI
import WidgetKit

@main
struct DashCastWidgets: WidgetBundle {
    var body: some Widget {
        RideCard()
        QuickRide()
    }
}

struct RideCard: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: RideActivity.self) { c in
            HStack(spacing: 14) {
                Image(systemName: c.state.symbol).font(.largeTitle.bold()).foregroundStyle(.orange).frame(width: 50)
                VStack(alignment: .leading) {
                    Text(c.state.distance).font(.title2.bold())
                    Text(c.state.text).font(.subheadline).lineLimit(2)
                    Text("\(c.attributes.destination) · \(c.state.left)").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 0)
                VStack(alignment: .trailing) { Text("ETA").font(.caption).foregroundStyle(.secondary); Text(c.state.arrival, style: .time).font(.headline) }
            }
            .padding()
        } dynamicIsland: { c in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) { Image(systemName: c.state.symbol).font(.title.bold()).foregroundStyle(.orange) }
                DynamicIslandExpandedRegion(.center) { Text(c.state.distance).font(.title2.bold()) }
                DynamicIslandExpandedRegion(.trailing) { Text(c.state.arrival, style: .time).font(.headline) }
                DynamicIslandExpandedRegion(.bottom) { Text(c.state.text).font(.subheadline).lineLimit(2) }
            } compactLeading: {
                Image(systemName: c.state.symbol).foregroundStyle(.orange)
            } compactTrailing: {
                Text(c.state.distance)
            } minimal: {
                Image(systemName: c.state.symbol).foregroundStyle(.orange)
            }
        }
    }
}

struct QuickRide: Widget {
    struct Entry: TimelineEntry { let date = Date() }
    struct Provider: TimelineProvider {
        func placeholder(in context: Context) -> Entry { Entry() }
        func getSnapshot(in context: Context, completion: @escaping (Entry) -> Void) { completion(Entry()) }
        func getTimeline(in context: Context, completion: @escaping (Timeline<Entry>) -> Void) { completion(Timeline(entries: [Entry()], policy: .never)) }
    }
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "QuickRide", provider: Provider()) { _ in QuickRideView().containerBackground(.background, for: .widget) }
            .configurationDisplayName("Quick ride")
            .description("Start a ride home, to work or to fuel.")
            .supportedFamilies([.systemSmall, .systemMedium])
    }
}

private struct QuickRideView: View {
    @Environment(\.widgetFamily) private var family
    var body: some View {
        if family == .systemSmall {
            item("Ride home", "house.fill").widgetURL(URL(string: "dashcast://go/home"))
        } else {
            HStack {
                Link(destination: URL(string: "dashcast://go/home")!) { item("Home", "house.fill") }
                Link(destination: URL(string: "dashcast://go/work")!) { item("Work", "briefcase.fill") }
                Link(destination: URL(string: "dashcast://go/fuel")!) { item("Fuel", "fuelpump.fill") }
            }
        }
    }
    private func item(_ name: String, _ icon: String) -> some View {
        VStack(spacing: 8) { Image(systemName: icon).font(.title).foregroundStyle(.orange); Text(name).font(.headline).foregroundStyle(Color.primary) }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
