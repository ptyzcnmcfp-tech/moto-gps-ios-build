import Foundation
import MotoNavigationCore

/// Weather source consumed by `AppModel`. The round display only receives the
/// mapped `WeatherForecast`, so providers can be swapped without BLE changes.
protocol WeatherForecastFetching {
    func fetchForecast(for point: WGS84Point?) async throws -> WeatherForecast
}

extension OpenMeteoWeatherService: WeatherForecastFetching {}

/// China Meteorological Administration public web API first. The previous
/// Open-Meteo/gateway pipeline remains as an automatic fallback when CMA is
/// unreachable or its page structure changes.
struct CompositeWeatherService: WeatherForecastFetching {
    let primary: WeatherForecastFetching
    let fallback: WeatherForecastFetching

    func fetchForecast(for point: WGS84Point?) async throws -> WeatherForecast {
        do {
            return try await primary.fetchForecast(for: point)
        } catch {
            NSLog("[CMAWeather] primary failed: \(error), falling back to Open-Meteo")
            return try await fallback.fetchForecast(for: point)
        }
    }
}

/// Uses the public JSON/HTML endpoints behind https://weather.cma.cn/ :
///  * `/api/map/weather/1`  - national station table with coordinates (cached)
///  * `/api/weather/view`   - live observation + 7 day forecast
///  * `/web/weather/{id}`   - 3-hourly table (temperature / weather icon / rain)
/// No API key is required. Station selection is nearest-neighbour by GPS.
struct CMAWeatherService: WeatherForecastFetching {
    private let session: URLSession
    private let stationCacheTTL: TimeInterval = 7 * 24 * 3600
    private let timeZone = TimeZone(identifier: "Asia/Shanghai")!

    init(session: URLSession = .shared) {
        self.session = session
    }

    // MARK: - Public entry

    func fetchForecast(for point: WGS84Point?) async throws -> WeatherForecast {
        guard let point, point.isValid else {
            throw WeatherServiceError.missingLocation
        }

        let stations = try await loadStations()
        guard let station = nearestStation(stations, to: point) else {
            throw WeatherServiceError.invalidResponse
        }

        async let viewResponse = fetchView(stationID: station.id)
        async let hourSlots = fetchHourSlots(stationID: station.id)

        let view = try await viewResponse
        guard let now = view.data?.now,
              let currentTemperature = now.temperature,
              let daily = view.data?.daily,
              daily.count >= 3 else {
            throw WeatherServiceError.invalidResponse
        }

        // The hourly table is HTML and may change independently of the JSON
        // API. If it is missing we still have a valid current + daily payload,
        // but the four hour columns are a core panel row, so treat an empty
        // parse as a primary failure and let the composite fall back.
        let slots = (try? await hourSlots) ?? []
        guard !slots.isEmpty else {
            throw WeatherServiceError.invalidResponse
        }

        let calendar = shanghaiCalendar()
        let currentHour = calendar.component(.hour, from: Date())
        let daytimeCode = (currentHour >= 6 && currentHour < 18)
            ? daily.first?.dayCode
            : daily.first?.nightCode
        let currentCode = slots.first?.code ?? daytimeCode
        let currentPrecipitationMM = now.precipitation
        let currentProbability = probability(
            code: currentCode,
            precipitationMM: currentPrecipitationMM
                ?? slots.first?.precipitationMM)

        // The CMA web table is a 3-hourly forecast while the round display's
        // four columns (and the BLE contract inherited from Open-Meteo) are
        // consecutive hours starting at the current hour. Resample onto that
        // hourly grid with temperature interpolation so labels and values are
        // not offset by 2-3 hours.
        let hours = resampleHours(
            slots: slots,
            currentTemperature: currentTemperature,
            currentCode: currentCode,
            currentPrecipitationMM: currentPrecipitationMM,
            fallbackCode: daytimeCode,
            calendar: calendar)

        let days: [WeatherDayForecast] = daily.enumerated().compactMap { index, day in
            guard let dateString = normalizeDate(day.date) else { return nil }
            let label = dayLabel(dateString: dateString, index: index)
            return WeatherDayForecast(
                id: dateString,
                dateString: dateString,
                dayLabel: label,
                highTemperature: day.high ?? currentTemperature,
                lowTemperature: day.low ?? currentTemperature,
                precipitationProbability: probability(
                    code: day.dayCode,
                    precipitationMM: nil),
                weatherCode: wmoCode(cmaCode: day.dayCode)
            )
        }

        return WeatherForecast(
            currentTemperature: currentTemperature,
            currentPrecipitationProbability: currentProbability,
            currentWeatherCode: wmoCode(cmaCode: currentCode),
            next24Hours: hours,
            next7Days: days
        )
    }

