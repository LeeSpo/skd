import SwiftUI
import UniformTypeIdentifiers

@MainActor
struct LogMonitor: View {
    @Bindable var model: LogMonitorModel
    let session: NativeSshSession
    let colors: ChromeColors

    @State private var isAddingPath = false
    @State private var customPath = ""
    @FocusState private var pathFocused: Bool
    @State private var exporting = false
    @State private var exportDocument: LogTextDocument?
    @State private var exportName = "log"
    @State private var exportError: String?
    @State private var scrollPhase: ScrollPhase = .idle

    var body: some View {
        let request = model.readRequest
        let query = LogSearch(model.search, regex: model.useRegex)
        let lines = model.visibleLines(matching: query)
        let allLines = model.snapshot?.lines ?? []
        let counts = Dictionary(grouping: allLines, by: \.level).mapValues(\.count)

        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                sourceMenu
                if isAddingPath { pathEntry }
                controls
                searchField
                filters(counts)
                if query.invalidRegex {
                    Text("Invalid regex. Using literal search.")
                        .foregroundStyle(colors.muted)
                }
                if let error = exportError ?? model.readError ?? model.discoveryError {
                    Text(error)
                        .foregroundStyle(Color(nsColor: colors.destructive))
                        .lineLimit(3)
                        .textSelection(.enabled)
                        .help(error)
                }
            }
            .padding(8)
            .background(colors.panelToolbar)
            Divider()
            logContent(lines, query: query)
            Divider()
            HStack {
                Text(lines.count == allLines.count
                     ? "\(allLines.count) lines"
                     : "\(lines.count) of \(allLines.count) lines")
                    .monospacedDigit()
                Spacer(minLength: 0)
                if model.liveTail { Label("Live", systemImage: "circle.fill").labelStyle(.titleAndIcon) }
            }
            .foregroundStyle(colors.muted)
            .padding(.horizontal, 8)
            .frame(height: 25)
            .background(colors.panelToolbar)
        }
        .font(Typography.Token.secondary.font)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: model.discoveryRevision) {
            await model.discover { try await session.monitorLogSources() }
        }
        .task(id: request) {
            guard let request else { return }
            await model.read(request) { input in
                try await session.monitorReadLog(kind: input.kind, path: input.path, lines: input.lineCount)
            }
        }
        .fileExporter(isPresented: $exporting, document: exportDocument, contentType: LogTextDocument.contentType,
                      defaultFilename: exportName) { result in
            exportDocument = nil
            if case .failure(let error) = result { exportError = error.localizedDescription }
        }
    }

    private var sourceMenu: some View {
        let sources = model.sources
        return HStack(spacing: 5) {
            Menu {
                sourceSection("Log Files", sources.filter { $0.kind == .file && $0.category != "custom" })
                sourceSection("Services (journalctl)", sources.filter { $0.kind == .journal })
                sourceSection("Docker Containers", sources.filter { $0.kind == .docker })
                sourceSection("Custom Paths", sources.filter { $0.category == "custom" })
                if !sources.isEmpty { Divider() }
                Button("Add Log Path…") {
                    isAddingPath = true
                    pathFocused = true
                }
                Button("Discover Sources", action: model.rediscover).disabled(model.isDiscovering)
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "doc.text")
                    Text(model.selectedSource?.name ?? "Choose Log Source")
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .accessibilityLabel("Log Source")
            .accessibilityValue(model.selectedSource?.name ?? "None")
            .help(model.selectedSource?.path ?? "Choose Log Source")
            if model.isDiscovering || model.isReading { ProgressView().controlSize(.small) }
        }
    }

    @ViewBuilder
    private func sourceSection(_ title: String, _ sources: [LogSource]) -> some View {
        if !sources.isEmpty {
            Section(title) {
                ForEach(sources, id: \.id) { source in
                    Button {
                        model.select(source)
                    } label: {
                        let label = source.sizeHuman.map { "\(source.name) · \($0)" } ?? source.name
                        if model.selectedSource?.id == source.id {
                            Label(label, systemImage: "checkmark")
                        } else {
                            Text(label)
                        }
                    }
                    .help(source.path)
                }
            }
        }
    }

    private var pathEntry: some View {
        HStack(spacing: 5) {
            TextField("Remote log path", text: $customPath)
                .focused($pathFocused)
                .onSubmit(addCustomPath)
            Button("Open", action: addCustomPath)
                .disabled(normalizedPath.isEmpty)
            Button {
                isAddingPath = false
            } label: {
                Image(systemName: "xmark")
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Cancel Adding Log Path")
        }
    }

    private var normalizedPath: String { customPath.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func addCustomPath() {
        guard !normalizedPath.isEmpty else { return }
        model.openFile(normalizedPath)
        customPath = ""
        isAddingPath = false
    }

    private var controls: some View {
        HStack(spacing: 4) {
            iconButton("Refresh Log", "arrow.clockwise", action: model.refresh)
                .disabled(model.selectedSource == nil || model.isReading)
            iconButton(model.liveTail ? "Pause Live Tail" : "Start Live Tail",
                       model.liveTail ? "pause.fill" : "play.fill", selected: model.liveTail) {
                model.liveTail.toggle()
            }
            .disabled(model.selectedSource == nil)
            Menu("\(model.refreshSeconds)s") {
                Picker("Live Tail Interval", selection: $model.refreshSeconds) {
                    ForEach(LogMonitorModel.refreshIntervals, id: \.self) { value in
                        Text("\(value)s").tag(value)
                    }
                }
            }
            .fixedSize()
            .accessibilityLabel("Live Tail Interval")
            .help("Live Tail Interval")
            Spacer(minLength: 0)
            iconButton("Follow Latest", "arrow.down.to.line", selected: model.followLatest) {
                model.followLatest.toggle()
            }
            iconButton("Export Log", "square.and.arrow.down", action: beginExport)
                .disabled(model.snapshot?.output.isEmpty != false)
        }
    }

    private var searchField: some View {
        HStack(spacing: 4) {
            TextField("Search logs", text: $model.search)
                .accessibilityLabel("Search Logs")
            Button {
                model.useRegex.toggle()
            } label: {
                Text(".*").font(Typography.Token.bodyMonoSemibold.font)
            }
            .buttonStyle(ChromeButtonStyle(colors: colors, box: 23, selected: model.useRegex))
            .accessibilityLabel("Regular Expression")
            .accessibilityAddTraits(model.useRegex ? .isSelected : [])
            .help("Regular Expression")
        }
    }

    private func filters(_ counts: [LogLevel: Int]) -> some View {
        HStack(spacing: 3) {
            ForEach(LogMonitorModel.levels, id: \.self) { level in
                let selected = model.levels.contains(level)
                let count = counts[level, default: 0]
                Button {
                    if selected { model.levels.remove(level) } else { model.levels.insert(level) }
                } label: {
                    Text(String(level.label.prefix(1)))
                        .font(Typography.Token.secondarySemibold.font)
                        .foregroundStyle(tint(for: level))
                }
                .buttonStyle(ChromeButtonStyle(colors: colors, box: 20, selected: selected))
                .accessibilityLabel("\(level.label), \(count) lines")
                .accessibilityAddTraits(selected ? .isSelected : [])
                .help("\(level.label) (\(count))")
            }
            Spacer(minLength: 0)
            Menu("\(model.lineCount) lines") {
                Picker("Tail Lines", selection: $model.lineCount) {
                    ForEach(LogMonitorModel.lineCounts, id: \.self) { value in
                        Text("\(value) lines").tag(value)
                    }
                }
            }
            .fixedSize()
            .accessibilityLabel("Tail Lines")
        }
    }

    private enum ScrollEnd: Hashable { case latest }

    @ViewBuilder
    private func logContent(_ lines: [LogLine], query: LogSearch) -> some View {
        if lines.isEmpty {
            let message = if model.selectedSource == nil {
                model.isDiscovering ? "Discovering log sources…" : "Choose a source or add a log path."
            } else if model.isReading && model.snapshot == nil {
                "Loading log…"
            } else if model.snapshot?.lines.isEmpty == false {
                "No matching log lines."
            } else if model.readError == nil {
                "No log lines to display."
            } else {
                "Log unavailable."
            }
            Text(message)
                .foregroundStyle(colors.muted)
                .multilineTextAlignment(.center)
                .padding(12)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollViewReader { scroll in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(lines, id: \.lineNumber) { line in logRow(line, query: query) }
                        Color.clear.frame(height: 1).id(ScrollEnd.latest)
                    }
                    .textSelection(.enabled)
                }
                .defaultScrollAnchor(model.followLatest ? .bottom : .top, for: .initialOffset)
                .onScrollPhaseChange { _, phase in scrollPhase = phase }
                .onScrollGeometryChange(for: ScrollPosition.self) { geometry in
                    ScrollPosition(offset: geometry.contentOffset.y,
                                   remaining: geometry.contentSize.height - geometry.visibleRect.maxY)
                } action: { old, new in
                    guard scrollPhase == .interacting || scrollPhase == .decelerating else { return }
                    if new.remaining <= 8 {
                        model.followLatest = true
                    } else if new.offset < old.offset - 1 {
                        model.followLatest = false
                    }
                }
                .onChange(of: model.contentRevision, initial: true) {
                    if model.followLatest { scroll.scrollTo(ScrollEnd.latest, anchor: .bottom) }
                }
                .onChange(of: model.followLatest) {
                    if model.followLatest { scroll.scrollTo(ScrollEnd.latest, anchor: .bottom) }
                }
            }
        }
    }

    private struct ScrollPosition: Equatable {
        let offset: CGFloat
        let remaining: CGFloat
    }

    private func logRow(_ line: LogLine, query: LogSearch) -> some View {
        HStack(alignment: .top, spacing: 5) {
            Text(line.lineNumber.formatted(.number.grouping(.never)))
                .foregroundStyle(colors.muted)
                .frame(width: 28, alignment: .trailing)
                .accessibilityLabel("Line \(line.lineNumber)")
            Text(line.level == .unknown ? "·" : String(line.level.label.prefix(1)))
                .font(Typography.Token.secondaryMonoSemibold.font)
                .foregroundStyle(tint(for: line.level))
                .frame(width: 12)
                .accessibilityLabel(line.level.label)
            Text(styled(line, query: query))
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(Typography.Token.secondaryMono.font)
        .padding(.horizontal, 5)
        .padding(.vertical, 2)
        .background(line.lineNumber.isMultiple(of: 2) ? colors.hairline.opacity(0.35) : .clear)
    }

    private func styled(_ line: LogLine, query: LogSearch) -> AttributedString {
        var result = AttributedString(line.raw)
        if let timestamp = line.timestamp, let range = line.raw.range(of: timestamp),
           let indices = Range(range, in: result) {
            result[indices].foregroundColor = colors.muted
        }
        for range in query.ranges(in: line.raw) {
            if let indices = Range(range, in: result) {
                result[indices].backgroundColor = Color.yellow
                result[indices].foregroundColor = Color.black
            }
        }
        return result
    }

    private func tint(for level: LogLevel) -> Color {
        switch level {
        case .error: Color(nsColor: colors.destructive)
        case .warn: Color(nsColor: .systemOrange)
        case .info: Color(nsColor: colors.primary)
        case .debug, .unknown: colors.muted
        case .trace: Color(nsColor: .systemPurple)
        }
    }

    private func iconButton(_ title: String, _ symbol: String, selected: Bool = false,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: symbol) }
            .buttonStyle(ChromeButtonStyle(colors: colors, box: 23, selected: selected))
            .accessibilityLabel(title)
            .accessibilityAddTraits(selected ? .isSelected : [])
            .help(title)
    }

    private func beginExport() {
        guard let snapshot = model.snapshot, !snapshot.output.isEmpty else { return }
        exportError = nil
        exportName = (model.selectedSource?.name ?? "log")
            .replacingOccurrences(of: "/", with: "_")
            + "_"
            + Date.now.ISO8601Format().replacingOccurrences(of: ":", with: "-")
            + ".log"
        exportDocument = LogTextDocument(text: snapshot.output)
        exporting = true
    }
}

private extension LogLevel {
    var label: String {
        switch self {
        case .error: "Error"
        case .warn: "Warning"
        case .info: "Info"
        case .debug: "Debug"
        case .trace: "Trace"
        case .unknown: "Unknown"
        }
    }
}

private struct LogTextDocument: FileDocument {
    static let contentType = UTType(filenameExtension: "log", conformingTo: .plainText) ?? .plainText
    static let readableContentTypes = [contentType]
    let text: String

    init(text: String) { self.text = text }

    init(configuration: ReadConfiguration) throws {
        guard let contents = configuration.file.regularFileContents else {
            throw CocoaError(.fileReadCorruptFile)
        }
        text = String(decoding: contents, as: UTF8.self)
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: Data(text.utf8))
    }
}
