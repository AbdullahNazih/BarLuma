import Foundation

struct DashboardPreferences: Codable {
    var summary = true
    var cpuStatus = true
    var memoryStatus = true
    var thermalStatus = true
    var memoryDetails = true
    var thermalDetails = true
    var networkTotals = true
    var cpuHistory = true
    var memoryHistory = true
    var networkHistory = true

    var showsSummary: Bool { summary && (cpuStatus || memoryStatus || thermalStatus) }
    var showsCPUStatus: Bool { summary && cpuStatus }
    var showsMemoryStatus: Bool { summary && memoryStatus }
    var showsThermalStatus: Bool { summary && thermalStatus }
}

struct MetricHistory {
    static let duration: TimeInterval = 3600

    struct Point: Identifiable {
        let time: TimeInterval
        let value: Double
        let segment: Int
        var id: TimeInterval { time }
    }

    private(set) var points: [Point] = []
    private var segment = 0
    private var interrupted = false

    mutating func record(_ value: Double?, at time: TimeInterval, maximumGap: TimeInterval) {
        // A manual clock adjustment can move timestamps backwards.
        if let last = points.last, time <= last.time {
            points.removeAll()
            interrupt()
        }
        points.removeAll { $0.time < time - Self.duration }
        guard let value else {
            interrupt()
            return
        }
        if interrupted || points.last.map({ time - $0.time > maximumGap }) == true { segment += 1 }
        interrupted = false
        points.append(Point(time: time, value: value, segment: segment))
    }

    mutating func interrupt() { interrupted = true }
}

struct DailyNetworkTotals: Codable {
    let day: Date
    var received: UInt64 = 0
    var sent: UInt64 = 0
}

enum MemoryPressure: String {
    case normal = "Normal"
    case elevated = "Elevated"
    case critical = "Critical"

    var explanation: String {
        switch self {
        case .normal: return "macOS is managing the current memory load."
        case .elevated: return "If the Mac feels slow, review memory use in Activity Monitor."
        case .critical: return "Review memory use in Activity Monitor and close apps you can spare."
        }
    }
}

extension ProcessInfo.ThermalState {
    var dashboardDescription: String {
        switch self {
        case .nominal: return "Normal"
        case .fair: return "Elevated"
        case .serious: return "High"
        case .critical: return "Critical"
        @unknown default: return "Unavailable"
        }
    }

    var dashboardExplanation: String {
        switch self {
        case .nominal: return "macOS reports normal thermal conditions."
        case .fair: return "macOS reports increased heat."
        case .serious, .critical: return "Heat may affect performance. Reduce heavy workloads and check airflow."
        @unknown default: return "macOS did not report a recognized thermal status."
        }
    }
}