    // MARK: - Station table

    fileprivate struct Station: Codable {
        let id: String
        let lat: Double
        let lon: Double
    }

    private struct ViewResponse: Decodable {
        let code: Int?
        let data: ViewPayload?
    }

    private struct ViewPayload: Decodable {
        let now: NowPayload?
        let daily: [DailyPayload]?
    }

    private struct NowPayload: Decodable {
        let temperature: Double?
        let precipitation: Double?
    }

    private struct DailyPayload: Decodable {
        let date: String?
        let high: Double?
        let low: Double?
        let dayText: String?
        let dayCode: Int?
        let nightText: String?
        let nightCode: Int?
    }

    private struct HourSlot {
        var label: String
        var code: Int?
        var temperature: Double?
        var precipitationMM: Double?
    }

    private func loadStations() async throws -> [Station] {
        if let cached = readStationCache(),
           let fetchedAt = stationCacheDate(),
           Date().timeIntervalSince(fetchedAt) < stationCacheTTL,
           !cached.isEmpty {
            return cached
        }

        do {
            let url = URL(string: "https://weather.cma.cn/api/map/weather/1")!
            let (data, response) = try await session.data(for: makeRequest(url))
            guard let http = response as? HTTPURLResponse,
                  (200 ..< 300).contains(http.statusCode),
                  let stations = parseStations(data),
                  !stations.isEmpty else {
                throw WeatherServiceError.invalidResponse
            }
            writeStationCache(stations)
            return stations
        } catch {
            // Network failure: an old station table is far better than none.
            if let stale = readStationCache(), !stale.isEmpty {
                return stale
            }
            throw error
        }
    }

