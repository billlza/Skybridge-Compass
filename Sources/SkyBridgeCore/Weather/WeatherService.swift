//
// WeatherService.swift
// SkyBridgeCore
//
// 智能天气服务 - 多API降级策略
// Created: 2025-10-19
//

import Foundation
import SkyBridgeWeatherRendering
import OSLog
import Combine

/// 天气信息
public struct WeatherInfo: Sendable, Codable {
    public let temperature: Double // 摄氏度
    public let condition: WeatherCondition
    public let humidity: Double // 百分比
    public let windSpeed: Double // km/h
    public let visibility: Double? // km
    public let aqi: Int? // 空气质量指数
    public let description: String
    public let location: String
    public let timestamp: Date
    public let source: String
    
    public init(temperature: Double, condition: WeatherCondition, humidity: Double, windSpeed: Double, visibility: Double?, aqi: Int?, description: String, location: String, source: String, timestamp: Date = Date()) {
        self.temperature = temperature
        self.condition = condition
        self.humidity = humidity
        self.windSpeed = windSpeed
        self.visibility = visibility
        self.aqi = aqi
        self.description = description
        self.location = location
        self.timestamp = timestamp
        self.source = source
    }
}

/// 天气状态
public typealias WeatherCondition = SkyBridgeWeatherRendering.DashboardWeatherCondition

extension DashboardWeatherCondition {
 /// 是否需要薄雾效果
    public var needsFogEffect: Bool {
        switch self {
        case .foggy, .haze: return true
        default: return false
        }
    }
    
 /// 薄雾浓度 (0-1)
    public var fogIntensity: Double {
        switch self {
        case .haze: return 0.3
        case .foggy: return 0.5
        default: return 0.0
        }
    }
}

/// SkyBridge天气服务 - 集成多个API并智能降级
@MainActor
public final class SkyBridgeWeatherService: ObservableObject {
    private static let weatherCacheStore = CodablePersistenceStore<WeatherInfo>(
        location: .protectedApplicationSupport(
            path: "Weather/last-known-weather.json",
            legacyUserDefaultsKey: "com.skybridge.lastKnownWeather"
        )
    )
 // MARK: - Published Properties
    
    @Published public private(set) var currentWeather: WeatherInfo?
    @Published public private(set) var isLoading: Bool = false
    @Published public private(set) var error: WeatherError?
    
 // MARK: - Private Properties
    
    private let logger = Logger(subsystem: "com.skybridge.weather", category: "Service")
    private let cacheValidityDuration: TimeInterval = 1800 // 30分钟缓存
    private let wttrFailureCooldownSeconds: TimeInterval = 1800 // wttr.in 失败后冷却 30 分钟，避免反复超时刷屏
    private let wttrCooldownUntilKey = "com.skybridge.weather.wttrCooldownUntil"
    
 // MARK: - Errors
    
    public enum WeatherError: LocalizedError, Sendable {
        case noLocation
        case apiError(String)
        case networkError
        case invalidResponse
        
        public var errorDescription: String? {
            switch self {
            case .noLocation: return "无法获取位置信息"
            case .apiError(let msg): return "API错误: \(msg)"
            case .networkError: return "网络连接失败"
            case .invalidResponse: return "无效的天气数据"
            }
        }
    }
    
 // MARK: - Public Methods
    
 /// 获取天气（智能降级）
    public func fetchWeather(for location: LocationInfo) async {
        guard !isLoading else { return }
        
        isLoading = true
        error = nil
        logger.info("🌤️ 获取天气数据: \(location.city ?? "未知")")
        defer {
            isLoading = false
        }
        
        var weatherInfo: WeatherInfo?
        var usedCache = false
        
 // 策略1: 优先使用 wttr.in (免费且功能强大)
        if shouldAttemptWttr(),
           let weather = await fetchFromWttr(latitude: location.latitude, longitude: location.longitude, city: location.city) {
            weatherInfo = weather
        }
 // 策略2: 降级到 Open-Meteo (免费无API key)
        else if let weather = await fetchFromOpenMeteo(latitude: location.latitude, longitude: location.longitude, city: location.city) {
            weatherInfo = weather
        }
 // 策略3: 最终降级到缓存
        else if let cached = loadCachedWeather() {
            logger.warning("📦 使用缓存天气数据")
            weatherInfo = cached
            usedCache = true
        }
        
        if let weather = weatherInfo {
            currentWeather = weather
            cacheWeather(weather)

 // 如果获取到天气数据但缺少 AQI，后台补充 AQI 数据，不阻塞首屏天气显示。
            if weather.aqi == nil && !usedCache {
                Task { [weak self] in
                    await self?.enrichAirQuality(for: weather, latitude: location.latitude, longitude: location.longitude)
                }
            }
        } else {
            error = .networkError
        }
    }
    
