import Foundation
import MotoNavigationCore

/// Caiyun (ColorfulClouds) weather API v2.6 as the primary source.
///
/// The token returns real hourly forecasts starting at the current hour
/// (24 points), 3-day daily forecasts and live observations, which matches the
/// round display's four hour columns and two day rows without resampling.
///
/// Hourly rain chance uses the official `probability` field (percent, 0-100)
/// attached to each precipitation point. Responses without that field fall
/// back to a qualitative estimate from precipitation amount and sky condition.
/// The personal token is embedded for this sideload-only build; it can be
/// rotated in the Caiyun console and should move behind the gateway if the App
/// is ever distributed more widely.
struct CaiyunWeatherService: WeatherForecastFetching {
    private let session: URLSession
    private let token: String
    private let timeZone = TimeZone(identifier: "Asia/Shanghai")!

    init(token: String = "4iWmmnJQXb1wVfeb", session: URLSession = .shared) {
        self.token = token
        self.session = session
    }

    func fetchForecast(for point: WGS84Point?) async throws -> WeatherForecast {
        guard let point, point.isValid else {
            throw WeatherServiceError.missingLocation
        }

        // Caiyun path order is longitude,latitude.
        let longitude = String(format: "%.5f", point.longitudeDeg)
        let latitude = String(format: "%.5f", point.latitudeDeg)
        var components = URLComponents(
            string: "https://api.caiyunapp.com/v2.6/\(token)/\(longitude),\(latitude)/weather")!
        components.queryItems = [
            URLQueryItem(name: "alert", value: "false"),
            URLQueryItem(name: "hourly", value: "true"),
            URLQueryItem(name: "hourlysteps", value: "24"),
            URLQueryItem(name: "dailysteps", value: "3")
        ]

        var request = URLRequest(url: components.url!)
        request.timeoutInterval = 12
        request.setValue("MOTO-GPS/0.4.14", forHTTPHeaderField: "User-Agent")
        request.setValue("zh-CN", forHTTPHeaderField: "Accept-Language")

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw WeatherServiceError.networkFailure(error.localizedDescription)
        }
        guard let http = response as? HTTPURLResponse,
              (200 ..< 300).contains(http.statusCode) else {
            throw WeatherServiceError.networkFailure("caiyun http error")
        }

        let envelope: CYResponse
        do {
            envelope = try JSONDecoder().decode(CYResponse.self, from: data)
        } catch {
            throw WeatherServiceError.invalidResponse
        }
        guard envelope.status == "ok",
              let result = envelope.result,
              let realtime = result.realtime,
              let currentTemperature = realtime.temperature,
              let hourly = result.hourly,
              let temperatures = hourly.temperature,
              !temperatures.isEmpty else {
            throw WeatherServiceError.invalidResponse
        }

        let skySeries = hourly.skycon ?? []
        let precipitationSeries = hourly.precipitation ?? []

        let hours: [WeatherHourForecast] = temperatures.enumerated().map { index, point in
            let sky = index < skySeries.count ? skySeries[index].value : nil
            let precipitationPoint = index < precipitationSeries.count
                ? precipitationSeries[index] : nil
            return WeatherHourForecast(
                id: index,
                timeString: point.datetime ?? "",
                hourLabel: hourLabel(from: point.datetime),
                temperature: point.value ?? currentTemperature,
                precipitationProbability: probability(
                    officialPercent: precipitationPoint?.probability,
                    skycon: sky,
                    precipitationMM: precipitationPoint?.value),
                weatherCode: wmoCode(skycon: sky))
        }

        let currentSky = realtime.skycon ?? skySeries.first?.value
        let currentPrecipitationPoint = precipitationSeries.first
        let currentProbability = probability(
            officialPercent: currentPrecipitationPoint?.probability,
            skycon: currentSky,
            precipitationMM: currentPrecipitationPoint?.value)

        let daily = result.daily
        let dayTemperatures = daily?.temperature ?? []
        let daytimeSky = daily?.skycon_08h_20h?.isEmpty == false
            ? daily?.skycon_08h_20h : daily?.skycon
        let dayPrecipitation = daily?.precipitation ?? []

        let days: [WeatherDayForecast] = dayTemperatures.enumerated().compactMap { index, day in
            guard let rawDate = day.date,
                  rawDate.count >= 10 else { return nil }
            let dateString = String(rawDate.prefix(10))
            guard let high = day.max, let low = day.min else { return nil }
            let sky = index < (daytimeSky?.count ?? 0) ? daytimeSky?[index].value : nil
            let precipitationPoint = index < dayPrecipitation.count
                ? dayPrecipitation[index] : nil
            return WeatherDayForecast(
                id: dateString,
                dateString: dateString,
                dayLabel: dayLabel(dateString: dateString, index: index),
                highTemperature: high,
                lowTemperature: low,
                precipitationProbability: probability(
                    officialPercent: precipitationPoint?.probability,
                    skycon: sky,
                    precipitationMM: precipitationPoint?.value),
                weatherCode: wmoCode(skycon: sky))
        }

