import Charts
import SwiftUI

@MainActor
struct MonitorPanelPicker: View {
    @Bindable var settings: AppSettings
    let colors: ChromeColors

    var body: some View {
        ChromeIconMenu(title: "Choose Monitor Panels", icon: .settings2, colors: colors) {
            ForEach(MonitorPanel.allCases, id: \.self) { panel in
                Toggle(panel.title, isOn: Binding(
                    get: { settings.monitorPanels.contains(panel) },
                    set: { enabled in
                        if enabled {
                            settings.monitorPanels.insert(panel)
                        } else {
                            settings.monitorPanels.remove(panel)
                        }
                        settings.save()
                    }
                ))
            }
        }
    }
}

@MainActor
struct SystemMonitor: View {
    let session: NativeSshSession
    let panels: Set<MonitorPanel>
    let colors: ChromeColors

    @State private var overview = MonitorPoll<SystemStats?>(nil)
    @State private var processes = MonitorPoll<[MonitorProcess]>([])
    @State private var disks = MonitorPoll<[DiskInfo]>([])
    @State private var gpu = MonitorPoll(GpuReadings())
    @State private var network = MonitorPoll(MonitorHistory<[NetworkBandwidth]>())
    @State private var latency = MonitorPoll(MonitorHistory<Double>())
    @State private var processSort = MonitorProcessSort.cpu
    @State private var selectedGPU: UInt32?
    @State private var selectedInterface: String?

