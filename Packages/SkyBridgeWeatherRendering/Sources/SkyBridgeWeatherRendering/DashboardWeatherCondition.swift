import Foundation

/// The stored names are also used by existing weather caches on both platforms.
public enum DashboardWeatherCondition: String, Codable, CaseIterable, Sendable {
    case clear = "晴朗"
    case cloudy = "多云"
    case rainy = "雨天"
    case snowy = "雪天"
    case foggy = "雾天"
    case haze = "雾霾"
    case stormy = "暴风雨"
    case unknown = "未知"

    public var iconName: String {
        switch self {
        case .clear: return "sun.max.fill"
        case .cloudy: return "cloud.fill"
        case .rainy: return "cloud.rain.fill"
        case .snowy: return "cloud.snow.fill"
        case .foggy: return "cloud.fog.fill"
        case .haze: return "aqi.medium"
        case .stormy: return "cloud.bolt.rain.fill"
        case .unknown: return "questionmark.circle"
        }
    }

    /// Classifies a provider response without treating an absent code as a clear sky.
    public static func reported(code: Int?, description: String? = nil) -> Self {
        if let text = description?.lowercased() {
            if ["haze", "smoke", "mist"].contains(where: text.contains) { return .haze }
            if text.contains("fog") { return .foggy }
            if text.contains("thunder") || text.contains("storm") { return .stormy }
            if ["snow", "sleet", "blizzard", "ice pellet"].contains(where: text.contains) { return .snowy }
            if ["rain", "drizzle", "shower"].contains(where: text.contains) { return .rainy }
            if text.contains("cloud") || text.contains("overcast") { return .cloudy }
            if ["clear", "sunny", "fair"].contains(where: text.contains) { return .clear }
        }
        guard let code else { return .unknown }
        switch code {
        case 0, 113: return .clear
        case 1...3, 116, 119, 122: return .cloudy
        case 143: return .haze
        case 45, 48, 248, 260: return .foggy
        case 51, 53, 55, 56, 57, 61, 63, 65, 66, 67, 80...82, 176, 263, 266, 281, 284, 293, 296, 299, 302, 305, 308,
             311, 314, 353, 356, 359: return .rainy
        case 71, 73, 75, 77, 85, 86, 179, 182, 185, 227, 230, 317, 320, 323, 326, 329, 332,
             335, 338, 350, 362, 365, 368, 371, 374, 377: return .snowy
        case 95, 96, 99, 200, 386, 389, 392, 395: return .stormy
        default: return .unknown
        }
    }

    public static func hazeIntensity(aqi: Int?) -> Double {
        guard let aqi else { return 0.6 }
        switch aqi {
        case 0..<50: return 0.2
        case 50..<100: return 0.35
        case 100..<150: return 0.5
        case 150..<200: return 0.65
        case 200..<300: return 0.8
        default: return 1
        }
    }
}
