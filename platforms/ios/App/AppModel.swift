import Combine
import CoreLocation
import Foundation
import MotoNavigationCore
import UIKit

/// Survives a cold launch. iOS may reclaim a backgrounded navigation app when
/// the rider stops for a while; without this record the relaunched app came up
/// at the destination search screen and the round display lost its guidance.
struct NavigationSessionRecord: Codable {
    var place: PlaceSearchResult
    var startedAt: Date
}

struct DisplaySettingsState: Equatable, Codable {
    var brightnessPercent: Double = 80
    var arrowSize: Int = 1
    var arrowColor: Int = 0
    var headingSensitivity: Int = 5
    var volumePercent: Double = 50
    var soundEnabled: Bool = true
    /// Phone-side compass installation correction in degrees [-180, 180].
    var compassOffsetDeg: Double = 0
    /// 0 = fixed handlebar mount, 1 = handheld, 2 = pocket/bag.
    var compassMountMode: Int = 0

    enum CodingKeys: String, CodingKey {
        case brightnessPercent, arrowSize, arrowColor, headingSensitivity
        case volumePercent, soundEnabled, compassOffsetDeg, compassMountMode
    }

    init() {}

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        brightnessPercent = try container.decodeIfPresent(Double.self, forKey: .brightnessPercent) ?? 80
        arrowSize = try container.decodeIfPresent(Int.self, forKey: .arrowSize) ?? 1
        arrowColor = try container.decodeIfPresent(Int.self, forKey: .arrowColor) ?? 0
        headingSensitivity = try container.decodeIfPresent(Int.self, forKey: .headingSensitivity) ?? 5
        volumePercent = try container.decodeIfPresent(Double.self, forKey: .volumePercent) ?? 50
        soundEnabled = try container.decodeIfPresent(Bool.self, forKey: .soundEnabled) ?? true
        compassOffsetDeg = try container.decodeIfPresent(Double.self, forKey: .compassOffsetDeg) ?? 0
        compassMountMode = try container.decodeIfPresent(Int.self, forKey: .compassMountMode) ?? 0
    }
}

@MainActor
final class AppModel: ObservableObject {
    @Published private(set) var navigation = MotoNavCoreBridge().snapshot
    @Published private(set) var device = BLEDeviceSnapshot()
    @Published private(set) var navigationFailure: String?
    @Published private(set) var isNavigationActive = false
    @Published private(set) var isDemoActive = false
    @Published private(set) var compassSample: PhoneCompassHeadingSource.Sample?
    @Published private(set) var compassDisplayHeadingDeg: Double?

    @Published var destinationQuery = ""
    @Published private(set) var placeResults: [PlaceSearchResult] = []
    @Published private(set) var selectedPlace: PlaceSearchResult?
    @Published private(set) var recentPlaces: [PlaceSearchResult] = []
    @Published private(set) var isSearchingPlaces = false
    @Published private(set) var placeSearchFailure: String?
    @Published private(set) var searchLocationStatus: SearchLocationBiasStatus = .preparing
    @Published private(set) var routePreviewCandidates: [RoutePreviewCandidate] = []
    @Published private(set) var selectedRoutePreviewID: String?
    @Published private(set) var routePreviewOrigin: WGS84Point?
    @Published private(set) var isPlanningRoutePreview = false
    @Published private(set) var routePreviewFailure: String?

    private let bluetooth = ESP32BLECentral()
    private let liveLocation = CoreLocationNavigationSource()
    private let compassHeading = PhoneCompassHeadingSource()
    private let searchLocation = SearchLocationBiasSource()
    /// Keeps the App alive once the screen locks during a ride.
    private let backgroundKeepAlive = BackgroundKeepAlive()
    private var lifecycleObservers: [NSObjectProtocol] = []
    /// Shown on the ride screen when the phone would stop guiding after a lock.
    @Published private(set) var lockScreenWarning: String?
    private var liveRouteProvider: AmapGatewayRouteProvider
    private var placeProvider: AmapGatewayPlaceProvider
    private let mediaController = AppleMusicRemoteController()
    private let incomingCalls = IncomingCallWatcher()
    private let weatherService: WeatherForecastFetching = CompositeWeatherService(
        primary: CaiyunWeatherService(),
        fallback: CompositeWeatherService(
            primary: CMAWeatherService(),
            fallback: OpenMeteoWeatherService()))
    private var weatherRefreshTask: Task<Void, Never>?
    private var latestWeather: WeatherForecast?
    // Reverse-geocoded captions for the round display's weather header.
    private var weatherPlaceCity = ""
    private var weatherPlaceDistrict = ""
    private var weatherPlaceResolvedAt: Date?
    private var lastWeatherRefreshAt = Date.distantPast
    // Last coordinate used for weather, persisted so the first connection after
    // a cold launch can refresh immediately instead of waiting for a GPS fix.
    private var cachedWeatherPoint: WGS84Point?
    // True while a connection happened before any fresh fix was available.
    private var refreshWeatherOnNextFix = false
    private var wasDeviceConnected = false
    private var arrivalStopTask: Task<Void, Never>?
    private var arrivalStopHandled = false
    private var compassCalibrationToken: UInt8 = 0
    private var compassCalibrationClearAt: Date?
    private var connectCompassAutoAlignPending = false
    private var connectCompassAutoAlignEarliest = Date.distantPast
    let surroundingMap: SurroundingMapStore
    @Published private(set) var mapGatewayBaseURL: URL
    @Published var displaySettings: DisplaySettingsState
    @Published private(set) var isUpdatingGateway = false
    private var runtime: SharedNavigationRuntime?
    private var endingNavigation = false
    private var placeSearchTask: Task<Void, Never>?
    private var routePreviewTask: Task<Void, Never>?
    private var routePreviewRequestID: UInt32 = 1
    private var routePreviewGeneration: UInt64 = 0

    private static let recentPlacesKey = "MotoGPS.RecentPlaces.v1"
    private static let displaySettingsKey = "MotoGPS.DisplaySettings.v1"
    private static let cachedWeatherPointKey = "MotoGPS.CachedWeatherPoint.v1"
    private static let activeNavigationSessionKey = "MotoGPS.ActiveNavigationSession.v1"
    private var restoreNavigationTask: Task<Void, Never>?
    private var pendingAutoStartNavigation = false