    private struct GpuReadings {
        var detection: GpuDetectionResult?
        var history = MonitorHistory<[GpuStats]>()
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                overviewPanel
                processesPanel
                diskPanel
                gpuPanel
                networkPanel
                latencyPanel
            }
            .font(Typography.Token.secondary.font)
            .padding(.horizontal, 16)
        }
        .overlay {
            if panels.isEmpty {
                RightPanelPlaceholder(symbol: "slider.horizontal.3", text: "Choose a panel to view system metrics.",
                                      colors: colors)
            }
        }
    }

    private var overviewPanel: some View {
        let active = panels.contains(.overview)
        return Group {
            if active {
                section(.overview, poll: overview) {
                    if let stats = overview.value {
                        usage("CPU", stats.cpuPercent)
                        usage("Memory", percent(stats.memory), detail: capacity(stats.memory))
                        if stats.swap.total > 0 {
                            usage("Swap", percent(stats.swap), detail: capacity(stats.swap))
                        }
                    }
                }
            }
        }
        .task(id: active) {
            await overview.run(active: active, panel: .overview) {
                try await session.monitorOverview()
            }
        }
    }

    private var processesPanel: some View {
        let active = panels.contains(.processes)
        let sort = processSort
        return Group {
            if active {
                section(.processes, poll: processes) {
                    if processes.value.isEmpty {
                        message("No processes reported.")
                    } else {
                        processRow(Text("PID"), sortButton("CPU", .cpu), sortButton("Mem", .memory),
                                   command: Text("Command"))
                            .foregroundStyle(colors.muted)
                        ForEach(processes.value, id: \.pid) { process in
                            processRow(Text(process.pid.formatted(.number.grouping(.never))),
                                       reading(process.cpuPercent), reading(process.memoryPercent),
                                       command: Text(process.command)
                                    .fontDesign(.monospaced)
                                    .help("\(process.user) · \(process.command)"))
                        }
                    }
                }
            }
        }
        .task(id: ProcessPollKey(active: active, sort: sort)) {
            await processes.run(active: active, panel: .processes) {
                try await session.monitorProcesses(sort: sort)
            }
        }
    }

    private struct ProcessPollKey: Equatable {
        let active: Bool
        let sort: MonitorProcessSort
    }

    private func sortButton(_ label: String, _ sort: MonitorProcessSort) -> some View {
        let active = processSort == sort
        let title = "Sort processes by " + (sort == .cpu ? "CPU" : "memory")
        return Button { processSort = sort } label: {
            HStack(spacing: 3) {
                Text(label)
                if active { ChromeIcon.down.view(size: 8) }
            }
            .foregroundStyle(active ? colors.foreground : colors.muted)
            .frame(maxWidth: .infinity, alignment: .trailing)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityAddTraits(active ? .isSelected : [])
        .help(title)
    }

    private func processRow(_ pid: Text, _ cpu: some View, _ memory: some View, command: some View) -> some View {
        HStack(spacing: 6) {
            pid.frame(width: 42, alignment: .leading)
            cpu.frame(width: 40, alignment: .trailing)
            memory.frame(width: 38, alignment: .trailing)
            command.frame(maxWidth: .infinity, alignment: .leading)
        }
        .lineLimit(1)
        .monospacedDigit()
    }

    private var diskPanel: some View {
        let active = panels.contains(.disk)
        return Group {
            if active {
                section(.disk, poll: disks) {
                    if disks.value.isEmpty { message("No filesystems reported.") }
                    ForEach(disks.value, id: \.path) { disk in
                        usage(disk.path, Double(disk.usage), detail: "\(disk.used) / \(disk.total)")
                            .help("\(disk.filesystem) · \(disk.available) available")
                    }
                }
            }
        }
        .task(id: active) {
            await disks.run(active: active, panel: .disk) { try await session.monitorDisks() }
        }
    }

    private var gpuPanel: some View {
        let active = panels.contains(.gpu)
        return Group {
            if active {
                section(.gpu, poll: gpu, tools: {
                    if let detection = gpu.value.detection, detection.gpus.count > 1 {
                        PanelValueMenu(label: "GPU", value: selectedGPU.map { "GPU \($0)" } ?? "All GPUs",
                                       colors: colors) {
                            Picker("GPU", selection: $selectedGPU) {
                                Text("All GPUs").tag(nil as UInt32?)
                                ForEach(detection.gpus, id: \.index) { info in
                                    Text("GPU \(info.index)").tag(Optional(info.index))
                                }
                            }
                        }
                    }
                }) {
                    if let detection = gpu.value.detection, detection.available {
                        gpuReadings(detection)
                    } else {
                        message("No supported GPU detected.")
                    }
                }
            }
        }
        .task(id: active) {
            await gpu.run(active: active, every: MonitorPanel.gpu.interval, fetch: {
                let detection: GpuDetectionResult
                if let cached = gpu.value.detection {
                    detection = cached
                } else {
                    detection = try await session.monitorDetectGpu()
                }
                try Task.checkCancellation()
                let stats = detection.available ? try await session.monitorGpuStats() : []
                return (detection, stats)
            }) { readings, sample in
                readings.detection = sample.0
                if sample.0.available { readings.history.append(sample.1) }
                return sample.0.available
            }
        }
    }

    @ViewBuilder
    private func gpuReadings(_ detection: GpuDetectionResult) -> some View {
        let history = gpu.value.history.samples
        let devices = (history.last?.value ?? []).filter { selectedGPU == nil || $0.index == selectedGPU }
        if devices.isEmpty { message("No GPU metrics reported.") }
        ForEach(devices, id: \.index) { device in
            VStack(alignment: .leading, spacing: 6) {
                Text("GPU \(device.index) · \(device.name)")
                    .font(Typography.Token.secondarySemibold.font)
                    .lineLimit(1)
                    .help(device.name)
                if let info = detection.gpus.first(where: { $0.index == device.index }) {
                    let versions = [info.driverVersion.map { "Driver \($0)" }, info.cudaVersion.map { "CUDA \($0)" }]
                        .compactMap { $0 }
                    if !versions.isEmpty { message(versions.joined(separator: " · ")) }
                }
                usage("Utilization", device.utilization)
                usage("VRAM", device.memoryPercent,
                      detail: "\(device.memoryUsed.formatted()) / \(device.memoryTotal.formatted()) MiB")
                if let temperature = device.temperature, temperature.isFinite {
                    metric("Temperature", temperature.formatted(.number.precision(.fractionLength(0))) + " °C",
                           tint: color(MonitorSeverity(temperature, temperature: true)))
                }
                if let watts = device.powerDraw, watts.isFinite {
                    let limit = device.powerLimit.flatMap { $0.isFinite ? $0 : nil }
                        .map { " / " + $0.formatted(.number.precision(.fractionLength(0))) } ?? ""
                    metric("Power", watts.formatted(.number.precision(.fractionLength(0))) + limit + " W")
                }
                if let fan = device.fanSpeed { metric("Fan", percentText(fan)) }
                if let encoder = device.encoderUtil { usage("Encoder", encoder) }
                if let decoder = device.decoderUtil { usage("Decoder", decoder) }
            }
            if device.index != devices.last?.index { Divider() }
        }

        let series: [MonitorTrend.Series] = if devices.count == 1, let index = devices.first?.index {
            [gpuSeries("Utilization", index: index, tint: primary, metric: \.utilization),
             gpuSeries("VRAM", index: index, tint: .teal, metric: \.memoryPercent)]
        } else {
            devices.enumerated().map { offset, device in
                gpuSeries("GPU \(device.index)", index: device.index,
                          tint: chartColors[offset % chartColors.count], metric: \.utilization)
            }
        }
        if !series.isEmpty { MonitorTrend(series: series, unit: "%", maximum: 100, colors: colors) }
    }

    private func gpuSeries(_ label: String, index: UInt32, tint: Color,
                           metric: KeyPath<GpuStats, Double>) -> MonitorTrend.Series {
        MonitorTrend.Series(label: label, tint: tint, points: gpu.value.history.samples.compactMap { sample in
            sample.value.first(where: { $0.index == index }).map {
                MonitorTrend.Point(time: sample.time, value: $0[keyPath: metric])
            }
        })
    }

    private var networkPanel: some View {
        let active = panels.contains(.network)
        return Group {
            if active {
                let interfaces = (network.value.samples.last?.value ?? []).map(\.interface).sorted()
                section(.network, poll: network, tools: {
                    if !interfaces.isEmpty {
                        PanelValueMenu(label: "Interface", value: selectedInterface ?? "All Interfaces", colors: colors) {
                            Picker("Interface", selection: $selectedInterface) {
                                Text("All Interfaces").tag(nil as String?)
                                ForEach(interfaces, id: \.self) { name in
                                    Text(name).tag(Optional(name))
                                }
                            }
                        }
                    }
                }) { networkReadings(interfaces) }
            }
        }
        .task(id: active) {
            await network.run(active: active, every: MonitorPanel.network.interval, fetch: {
                try await session.monitorBandwidth()
            }) { history, bandwidth in
                history.append(bandwidth)
                return true
            }
        }
    }

    private func networkReadings(_ interfaces: [String]) -> some View {
        let selection = interfaces.first { $0 == selectedInterface }
        let download = networkSeries("Download", tint: primary, interface: selection, metric: \.rxBytesPerSec)
        let upload = networkSeries("Upload", tint: .teal, interface: selection, metric: \.txBytesPerSec)
        return Group {
            if interfaces.isEmpty {
                message("No network interfaces reported.")
            } else {
                metric(download.label, rate(download.points.last?.value), tint: download.tint)
                metric(upload.label, rate(upload.points.last?.value), tint: upload.tint)
                MonitorTrend(series: [download, upload], unit: "B/s", colors: colors)
            }
        }
        .onChange(of: interfaces) { _, names in
            if let selectedInterface, !names.contains(selectedInterface) { self.selectedInterface = nil }
        }
    }

    private func networkSeries(_ label: String, tint: Color, interface: String?,
                               metric: KeyPath<NetworkBandwidth, Double>) -> MonitorTrend.Series {
        let points = network.value.samples.compactMap { sample -> MonitorTrend.Point? in
            let rows = sample.value.filter { interface == nil || $0.interface == interface }
            guard !rows.isEmpty else { return nil }
            return MonitorTrend.Point(time: sample.time, value: rows.reduce(0) { $0 + $1[keyPath: metric] })
        }
        return MonitorTrend.Series(label: label, tint: tint, points: points)
    }

    private var latencyPanel: some View {
        let active = panels.contains(.latency)
        return Group {
            if active {
                section(.latency, poll: latency) {
                    let points = latency.value.samples.map { MonitorTrend.Point(time: $0.time, value: $0.value) }
                    if let latest = points.last {
                        metric("Round Trip", latest.value.formatted(.number.precision(.fractionLength(1))) + " ms")
                        MonitorTrend(series: [.init(label: "Round Trip", tint: primary, points: points)],
                                     unit: "ms", colors: colors)
                    }
                }
            }
        }
        .task(id: active) {
            await latency.run(active: active, every: MonitorPanel.latency.interval, fetch: {
                try await session.monitorLatency()
            }) { history, sample in
                history.append(sample)
                return true
            }
        }
    }

    private func section<Value, Tools: View, Content: View>(
        _ panel: MonitorPanel, poll: MonitorPoll<Value>,
        @ViewBuilder tools: () -> Tools = { EmptyView() },
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 7) {
                Image(systemName: panel.symbol)
                    .foregroundStyle(colors.muted)
                    .frame(width: 15)
                    .accessibilityHidden(true)
                Text(panel.title)
                    .font(Typography.Token.bodySemibold.font)
                    .fixedSize()
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                tools()
            }
            .font(Typography.Token.body.font)
            .frame(height: 24)
            VStack(alignment: .leading, spacing: panel == .processes ? 7 : 12) {
                if poll.hasSample {
                    content()
                } else if poll.error == nil {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        message("Sampling…")
                    }
                }
                if let error = poll.error {
                    Text(error)
                        .foregroundStyle(Color(nsColor: colors.destructive))
                        .textSelection(.enabled)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.top, 12)
        .padding(.bottom, 18)
        .background(alignment: .top) {
            if panel != MonitorPanel.allCases.first(where: panels.contains) {
                Rectangle().fill(colors.hairline).frame(height: 1)
            }
        }
    }

    private func message(_ label: String) -> some View {
        Text(label).foregroundStyle(colors.muted)
    }

    private var primary: Color { Color(nsColor: colors.primary) }
    private var chartColors: [Color] { [primary, .teal, .purple, .orange, .blue] }

    private func color(_ severity: MonitorSeverity) -> Color {
        switch severity {
        case .normal: colors.foreground
        case .warning: Color(nsColor: .systemOrange)
        case .critical: Color(nsColor: colors.destructive)
        }
    }

    private func usage(_ label: String, _ value: Double, detail: String? = nil) -> some View {
        let severity = MonitorSeverity(value)
        let fraction = value.isFinite ? min(100, max(0, value)) / 100 : 0
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(label).font(Typography.Token.dense.font).lineLimit(1).truncationMode(.middle).help(label)
                Spacer(minLength: 4)
                if let detail {
                    Text(detail).monospacedDigit().foregroundStyle(colors.muted).lineLimit(1).help(detail)
                }
                Text(percentText(value, digits: 1))
                    .font(Typography.Token.bodyMedium.font)
                    .monospacedDigit()
                    .foregroundStyle(color(severity))
                    .fixedSize()
            }
            GeometryReader { geometry in
                Capsule().fill(colors.increaseContrast ? colors.hairline : colors.foreground.opacity(0.10))
                    .overlay(alignment: .leading) {
                        Capsule().fill(severity == .normal ? primary : color(severity))
                            .frame(width: geometry.size.width * fraction)
                    }
            }
            .frame(height: 4)
            .accessibilityHidden(true)
        }
        .accessibilityElement(children: .combine)
    }

    private func reading(_ value: Double, digits: Int = 0) -> Text {
        Text(percentText(value, digits: digits))
            .font(Typography.Token.secondaryMedium.font)
            .monospacedDigit()
            .foregroundColor(color(MonitorSeverity(value)))
    }

    private func metric(_ label: String, _ value: String, tint: Color? = nil) -> some View {
        HStack {
            Text(label).foregroundStyle(colors.muted)
            Spacer()
            Text(value).monospacedDigit().foregroundStyle(tint ?? colors.foreground)
        }
    }

    private func percentText(_ value: Double, digits: Int = 0) -> String {
        guard value.isFinite else { return "—" }
        return (value / 100).formatted(.percent.precision(.fractionLength(digits)))
    }

    private func percent(_ stats: MemoryStats) -> Double {
        stats.total > 0 ? 100 * Double(stats.used) / Double(stats.total) : 0
    }

    private func capacity(_ stats: MemoryStats) -> String {
        if stats.total < 1024 { return "\(stats.used.formatted()) / \(stats.total.formatted()) MiB" }
        let format = FloatingPointFormatStyle<Double>.number.precision(.fractionLength(1))
        return "\((Double(stats.used) / 1024).formatted(format)) / \((Double(stats.total) / 1024).formatted(format)) GiB"
    }

    private func rate(_ value: Double?) -> String {
        guard let value, value.isFinite else { return "—" }
        let bytes = value >= Double(Int64.max) ? Int64.max : Int64(max(0, value))
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .binary) + "/s"
    }
}

