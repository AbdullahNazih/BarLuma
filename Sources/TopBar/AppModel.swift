import AppKit
import Combine
import ServiceManagement

@MainActor
final class AppModel: ObservableObject {
    @Published var preferences: Preferences {
        didSet {
            if let data = preferences.persistedData { defaults?.set(data, forKey: "preferences.v1") }
            if preferences.automaticLocation || !preferences.weather { defaults?.removeObject(forKey: "weather.v1") }
            if oldValue.network != preferences.network { lastNetwork = nil; download = nil; upload = nil }
            if oldValue.cpu != preferences.cpu { lastCPU = nil; cpu = nil }
            let previous = oldValue.dashboard
            let current = preferences.dashboard
            if previous.cpuHistory && !current.cpuHistory { cpuHistory = MetricHistory() }
            if previous.memoryHistory && !current.memoryHistory { memoryHistory = MetricHistory() }
            if previous.networkHistory && !current.networkHistory {
                downloadHistory = MetricHistory()
                uploadHistory = MetricHistory()
            }
            if previous.networkTotals != current.networkTotals {
                totalsBaseline = nil
                if !current.networkTotals {
                    networkTotals = nil
                    defaults?.removeObject(forKey: Self.networkTotalsKey)
                }
            }
            if !current.showsCPUStatus { resetCPUStatus() }
            if !needsCPU { cpu = nil; lastCPU = nil }
            if !needsMemory { memory = nil }
            if !needsNetwork { download = nil; upload = nil; interface = nil; lastNetwork = nil }
            if !needsPressure { memoryPressure = nil }
            if !current.memoryDetails { swapUsed = nil }
            if !needsThermal { thermalState = nil }
            let modeChanged = oldValue.onDemand != preferences.onDemand
            if modeChanged && !samplingAllowed { pauseMetrics() }
            if modeChanged && samplingAllowed && !sleeping { sample() }
            configureTimer()
            if modeChanged || oldValue.weather != preferences.weather || oldValue.location?.id != preferences.location?.id {
                weatherTask?.cancel()
                weatherTask = nil
                weatherError = nil
                if oldValue.location?.id != preferences.location?.id { weather = nil }
                configureWeather()
            }
            if modeChanged || oldValue.automaticLocation != preferences.automaticLocation || oldValue.weather != preferences.weather {
                configureLocation()
            }
            onChange?()
        }
    }
    @Published private(set) var download: Double?
    @Published private(set) var upload: Double?
    @Published private(set) var cpu: Double?
    @Published private(set) var memory: MemoryReading?
    @Published private(set) var memoryPressure: MemoryPressure?
    @Published private(set) var swapUsed: UInt64?
    @Published private(set) var thermalState: ProcessInfo.ThermalState?
    @Published private(set) var sustainedCPU = false
    @Published private(set) var cpuHistory = MetricHistory()
    @Published private(set) var memoryHistory = MetricHistory()
    @Published private(set) var downloadHistory = MetricHistory()
    @Published private(set) var uploadHistory = MetricHistory()
    @Published private(set) var networkTotals: DailyNetworkTotals?
    @Published private(set) var interface: String?
    @Published private(set) var weather: WeatherSnapshot?
    @Published private(set) var weatherError: String?
    @Published private(set) var refreshingWeather = false
    @Published private(set) var lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
    @Published var loginEnabled = SMAppService.mainApp.status == .enabled
    @Published var loginError: String?
    var onChange: (() -> Void)?
    let locationService = LocationService()
    private let defaults: UserDefaults?
    private var timer: Timer?
    private var weatherTimer: Timer?
    private var weatherTask: Task<Void, Never>?
    private var lastCPU: CPUTicks?
    private var lastNetwork: NetworkCounters?
    private static let networkTotalsKey = "networkTotals.v1"
    private var totalsBaseline: NetworkCounters?
    private var lastTotalsSave: TimeInterval?
    private var highCPUStart: TimeInterval?
    private var lastCPUStatusSample: TimeInterval?
    private var systemSleeping = false
    private var displaysSleeping = false
    private var uninstalling = false
    private var sleeping: Bool { systemSleeping || displaysSleeping || uninstalling }
    private var dashboardVisible = false
    private var manualLocationRequested = false
    private var observers: [NSObjectProtocol] = []