 // MARK: - API Implementations
    
 /// wttr.in API (推荐: 免费、无需API key、支持空气质量)
    private func fetchFromWttr(latitude: Double, longitude: Double, city: String?) async -> WeatherInfo? {
 // wttr.in 支持坐标查询
        let urlString = "https://wttr.in/\(latitude),\(longitude)?format=j1"

        guard let url = URL(string: urlString) else { return nil }

        do {
            let data = try await fetchData(from: url, timeout: 5)
            let response = try JSONDecoder().decode(WttrResponse.self, from: data)

            guard let current = response.current_condition.first,
                  let temperature = Double(current.temp_C), temperature.isFinite,
                  let humidity = Double(current.humidity), humidity.isFinite,
                  let windSpeed = Double(current.windspeedKmph), windSpeed.isFinite else {
                throw WeatherError.invalidResponse
            }

 // 解析天气状态
            let condition = WeatherCondition.reported(code: Int(current.weatherCode), description: current.weatherDesc.first?.value ?? "")

 // 计算AQI（如果有PM2.5数据）
            let aqi = current.pm2_5.flatMap(Double.init).flatMap(DashboardAirQuality.index(pm25:))

            // 🔧 优先使用传入的city，否则尝试从API响应获取，最后用坐标
            let locationName = city ?? response.nearest_area?.first?.areaName?.first?.value ?? formatCoordinates(latitude, longitude)

            let weather = WeatherInfo(
                temperature: temperature,
                condition: condition,
                humidity: humidity,
                windSpeed: windSpeed,
                visibility: Double(current.visibility) ?? nil,
                aqi: aqi,
                description: current.weatherDesc.first?.value ?? "未知",
                location: locationName,
                source: "wttr.in"
            )

            logger.info("✅ wttr.in 天气获取成功: \(condition.rawValue), \(weather.temperature)°C")
            return weather

        } catch {
            // 请求失败时不阻塞主流程，记录简洁日志并返回nil以触发降级。
            // 同时触发“失败冷却”，避免在代理/网络不通时反复触发系统级 NW/CFNetwork 报错刷屏。
            markWttrFailedIfNeeded(error)
            logger.debug("❌ wttr.in 请求失败(超时或网络不可用): \(error.localizedDescription)")
            return nil
        }
    }
    
    // MARK: - wttr.in failure cooldown (避免反复超时导致系统刷屏)
    
    private func shouldAttemptWttr() -> Bool {
        let until = UserDefaults.standard.double(forKey: wttrCooldownUntilKey)
        if until <= 0 { return true }
        return Date().timeIntervalSince1970 >= until
    }
    
    private func markWttrFailedIfNeeded(_ error: Error) {
        // 只对典型的“网络不可用/超时/连接丢失”触发冷却，避免把 4xx/JSON 解析等逻辑错误也当成网络问题。
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain {
            switch ns.code {
            case NSURLErrorTimedOut, NSURLErrorCannotConnectToHost, NSURLErrorNetworkConnectionLost, NSURLErrorNotConnectedToInternet,
                 NSURLErrorDNSLookupFailed, NSURLErrorCannotFindHost, NSURLErrorInternationalRoamingOff:
                let until = Date().addingTimeInterval(wttrFailureCooldownSeconds).timeIntervalSince1970
                UserDefaults.standard.set(until, forKey: wttrCooldownUntilKey)
            default:
                break
            }
        }
    }