private extension MonitorPanel {
    var symbol: String {
        switch self {
        case .overview: "waveform.path.ecg"
        case .processes: "list.bullet"
        case .disk: "internaldrive"
        case .gpu: "cpu"
        case .network: "network"
        case .latency: "timer"
        }
    }
}

private struct MonitorTrend: View {
    struct Point: Identifiable {
        let time: Date
        let value: Double
        var id: Date { time }
    }

    struct Series: Identifiable {
        let label: String
        let tint: Color
        let points: [Point]
        var id: String { label }
    }

    let series: [Series]
    let unit: String
    var maximum: Double?
    let colors: ChromeColors

    var body: some View {
        let upper = maximum ?? max(1, (series.flatMap(\.points).map(\.value).filter(\.isFinite).max() ?? 0) * 1.1)
        Chart(series) { line in
            ForEach(line.points.filter { $0.value.isFinite }) { point in
                LineMark(x: .value("Time", point.time), y: .value(unit, point.value),
                         series: .value("Metric", line.label))
                    .foregroundStyle(line.tint)
                    .accessibilityLabel(line.label)
                if line.points.count == 1 {
                    PointMark(x: .value("Time", point.time), y: .value(unit, point.value))
                        .foregroundStyle(line.tint)
                        .accessibilityHidden(true)
                }
            }
        }
        .chartYScale(domain: 0...upper)
        .chartYAxis {
            AxisMarks(position: .leading, values: .automatic(desiredCount: 3)) { anchor in
                AxisGridLine().foregroundStyle(colors.hairline)
                AxisValueLabel {
                    if let number = anchor.as(Double.self) {
                        let scaled = unit == "B/s" ? number / 1024 : number
                        let suffix = unit == "B/s" ? " KiB/s" : " " + unit
                        Text(scaled.formatted(.number.precision(.fractionLength(0...1))) + suffix)
                    }
                }
            }
        }
        .chartXAxis {
            AxisMarks(values: .automatic(desiredCount: 3)) {
                AxisValueLabel(format: .dateTime.minute().second())
            }
        }
        .frame(height: 84)

        if series.count > 1, unit == "%" {
            HStack(spacing: 7) {
                ForEach(series) { line in
                    Text(line.label).foregroundStyle(line.tint).lineLimit(1)
                }
            }
        }
    }
}