    init(gatewayBaseURL: URL = AppConfiguration.gatewayBaseURL) {
        liveRouteProvider = AmapGatewayRouteProvider(baseURL: gatewayBaseURL)
        placeProvider = AmapGatewayPlaceProvider(baseURL: gatewayBaseURL)
        mapGatewayBaseURL = gatewayBaseURL
        surroundingMap = SurroundingMapStore(baseURL: gatewayBaseURL)
        recentPlaces = Self.loadRecentPlaces()
        cachedWeatherPoint = Self.loadCachedWeatherPoint()
        if let data = UserDefaults.standard.data(forKey: Self.displaySettingsKey),
           let decoded = try? JSONDecoder().decode(
               DisplaySettingsState.self, from: data) {
            displaySettings = decoded
        } else {
            displaySettings = DisplaySettingsState()
        }

        surroundingMap.onScene = { [weak self] scene in
            self?.bluetooth.sendMapScene(scene)
        }

        incomingCalls.onCall = { [weak self] state, callID, caller in
            self?.bluetooth.sendIncomingCall(
                state: state, callID: callID, caller: caller)
        }
        incomingCalls.start()

        compassHeading.onSample = { [weak self] sample in
            self?.handleCompassSample(sample)
        }

        bluetooth.onSnapshotChange = { [weak self] snapshot in
            self?.device = snapshot
            let isConnected: Bool
            if case .connected = snapshot.connection {
                isConnected = true
            } else {
                isConnected = false
            }
            guard let self else { return }
            if isConnected && !self.wasDeviceConnected {
                self.compassHeading.start()
                self.handleDeviceConnected()
            } else if !isConnected && self.wasDeviceConnected {
                self.compassHeading.stop()
                self.connectCompassAutoAlignPending = false
                self.compassCalibrationClearAt = nil
            }
            self.wasDeviceConnected = isConnected
        }
        bluetooth.onDeviceCommand = { [weak self] command in
            guard let self else { return .failed }
            switch command.kind {
            case 0:
                guard let runtime = self.runtime else { return .invalidState }
                return runtime.selectDisplayPage(rawValue: command.page)
                    ? .accepted
                    : .unsupported
            case 16 ... 19:
                return self.mediaController.handleDeviceCommand(kind: command.kind)
            default:
                return .unsupported
            }
        }
        mediaController.onStateChange = { [weak self] state in
            self?.bluetooth.sendMediaState(state)
        }
        searchLocation.onLocationChange = { [weak self] point in
            guard let self else { return }
            if let point {
                self.cachedWeatherPoint = point
                Self.saveCachedWeatherPoint(point)
            }
            // A connection that landed before the first fix retried with the
            // cached coordinate; refresh once more now that the point is real.
            if point != nil, self.refreshWeatherOnNextFix {
                self.refreshWeatherOnNextFix = false
                self.refreshWeather()
            } else if point != nil,
               self.latestWeather == nil
                   || Date().timeIntervalSince(self.lastWeatherRefreshAt) > 20 * 60 {
                self.refreshWeather()
            }
            let query = self.destinationQuery.trimmingCharacters(in: .whitespacesAndNewlines)
            if point != nil, self.selectedPlace == nil, query.count >= 2 {
                // A fresh one-shot fix may arrive after a nationwide request
                // has already started. Replace it with a location-biased search
                // without requesting location again and creating a callback loop.
                self.schedulePlaceSearch(query: query, delay: .zero)
            }
            if point != nil, self.selectedPlace != nil,
               self.isPlanningRoutePreview, self.routePreviewTask == nil
            {
                self.beginRoutePreviewRequestIfPossible()
            }
        }
        searchLocation.onStatusChange = { [weak self] status in
            guard let self else { return }
            self.searchLocationStatus = status
            guard self.isPlanningRoutePreview,
                  self.routePreviewTask == nil,
                  self.searchLocation.latestPoint == nil
            else { return }
            if status == .permissionDenied {
                self.failRoutePreview("需要当前位置才能规划路线，请在系统设置中允许定位")
            } else if status == .unavailable {
                self.failRoutePreview("暂时无法获取当前位置，请到开阔位置后重试")
            }
        }

        #if DEBUG
        // Offline UI checks must not request device permissions or contact services.
        if ProcessInfo.processInfo.arguments.contains("--moto-ui-offline") { return }
        #endif
        searchLocation.prepare()
        mediaController.start()
        bluetooth.connect()
        updateDisplaySettings(displaySettings)
        restoreActiveNavigationIfPossible()
        installLifecycleObservers()

        #if DEBUG
        // Command-line-only hook for a repeatable phone-to-round-screen smoke
        // test. Normal App launches and the visible demo control are unchanged.
        if ProcessInfo.processInfo.arguments.contains("--moto-demo-on-launch") {
            Task { @MainActor [weak self] in
                self?.startDemoNavigation()
            }
        }
        #endif
    }

