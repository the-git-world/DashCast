// DashCast — what the Lock Screen card shows. Shared by the app and its widgets. AGPL-3.0: see NOTICE.

import ActivityKit
import Foundation

struct RideActivity: ActivityAttributes {
    struct ContentState: Codable, Hashable { var symbol: String; var distance: String; var text: String; var arrival: Date; var left: String }
    var destination: String
}
