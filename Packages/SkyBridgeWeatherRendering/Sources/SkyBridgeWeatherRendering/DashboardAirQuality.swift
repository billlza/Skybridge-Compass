import Foundation
import OSLog

/// Air-quality input for the dashboard. Only an explicitly configured provider receives a request.
public enum DashboardAirQuality {
    public struct Reading: Sendable {
        public let index: Int
        public let source: String
    }

    private struct Pollution: Decodable {
        struct Entry: Decodable {
            struct Components: Decodable { let pm2_5: Double }
            let components: Components
        }
        let list: [Entry]
    }

    private struct WorldIndex: Decodable {
        struct Station: Decodable { let aqi: Int }
        let status: String
        let data: Station
    }

    public static func index(pm25: Double) -> Int? {
        guard pm25.isFinite, pm25 >= 0 else { return nil }
        switch pm25 {
        case ..<35: return Int(pm25 * 50 / 35)
        case ..<75: return Int(50 + (pm25 - 35) * 50 / 40)
        case ..<115: return Int(100 + (pm25 - 75) * 50 / 40)
        case ..<150: return Int(150 + (pm25 - 115) * 50 / 35)
        case ..<250: return Int(200 + (pm25 - 150))
        case ..<500: return Int(300 + (pm25 - 250) * 200 / 250)
        default: return 500
        }
    }

    public static func visibilityEstimate(kilometers: Double?) -> Int? {
        guard let kilometers, kilometers.isFinite, kilometers >= 0 else { return nil }
        switch kilometers {
        case 10...: return 50
        case 7...: return 100
        case 4...: return 150
        case 2...: return 200
        case 1...: return 250
        default: return 300
        }
    }

    public static func supplement(latitude: Double, longitude: Double, visibility: Double?) async -> Reading? {
        let defaults = UserDefaults.standard
        if let key = defaults.string(forKey: "OPENWEATHERMAP_API_KEY"), !key.isEmpty {
            var url = URLComponents()
            url.scheme = "https"
            url.host = "api.openweathermap.org"
            url.path = "/data/2.5/air_pollution"
            url.queryItems = [URLQueryItem(name: "lat", value: String(latitude)),
                              URLQueryItem(name: "lon", value: String(longitude)), URLQueryItem(name: "appid", value: key)]
            if let report = await fetch(Pollution.self, from: url),
               let pm25 = report.list.first?.components.pm2_5, let index = index(pm25: pm25) {
                return Reading(index: index, source: "OpenWeatherMap PM2.5")
            }
        }
        if let token = defaults.string(forKey: "WAQI_API_TOKEN"), !token.isEmpty, !Task.isCancelled {
            var url = URLComponents()
            url.scheme = "https"
            url.host = "api.waqi.info"
            url.path = "/feed/geo:\(latitude);\(longitude)/"
            url.queryItems = [URLQueryItem(name: "token", value: token)]
            if let report = await fetch(WorldIndex.self, from: url), report.status == "ok", report.data.aqi >= 0 {
                return Reading(index: report.data.aqi, source: "WAQI")
            }
        }
        return visibilityEstimate(kilometers: visibility).map { Reading(index: $0, source: "AQI (visibility estimate)") }
    }

    private static func fetch<T: Decodable>(_ type: T.Type, from components: URLComponents) async -> T? {
        guard let url = components.url, !Task.isCancelled else { return nil }
        let logger = Logger(subsystem: "com.skybridge.weather", category: "AirQuality")
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 3
        configuration.timeoutIntervalForResource = 3
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        do {
            let (data, response) = try await session.data(from: url)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                logger.debug("Air-quality provider \(components.host ?? "") rejected the request")
                return nil
            }
            return try JSONDecoder().decode(type, from: data)
        } catch {
            logger.debug("Air-quality lookup failed for \(components.host ?? "") [\((error as NSError).code)]")
            return nil
        }
    }
}
