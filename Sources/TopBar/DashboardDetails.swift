import Charts
import SwiftUI

struct DeviceStatusView: View {
    @ObservedObject var model: AppModel

    private var settings: DashboardPreferences { model.preferences.dashboard }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Device status").font(.headline)
            if settings.showsCPUStatus {
                status("CPU", value: cpuStatus, detail: cpuExplanation)
            }
            if settings.showsMemoryStatus {
                status("Memory", value: model.memoryPressure?.rawValue ?? "Unavailable",
                       detail: model.memoryPressure?.explanation ?? "macOS hasn’t provided a memory pressure reading.")
            }
            if settings.showsThermalStatus {
                status("Thermal", value: model.thermalState?.dashboardDescription ?? "Measuring…",
                       detail: model.thermalState?.dashboardExplanation)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 14))
    }

    private var cpuStatus: String {
        guard model.cpu != nil else { return "Measuring…" }
        return model.sustainedCPU ? "Sustained high load" : "No sustained high load"
    }

    private var cpuExplanation: String? {
        guard model.cpu != nil else { return nil }
        return model.sustainedCPU
            ? "CPU use has stayed at or above 85% for at least a minute."
            : "BarLuma flags CPU use of 85% or more when it lasts at least a minute."
    }

    private func status(_ name: String, value: String, detail: String?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("\(name) · \(value)").font(.subheadline.weight(.medium))
            if let detail { Text(detail).font(.caption).foregroundStyle(.secondary) }
        }
        .accessibilityElement(children: .combine)
    }
}

struct HistoryDisclosure: View {
    let title: String
    let history: MetricHistory
    var upload: MetricHistory? = nil

    var body: some View {
        DisclosureGroup(title) {
            if history.points.isEmpty && upload?.points.isEmpty != false {
                Text("Waiting for samples…").foregroundStyle(.secondary)
            } else {
                chart
                if upload != nil {
                    Text("Mint: download · Blue: upload · Mbps").foregroundStyle(.secondary)
                } else {
                    Text("Utilization (%)").foregroundStyle(.secondary)
                }
            }
        }.font(.caption)
    }

    private var chart: some View {
        let now = Date()
        let peak = (history.points + (upload?.points ?? [])).map(\.value).max() ?? 0
        return Chart {
            marks(history, name: upload == nil ? title : "Download", color: .mint)
            if let upload { marks(upload, name: "Upload", color: .blue) }
        }
        .chartXScale(domain: now.addingTimeInterval(-MetricHistory.duration)...now)
        .chartYScale(domain: 0...(upload == nil ? 100 : max(1, peak * 1.05)))
        .chartXAxis {
            AxisMarks(values: [now.addingTimeInterval(-MetricHistory.duration), now]) { _ in
                AxisValueLabel(format: .dateTime.hour().minute())
            }
        }
        .frame(height: 95)
        .accessibilityLabel(title)
    }

    @ChartContentBuilder
    private func marks(_ history: MetricHistory, name: String, color: Color) -> some ChartContent {
        ForEach(history.points) { point in
            LineMark(x: .value("Time", Date(timeIntervalSinceReferenceDate: point.time)),
                     y: .value("Reading", point.value),
                     series: .value("Series", "\(name)-\(point.segment)"))
                .foregroundStyle(color)
        }
        if let point = history.points.last {
            PointMark(x: .value("Time", Date(timeIntervalSinceReferenceDate: point.time)),
                      y: .value("Reading", point.value))
                .foregroundStyle(color)
        }
    }
}