    var menuReadingsPaused: Bool { preferences.onDemand && !dashboardVisible }
    private var samplingAllowed: Bool { !menuReadingsPaused }
    private var automaticWeatherAllowed: Bool { samplingAllowed || manualLocationRequested }

    var effectiveInterval: Double {
        (preferences.onDemand || lowPower) ? max(10, preferences.interval) : preferences.interval
    }
    private var needsCPU: Bool { preferences.cpu || preferences.dashboard.cpuHistory || preferences.dashboard.showsCPUStatus }
    private var needsMemory: Bool { preferences.memory || preferences.dashboard.memoryHistory || preferences.dashboard.memoryDetails }
    private var needsNetwork: Bool { preferences.network || preferences.dashboard.networkHistory || preferences.dashboard.networkTotals }
    private var needsPressure: Bool { preferences.dashboard.showsMemoryStatus || preferences.dashboard.memoryDetails }
    private var needsThermal: Bool { preferences.dashboard.showsThermalStatus || preferences.dashboard.thermalDetails }
    private var hasMetrics: Bool { needsCPU || needsMemory || needsNetwork || needsPressure || needsThermal }
    var weatherCondition: WeatherCondition? { weather.flatMap { $0.isStale ? nil : $0.condition } }

    var isSamplingMetrics: Bool { timer?.isValid == true }
    var hasBackgroundWork: Bool {
        isSamplingMetrics || weatherTimer?.isValid == true || weatherTask != nil || locationService.isEnabled
    }

