// DashCast — units, and the spoken directions in English, Hindi and Tamil. AGPL-3.0: see NOTICE.

import Foundation

enum Units {
    static var miles: Bool { UserDefaults.standard.bool(forKey: "miles") }
    static func speed(_ metresPerSecond: Double) -> Int { Int((metresPerSecond * (miles ? 2.236936 : 3.6)).rounded()) }
    static var speedName: String { miles ? "mph" : "km/h" }
}

func speedText(_ metresPerSecond: Double) -> String { "\(Units.speed(metresPerSecond)) \(Units.speedName)" }

func distanceText(_ m: Double) -> String {
    if Units.miles {
        let miles = m / 1609.344
        if miles >= 9.95 { return "\(Int(miles.rounded())) mi" }
        if miles >= 0.19 { return String(format: "%.1f mi", miles) }
        return "\(Int((max(0, m) * 3.28084 / 50).rounded() * 50)) ft"
    }
    if m >= 9_950 { return "\(Int((m / 1000).rounded())) km" }
    if m >= 950 { return String(format: "%.1f km", m / 1000) }
    let step = m > 200 ? 50.0 : 10.0
    return "\(Int((max(0, m) / step).rounded() * step)) m"
}

enum Speech: String, CaseIterable {
    case english = "en", hindi = "hi", tamil = "ta"

    var name: String { switch self { case .english: "English"; case .hindi: "हिन्दी"; case .tamil: "தமிழ்" } }
    /// Used when the rider has not picked a voice.
    var code: String? { switch self { case .english: nil; case .hindi: "hi-IN"; case .tamil: "ta-IN" } }

    enum Line { case arrived, newRoute, faster, stop, camera, overLimit }

    func say(_ l: Line) -> String {
        switch self {
        case .english: switch l {
            case .arrived: "You have arrived"; case .newRoute: "New route"; case .faster: "Faster route found"
            case .stop: "You have reached your stop"; case .camera: "Speed camera ahead"; case .overLimit: "You are over the speed limit" }
        case .hindi: switch l {
            case .arrived: "आप पहुँच गए हैं"; case .newRoute: "नया रास्ता"; case .faster: "तेज़ रास्ता मिला"
            case .stop: "आप अपने स्टॉप पर पहुँच गए हैं"; case .camera: "आगे स्पीड कैमरा है"; case .overLimit: "आप गति सीमा से ऊपर हैं" }
        case .tamil: switch l {
            case .arrived: "நீங்கள் வந்து சேர்ந்துவிட்டீர்கள்"; case .newRoute: "புதிய வழி"; case .faster: "வேகமான வழி கிடைத்தது"
            case .stop: "உங்கள் நிறுத்தத்தை அடைந்துவிட்டீர்கள்"; case .camera: "முன்னால் வேக கேமரா உள்ளது"; case .overLimit: "நீங்கள் வேக வரம்பை மீறுகிறீர்கள்" }
        }
    }

    func turn(_ m: Maneuver) -> String {
        if self == .english { return m.isArrival ? "Your destination is just ahead" : m.isStop ? "Your stop is just ahead" : m.text }
        let hi = self == .hindi
        if m.isArrival { return hi ? "आपकी मंज़िल बस आगे है" : "நீங்கள் சேர வேண்டிய இடம் சற்று முன்னால் உள்ளது" }
        if m.isStop { return hi ? "आपका स्टॉप बस आगे है" : "உங்கள் நிறுத்தம் சற்று முன்னால் உள்ளது" }
        switch m.symbol {
        case "arrow.turn.up.left": return hi ? "बाएँ मुड़ें" : "இடதுபுறம் திரும்பவும்"
        case "arrow.turn.up.right": return hi ? "दाएँ मुड़ें" : "வலதுபுறம் திரும்பவும்"
        case "arrow.up.left": return hi ? "बाएँ रहें" : "இடதுபுறமாகச் செல்லவும்"
        case "arrow.up.right": return hi ? "दाएँ रहें" : "வலதுபுறமாகச் செல்லவும்"
        case "arrow.uturn.left", "arrow.uturn.right": return hi ? "यू-टर्न लें" : "யூ-டர்ன் எடுக்கவும்"
        case "arrow.triangle.capsulepath": return hi ? "आगे गोल चक्कर है" : "முன்னால் ரவுண்டானா உள்ளது"
        default: return hi ? "सीधे चलें" : "நேராகச் செல்லவும்"
        }
    }

    func turn(_ m: Maneuver, in metres: Double) -> String {
        let d = distanceText(metres)
        func swap(_ pairs: [(String, String)]) -> String {
            for (short, long) in pairs where d.hasSuffix(short) { return d.dropLast(short.count) + long }
            return d
        }
        switch self {
        case .english: return "In \(swap([(" km", " kilometres"), (" mi", " miles"), (" ft", " feet"), (" m", " metres")])), \(m.isArrival ? "you will arrive" : m.isStop ? "you will reach your stop" : m.text)"
        case .hindi: return "\(swap([(" km", " किलोमीटर"), (" mi", " मील"), (" ft", " फ़ुट"), (" m", " मीटर")])) में, \(turn(m))"
        case .tamil: return "\(swap([(" km", " கிலோமீட்டரில்"), (" mi", " மைலில்"), (" ft", " அடியில்"), (" m", " மீட்டரில்")])), \(turn(m))"
        }
    }
}