        return WeatherForecast(
            currentTemperature: currentTemperature,
            currentPrecipitationProbability: currentProbability,
            currentWeatherCode: wmoCode(skycon: currentSky),
            next24Hours: Array(hours.prefix(24)),
            next7Days: days)
    }

    // MARK: - Mapping

    /// Caiyun skycon enum -> WMO codes understood by the round display.
    private func wmoCode(skycon: String?) -> Int {
        guard let skycon else { return 3 }
        switch skycon {
        case "CLEAR_DAY", "CLEAR_NIGHT":
            return 0
        case "PARTLY_CLOUDY_DAY", "PARTLY_CLOUDY_NIGHT":
            return 1
        case "CLOUDY":
            return 3
        case "LIGHT_HAZE", "MODERATE_HAZE", "HEAVY_HAZE", "FOG":
            return 45
        case "LIGHT_RAIN":
            return 61
        case "MODERATE_RAIN":
            return 63
        case "HEAVY_RAIN":
            return 65
        case "STORM_RAIN":
            return 82
        case "LIGHT_SNOW":
            return 71
        case "MODERATE_SNOW":
            return 73
        case "HEAVY_SNOW", "STORM_SNOW":
            return 75
        case "SLEET":
            return 66
        case "HAIL":
            return 96
        case "DUST", "SAND", "WIND":
            return 45
        default:
            if skycon.contains("RAIN") { return 63 }
            if skycon.contains("SNOW") { return 73 }
            return 3
        }
    }

    private func isWet(_ skycon: String?) -> Bool {
        guard let skycon else { return false }
        return skycon.contains("RAIN")
            || skycon.contains("SNOW")
            || skycon == "SLEET"
            || skycon == "HAIL"
    }

    /// Rain chance for the panel. `officialPercent` is Caiyun's own 0-100
    /// probability and is authoritative when present (including an explicit 0).
    /// Only older payloads without that field use the amount/sky estimate.
    private func probability(
        officialPercent: Double?,
        skycon: String?,
        precipitationMM: Double?
    ) -> Int {
        if let officialPercent {
            return Int(min(100, max(0, officialPercent.rounded())))
        }
        if let mm = precipitationMM, mm > 0 {
            return min(90, 55 + Int((mm * 25).rounded()))
        }
        if isWet(skycon) { return 65 }
        return 0
    }

    private func hourLabel(from datetime: String?) -> String {
        guard let datetime,
              let timePart = datetime.split(separator: "T").last,
              timePart.count >= 2 else { return "--:00" }
        return String(timePart.prefix(2)) + ":00"
    }

    private func dayLabel(dateString: String, index: Int) -> String {
        if index == 0 { return "今天" }
        let parser = DateFormatter()
        parser.locale = Locale(identifier: "en_US_POSIX")
        parser.dateFormat = "yyyy-MM-dd"
        parser.timeZone = timeZone
        guard let date = parser.date(from: dateString) else { return dateString }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.timeZone = timeZone
        formatter.dateFormat = "d日"
        return formatter.string(from: date)
    }

    // MARK: - Response models

    private struct CYResponse: Decodable {
        let status: String?
        let result: CYResult?
    }

    private struct CYResult: Decodable {
        let realtime: CYRealtime?
        let hourly: CYHourly?
        let daily: CYDaily?
    }

    private struct CYRealtime: Decodable {
        let temperature: Double?
        let skycon: String?
    }

    private struct CYPointNumber: Decodable {
        let datetime: String?
        let date: String?
        let value: Double?
        // Caiyun precipitation probability in percent (0-100). Optional because
        // older API tiers/payloads may omit it; callers then estimate.
        let probability: Double?
    }

    private struct CYPointString: Decodable {
        let datetime: String?
        let date: String?
        let value: String?
    }

    private struct CYDayTemperature: Decodable {
        let date: String?
        let max: Double?
        let min: Double?
    }

    private struct CYHourly: Decodable {
        let temperature: [CYPointNumber]?
        let skycon: [CYPointString]?
        let precipitation: [CYPointNumber]?
    }

    private struct CYDaily: Decodable {
        let temperature: [CYDayTemperature]?
        let skycon: [CYPointString]?
        // Daytime (08:00-20:00) dominant phenomenon, preferred when present.
        let skycon_08h_20h: [CYPointString]?
        let precipitation: [CYPointNumber]?
    }
}