 /// Open-Meteo API (备用: 免费、开源、无需API key)
    private func fetchFromOpenMeteo(latitude: Double, longitude: Double, city: String?) async -> WeatherInfo? {
        let urlString = "https://api.open-meteo.com/v1/forecast?latitude=\(latitude)&longitude=\(longitude)&current=temperature_2m,relative_humidity_2m,weather_code,wind_speed_10m,visibility&timezone=auto"

        guard let url = URL(string: urlString) else { return nil }

        do {
            let data = try await fetchData(from: url, timeout: 5)
            let response = try JSONDecoder().decode(OpenMeteoResponse.self, from: data)

            let condition = WeatherCondition.reported(code: response.current.weather_code, description: nil)

 // 18.5: 安全处理 visibility optional (Requirements 8.1)
 // 使用 map 替代 force unwrap，更安全地处理 Optional
            let visibilityKm = response.current.visibility.map { $0 / 1000 }

            // 🔧 如果city为nil，尝试通过坐标反向解析或使用格式化坐标
            let locationName = city ?? formatCoordinates(latitude, longitude)

            let weather = WeatherInfo(
                temperature: response.current.temperature_2m,
                condition: condition,
                humidity: response.current.relative_humidity_2m,
                windSpeed: response.current.wind_speed_10m,
                visibility: visibilityKm,
                aqi: nil, // Open-Meteo 不提供AQI
                description: condition.rawValue,
                location: locationName,
                source: "Open-Meteo"
            )

            logger.info("✅ Open-Meteo 天气获取成功: \(condition.rawValue), \(weather.temperature)°C")
            return weather

        } catch {
            logger.error("❌ Open-Meteo 请求失败: \(error.localizedDescription)")
            return nil
        }
    }

    /// 格式化坐标为更友好的显示格式
    private func formatCoordinates(_ latitude: Double, _ longitude: Double) -> String {
        let latDir = latitude >= 0 ? "N" : "S"
        let lonDir = longitude >= 0 ? "E" : "W"
        return String(format: "%.2f°%@ %.2f°%@", abs(latitude), latDir, abs(longitude), lonDir)
    }
    
    private func enrichAirQuality(for weather: WeatherInfo, latitude: Double, longitude: Double) async {
        guard let reading = await DashboardAirQuality.supplement(latitude: latitude, longitude: longitude,
                                                                 visibility: weather.visibility),
              currentWeather?.timestamp == weather.timestamp else { return }
        let updated = WeatherInfo(temperature: weather.temperature, condition: weather.condition,
                                  humidity: weather.humidity, windSpeed: weather.windSpeed,
                                  visibility: weather.visibility, aqi: reading.index, description: weather.description,
                                  location: weather.location, source: weather.source + " + " + reading.source,
                                  timestamp: weather.timestamp)
        currentWeather = updated
        cacheWeather(updated)
    }

    private func fetchData(from url: URL, timeout: TimeInterval) async throws -> Data {
        var request = URLRequest(url: url)
        request.timeoutInterval = timeout
        let session = Self.ephemeralURLSession(timeout: timeout)
        let (data, response) = try await session.data(for: request)
        try validateHTTPResponse(response)
        return data
    }

    private static func ephemeralURLSession(timeout: TimeInterval) -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout
        configuration.waitsForConnectivity = false
        return URLSession(configuration: configuration)
    }

    private func validateHTTPResponse(_ response: URLResponse) throws {
        guard let httpResponse = response as? HTTPURLResponse else { return }
        guard (200..<300).contains(httpResponse.statusCode) else {
            throw WeatherError.apiError("HTTP \(httpResponse.statusCode)")
        }
    }
    
 // MARK: - Cache Management
    
    private func cacheWeather(_ weather: WeatherInfo) {
        try? Self.weatherCacheStore.save(weather)
    }
    
    private func loadCachedWeather() -> WeatherInfo? {
        guard let weather = Self.weatherCacheStore.load() else {
            return nil
        }
        
 // 检查缓存是否过期
        if Date().timeIntervalSince(weather.timestamp) < cacheValidityDuration {
            return weather
        }
        
        return nil
    }
}

// MARK: - API Response Models

private struct WttrResponse: Codable {
    let current_condition: [CurrentCondition]
    let nearest_area: [NearestArea]?

    struct CurrentCondition: Codable {
        let temp_C: String
        let weatherCode: String
        let weatherDesc: [Description]
        let humidity: String
        let windspeedKmph: String
        let visibility: String
        let pm2_5: String?

        struct Description: Codable {
            let value: String
        }
    }

    struct NearestArea: Codable {
        let areaName: [NameValue]?
        let region: [NameValue]?
        let country: [NameValue]?

        struct NameValue: Codable {
            let value: String
        }
    }
}

private struct OpenMeteoResponse: Codable {
    let current: Current
    
    struct Current: Codable {
        let temperature_2m: Double
        let relative_humidity_2m: Double
        let weather_code: Int
        let wind_speed_10m: Double
        let visibility: Double?
    }
}
