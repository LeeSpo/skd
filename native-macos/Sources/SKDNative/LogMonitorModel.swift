import Foundation

@MainActor @Observable
package final class LogMonitorModel {
    static let lineCounts = [50, 100, 200, 500, 1_000]
    static let refreshIntervals = [1, 2, 3, 5, 10]
    static let levels: [LogLevel] = [.error, .warn, .info, .debug, .trace]

    private var discovered: [LogSource] = []
    private var custom: [LogSource] = []
    package private(set) var selectedSource: LogSource?
    package private(set) var snapshot: LogSnapshot?
    private(set) var isDiscovering = false
    private(set) var isReading = false
    package private(set) var discoveryError: String?
    package private(set) var readError: String?
    private(set) var contentRevision = 0
    private(set) var discoveryRevision = 0
    private var refreshRevision = 0

    package var lineCount = 200
    package var liveTail = false
    package var refreshSeconds = 3
    var followLatest = true
    var search = ""
    var useRegex = false
    package var levels: Set<LogLevel> = []

    @ObservationIgnored private var discoveryGeneration = 0
    @ObservationIgnored private var readGeneration = 0
    @ObservationIgnored private var didDiscover = false

    package init() {}

    package var sources: [LogSource] {
        let customPaths = Set(custom.map(\.path))
        return discovered.filter { $0.kind != .file || !customPaths.contains($0.path) } + custom
    }

    package struct ReadRequest: Equatable {
        package let kind: LogSourceKind
        package let path: String
        package let lineCount: UInt32
        let interval: Duration?
        let revision: Int
    }

    package var readRequest: ReadRequest? {
        guard let source = selectedSource else { return nil }
        return ReadRequest(kind: source.kind, path: source.path, lineCount: UInt32(clamping: lineCount),
                           interval: liveTail ? .seconds(refreshSeconds) : nil, revision: refreshRevision)
    }

    func rediscover() {
        discoveryGeneration += 1
        didDiscover = false
        discoveryRevision += 1
    }

    package func discover(using fetch: () async throws -> [LogSource]) async {
        guard !didDiscover, !Task.isCancelled else { return }
        discoveryGeneration += 1
        let generation = discoveryGeneration
        isDiscovering = true
        discoveryError = nil
        defer { if discoveryGeneration == generation { isDiscovering = false } }
        do {
            let sources = try await fetch()
            guard !Task.isCancelled, discoveryGeneration == generation else { return }
            discovered = sources
            didDiscover = true
        } catch {
            guard !Task.isCancelled, discoveryGeneration == generation else { return }
            discoveryError = sshMessage(error)
        }
    }

    package func openFile(_ path: String) {
        guard !path.isEmpty else { return }
        if let existing = sources.first(where: { $0.kind == .file && $0.path == path }) {
            select(existing)
        } else {
            let source = LogSource(id: "custom:\(path)", name: RemotePath.name(of: path), sourceType: "file",
                                   path: path, category: "custom", sizeHuman: nil)
            custom.append(source)
            select(source)
        }
    }

    package func select(_ source: LogSource) {
        if selectedSource?.id != source.id {
            snapshot = nil
            liveTail = false
            selectedSource = source
        }
        refresh()
    }

    func refresh() {
        readError = nil
        refreshRevision += 1
    }

    package func read(_ request: ReadRequest, using fetch: (ReadRequest) async throws -> LogSnapshot) async {
        guard !Task.isCancelled, request == readRequest else { return }
        readGeneration += 1
        let generation = readGeneration
        func isCurrent() -> Bool {
            !Task.isCancelled && readGeneration == generation && readRequest == request
        }
        isReading = true
        defer { if readGeneration == generation { isReading = false } }

        while isCurrent() {
            do {
                let result = try await fetch(request)
                guard isCurrent() else { return }
                if snapshot?.output != result.output {
                    snapshot = result
                    contentRevision += 1
                }
                readError = nil
            } catch {
                guard isCurrent() else { return }
                readError = sshMessage(error)
            }
            isReading = false
            guard let interval = request.interval else { return }
            do { try await Task.sleep(for: interval) } catch { return }
        }
    }

    func disconnected() {
        discoveryGeneration += 1
        readGeneration += 1
        isDiscovering = false
        isReading = false
        liveTail = false
        snapshot = nil
        discovered = []
        didDiscover = false
        discoveryError = nil
        readError = nil
    }

    package func visibleLines(matching query: LogSearch) -> [LogLine] {
        (snapshot?.lines ?? []).filter { line in
            (levels.isEmpty || levels.contains(line.level)) && query.matches(line.raw)
        }
    }
}

extension LogSource {
    var kind: LogSourceKind {
        switch sourceType {
        case "journal": .journal
        case "docker": .docker
        default: .file
        }
    }
}

package struct LogSearch {
    private let matcher: NSRegularExpression?
    package let invalidRegex: Bool

    package init(_ text: String, regex: Bool) {
        let literal = NSRegularExpression.escapedPattern(for: text)
        let pattern = regex ? text : literal
        let parsed = text.isEmpty ? nil : try? NSRegularExpression(pattern: pattern, options: .caseInsensitive)
        invalidRegex = regex && !text.isEmpty && parsed == nil
        matcher = invalidRegex ? try? NSRegularExpression(pattern: literal, options: .caseInsensitive) : parsed
    }

    package func matches(_ text: String) -> Bool {
        guard let matcher else { return true }
        return matcher.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    func ranges(in text: String) -> [Range<String.Index>] {
        guard let matcher else { return [] }
        var ranges: [Range<String.Index>] = []
        matcher.enumerateMatches(in: text, range: NSRange(text.startIndex..., in: text)) { match, _, stop in
            guard let match, match.range.length > 0, let range = Range(match.range, in: text) else { return }
            ranges.append(range)
            // Keep highlighting a very long or repetitive line responsive.
            if ranges.count == 256 { stop.pointee = true }
        }
        return ranges
    }
}