    init(defaults: UserDefaults? = .standard, initialPreferences: Preferences? = nil) {
        self.defaults = defaults
        let savedPreferences = defaults?.data(forKey: "preferences.v1")
        preferences = initialPreferences ?? Preferences.load(savedPreferences)
        if let data = defaults?.data(forKey: "weather.v1"), data.count <= 65_536 {
            weather = try? JSONDecoder().decode(WeatherSnapshot.self, from: data)
        }
        if preferences.automaticLocation || !preferences.weather || weather?.isValid() != true || weather?.locationID != preferences.location?.id { weather = nil }
        if weather == nil, defaults?.object(forKey: "weather.v1") != nil {
            defaults?.removeObject(forKey: "weather.v1")
        }
        if savedPreferences != nil, let data = preferences.persistedData, data != savedPreferences {
            defaults?.set(data, forKey: "preferences.v1")
        }
        if preferences.dashboard.networkTotals,
           let data = defaults?.data(forKey: Self.networkTotalsKey), data.count < 1024 {
            networkTotals = try? JSONDecoder().decode(DailyNetworkTotals.self, from: data)
        }
        observers.append(NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                if let self, !self.sleeping { self.saveNetworkTotals() }
            }
        })
        let workspace = NSWorkspace.shared.notificationCenter
        for (notification, sleeping, displayOnly) in [
            (NSWorkspace.willSleepNotification, true, false),
            (NSWorkspace.didWakeNotification, false, false),
            (NSWorkspace.screensDidSleepNotification, true, true),
            (NSWorkspace.screensDidWakeNotification, false, true)
        ] {
            observers.append(workspace.addObserver(forName: notification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.updateSuspension {
                        if displayOnly { self.displaysSleeping = sleeping }
                        else { self.systemSleeping = sleeping }
                    }
                }
            })
        }
        observers.append(NotificationCenter.default.addObserver(forName: .NSProcessInfoPowerStateDidChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
                self?.configureTimer()
            }
        })
        locationService.onLocation = { [weak self] location in
            guard let self, self.preferences.automaticLocation, self.preferences.weather else { return }
            if self.preferences.location != location { self.preferences.location = location }
        }
        if samplingAllowed { sample() }
        configureTimer()
        configureWeather()
        configureLocation()
    }

    func setDashboardVisible(_ visible: Bool) {
        guard dashboardVisible != visible else { return }
        dashboardVisible = visible
        guard preferences.onDemand else { return }
        if visible && !sleeping { sample() }
        if !visible { pauseMetrics() }
        configureTimer()
        configureWeather()
        configureLocation()
        onChange?()
    }

    func requestLocation() {
        guard !sleeping, preferences.weather, preferences.automaticLocation else { return }
        manualLocationRequested = true
        locationService.configure(enabled: true, requestImmediately: false)
        locationService.request(force: true)
        refreshWeather()
    }

    func settingsDidClose() {
        guard manualLocationRequested else { return }
        manualLocationRequested = false
        configureLocation()
        if !automaticWeatherAllowed { configureWeather() }
    }

    private func configureLocation() {
        locationService.configure(enabled: !sleeping && preferences.weather && preferences.automaticLocation && automaticWeatherAllowed)
    }

    private func configureTimer() {
        timer?.invalidate()
        timer = nil
        guard !sleeping, samplingAllowed, hasMetrics else { return }
        // One coalescible timer for all enabled local modules.
        let next = Timer(timeInterval: effectiveInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.sample() }
        }
        next.tolerance = effectiveInterval * 0.3
        RunLoop.main.add(next, forMode: .common)
        timer = next
    }

    private func sample() {
        guard !sleeping, samplingAllowed, hasMetrics else { return }
        let date = Date()
        let uptime = ProcessInfo.processInfo.systemUptime
        let historyTime = date.timeIntervalSinceReferenceDate
        let maximumGap = effectiveInterval * 2.5
        let settings = preferences.dashboard

        if needsCPU {
            if let ticks = SystemMetrics.cpu() {
                cpu = lastCPU.flatMap { ticks.utilization(since: $0) }
                lastCPU = ticks
            } else { cpu = nil; lastCPU = nil }
        }
        if needsMemory { memory = SystemMetrics.memory() }
        if needsPressure { memoryPressure = SystemMetrics.memoryPressure() }
        if settings.memoryDetails { swapUsed = SystemMetrics.swapUsed() }
        if needsThermal { thermalState = ProcessInfo.processInfo.thermalState }
        if settings.showsCPUStatus { trackCPUStatus(at: uptime, maximumGap: maximumGap) }
        if needsNetwork {
            let counters = SystemMetrics.network()
            if let counters {
                let rates = lastNetwork.flatMap { counters.rates(since: $0) }
                download = rates?.download
                upload = rates?.upload
                interface = counters.interface
                lastNetwork = counters
            } else {
                lastNetwork = nil; download = nil; upload = nil; interface = nil
            }
            if settings.networkTotals { trackNetworkTotals(counters, date: date, uptime: uptime) }
        }
        if settings.cpuHistory { cpuHistory.record(cpu, at: historyTime, maximumGap: maximumGap) }
        if settings.memoryHistory { memoryHistory.record(memory?.percent, at: historyTime, maximumGap: maximumGap) }
        if settings.networkHistory {
            downloadHistory.record(download, at: historyTime, maximumGap: maximumGap)
            uploadHistory.record(upload, at: historyTime, maximumGap: maximumGap)
        }
        onChange?()
    }

    private func resetCPUStatus() {
        highCPUStart = nil
        lastCPUStatusSample = nil
        if sustainedCPU { sustainedCPU = false }
    }

    private func trackCPUStatus(at time: TimeInterval, maximumGap: TimeInterval) {
        guard let cpu, cpu >= 85 else {
            resetCPUStatus()
            return
        }
        if lastCPUStatusSample.map({ time - $0 > maximumGap }) == true { resetCPUStatus() }
        let start = highCPUStart ?? time
        highCPUStart = start
        lastCPUStatusSample = time
        sustainedCPU = time - start >= 60
    }

    private func trackNetworkTotals(_ counters: NetworkCounters?, date: Date, uptime: TimeInterval) {
        let day = Calendar.current.startOfDay(for: date)
        if networkTotals?.day != day {
            networkTotals = DailyNetworkTotals(day: day)
            totalsBaseline = nil
            lastTotalsSave = nil
        }
        if let counters, let baseline = totalsBaseline, let bytes = counters.bytes(since: baseline),
           var totals = networkTotals {
            let received = totals.received.addingReportingOverflow(bytes.received)
            let sent = totals.sent.addingReportingOverflow(bytes.sent)
            totals.received = received.overflow ? .max : received.partialValue
            totals.sent = sent.overflow ? .max : sent.partialValue
            networkTotals = totals
        }
        totalsBaseline = counters
        if lastTotalsSave.map({ uptime - $0 >= 30 }) ?? true {
            saveNetworkTotals()
            lastTotalsSave = uptime
        }
    }

    private func saveNetworkTotals() {
        guard preferences.dashboard.networkTotals, let networkTotals,
              let data = try? JSONEncoder().encode(networkTotals) else { return }
        defaults?.set(data, forKey: Self.networkTotalsKey)
    }

    private func configureWeather() {
        weatherTimer?.invalidate()
        weatherTimer = nil
        guard !sleeping, automaticWeatherAllowed, preferences.weather else {
            weatherTask?.cancel()
            weatherTask = nil
            refreshingWeather = false
            return
        }
        refreshWeather()
        guard !preferences.onDemand, preferences.location != nil else { return }
        let next = Timer(timeInterval: 900, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshWeather() }
        }
        next.tolerance = 90
        RunLoop.main.add(next, forMode: .common)
        weatherTimer = next
    }

    func refreshWeather(force: Bool = false) {
        guard !sleeping, preferences.weather, force || automaticWeatherAllowed else { return }
        if preferences.automaticLocation { locationService.request() }
        guard let location = preferences.location, weatherTask == nil else { return }
        if !force, let weather, weather.locationID == location.id, Date().timeIntervalSince(weather.fetchedAt) < 900 { return }
        refreshingWeather = true
        weatherError = nil
        weatherTask = Task { [weak self] in
            guard !Task.isCancelled else { return }
            do {
                let snapshot = try await WeatherAPI.weather(at: location)
                guard !Task.isCancelled, let self, self.preferences.weather, self.preferences.location?.id == location.id else { return }
                self.weather = snapshot
                if !self.preferences.automaticLocation, let data = try? JSONEncoder().encode(snapshot) {
                    self.defaults?.set(data, forKey: "weather.v1")
                }
            } catch {
                guard !Task.isCancelled, let self else { return }
                self.weatherError = "Weather unavailable. Try refreshing again."
            }
            guard !Task.isCancelled, let self else { return }
            self.refreshingWeather = false
            self.weatherTask = nil
            self.onChange?()
        }
    }

    private func updateSuspension(_ change: () -> Void) {
        let wasSleeping = sleeping
        change()
        guard wasSleeping != sleeping else { return }
        if sleeping {
            manualLocationRequested = false
            pauseMetrics()
        } else if samplingAllowed {
            sample()
        }
        configureTimer()
        configureWeather()
        configureLocation()
    }

    private func pauseMetrics() {
        lastCPU = nil; lastNetwork = nil
        totalsBaseline = nil
        saveNetworkTotals()
        resetCPUStatus()
        cpuHistory.interrupt()
        memoryHistory.interrupt()
        downloadHistory.interrupt()
        uploadHistory.interrupt()
    }

    func prepareForUninstall() {
        updateSuspension { uninstalling = true }
    }

    func resumeAfterFailedUninstall() {
        loginEnabled = SMAppService.mainApp.status == .enabled
        updateSuspension { uninstalling = false }
    }

    func setLogin(_ enabled: Bool) {
        do {
            if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            loginEnabled = SMAppService.mainApp.status == .enabled
            loginError = SMAppService.mainApp.status == .requiresApproval ? "Allow BarLuma in System Settings → General → Login Items." : nil
        } catch {
            loginEnabled = SMAppService.mainApp.status == .enabled
            loginError = "Could not update login setting. Move the app to Applications and try again."
        }
    }
}