    private func parseStations(_ data: Data) -> [Station]? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let payload = json["data"] as? [String: Any],
              let city = payload["city"] as? [[Any]] else {
            return nil
        }
        var stations: [Station] = []
        stations.reserveCapacity(city.count)
        for row in city {
            // Row layout: [id, name, country, mapIcon, lat, lon, ...]
            guard row.count >= 6,
                  let id = row[0] as? String,
                  let lat = (row[4] as? NSNumber)?.doubleValue,
                  let lon = (row[5] as? NSNumber)?.doubleValue,
                  (-90 ... 90).contains(lat),
                  (-180 ... 180).contains(lon) else {
                continue
            }
            stations.append(Station(id: id, lat: lat, lon: lon))
        }
        return stations
    }

    private func nearestStation(_ stations: [Station], to point: WGS84Point) -> Station? {
        var best: Station?
        var bestDistance = Double.infinity
        for station in stations {
            let distance = haversineMeters(
                lat1: point.latitudeDeg, lon1: point.longitudeDeg,
                lat2: station.lat, lon2: station.lon)
            if distance < bestDistance {
                bestDistance = distance
                best = station
            }
        }
        return best
    }

    private func haversineMeters(
        lat1: Double, lon1: Double, lat2: Double, lon2: Double
    ) -> Double {
        let earthRadius = 6_371_000.0
        let dLat = (lat2 - lat1) * .pi / 180
        let dLon = (lon2 - lon1) * .pi / 180
        let a = sin(dLat / 2) * sin(dLat / 2)
            + cos(lat1 * .pi / 180) * cos(lat2 * .pi / 180)
            * sin(dLon / 2) * sin(dLon / 2)
        return 2 * earthRadius * asin(sqrt(a))
    }

    // MARK: - Forecast requests

    private func fetchView(stationID: String) async throws -> ViewResponse {
        var components = URLComponents(string: "https://weather.cma.cn/api/weather/view")!
        components.queryItems = [URLQueryItem(name: "stationid", value: stationID)]
        let (data, response) = try await session.data(for: makeRequest(components.url!))
        guard let http = response as? HTTPURLResponse,
              (200 ..< 300).contains(http.statusCode) else {
            throw WeatherServiceError.invalidResponse
        }
        do {
            return try JSONDecoder().decode(ViewResponse.self, from: data)
        } catch {
            throw WeatherServiceError.invalidResponse
        }
    }

    private func fetchHourSlots(stationID: String) async throws -> [HourSlot] {
        let url = URL(string: "https://weather.cma.cn/web/weather/\(stationID).html")!
        let (data, response) = try await session.data(for: makeRequest(url))
        guard let http = response as? HTTPURLResponse,
              (200 ..< 300).contains(http.statusCode),
              let html = String(data: data, encoding: .utf8) else {
            throw WeatherServiceError.invalidResponse
        }
        let slots = parseHourSlots(html)
        guard !slots.isEmpty else { throw WeatherServiceError.invalidResponse }
        return slots
    }

    private func makeRequest(_ url: URL) -> URLRequest {
        var request = URLRequest(url: url)
        request.timeoutInterval = 12
        request.setValue(
            "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) "
            + "AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 "
            + "Mobile/15E148 Safari/604.1",
            forHTTPHeaderField: "User-Agent")
        request.setValue("https://weather.cma.cn/", forHTTPHeaderField: "Referer")
        request.setValue("application/json,text/html,*/*", forHTTPHeaderField: "Accept")
        request.setValue("zh-CN,zh-Hans;q=0.9", forHTTPHeaderField: "Accept-Language")
        return request
    }

    // MARK: - Hourly HTML parsing

    private func parseHourSlots(_ html: String) -> [HourSlot] {
        guard let tableMarker = html.range(of: "id=\"hourTable_0\"") else { return [] }
        let afterMarker = html[tableMarker.lowerBound...]
        let tableEnd: String.Index
        if let closing = afterMarker.range(of: "</table>") {
            tableEnd = closing.upperBound
        } else {
            tableEnd = afterMarker.index(
                afterMarker.startIndex, offsetBy: 12_000,
                limitedBy: afterMarker.endIndex) ?? afterMarker.endIndex
        }
        let table = String(afterMarker[..<tableEnd])

        guard let rowRegex = try? NSRegularExpression(
            pattern: "<tr[^>]*>(.*?)</tr>",
            options: [.dotMatchesLineSeparators, .caseInsensitive]) else {
            return []
        }
        let cellRegex = try? NSRegularExpression(
            pattern: "<td[^>]*>(.*?)</td>",
            options: [.dotMatchesLineSeparators, .caseInsensitive])

        var labels: [String] = []
        var codes: [Int?] = []
        var temperatures: [Double?] = []
        var precipitation: [Double?] = []

        let tableNSRange = NSRange(table.startIndex..., in: table)
        rowRegex.enumerateMatches(in: table, options: [], range: tableNSRange) { match, _, _ in
            guard let match, match.numberOfRanges >= 2,
                  let rowRange = Range(match.range(at: 1), in: table),
                  let cellRegex else { return }
            let rowBody = String(table[rowRange])
            let rowNSRange = NSRange(rowBody.startIndex..., in: rowBody)
            let cellMatches = cellRegex.matches(in: rowBody, options: [], range: rowNSRange)
            guard cellMatches.count >= 2 else { return }

            let cells = cellMatches.compactMap { cellMatch -> String? in
                guard cellMatch.numberOfRanges >= 2,
                      let range = Range(cellMatch.range(at: 1), in: rowBody) else { return nil }
                return String(rowBody[range])
            }
            guard cells.count >= 2 else { return }

            let rowName = plainText(cells[0])
            let values = Array(cells.dropFirst())
            if rowName.contains("时间") {
                labels = values.map { plainText($0) }
            } else if rowName.contains("天气") {
                codes = values.map { iconCode($0) }
            } else if rowName.contains("气温") {
                temperatures = values.map { firstNumber($0) }
            } else if rowName.contains("降水") {
                precipitation = values.map { precipitationMM($0) }
            }
        }

        // The first table starts at the current 3-hour slot and holds 8
        // columns; the round display consumes the first four.
        let count = min(labels.count, 4)
        guard count > 0 else { return [] }
        var slots: [HourSlot] = []
        slots.reserveCapacity(count)
        for index in 0 ..< count {
            slots.append(HourSlot(
                label: labels[index],
                code: index < codes.count ? codes[index] : nil,
                temperature: index < temperatures.count ? temperatures[index] : nil,
                precipitationMM: index < precipitation.count ? precipitation[index] : nil
            ))
        }
        return slots
    }

    private func plainText(_ htmlFragment: String) -> String {
        var text = htmlFragment.replacingOccurrences(
            of: "<[^>]+>", with: "", options: .regularExpression)
        text = text.replacingOccurrences(of: "&nbsp;", with: " ")
        text = text.replacingOccurrences(of: "&#160;", with: " ")
        text = text.replacingOccurrences(of: "&amp;", with: "&")
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func iconCode(_ cellHTML: String) -> Int? {
        guard let regex = try? NSRegularExpression(pattern: #"/w(\d+)\.(?:png|svg)"#, options: []),
              let match = regex.firstMatch(
                in: cellHTML,
                options: [],
                range: NSRange(cellHTML.startIndex..., in: cellHTML)),
              match.numberOfRanges >= 2,
              let range = Range(match.range(at: 1), in: cellHTML) else {
            return nil
        }
        return Int(cellHTML[range])
    }

    private func firstNumber(_ cellHTML: String) -> Double? {
        let text = plainText(cellHTML)
        guard let regex = try? NSRegularExpression(pattern: #"-?\d+(?:\.\d+)?"#, options: []),
              let match = regex.firstMatch(
                in: text, options: [], range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range, in: text) else {
            return nil
        }
        return Double(text[range])
    }

    private func precipitationMM(_ cellHTML: String) -> Double? {
        let text = plainText(cellHTML)
        if text.contains("无") { return 0 }
        return firstNumber(cellHTML)
    }

    // MARK: - Hourly resampling

    private struct HourAnchor {
        let absoluteHour: Int
        let temperature: Double
        let code: Int?
        let precipitationMM: Double?
    }

    private func parseHourLabel(_ label: String) -> Int? {
        guard let first = label.split(separator: ":").first,
              let hour = Int(first) else { return nil }
        return hour
    }

    /// Resamples the 3-hourly CMA table onto 24 consecutive hourly buckets
    /// starting at the current hour. Temperature is linearly interpolated
    /// between forecast anchors; weather code and rainfall take the nearest
    /// forecast slot. The live observation anchors the current hour.
    private func resampleHours(
        slots: [HourSlot],
        currentTemperature: Double,
        currentCode: Int?,
        currentPrecipitationMM: Double?,
        fallbackCode: Int?,
        calendar: Calendar
    ) -> [WeatherHourForecast] {
        let currentHourOfDay = calendar.component(.hour, from: Date())
        let currentAbs = currentHourOfDay

        // "HH:mm" columns are converted to hours counted from today 00:00,
        // rolling forward whenever the table passes midnight.
        var forecastAnchors: [HourAnchor] = []
        var cursor = currentAbs - 1
        for slot in slots {
            guard let hour = parseHourLabel(slot.label),
                  let temperature = slot.temperature else { continue }
            var absolute = hour
            while absolute <= cursor { absolute += 24 }
            cursor = absolute
            forecastAnchors.append(HourAnchor(
                absoluteHour: absolute,
                temperature: temperature,
                code: slot.code,
                precipitationMM: slot.precipitationMM))
        }

        let observation = HourAnchor(
            absoluteHour: currentAbs,
            temperature: currentTemperature,
            code: currentCode,
            precipitationMM: currentPrecipitationMM)

        var anchors: [HourAnchor] = [observation]
        anchors.append(contentsOf: forecastAnchors.filter {
            $0.absoluteHour > currentAbs
        })
        anchors.sort { $0.absoluteHour < $1.absoluteHour }

        let currentHourDate = calendar.date(
            bySettingHour: currentHourOfDay, minute: 0, second: 0, of: Date()) ?? Date()
        let isoFormatter = DateFormatter()
        isoFormatter.locale = Locale(identifier: "en_US_POSIX")
        isoFormatter.dateFormat = "yyyy-MM-dd'T'HH:mm"
        isoFormatter.timeZone = timeZone

        return (0 ..< 24).map { offset in
            let target = currentAbs + offset
            let sampled = sampleHour(target: target, anchors: anchors)
            let date = calendar.date(
                byAdding: .hour, value: offset, to: currentHourDate) ?? currentHourDate
            let label = String(format: "%02d:00", target % 24)
            return WeatherHourForecast(
                id: offset,
                timeString: isoFormatter.string(from: date),
                hourLabel: label,
                temperature: sampled.temperature,
                precipitationProbability: probability(
                    code: sampled.code ?? fallbackCode,
                    precipitationMM: sampled.precipitationMM),
                weatherCode: wmoCode(cmaCode: sampled.code ?? fallbackCode))
        }
    }

    private func sampleHour(
        target: Int,
        anchors: [HourAnchor]
    ) -> (temperature: Double, code: Int?, precipitationMM: Double?) {
        guard let first = anchors.first, let last = anchors.last else {
            return (0, nil, nil)
        }
        if target <= first.absoluteHour {
            return (first.temperature, first.code, first.precipitationMM)
        }
        if target >= last.absoluteHour {
            return (last.temperature, last.code, last.precipitationMM)
        }
        for index in 0 ..< (anchors.count - 1) {
            let left = anchors[index]
            let right = anchors[index + 1]
            guard target >= left.absoluteHour,
                  target <= right.absoluteHour else { continue }
            let span = right.absoluteHour - left.absoluteHour
            let ratio = span > 0
                ? Double(target - left.absoluteHour) / Double(span)
                : 0
            let temperature = left.temperature
                + (right.temperature - left.temperature) * ratio
            // Phenomena are discrete: use the closer forecast slot.
            let nearest = ratio >= 0.5 ? right : left
            return (temperature, nearest.code, nearest.precipitationMM)
        }
        return (last.temperature, last.code, last.precipitationMM)
    }

    // MARK: - Code / label mapping

    /// CMA site icon codes (`/static/img/w/icon/wN.png`) mapped to the WMO
    /// codes the round display already understands.
    private func wmoCode(cmaCode: Int?) -> Int {
        guard let cmaCode else { return 3 }
        switch cmaCode {
        case 0: return 0                    // 晴
        case 1: return 1                    // 多云
        case 2: return 3                    // 阴
        case 3: return 80                   // 阵雨
        case 4: return 95                   // 雷阵雨
        case 5: return 96                   // 雷阵雨伴有冰雹
        case 6: return 66                   // 雨夹雪
        case 7, 21: return 61               // 小雨 / 小到中雨
        case 8, 22: return 63               // 中雨 / 中到大雨
        case 9, 23: return 65               // 大雨 / 大到暴雨
        case 10, 24: return 81              // 暴雨 / 暴雨到大暴雨
        case 11, 12, 25: return 82           // 大暴雨 / 特大暴雨
        case 13: return 85                  // 阵雪
        case 14, 26: return 71              // 小雪 / 小到中雪
        case 15, 27: return 73              // 中雪 / 中到大雪
        case 16, 17, 28: return 75          // 大雪 / 暴雪 / 大到暴雪
        case 19: return 67                  // 冻雨
        case 18, 20, 29, 30, 31, 32, 53:
            return 45                       // 雾 / 沙尘 / 浮尘 / 霾
        default: return 3
        }
    }

    private func isWetCMA(code: Int?) -> Bool {
        guard let code else { return false }
        switch code {
        case 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 19,
             21, 22, 23, 24, 25, 26, 27, 28:
            return true
        default:
            return false
        }
    }

    /// CMA does not publish hourly precipitation probability on this page.
    /// Derive a qualitative value from measured/forecast rainfall amount and
    /// weather phenomenon code so the panel's rain column is not always zero.
    private func probability(code: Int?, precipitationMM: Double?) -> Int {
        if let mm = precipitationMM, mm > 0 {
            return min(90, 55 + Int((mm * 25).rounded()))
        }
        if isWetCMA(code: code) { return 65 }
        return 0
    }

    private func normalizeDate(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let parts = raw.trimmingCharacters(in: .whitespaces)
            .components(separatedBy: "/")
        guard parts.count == 3 else { return raw }
        return String(format: "%04d-%02d-%02d",
                      Int(parts[0]) ?? 0,
                      Int(parts[1]) ?? 0,
                      Int(parts[2]) ?? 0)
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

    private func shanghaiCalendar() -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return calendar
    }

    // MARK: - Station cache persistence

    private var cacheURL: URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("cma-stations-v1.json")
    }

    private let cacheDateKey = "CMAWeatherStationCacheFetchedAt"

    private func stationCacheDate() -> Date? {
        UserDefaults.standard.object(forKey: cacheDateKey) as? Date
    }

    private func readStationCache() -> [Station]? {
        guard let url = cacheURL,
              let data = try? Data(contentsOf: url),
              let stations = try? JSONDecoder().decode([Station].self, from: data) else {
            return nil
        }
        return stations
    }

    private func writeStationCache(_ stations: [Station]) {
        guard let url = cacheURL,
              let data = try? JSONEncoder().encode(stations) else { return }
        try? data.write(to: url, options: .atomic)
        UserDefaults.standard.set(Date(), forKey: cacheDateKey)
    }
}