    deinit {
        placeSearchTask?.cancel()
        routePreviewTask?.cancel()
        weatherRefreshTask?.cancel()
        arrivalStopTask?.cancel()
        restoreNavigationTask?.cancel()
        for observer in lifecycleObservers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    // MARK: - Screen lock / background

    /// iOS stops the in-process frame tasks as soon as the App is suspended, so
    /// a locked phone used to stall the round display even though the ride was
    /// still running. Holding Core Location plus a background task keeps the
    /// process resident, and every unlock re-syncs the display immediately
    /// instead of waiting for the 24 s link watchdog.
    private func installLifecycleObservers() {
        let center = NotificationCenter.default
        lifecycleObservers.append(
            center.addObserver(
                forName: UIApplication.didEnterBackgroundNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in self?.handleDidEnterBackground() }
            })
        lifecycleObservers.append(
            center.addObserver(
                forName: UIApplication.didBecomeActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in self?.handleDidBecomeActive() }
            })
    }

    private func handleDidEnterBackground() {
        updateLockScreenWarning()
        // Hold the process while a ride is running, and also whenever the panel
        // is still paired without one. Suspending on lock is what made a
        // rebooted round display look unreachable until the App was reopened:
        // Core Bluetooth only reconnects from a live process (or a pending
        // connect request), and the location stream is the residency this App
        // is entitled to.
        guard isNavigationActive || bluetooth.isMaintainingLink else { return }
        backgroundKeepAlive.start()
    }

    private func handleDidBecomeActive() {
        backgroundKeepAlive.stop()
        updateLockScreenWarning()
        updateIdleTimer()
        // Repaint the display right away: while the App was suspended it kept
        // sending heartbeats that nobody answered, so it may already believe the
        // phone is gone.
        bluetooth.resumeAfterForeground()
        // Retained snapshots are consumed once they are written, so re-push the
        // ambient state that has no periodic sender of its own.
        if let forecast = latestWeather {
            bluetooth.sendWeatherSnapshot(makeWeatherSnapshotInput(forecast))
        }
        updateDisplaySettings(displaySettings)
    }

    /// The phone sits on the handlebar clamp for the whole ride, so keep its
    /// screen awake. Letting it lock used to interrupt GPS, the Bluetooth write
    /// pump and the frame stream at the same moment.
    private func updateIdleTimer() {
        let shouldStayAwake =
            isNavigationActive && UIApplication.shared.applicationState == .active
        guard UIApplication.shared.isIdleTimerDisabled != shouldStayAwake else { return }
        UIApplication.shared.isIdleTimerDisabled = shouldStayAwake
    }

    private func updateLockScreenWarning() {
        guard isNavigationActive else {
            lockScreenWarning = nil
            return
        }
        lockScreenWarning =
            backgroundKeepAlive.isEffective
            ? nil
            : "锁屏后导航会暂停：请到「设置 › 隐私与安全性 › 定位服务 › MOTO GPS」把权限改成“始终”"
    }

    private func refreshRideLifecycle() {
        updateIdleTimer()
        updateLockScreenWarning()
        if !isNavigationActive {
            backgroundKeepAlive.stop()
        }
    }

    var isGatewayConfigured: Bool {
        (try? GatewayConfiguration.normalizedURL(mapGatewayBaseURL.absoluteString)) != nil
    }

    func saveGatewayAddress(_ address: String) async throws {
        guard !isNavigationActive, !isUpdatingGateway else {
            throw GatewaySettingsError.navigationActive
        }
        let url = try GatewayConfiguration.normalizedURL(address)
        isUpdatingGateway = true
        defer { isUpdatingGateway = false }
        clearDestination()
        await surroundingMap.changeGateway(to: url)
        liveRouteProvider = AmapGatewayRouteProvider(baseURL: url)
        placeProvider = AmapGatewayPlaceProvider(baseURL: url)
        mapGatewayBaseURL = url
        try GatewayConfiguration.save(url.absoluteString)
    }

    func updateDisplaySettings(_ settings: DisplaySettingsState) {
        let previousCompassOffset = displaySettings.compassOffsetDeg
        let previousCompassMountMode = displaySettings.compassMountMode
        var clamped = settings
        clamped.brightnessPercent = min(max(settings.brightnessPercent, 0), 100)
        clamped.arrowSize = min(max(settings.arrowSize, 0), 2)
        clamped.arrowColor = min(max(settings.arrowColor, 0), 4)
        clamped.headingSensitivity = min(max(settings.headingSensitivity, 1), 10)
        clamped.volumePercent = min(max(settings.volumePercent, 0), 100)
        clamped.compassOffsetDeg = min(max(settings.compassOffsetDeg, -180), 180)
        clamped.compassMountMode = min(max(settings.compassMountMode, 0), 2)
        displaySettings = clamped
        if let data = try? JSONEncoder().encode(clamped) {
            UserDefaults.standard.set(data, forKey: Self.displaySettingsKey)
        }
        if (clamped.compassOffsetDeg != previousCompassOffset ||
            clamped.compassMountMode != previousCompassMountMode),
           compassSample != nil {
            // Slider/driving-calibration edits are explicit alignment actions.
            armCompassCalibration(duration: 1)
        }
        if let compassSample {
            handleCompassSample(compassSample)
        }
        bluetooth.sendDisplaySettings(
            brightnessPercent: UInt8(clamped.brightnessPercent.rounded()),
            arrowSize: UInt8(clamped.arrowSize),
            arrowColor: UInt8(clamped.arrowColor),
            headingSensitivity: UInt8(clamped.headingSensitivity),
            volumePercent: UInt8(clamped.volumePercent.rounded()),
            soundEnabled: clamped.soundEnabled)
    }

    var canCalibrateCompassFromMotion: Bool {
        guard let sample = compassSample,
              let speed = sample.speedMps,
              let course = sample.courseDeg,
              let rawHeading = sample.trueHeadingDeg
        else { return false }
        return speed >= 2.0 && course >= 0 && rawHeading >= 0
    }

    func calibrateCompassOffsetToMotion() {
        guard canCalibrateCompassFromMotion,
              let sample = compassSample,
              let course = sample.courseDeg,
              let rawHeading = sample.trueHeadingDeg
        else { return }

        var offset = course - rawHeading
        offset = offset.truncatingRemainder(dividingBy: 360)
        if offset > 180 { offset -= 360 }
        if offset < -180 { offset += 360 }

        var settings = displaySettings
        settings.compassOffsetDeg = offset
        updateDisplaySettings(settings)
    }

    private func handleCompassSample(_ sample: PhoneCompassHeadingSource.Sample) {
        compassSample = sample

        let speed = sample.speedMps
        let moving = (speed ?? 0) >= 0.6
        // Above roughly walking/city crawl speed, GPS course is stable enough.
        // At rest or low speed, CLHeading is the absolute anchor the firmware
        // cannot derive from GPS course.
        let useGpsCourse = (speed ?? 0) >= 2.0 && sample.courseDeg != nil

        let heading: Double?
        let source: UInt8
        if useGpsCourse, let course = sample.courseDeg {
            // GPS course is already the vehicle's absolute motion direction and
            // must not receive the phone-installation yaw offset.
            heading = Self.normalizeHeading(course)
            source = 1
        } else if let rawHeading = sample.trueHeadingDeg, rawHeading >= 0 {
            heading = Self.normalizeHeading(
                rawHeading + displaySettings.compassOffsetDeg)
            source = 2
        } else if let course = sample.courseDeg, course >= 0 {
            heading = Self.normalizeHeading(course)
            source = 1
        } else {
            heading = nil
            source = 0
        }

        compassDisplayHeadingDeg = heading
        let hasManualOffset = abs(displaySettings.compassOffsetDeg) > 0.05
        let calibrated = heading != nil &&
            (displaySettings.compassMountMode == 0 || hasManualOffset)

        let calibrationToken = calibrationTokenForCurrentSample(
            heading: heading,
            source: source,
            accuracyDeg: sample.headingAccuracyDeg,
            at: Date())

        bluetooth.updateCompassTelemetry(
            headingDeg: heading,
            accuracyDeg: sample.headingAccuracyDeg,
            speedMps: speed,
            source: source,
            calibrated: calibrated,
            moving: moving,
            mountMode: UInt8(displaySettings.compassMountMode),
            calibrationToken: calibrationToken
        )
    }

    @discardableResult
    func calibrateCompassHeadingNow() -> Bool {
        guard let sample = compassSample,
              sample.trueHeadingDeg?.isFinite == true else {
            return false
        }
        armCompassCalibration(duration: 3)
        handleCompassSample(sample)
        return true
    }

    private func armCompassCalibration(duration: TimeInterval) {
        compassCalibrationToken &+= 1
        if compassCalibrationToken == 0 {
            compassCalibrationToken = 1
        }
        compassCalibrationClearAt = Date().addingTimeInterval(duration)
    }

    private func calibrationTokenForCurrentSample(
        heading: Double?,
        source: UInt8,
        accuracyDeg: Double?,
        at date: Date
    ) -> UInt8 {
        if date >= (compassCalibrationClearAt ?? .distantPast) {
            compassCalibrationClearAt = nil
        }

        // BLE reconnects can happen while CoreLocation is still emitting its
        // initial calibration transition. Wait briefly and require a usable
        // phone heading; entering the compass page later also re-aligns once.
        if connectCompassAutoAlignPending,
           heading != nil,
           source == 2,
           let accuracyDeg,
           accuracyDeg >= 0,
           accuracyDeg <= 45,
           date >= connectCompassAutoAlignEarliest {
            connectCompassAutoAlignPending = false
            armCompassCalibration(duration: 3)
        }

        guard compassCalibrationClearAt != nil else { return 0 }
        return compassCalibrationToken
    }

    private static func normalizeHeading(_ degrees: Double) -> Double {
        let normalized = degrees.truncatingRemainder(dividingBy: 360)
        return normalized < 0 ? normalized + 360 : normalized
    }

    private func handleDeviceConnected() {
        connectCompassAutoAlignPending = true
        connectCompassAutoAlignEarliest = Date().addingTimeInterval(2)
        if let forecast = latestWeather {
            // Paint the retained snapshot at once so the page is never blank
            // while the fresh request is in flight.
            bluetooth.sendWeatherSnapshot(makeWeatherSnapshotInput(forecast))
        }
        // Every connection re-anchors the four hour columns to the current
        // hour, but BLE supervision timeouts can cause several reconnects per
        // minute. When a successful snapshot is younger than 10 minutes the
        // retained copy above is enough: do not spend a weather API call on
        // every reconnect. A missing refresh task (cold path) still starts.
        refreshWeatherOnNextFix = searchLocation.latestPoint == nil
        if refreshWeatherOnNextFix {
            searchLocation.refresh()
        }
        let weatherThrottled = latestWeather != nil
            && Date().timeIntervalSince(lastWeatherRefreshAt) < 10 * 60
        if !weatherThrottled || weatherRefreshTask == nil {
            refreshWeather()
        }
    }

    func refreshWeather() {
        weatherRefreshTask?.cancel()
        weatherRefreshTask = Task { @MainActor [weak self] in
            var consecutiveFailures = 0
            while !Task.isCancelled {
                guard let self else { return }
                do {
                    let point = self.searchLocation.latestPoint ?? self.cachedWeatherPoint
                    let forecast = try await self.weatherService.fetchForecast(
                        for: point)
                    guard !Task.isCancelled else { return }
                    consecutiveFailures = 0
                    self.latestWeather = forecast
                    self.lastWeatherRefreshAt = Date()
                    if let point {
                        await self.resolveWeatherPlace(for: point)
                    }
                    guard !Task.isCancelled else { return }
                    self.bluetooth.sendWeatherSnapshot(
                        self.makeWeatherSnapshotInput(forecast))
                    // Weather changes slowly and the free Caiyun quota is
                    // annual; 20 minutes keeps the panel fresh without burning
                    // calls on a long connected ride.
                    try? await Task.sleep(for: .seconds(1200))
                } catch {
                    // Keep the last valid snapshot on the round display. A short
                    // retry avoids waiting an hour after a cold start, temporary
                    // location fix, or BLE/network hiccup; successful refreshes
                    // then return to the hourly cycle.
                    consecutiveFailures += 1
                    let retrySeconds = min(30, 10 * consecutiveFailures)
                    try? await Task.sleep(for: .seconds(retrySeconds))
                }
            }
        }
    }

    private func resolveWeatherPlace(for point: WGS84Point) async {
        if let last = weatherPlaceResolvedAt,
           Date().timeIntervalSince(last) < 10 * 60,
           !weatherPlaceCity.isEmpty || !weatherPlaceDistrict.isEmpty {
            return
        }
        let location = CLLocation(latitude: point.latitudeDeg,
                                  longitude: point.longitudeDeg)
        guard let placemark = try? await CLGeocoder()
            .reverseGeocodeLocation(location).first else {
            return
        }
        let city = placemark.locality
            ?? placemark.administrativeArea
            ?? placemark.name
            ?? ""
        let district = placemark.subLocality
            ?? placemark.subAdministrativeArea
            ?? ""
        weatherPlaceResolvedAt = Date()
        guard city != weatherPlaceCity || district != weatherPlaceDistrict else {
            return
        }
        weatherPlaceCity = city
        weatherPlaceDistrict = district
        // Push the captions immediately; the regular weather frame follows.
        if let forecast = latestWeather {
            bluetooth.sendWeatherSnapshot(makeWeatherSnapshotInput(forecast))
        }
    }

    private func makeWeatherSnapshotInput(
        _ forecast: WeatherForecast
    ) -> MotoBLEWeatherSnapshotInput {
        let input = MotoBLEWeatherSnapshotInput()
        input.currentTemperatureC = Self.clampedTemperature(forecast.currentTemperature)
        input.currentPrecipitationProbability =
            Self.clampedProbability(forecast.currentPrecipitationProbability)
        input.currentWeatherCode = Self.clampedWeatherCode(forecast.currentWeatherCode)
        input.cityLabel = weatherPlaceCity
        input.districtLabel = weatherPlaceDistrict

        let hours = forecast.next24Hours.prefix(4).map { hour in
            let item = MotoBLEWeatherHourInput()
            item.label = hour.hourLabel
            item.precipitationProbability =
                Self.clampedProbability(hour.precipitationProbability)
            item.temperatureC = Self.clampedTemperature(hour.temperature)
            item.weatherCode = Self.clampedWeatherCode(hour.weatherCode)
            return item
        }
        input.hours = Array(hours)

        // The round display's "未来2天" starts tomorrow (今天+1, 今天+2).
        let days = forecast.next7Days.dropFirst().prefix(2).map { day in
            let item = MotoBLEWeatherDayInput()
            item.label = day.dayLabel
            item.highTemperatureC = Self.clampedTemperature(day.highTemperature)
            item.lowTemperatureC = Self.clampedTemperature(day.lowTemperature)
            item.precipitationProbability =
                Self.clampedProbability(day.precipitationProbability)
            item.weatherCode = Self.clampedWeatherCode(day.weatherCode)
            return item
        }
        input.days = Array(days)

        // 外缘 12 段降水环：next24Hours 从当前小时开始，取前 12 个概率。
        input.rainRingProbabilities = forecast.next24Hours.prefix(12).map {
            NSNumber(value: Self.clampedProbability($0.precipitationProbability))
        }

        // 天气页经纬度：复用天气/搜索定位，随天气低频帧下发给圆屏。
        if let point = searchLocation.latestPoint ?? cachedWeatherPoint,
           point.latitudeDeg.isFinite, point.longitudeDeg.isFinite,
           abs(point.latitudeDeg) <= 90, abs(point.longitudeDeg) <= 180 {
            input.hasGeo = true
            input.latitudeE6 = Int32(clamping: Int64(
                (point.latitudeDeg * 1_000_000).rounded()))
            input.longitudeE6 = Int32(clamping: Int64(
                (point.longitudeDeg * 1_000_000).rounded()))
        }
        return input
    }

    private static func clampedTemperature(_ value: Double) -> Int8 {
        let limited = min(max(value, -40), 60)
        return Int8(clamping: Int(round(limited)))
    }

    private static func clampedProbability(_ value: Int) -> UInt8 {
        UInt8(clamping: min(max(value, 0), 100))
    }

    private static func clampedWeatherCode(_ value: Int) -> UInt8 {
        UInt8(clamping: min(max(value, 0), 255))
    }

    var deviceReady: Bool {
        if case .connected = device.connection {
            return device.negotiatedProtocol == "V1"
        }
        return false
    }

    /// Navigation can start before BLE is ready. The central retains the newest
    /// snapshot and synchronizes it when the round display reconnects.
    var canStartNavigation: Bool {
        selectedPlace != nil && selectedRoutePreview != nil && !isPlanningRoutePreview
    }

    var selectedRoutePreview: RoutePreviewCandidate? {
        guard let selectedRoutePreviewID else { return nil }
        return routePreviewCandidates.first { $0.id == selectedRoutePreviewID }
    }

    var mapDownloadRoute: [GCJ02Point] {
        if isNavigationActive { return runtime?.activeRoutePolyline ?? [] }
        return selectedRoutePreview?.route.polyline ?? []
    }

    var hasRoutePreview: Bool {
        !routePreviewCandidates.isEmpty
    }

    var searchBiasAvailable: Bool {
        searchLocationStatus == .available
    }

    var phaseTitle: String {
        if navigationFailure != nil { return "导航需要处理" }
        switch navigation.stateName {
        case "acquiring": return isDemoActive ? "演示即将开始" : "正在获取位置"
        case "planning": return "正在规划路线"
        case "navigating": return isDemoActive ? "正在演示导航" : "导航已发送到圆屏"
        case "rerouting": return "偏航，正在重新规划"
        case "arrived": return isDemoActive ? "演示完成" : "已经到达"
        default: return "准备出发"
        }
    }

    var phaseDetail: String {
        if let navigationFailure { return navigationFailure }
        if isDemoActive, navigation.stateName == "navigating" {
            return deviceReady
                ? "真实济南路网正在同步 · 道路 © OpenStreetMap contributors"
                : "真实济南路网运行中 · 道路 © OpenStreetMap contributors"
        }
        switch navigation.stateName {
        case "acquiring": return "请保持精确定位开启"
        case "planning": return "正在读取高德实时路线与路况"
        case "navigating": return deviceReady ? "手机可以锁屏并放入口袋" : "手机继续导航，圆屏连接后自动同步"
        case "rerouting": return "新路线生成后会自动同步到圆屏"
        case "arrived": return "本次导航已经完成"
        default: return "选择终点后，路线会通过蓝牙发送到圆屏"
        }
    }

    var remainingDistanceText: String {
        formatDistance(navigation.remainingDistanceM)
    }

    var remainingDurationText: String {
        formatDuration(Int(navigation.remainingDurationS))
    }

    var primaryActionTitle: String {
        if isNavigationActive { return "结束导航" }
        if isPlanningRoutePreview { return "正在规划路线" }
        if selectedPlace == nil { return "请先选择终点" }
        if selectedRoutePreview == nil { return "重新规划路线" }
        return "开始导航"
    }

    var activeDestinationName: String {
        isDemoActive ? "MOTO GPS 演示路线" : (selectedPlace?.name ?? "目的地")
    }

    var searchScopeText: String {
        switch searchLocationStatus {
        case .available:
            return "已按当前位置优先排序"
        case .preparing:
            return "正在获取当前位置；暂按全国搜索"
        case .permissionDenied:
            return "未获定位权限；暂按全国搜索"
        case .unavailable:
            return "当前位置暂不可用；暂按全国搜索"
        }
    }

    func destinationQueryDidChange() {
        guard !isNavigationActive, !isUpdatingGateway else { return }
        navigationFailure = nil
        let query = destinationQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        if selectedPlace?.name == query {
            // Selecting a POI writes its canonical name back into the field.
            // That programmatic change must not immediately launch another
            // search and temporarily disable the Start Navigation action.
            placeSearchTask?.cancel()
            placeResults = []
            isSearchingPlaces = false
            return
        }
        if selectedPlace?.name != query {
            selectedPlace = nil
            clearRoutePreviewState()
        }
        schedulePlaceSearch(query: query, delay: .milliseconds(480))
    }

    func submitDestinationSearch() {
        guard !isNavigationActive, !isUpdatingGateway else { return }
        searchLocation.refresh()
        let query = destinationQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        schedulePlaceSearch(query: query, delay: .zero)
    }

    func selectPlace(_ place: PlaceSearchResult) {
        guard !isUpdatingGateway else { return }
        placeSearchTask?.cancel()
        isSearchingPlaces = false
        placeSearchFailure = nil
        navigationFailure = nil
        selectedPlace = place
        destinationQuery = place.name
        placeResults = []
        remember(place)
        planRoutePreview()
    }

    func clearDestination() {
        guard !isNavigationActive else { return }
        placeSearchTask?.cancel()
        destinationQuery = ""
        selectedPlace = nil
        placeResults = []
        isSearchingPlaces = false
        placeSearchFailure = nil
        navigationFailure = nil
        clearRoutePreviewState()
    }

    func clearRecentPlaces() {
        recentPlaces = []
        UserDefaults.standard.removeObject(forKey: Self.recentPlacesKey)
    }

    func toggleNavigation() {
        if isNavigationActive {
            stopNavigation()
        } else if selectedRoutePreview == nil {
            planRoutePreview()
        } else {
            startNavigation()
        }
    }

    func startNavigation() {
        guard !isUpdatingGateway, isGatewayConfigured else {
            navigationFailure = "请先在网关设置中填写服务地址"
            return
        }
        guard let selectedPlace else {
            navigationFailure = "请先从搜索结果中选择终点"
            return
        }
        guard let selectedRoutePreview else {
            navigationFailure = "请先完成路线规划并选择一条路线"
            return
        }
        guard let routePreviewOrigin else {
            navigationFailure = "路线起点已失效，请重新规划路线"
            planRoutePreview()
            return
        }

        routePreviewTask?.cancel()
        routePreviewTask = nil
        surroundingMap.reset()
        resetArrivalStop()
        runtime?.stop()
        let runtime = SharedNavigationRuntime(
            locationSource: liveLocation,
            routeProvider: PreviewSelectedRouteProvider(
                selectedRoute: selectedRoutePreview.route,
                selectedRouteOrigin: routePreviewOrigin,
                liveProvider: liveRouteProvider
            )
        )
        bind(runtime)
        self.runtime = runtime
        // The preview route is what NavCore adopts verbatim for the first
        // request, so its signal count is known before any snapshot exists.
        bluetooth.setRouteTrafficLightCount(
            selectedRoutePreview.route.trafficLightCount ?? 0
        )
        isDemoActive = false
        navigationFailure = nil
        let started = runtime.start(
            destination: selectedPlace.location,
            destinationPOIID: selectedPlace.id.isEmpty ? nil : selectedPlace.id
        )
        isNavigationActive = started
        if !started {
            self.runtime = nil
        } else {
            saveNavigationSession(selectedPlace)
        }
        refreshRideLifecycle()
    }

    func startDemoNavigation() {
        guard !isNavigationActive, !isUpdatingGateway else { return }
        surroundingMap.reset()
        resetArrivalStop()
        runtime?.stop()
        let demoSession = DemoNavigationSession()
        let runtime = SharedNavigationRuntime(
            locationSource: DemoNavigationLocationSource(session: demoSession),
            routeProvider: DemoNavigationRouteProvider(
                liveProvider: liveRouteProvider,
                session: demoSession
            )
        )
        bind(runtime)
        self.runtime = runtime
        navigationFailure = nil
        isDemoActive = true
        let started = runtime.start(
            destination: JinanDemoFixture.requestedDestinationWGS84,
            destinationPOIID: JinanDemoFixture.destinationPOIID
        )
        isNavigationActive = started
        if !started {
            isDemoActive = false
            self.runtime = nil
        }
        refreshRideLifecycle()
    }

    func stopNavigation() {
        resetArrivalStop()
        clearNavigationSession()
        // Flag the closing snapshot so bind() sends it ahead of queued riding
        // updates instead of letting it wait behind the 200 ms coalescing.
        endingNavigation = true
        // The end frames are urgent and repeated, but a lock screen right at the
        // destination suspends the App before they leave. Hold an assertion for
        // the burst instead of losing the closing frame.
        let assertion = UIApplication.shared.beginBackgroundTask(
            withName: "moto.end.navigation")
        runtime?.stop()
        endingNavigation = false
        if assertion != .invalid {
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(3))
                UIApplication.shared.endBackgroundTask(assertion)
            }
        }
        runtime = nil
        isNavigationActive = false
        isDemoActive = false
        navigationFailure = nil
        surroundingMap.reset()
        // Ending navigation used to leave selectedPlace set, so the app stuck
        // on route preview with no obvious way back to the home/search screen.
        // Match the web shell: end → back to destination search.
        clearDestination()
        refreshRideLifecycle()
    }

    func selectRoutePreview(_ id: String) {
        guard routePreviewCandidates.contains(where: { $0.id == id }) else { return }
        selectedRoutePreviewID = id
        navigationFailure = nil
    }

    func planRoutePreview() {
        guard !isNavigationActive, !isUpdatingGateway, selectedPlace != nil else { return }
        guard isGatewayConfigured else {
            failRoutePreview("请先在网关设置中填写服务地址")
            return
        }
        routePreviewGeneration &+= 1
        routePreviewTask?.cancel()
        routePreviewTask = nil
        routePreviewCandidates = []
        selectedRoutePreviewID = nil
        routePreviewOrigin = nil
        routePreviewFailure = nil
        navigationFailure = nil
        isPlanningRoutePreview = true

        if searchLocationStatus == .permissionDenied {
            failRoutePreview("需要当前位置才能规划路线，请在系统设置中允许定位")
            return
        }
        if searchLocation.refreshForRoutePlanning() {
            // Always wait for this new one-shot fix. Reusing the location that
            // biased an earlier POI search can build a route from home after
            // the rider has already moved elsewhere.
            return
        }
        beginRoutePreviewRequestIfPossible()
    }

    func toggleDeviceConnection() {
        bluetooth.toggleConnection()
    }

    private func resetArrivalStop() {
        arrivalStopTask?.cancel()
        arrivalStopTask = nil
        arrivalStopHandled = false
    }

    private func saveNavigationSession(_ place: PlaceSearchResult) {
        let record = NavigationSessionRecord(place: place, startedAt: Date())
        guard let data = try? JSONEncoder().encode(record) else { return }
        UserDefaults.standard.set(data, forKey: Self.activeNavigationSessionKey)
    }

    private func clearNavigationSession() {
        restoreNavigationTask?.cancel()
        restoreNavigationTask = nil
        pendingAutoStartNavigation = false
        UserDefaults.standard.removeObject(forKey: Self.activeNavigationSessionKey)
    }

    /// iOS may terminate a backgrounded navigation app while the rider is
    /// parked, which then looked like "the app left navigation" and left the
    /// round display on its disconnected page. Resume the interrupted trip on
    /// launch: the destination is persisted, the route is requested again from
    /// the current fix, and guidance restarts by itself.
    private func restoreActiveNavigationIfPossible() {
        guard let data = UserDefaults.standard.data(
                forKey: Self.activeNavigationSessionKey
              ),
              let record = try? JSONDecoder().decode(
                NavigationSessionRecord.self, from: data
              ),
              Date().timeIntervalSince(record.startedAt) < 6 * 3600,
              isGatewayConfigured
        else {
            UserDefaults.standard.removeObject(
                forKey: Self.activeNavigationSessionKey)
            return
        }

        selectedPlace = record.place
        destinationQuery = record.place.name
        pendingAutoStartNavigation = true
        restoreNavigationTask = Task { @MainActor [weak self] in
            // The preview request needs a current fix; the one-shot location
            // request after launch normally answers within a few seconds.
            for _ in 0 ..< 20 {
                try? await Task.sleep(for: .seconds(1))
                guard let self, self.pendingAutoStartNavigation else { return }
                if self.searchLocation.latestPoint != nil {
                    self.planRoutePreview()
                    return
                }
            }
            guard let self else { return }
            self.pendingAutoStartNavigation = false
        }
    }

    private func scheduleArrivalStopIfNeeded() {
        guard isNavigationActive, !isDemoActive, !arrivalStopHandled else { return }
        arrivalStopHandled = true
        arrivalStopTask = Task { @MainActor [weak self] in
            // The round display shows a five second trip summary after the
            // arrival frame; stopping sooner tore that summary off the panel.
            try? await Task.sleep(for: .seconds(8))
            guard let self,
                  self.isNavigationActive,
                  !self.isDemoActive,
                  self.navigation.stateName == "arrived"
            else { return }
            self.stopNavigation()
        }
    }

    private func bind(_ runtime: SharedNavigationRuntime) {
        runtime.onSnapshot = { [weak self] snapshot in
            self?.navigation = snapshot
            self?.bluetooth.setRouteTrafficLightCount(runtime.acceptedTrafficLightCount)
            if snapshot.stateName == "navigating" || snapshot.stateName == "arrived" {
                self?.navigationFailure = nil
            }
            if self?.endingNavigation == true {
                self?.bluetooth.sendNavigationEndSnapshot(snapshot)
            } else {
                self?.bluetooth.sendNavigationSnapshot(snapshot)
            }
            if snapshot.stateName == "arrived" {
                self?.scheduleArrivalStopIfNeeded()
            }
            if snapshot.hasRouteView {
                self?.surroundingMap.update(
                    latitudeDeg: snapshot.routeViewOriginLatitudeDeg,
                    longitudeDeg: snapshot.routeViewOriginLongitudeDeg
                )
            }
        }
        runtime.onRouteAccepted = { [weak self] route in
            self?.bluetooth.setRouteTrafficLightCount(route.trafficLightCount ?? 0)
        }
        runtime.onFailure = { [weak self] message in
            self?.navigationFailure = message
        }
    }

    private func beginRoutePreviewRequestIfPossible() {
        guard routePreviewTask == nil,
              isPlanningRoutePreview,
              let place = selectedPlace,
              let origin = searchLocation.latestPoint
        else { return }

        let placeIdentity = Self.placeIdentity(place)
        routePreviewRequestID &+= 1
        if routePreviewRequestID == 0 { routePreviewRequestID = 1 }
        let request = RouteRequest(
            requestID: routePreviewRequestID,
            origin: origin,
            destination: place.location,
            destinationPOIID: place.id.isEmpty ? nil : place.id
        )
        let routeProvider = liveRouteProvider
        let generation = routePreviewGeneration
        routePreviewTask = Task { @MainActor [weak self, routeProvider] in
            defer {
                if self?.routePreviewGeneration == generation {
                    self?.routePreviewTask = nil
                }
            }
            do {
                let routes = try await routeProvider.routeOptions(for: request)
                try Task.checkCancellation()
                guard let self,
                      let currentPlace = self.selectedPlace,
                      Self.placeIdentity(currentPlace) == placeIdentity
                else { return }
                let candidates = routes.enumerated().map {
                    RoutePreviewCandidate(ordinal: $0.offset, route: $0.element)
                }
                guard let first = candidates.first else {
                    self.failRoutePreview("高德没有返回可用路线，请稍后重试")
                    return
                }
                self.routePreviewCandidates = candidates
                self.selectedRoutePreviewID = first.id
                self.routePreviewOrigin = origin
                self.routePreviewFailure = nil
                self.isPlanningRoutePreview = false
                if self.pendingAutoStartNavigation {
                    self.pendingAutoStartNavigation = false
                    self.startNavigation()
                }
            } catch is CancellationError {
                return
            } catch {
                guard let self, !Task.isCancelled else { return }
                self.failRoutePreview("路线规划失败，请检查网络后重试")
            }
        }
    }

    private func failRoutePreview(_ message: String) {
        pendingAutoStartNavigation = false
        routePreviewTask?.cancel()
        routePreviewTask = nil
        routePreviewCandidates = []
        selectedRoutePreviewID = nil
        routePreviewOrigin = nil
        isPlanningRoutePreview = false
        routePreviewFailure = message
    }

    private func clearRoutePreviewState() {
        routePreviewGeneration &+= 1
        routePreviewTask?.cancel()
        routePreviewTask = nil
        routePreviewCandidates = []
        selectedRoutePreviewID = nil
        routePreviewOrigin = nil
        isPlanningRoutePreview = false
        routePreviewFailure = nil
    }

    private func schedulePlaceSearch(query: String, delay: Duration) {
        placeSearchTask?.cancel()
        placeSearchFailure = nil

        guard !isUpdatingGateway, isGatewayConfigured else {
            placeResults = []
            isSearchingPlaces = false
            if query.count >= 2 { placeSearchFailure = "请先在网关设置中填写服务地址" }
            return
        }
        guard query.count >= 2 else {
            placeResults = []
            isSearchingPlaces = false
            return
        }
        guard selectedPlace?.name != query else {
            placeResults = []
            isSearchingPlaces = false
            return
        }

        // Never leave a previous query tappable while the next request is in
        // flight; selecting stale rows can start navigation to the wrong POI.
        placeResults = []
        isSearchingPlaces = true
        placeSearchTask = Task { @MainActor [weak self] in
            do {
                if delay != .zero {
                    try await Task.sleep(for: delay)
                }
                guard let self else { return }
                let places = try await self.placeProvider.search(
                    keywords: query,
                    near: self.searchLocation.latestPoint
                )
                try Task.checkCancellation()
                guard self.destinationQuery.trimmingCharacters(in: .whitespacesAndNewlines) == query else {
                    return
                }
                self.placeResults = Self.deduplicated(places)
                self.isSearchingPlaces = false
                self.placeSearchFailure = self.placeResults.isEmpty
                    ? "没有找到，试试输入更完整的地点名"
                    : nil
            } catch is CancellationError {
                return
            } catch {
                guard let self, !Task.isCancelled else { return }
                self.placeResults = []
                self.isSearchingPlaces = false
                self.placeSearchFailure = "地点搜索失败，请检查网络后重试"
            }
        }
    }

    private func remember(_ place: PlaceSearchResult) {
        let key = Self.placeIdentity(place)
        recentPlaces.removeAll { Self.placeIdentity($0) == key }
        // Distance belongs to one location fix, not to the place itself. Keep
        // the exact destination but do not show a stale distance after the
        // rider moves or relaunches the app.
        recentPlaces.insert(
            PlaceSearchResult(
                id: place.id,
                name: place.name,
                address: place.address,
                city: place.city,
                district: place.district,
                displayArea: place.displayArea,
                location: place.location,
                distanceM: nil
            ),
            at: 0
        )
        if recentPlaces.count > 8 {
            recentPlaces.removeLast(recentPlaces.count - 8)
        }
        if let data = try? JSONEncoder().encode(recentPlaces) {
            UserDefaults.standard.set(data, forKey: Self.recentPlacesKey)
        }
    }

    private static func loadRecentPlaces() -> [PlaceSearchResult] {
        guard let data = UserDefaults.standard.data(forKey: recentPlacesKey),
              let places = try? JSONDecoder().decode([PlaceSearchResult].self, from: data)
        else { return [] }
        return Array(deduplicated(places).prefix(8))
    }

    private static func saveCachedWeatherPoint(_ point: WGS84Point) {
        UserDefaults.standard.set([point.latitudeDeg, point.longitudeDeg],
                                  forKey: cachedWeatherPointKey)
    }

    private static func loadCachedWeatherPoint() -> WGS84Point? {
        guard let values = UserDefaults.standard
            .array(forKey: cachedWeatherPointKey) as? [Double],
              values.count == 2
        else { return nil }
        let point = WGS84Point(longitudeDeg: values[1], latitudeDeg: values[0])
        return point.isValid ? point : nil
    }

    private static func deduplicated(_ places: [PlaceSearchResult]) -> [PlaceSearchResult] {
        var seen = Set<String>()
        return places.filter { seen.insert(placeIdentity($0)).inserted }
    }

    private static func placeIdentity(_ place: PlaceSearchResult) -> String {
        if !place.id.isEmpty { return "id:\(place.id)" }
        return "geo:\(place.name)|\(place.location.longitudeDeg)|\(place.location.latitudeDeg)"
    }

    private func formatDistance(_ meters: Double) -> String {
        guard meters.isFinite, meters > 0 else { return "--" }
        return meters >= 1_000
            ? String(format: "%.1f km", meters / 1_000)
            : "\(Int(meters.rounded())) m"
    }

    private func formatDuration(_ seconds: Int) -> String {
        guard seconds > 0 else { return "--" }
        let minutes = max(1, Int(round(Double(seconds) / 60)))
        return minutes >= 60 ? "\(minutes / 60)时\(minutes % 60)分" : "\(minutes)分钟"
    }
}

private enum GatewaySettingsError: LocalizedError {
    case navigationActive
    var errorDescription: String? { "请先结束导航，再更换网关地址。" }
}
