import AppKit
import Security

/// Explicit, non-interactive CI smoke test. Never runs during ordinary launches.
@MainActor
enum SecurityDiagnostics {
    static func run(arguments: [String]) -> Int32 {
        var code: SecCode?
        var info: CFDictionary?
        let hasCode = SecCodeCopySelf([], &code) == errSecSuccess
        var staticCode: SecStaticCode?
        if let code { _ = SecCodeCopyStaticCode(code, [], &staticCode) }
        if let staticCode { _ = SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info) }
        let entitlements = (info as? [String: Any])?[kSecCodeInfoEntitlementsDict as String] as? [String: Any]
        var results = ["sandbox": hasCode && entitlements?["com.apple.security.app-sandbox"] as? Bool == true,
                       "cpu": SystemMetrics.cpu() != nil, "memory": SystemMetrics.memory() != nil]
        if arguments.contains("--require-dashboard-readings") {
            results["memoryPressure"] = SystemMetrics.memoryPressure() != nil
            results["swap"] = SystemMetrics.swapUsed() != nil
        }
        if arguments.contains("--require-idle-policy") {
            results.merge(idlePolicyChecks()) { _, value in value }
        }
        if arguments.contains("--require-network") { results["network"] = SystemMetrics.network() != nil }
        if let index = arguments.firstIndex(of: "--deny-read"), arguments.indices.contains(index + 1) {
            do {
                _ = try Data(contentsOf: URL(fileURLWithPath: arguments[index + 1]))
                results["outsideFileDenied"] = false
            } catch { results["outsideFileDenied"] = true }
        }
        if let data = try? JSONSerialization.data(withJSONObject: results, options: [.sortedKeys]),
           let text = String(data: data, encoding: .utf8) { print(text) }
        return results.values.allSatisfy { $0 } ? 0 : 1
    }

    private static func idlePolicyChecks() -> [String: Bool] {
        let model = AppModel(defaults: nil)
        let startsPaused = model.menuReadingsPaused && !model.hasBackgroundWork && model.memory == nil

        // Use a fixed, synthetic city. The queued weather task is cancelled before
        // yielding to the run loop, so this check neither requests location nor uses the network.
        var preferences = model.preferences
        preferences.automaticLocation = false
        preferences.location = WeatherLocation(id: 1, name: "CI test city", latitude: 0, longitude: 0, country: nil, admin1: nil)
        model.preferences = preferences
        let savedCityStaysIdle = !model.hasBackgroundWork
        model.setDashboardVisible(true)
        let opensWithReadings = !model.menuReadingsPaused && model.isSamplingMetrics &&
            model.memory != nil && model.refreshingWeather
        model.setDashboardVisible(false)
        let closesWithoutWork = model.menuReadingsPaused && !model.hasBackgroundWork && !model.refreshingWeather

        var updatesWhileIdle = 0
        model.onChange = { updatesWhileIdle += 1 }
        RunLoop.main.run(until: Date().addingTimeInterval(model.effectiveInterval * 1.3 + 0.5))
        let staysIdle = updatesWhileIdle == 0 && !model.hasBackgroundWork && model.weather == nil
        model.onChange = nil

        preferences = model.preferences
        preferences.weather = false
        preferences.onDemand = false
        model.preferences = preferences
        let liveModeWorks = model.isSamplingMetrics && !model.menuReadingsPaused
        model.preferences.onDemand = true
        let stopsAfterLiveMode = !model.hasBackgroundWork

        let workspace = NSWorkspace.shared.notificationCenter
        model.setDashboardVisible(true)
        let energyInterval = model.effectiveInterval >= 10
        workspace.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
        let stopsDuringDisplaySleep = !model.hasBackgroundWork
        workspace.post(name: NSWorkspace.willSleepNotification, object: nil)
        workspace.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
        let staysPausedDuringSystemSleep = !model.hasBackgroundWork
        workspace.post(name: NSWorkspace.didWakeNotification, object: nil)
        let resumesAfterWake = model.isSamplingMetrics
        model.setDashboardVisible(false)

        return [
            "idleAtLaunch": startsPaused && savedCityStaysIdle,
            "dashboardStartsSampling": opensWithReadings,
            "dashboardStopsSamplingAndWeather": closesWithoutWork && staysIdle,
            "liveModeCanBeDisabled": liveModeWorks && stopsAfterLiveMode,
            "onDemandCadence": energyInterval,
            "sleepStopsSampling": stopsDuringDisplaySleep && staysPausedDuringSystemSleep && resumesAfterWake
        ]
    }

}
