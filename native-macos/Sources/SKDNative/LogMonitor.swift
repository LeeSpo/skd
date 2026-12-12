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
    @FocusState private var searchFocused: Bool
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
            VStack(alignment: .leading, spacing: 7) {
                sourceBar
                if isAddingPath { pathEntry }
                if model.selectedSource != nil {
                    searchField
                    filters(counts)
                    if query.invalidRegex {
                        Text("Invalid regex. Using literal search.")
                            .foregroundStyle(colors.muted)
                    }
                }
                if let error = exportError ?? model.readError ?? model.discoveryError {
                    Text(error)
                        .foregroundStyle(Color(nsColor: colors.destructive))
                        .lineLimit(3)
                        .textSelection(.enabled)
                        .help(error)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            if model.selectedSource == nil {
                sourceList
            } else {
                hairline
                logContent(lines, query: query)
                hairline
                controls(visible: lines.count, total: allLines.count)
            }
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

    private var hairline: some View {
        Rectangle().fill(colors.hairline).frame(height: 1)
    }

    private struct SourceGroup: Identifiable {
        let title: String
        let symbol: String
        let sources: [LogSource]
        var id: String { title }
    }

    private var sourceGroups: [SourceGroup] {
        let sources = model.sources
        return [
            SourceGroup(title: "Log Files", symbol: "doc.text",
                        sources: sources.filter { $0.kind == .file && $0.category != "custom" }),
            SourceGroup(title: "Services (journalctl)", symbol: "gearshape",
                        sources: sources.filter { $0.kind == .journal }),
            SourceGroup(title: "Docker Containers", symbol: "shippingbox",
                        sources: sources.filter { $0.kind == .docker }),
            SourceGroup(title: "Custom Paths", symbol: "doc.text",
                        sources: sources.filter { $0.category == "custom" })
        ].filter { !$0.sources.isEmpty }
    }

    private var sourceBar: some View {
        HStack(spacing: 2) {
            if let source = model.selectedSource {
                sourceMenu(source)
                Spacer(minLength: 0)
                if model.isReading || model.isDiscovering { ProgressView().controlSize(.small) }
                iconButton("Refresh Log", "arrow.clockwise", action: model.refresh)
                    .disabled(model.isReading)
                iconButton("Export Log", "square.and.arrow.down", action: beginExport)
                    .disabled(model.snapshot?.output.isEmpty != false)
                    .opacity(model.snapshot?.output.isEmpty == false ? 1 : 0.45)
            } else {
                Text("Log Sources")
                    .font(Typography.Token.bodySemibold.font)
                    .accessibilityAddTraits(.isHeader)
                    .padding(.leading, 2)
                Spacer(minLength: 0)
                if model.isDiscovering { ProgressView().controlSize(.small) }
                iconButton("Discover Sources", "arrow.clockwise", action: model.rediscover)
                    .disabled(model.isDiscovering)
                iconButton("Add Log Path", "plus", selected: isAddingPath) { isAddingPath.toggle() }
            }
        }
        .frame(height: 26)
    }

    @ViewBuilder
    private var sourceList: some View {
        let groups = sourceGroups
        if groups.isEmpty {
            RightPanelPlaceholder(symbol: "doc.text.magnifyingglass",
                                  text: model.isDiscovering ? "Discovering log sources…"
                                       : "No log sources found. Use + to add a log path.", colors: colors)
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(groups) { group in
                        Text(group.title)
                            .font(Typography.Token.secondarySemibold.font)
                            .foregroundStyle(colors.muted)
                            .accessibilityAddTraits(.isHeader)
                            .padding(.horizontal, 8)
                            .frame(height: 28)
                        ForEach(group.sources, id: \.id) { source in
                            Button { select(source) } label: {
                                HStack(spacing: 8) {
                                    Image(systemName: group.symbol)
                                        .foregroundStyle(colors.muted)
                                        .frame(width: 14)
                                    Text(source.name)
                                        .font(Typography.Token.dense.font)
                                        .truncationMode(.middle)
                                    Spacer(minLength: 0)
                                    if let size = source.sizeHuman {
                                        Text(size).foregroundStyle(colors.muted)
                                    }
                                }
                                .lineLimit(1)
                                .padding(.horizontal, 8)
                                .frame(height: 28)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(SidebarGhostButtonStyle(colors: colors))
                            .help(source.path)
                        }
                        Color.clear.frame(height: 8)
                    }
                }
                .padding(.horizontal, 8)
            }
        }
    }

    private func select(_ source: LogSource) {
        isAddingPath = false
        model.select(source)
    }

    private func sourceMenu(_ source: LogSource) -> some View {
        Menu {
            ForEach(sourceGroups) { group in
                sourceSection(group.title, group.sources)
            }
            Divider()
            Button("Add Log Path…") { isAddingPath = true }
            Button("Discover Sources", action: model.rediscover).disabled(model.isDiscovering)
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "doc.text").foregroundStyle(colors.muted)
                Text(source.name)
                    .font(Typography.Token.bodyMedium.font)
                    .lineLimit(1)
                    .truncationMode(.middle)
                ChromeIcon.down.view(size: 10).foregroundStyle(colors.muted)
            }
            .frame(height: 26)
            .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .accessibilityLabel("Log Source")
        .accessibilityValue(source.name)
        .help(source.path)
    }

    private func sourceSection(_ title: String, _ sources: [LogSource]) -> some View {
        Section(title) {
            ForEach(sources, id: \.id) { source in
                Button { select(source) } label: {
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

    private var pathEntry: some View {
        HStack(spacing: 5) {
            TextField("Remote log path", text: $customPath)
                .textFieldStyle(.plain)
                .font(Typography.Token.denseMono.font)
                .focused($pathFocused)
                .onAppear { pathFocused = true }
                .onSubmit(addCustomPath)
                .onExitCommand { isAddingPath = false }
            Button("Open", action: addCustomPath)
                .buttonStyle(.plain)
                .foregroundStyle(normalizedPath.isEmpty ? colors.muted : Color(nsColor: colors.primary))
                .disabled(normalizedPath.isEmpty)
            iconButton("Cancel Adding Log Path", "xmark") { isAddingPath = false }
        }
        .padding(.leading, 8)
        .padding(.trailing, 2)
        .background(fieldBackground(focused: pathFocused))
    }

    private func fieldBackground(focused: Bool) -> some View {
        RoundedRectangle(cornerRadius: 7)
            .fill(colors.foreground.opacity(0.06))
            .overlay {
                if focused || colors.increaseContrast {
                    RoundedRectangle(cornerRadius: 7)
                        .strokeBorder(focused ? Color(nsColor: colors.primary) : colors.hairline)
                }
            }
    }

    private var normalizedPath: String { customPath.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func addCustomPath() {
        guard !normalizedPath.isEmpty else { return }
        model.openFile(normalizedPath)
        customPath = ""
        isAddingPath = false
    }

    private func controls(visible: Int, total: Int) -> some View {
        HStack(spacing: 5) {
            iconButton(model.liveTail ? "Pause Live Tail" : "Start Live Tail",
                       model.liveTail ? "pause.fill" : "play.fill", selected: model.liveTail) {
                model.liveTail.toggle()
            }
            PanelValueMenu(label: "Live Tail Interval", value: "\(model.refreshSeconds)s", colors: colors) {
                Picker("Live Tail Interval", selection: $model.refreshSeconds) {
                    ForEach(LogMonitorModel.refreshIntervals, id: \.self) { value in
                        Text("\(value)s").tag(value)
                    }
                }
            }
            .fixedSize()
            iconButton("Follow Latest", "arrow.down.to.line", selected: model.followLatest) {
                model.followLatest.toggle()
            }
            Spacer(minLength: 0)
            let count = visible == total ? "\(total)" : "\(visible) of \(total)"
            ViewThatFits(in: .horizontal) {
                Text("\(count) lines")
                Text(visible == total ? count : "\(visible)/\(total)")
            }
            .monospacedDigit()
            .foregroundStyle(colors.muted)
            .accessibilityLabel("\(count) lines")
            Rectangle().fill(colors.hairline).frame(width: 1, height: 12).padding(.horizontal, 3)
            PanelValueMenu(label: "Tail Lines", value: "Tail \(model.lineCount)", colors: colors) {
                Picker("Tail Lines", selection: $model.lineCount) {
                    ForEach(LogMonitorModel.lineCounts, id: \.self) { value in
                        Text("\(value) lines").tag(value)
                    }
                }
            }
            .fixedSize()
        }
        .padding(.leading, 10)
        .padding(.trailing, 14)
        .frame(height: 36)
    }

    private var searchField: some View {
        HStack(spacing: 6) {
            ChromeIcon.search.view(size: 13).foregroundStyle(colors.muted)
            TextField("Search logs", text: $model.search)
                .textFieldStyle(.plain)
                .font(Typography.Token.dense.font)
                .focused($searchFocused)
                .accessibilityLabel("Search Logs")
                .onExitCommand { model.search = "" }
            if !model.search.isEmpty {
                Button { model.search = "" } label: { ChromeIcon.close.view(size: 10) }
                    .buttonStyle(.plain)
                    .foregroundStyle(colors.muted)
                    .accessibilityLabel("Clear Log Search")
            }
            Button { model.useRegex.toggle() } label: {
                Text(".*").font(Typography.Token.bodyMonoSemibold.font)
            }
            .buttonStyle(ChromeButtonStyle(colors: colors, box: 24, selected: model.useRegex))
            .accessibilityLabel("Regular Expression")
            .accessibilityAddTraits(model.useRegex ? .isSelected : [])
            .help("Regular Expression")
        }
        .padding(.leading, 9)
        .padding(.trailing, 2)
        .frame(height: 28)
        .background(fieldBackground(focused: searchFocused))
    }

    private func filters(_ counts: [LogLevel: Int]) -> some View {
        HStack(spacing: 2) {
            ForEach(LogMonitorModel.levels, id: \.self) { level in
                let selected = model.levels.contains(level)
                let count = counts[level, default: 0]
                Button {
                    if selected { model.levels.remove(level) } else { model.levels.insert(level) }
                } label: {
                    HStack(spacing: 4) {
                        Circle().fill(tint(for: level)).frame(width: 5, height: 5)
                        Text(level == .warn ? "Warn" : level.label)
                            .font(Typography.Token.secondaryMedium.font)
                            .foregroundStyle(selected ? colors.foreground : colors.muted)
                    }
                    .lineLimit(1)
                    .frame(maxWidth: .infinity)
                    .frame(height: 23)
                    .background(selected ? colors.selectedRow : .clear, in: RoundedRectangle(cornerRadius: 6))
                    .contentShape(Rectangle())
                }
                .buttonStyle(SidebarGhostButtonStyle(colors: colors))
                .accessibilityLabel("\(level.label), \(count) lines")
                .accessibilityAddTraits(selected ? .isSelected : [])
                .help("\(level.label) (\(count))")
            }
        }
    }

    private enum ScrollEnd: Hashable { case latest }

    @ViewBuilder
    private func logContent(_ lines: [LogLine], query: LogSearch) -> some View {
        if lines.isEmpty {
            let message = if model.isReading && model.snapshot == nil {
                "Loading log…"
            } else if model.snapshot?.lines.isEmpty == false {
                "No matching log lines."
            } else if model.readError == nil {
                "No log lines to display."
            } else {
                "Log unavailable."
            }
            RightPanelPlaceholder(symbol: model.snapshot?.lines.isEmpty == false ? "magnifyingglass" : "doc.text",
                                  text: message, colors: colors)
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
        .padding(.leading, 8)
        .padding(.trailing, 12)
        .padding(.vertical, 4)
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
        Button(action: action) { Image(systemName: symbol).font(Typography.Token.dense.font) }
            .buttonStyle(ChromeButtonStyle(colors: colors, box: 26, selected: selected,
                                           fillsSelection: colors.increaseContrast))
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
