import AppKit
import Foundation
import SKDNative

@MainActor
func monitoringAgainstFixture() async throws {
    let executable = try unwrap(ProcessInfo.processInfo.environment["SKD_FIXTURE"], "Missing SSH fixture")
    let workspace = temporaryWorkspace()
    let tools = workspace.connections.directory.appending(path: "monitor-tools", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: tools, withIntermediateDirectories: true)
    defer {
        workspace.closeAll()
        try? FileManager.default.removeItem(at: workspace.connections.directory)
    }
    let nvidia = tools.appending(path: "nvidia-smi")
    try """
    #!/bin/sh
    case "$1" in
        --query-gpu=index,name,driver_version)
            echo probe >> "$(dirname "$0")/probe.log"
            echo '0, Fixture GPU, 555.1' ;;
        --query-gpu=index,name,utilization.gpu,*)
            echo '0, Fixture GPU, 90, 512, 1024, 85, 40, 100, 32, 20, 18' ;;
        *) echo 'CUDA Version: 12.4' ;;
    esac
    """.write(to: nvidia, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: nvidia.path)

    let fixture = try Fixture(executable: executable, execTools: tools)
    defer { fixture.stop() }
    workspace.settings.hostKeyVerification = false
    workspace.connect(ConnectionRequest(record: nil, host: fixture.request.host, port: Int(fixture.request.port),
                                        username: fixture.request.username, authMethod: "password",
                                        password: fixture.request.password, privateKeySource: "path", privateKeyPath: "",
                                        privateKeyContent: "", passphrase: "", compression: true, keepAlive: true,
                                        keepAliveInterval: 60, serverAliveCountMax: 3))
    try expect(workspace.activeMonitorSSH == nil, "A closed monitor should have no active feed")
    workspace.rightPanelVisible = true
    let deadline = ContinuousClock.now + .seconds(10)
    while workspace.activeMonitorSSH == nil && ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(25))
    }
    let session = try unwrap(workspace.activeMonitorSSH, "The connected SSH terminal should activate the monitor")
    workspace.zenMode = true
    try expect(workspace.activeMonitorSSH === session, "Zen mode must keep the monitor active")
    workspace.rightPanelVisible = false
    try expect(workspace.activeMonitorSSH == nil, "Hiding the inspector must deactivate the feed")
    workspace.rightPanelVisible = true

    async let overview = session.monitorOverview()
    async let disks = session.monitorDisks()
    async let network = session.monitorBandwidth()
    async let latency = session.monitorLatency()
    let stats = try await overview
    try expect((0...100).contains(stats.cpuPercent) && stats.memory.used > 0 && stats.memory.used <= stats.memory.total,
               "The macOS overview returned invalid CPU or memory statistics")
    let volumes = try await disks
    try expect(volumes.contains { $0.path == "/" && !$0.total.isEmpty }, "The root volume did not reach the monitor")
    let rates = try await network
    try expect(!rates.isEmpty && rates.allSatisfy { $0.rxBytesPerSec >= 0 && $0.txBytesPerSec >= 0 },
               "The macOS network sample did not supply valid per-interface rates")
    try expect(try await latency > 0, "SSH latency did not measure the fixture round trip")
    for sort in [MonitorProcessSort.cpu, .memory] {
        let processes = try await session.monitorProcesses(sort: sort)
        try expect(processes.count == 8 && processes.allSatisfy { $0.pid > 0 && !$0.command.isEmpty },
                   "The monitor must supply the eight leading macOS processes")
        let usage = processes.map { sort == .cpu ? $0.cpuPercent : $0.memoryPercent }
        try expect(usage == usage.sorted(by: >), "The process feed did not respect the selected metric")
    }

    async let first = session.monitorDetectGpu()
    async let second = session.monitorDetectGpu()
    let detections = try await [first, second]
    try expect(detections.allSatisfy { $0.available && $0.vendor == .nvidia && $0.gpus.first?.cudaVersion == "12.4" },
               "The GPU probe did not return the fixture metadata")
    let gpu = try unwrap(try await session.monitorGpuStats().first, "Missing GPU readings")
    try expect(gpu.utilization == 90 && gpu.memoryPercent == 50 && gpu.temperature == 85 && gpu.encoderUtil == 20,
               "Incorrect GPU values crossed the bridge")
    let probeLog = try String(contentsOf: tools.appending(path: "probe.log"), encoding: .utf8)
    try expect(probeLog == "probe\n", "Concurrent GPU requests must share one probe per SSH connection")

    let sshPage = workspace.activePageId
    workspace.openLocalTerminal()
    try expect(workspace.activeMonitorSSH == nil, "A local terminal must not sample the inactive SSH host")
    workspace.activatePage(sshPage)
    try expect(workspace.activeMonitorSSH === session, "Switching back must use the focused SSH transport")
}

@MainActor
func monitorPollRejectsStaleSamples() async throws {
    let poll = MonitorPoll(0)
    var requests = 0
    await poll.run(active: false, every: .milliseconds(1), fetch: {
        requests += 1
        return 1
    }) { _, _ in false }
    try expect(requests == 0, "An inactive monitor section must not sample")

    let started = AsyncStream<Void>.makeStream()
    let finishOld = AsyncStream<Void>.makeStream()
    let oldTask = Task {
        await poll.run(active: true, every: .seconds(5), fetch: {
            started.continuation.yield(())
            for await _ in finishOld.stream { break }
            return -1
        }) { value, sample in
            value = sample
            return false
        }
    }
    for await _ in started.stream { break }
    await poll.run(active: true, every: .milliseconds(1), fetch: {
        requests += 1
        return requests
    }) { value, sample in
        value = sample
        return sample < 2
    }
    finishOld.continuation.yield(())
    await oldTask.value
    try expect(poll.value == 2 && requests == 2, "A replaced poll published an obsolete response")

    let clock = ContinuousClock()
    let sleeping = Task {
        await poll.run(active: true, every: .seconds(60), fetch: { 3 }) { value, sample in
            value = sample
            return true
        }
    }
    let deadline = clock.now + .seconds(2)
    while poll.value != 3 && clock.now < deadline { await Task.yield() }
    sleeping.cancel()
    await sleeping.value
    try expect(poll.value == 3 && clock.now < deadline, "Cancelling the section must interrupt its sleep")

    var history = MonitorHistory<Int>()
    for value in 0..<65 { history.append(value) }
    try expect(history.samples.map(\.value) == Array(5..<65), "Monitor history must be capped at 60 samples")
    try expect(MonitorPanel.overview.interval == .seconds(5) && MonitorPanel.processes.interval == .seconds(10)
               && MonitorPanel.disk.interval == .seconds(60) && MonitorPanel.gpu.interval == .seconds(5)
               && MonitorPanel.network.interval == .seconds(5) && MonitorPanel.latency.interval == .seconds(10),
               "Monitor intervals must match the migration plan")
    try expect(MonitorSeverity(49.9) == .normal && MonitorSeverity(50) == .warning
               && MonitorSeverity(89.9) == .warning && MonitorSeverity(90) == .critical
               && MonitorSeverity(59.9, temperature: true) == .normal
               && MonitorSeverity(60, temperature: true) == .warning
               && MonitorSeverity(84.9, temperature: true) == .warning
               && MonitorSeverity(85, temperature: true) == .critical,
               "Usage and GPU temperature thresholds must include their lower bounds")

    let workspace = temporaryWorkspace()
    let directory = workspace.connections.directory
    defer { try? FileManager.default.removeItem(at: directory) }
    try expect(workspace.settings.monitorPanels == [.overview], "Older preferences should enable the overview")
    workspace.settings.monitorPanels = [.gpu, .network, .latency]
    workspace.settings.save()
    try expect(AppSettings(directory: directory).monitorPanels == [.gpu, .network, .latency],
               "The monitor panel selection did not round-trip")
    workspace.settings.monitorPanels = []
    workspace.settings.save()
    try expect(AppSettings(directory: directory).monitorPanels.isEmpty, "Explicitly disabling all panels must persist")
}

@MainActor
func logMonitoringAgainstFixture() async throws {
    let executable = try unwrap(ProcessInfo.processInfo.environment["SKD_FIXTURE"], "Missing SSH fixture")
    let workspace = temporaryWorkspace()
    let directory = workspace.connections.directory
    let tools = directory.appending(path: "log-tools", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: tools, withIntermediateDirectories: true)
    defer {
        workspace.closeAll()
        try? FileManager.default.removeItem(at: directory)
    }

    func tool(_ name: String, _ script: String) throws {
        let url = tools.appending(path: name)
        try ("#!/bin/sh\n" + script + "\n").write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
    }
    try tool("find", #"printf '%s\n' "$(dirname "$0")/today's service.log""#)
    try tool("systemctl", "echo 'fixture.service loaded active running Fixture'")
    try tool("journalctl", """
        test "$1" = "--unit=fixture.service" || exit 2
        echo 'Dec 10 15:35:44 fixture: notice journal ready'
        """)
    try tool("docker", #"""
        case "$1" in
            ps) printf 'fixture-web\tUp 2 minutes\n' ;;
            logs)
                test "$4" = "--" && test "$5" = "fixture-web" || exit 2
                echo '15:35:45 debug stdout'
                echo '15:35:46 error stderr' >&2 ;;
            *) exit 2 ;;
        esac
        """#)

    let file = tools.appending(path: "today's service.log")
    let contents = "2026-12-10T15:35:42.000Z INFO ready 你好\n\n[2026-12-10 15:35:43] WARN retry [1]\nworker PANIC\n"
    try contents.write(to: file, atomically: true, encoding: .utf8)
    let empty = tools.appending(path: "empty.log")
    try Data().write(to: empty)
    let large = tools.appending(path: "large.log")
    try Data(repeating: 65, count: 1024 * 1024 + 1).write(to: large)

    let fixture = try Fixture(executable: executable, execTools: tools)
    defer { fixture.stop() }
    workspace.settings.hostKeyVerification = false
    workspace.connect(ConnectionRequest(record: nil, host: fixture.request.host, port: Int(fixture.request.port),
                                        username: fixture.request.username, authMethod: "password",
                                        password: fixture.request.password, privateKeySource: "path", privateKeyPath: "",
                                        privateKeyContent: "", passphrase: "", compression: true, keepAlive: true,
                                        keepAliveInterval: 60, serverAliveCountMax: 3))
    let deadline = ContinuousClock.now + .seconds(10)
    while workspace.activePortForwards == nil && ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(25))
    }
    let pane = try unwrap(workspace.activePane, "Missing log monitor pane")
    let session = try unwrap(pane.sshSession, "Missing log monitor SSH transport")
    let model = pane.logMonitor
    // BEGIN RIGHT PANEL CAPTURES
    do {
        let window = WorkspaceWindow(contentRect: CGRect(x: 0, y: 0, width: 1240, height: 600),
                                     styleMask: [.borderless], backing: .buffered, defer: false)
        workspace.appearance.palette = .cupertino
        workspace.settings.terminalThemeId = "tokyo-night"
        workspace.appearance.attach(to: window)
        workspace.settings.enableNotifications = false
        workspace.rightPanelTab = .logs
        workspace.settings.rightPanelWidth = 308
        workspace.rightPanelVisible = true
        window.workspace = workspace
        window.installContent(WorkspaceChrome(workspace: workspace))
        let content = try unwrap(window.contentView, "Missing test window")
        func capture(_ tag: String, width: CGFloat = 308, wait: Int = 500) async throws {
            workspace.settings.rightPanelWidth = width
            for _ in 0 ..< wait / 25 {
                content.layoutSubtreeIfNeeded()
                try await Task.sleep(for: .milliseconds(25))
            }
            let rect = CGRect(x: content.bounds.maxX - width, y: 0, width: width, height: content.bounds.height)
            let rep = try unwrap(content.bitmapImageRepForCachingDisplay(in: rect), "Missing bitmap")
            content.cacheDisplay(in: rect, to: rep)
            try rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: "/private/tmp/skd-panel-\(tag).png"))
        }
        try await capture("sources", wait: 1400)
        workspace.settings.monitorPanels = [.overview, .processes, .gpu, .network]
        workspace.rightPanelTab = .monitor
        try await capture("multiple", width: 240, wait: 2400)
        workspace.settings.monitorPanels = [.overview, .network, .latency]
        try await capture("overview", wait: 3800)
        try await capture("compact", width: 240)
        workspace.rightPanelTab = .logs
        let demo = tools.appending(path: "gateway.log")
        try """
        15:36:09 INFO gateway started
        15:36:09 INFO listening on port 8080
        15:36:11 DEBUG cache ready
        15:36:12 INFO GET /status 200
        15:36:17 WARN slow response (840 ms)
        15:36:18 INFO GET /health 200
        15:36:21 ERROR upstream timeout
        15:36:22 INFO retry succeeded
        15:36:25 DEBUG worker connected
        15:36:27 INFO GET /status 200
        """.write(to: demo, atomically: true, encoding: .utf8)
        model.openFile(demo.path)
        try await capture("logs")
        model.liveTail = true
        model.lineCount = 1000
        model.refreshSeconds = 10
        try await capture("smalllogs", width: 240)
        workspace.appearance.theme = .light
        model.levels = [.warn, .error]
        try await capture("filtered", width: 240)
        workspace.rightPanelVisible = false
        try await Task.sleep(for: .milliseconds(100))
        model.liveTail = false
        model.lineCount = 200
        model.refreshSeconds = 3
        model.levels = []
    }
    // END RIGHT PANEL CAPTURES
    let sftp = try await SftpSession(connectionId: "log-fixture", ssh: session)
    await workspace.fileBrowser.attach(sftp, path: tools.path)
    let selected = try unwrap(workspace.fileBrowser.entries.first { $0.name == file.lastPathComponent },
                              "The SFTP browser did not find the test log")
    workspace.openInLogMonitor(selected.path, from: sftp.ssh)
    try expect(workspace.showsRightPanel && workspace.rightPanelTab == .logs && model.selectedSource?.path == file.path,
               "Open in Log Monitor did not reveal Logs and select the right file")

    await model.discover { try await session.monitorLogSources() }
    try expect(model.discoveryError == nil && model.sources.filter { $0.path == file.path }.count == 1,
               "Source discovery duplicated a file already selected from the browser")
    let discovered = try await session.monitorLogSources()
    try expect(discovered.contains { $0.path == file.path && $0.sizeHuman != nil },
               "Discovery lost the literal filename or did not read its size")
    let journal = try unwrap(model.sources.first { $0.path == "fixture.service" }, "Missing journal source")
    let container = try unwrap(model.sources.first { $0.path == "fixture-web" }, "Missing Docker source")
    try expect(container.sizeHuman == "Up 2 minutes", "Docker name and status were not split correctly")

    func fetch(_ request: LogMonitorModel.ReadRequest) async throws -> LogSnapshot {
        try await session.monitorReadLog(kind: request.kind, path: request.path, lines: request.lineCount)
    }
    func load() async throws {
        let request = try unwrap(model.readRequest, "The selected log did not create a request")
        await model.read(request, using: fetch)
    }

    try await load()
    let snapshot = try unwrap(model.snapshot, model.readError ?? "Missing log snapshot")
    try expect(snapshot.output == contents, "Export text must preserve the remote tail verbatim")
    try expect(snapshot.lines.map(\.lineNumber) == [1, 2, 3] &&
               snapshot.lines.map(\.level) == [.info, .warn, .error] &&
               snapshot.lines.first?.timestamp == "2026-12-10T15:35:42.000Z" &&
               snapshot.lines[1].message == "WARN retry [1]", "Log timestamps, line numbers or levels were wrong")
    model.levels = [.warn]
    try expect(model.visibleLines(matching: LogSearch("RETRY [1]", regex: false)).count == 1,
               "Literal search and severity filter must combine")
    let invalid = LogSearch("[", regex: true)
    try expect(invalid.invalidRegex && model.visibleLines(matching: invalid).count == 1,
               "An invalid regex should fall back to literal search")
    model.levels = []
    try expect(model.visibleLines(matching: LogSearch(#"你好|pani."#, regex: true)).count == 2,
               "Regex search should match the Unicode log and ignore case")

    model.select(journal)
    try await load()
    try expect(model.snapshot?.lines.first?.timestamp == "Dec 10 15:35:44", "Journal read lost the syslog timestamp")
    model.select(container)
    try await load()
    try expect(model.snapshot?.lines.map(\.level) == [.debug, .error], "Docker logs lost container stderr")

    model.openFile(empty.path)
    try await load()
    try expect(model.snapshot?.output == "" && model.readError == nil, "An empty log must load successfully")
    model.openFile(tools.appending(path: "missing.log").path)
    try await load()
    try expect(model.snapshot == nil && model.readError?.contains("missing.log") == true, "Missing files need an SSH error")
    model.openFile(large.path)
    try await load()
    try expect(model.snapshot == nil && model.readError?.contains("exceeds") == true, "Oversized logs must fail within the output limit")

    model.openFile(file.path)
    model.refreshSeconds = 1
    model.liveTail = true
    let polling = try unwrap(model.readRequest, "Missing live tail request")
    let task = Task { await model.read(polling, using: fetch) }
    defer { task.cancel() }
    let firstSample = ContinuousClock.now + .seconds(5)
    while model.snapshot?.output != contents && ContinuousClock.now < firstSample {
        try await Task.sleep(for: .milliseconds(25))
    }
    try expect(model.snapshot?.output == contents, "Live tail did not load the initial snapshot")
    let updated = contents + "15:36:03 TRACE new log line\n"
    try updated.write(to: file, atomically: true, encoding: .utf8)
    let refreshed = ContinuousClock.now + .seconds(5)
    while model.snapshot?.output != updated && ContinuousClock.now < refreshed {
        try await Task.sleep(for: .milliseconds(25))
    }
    try expect(model.snapshot?.output == updated, "Live tail did not pick up modified remote content")
    task.cancel()
    await task.value

    let sshPage = workspace.activePageId
    workspace.openLocalTerminal()
    workspace.openInLogMonitor(file.path, from: session)
    try expect(workspace.activePane?.logMonitor.selectedSource == nil && workspace.activeMonitorSSH == nil,
               "A stale file-browser action must not open a log on a different tab")
    workspace.activatePage(sshPage)
    try expect(workspace.activePane?.logMonitor === model && model.selectedSource?.path == file.path,
               "Switching tabs must keep the log sources and selections isolated")
}

@MainActor
func logMonitoringDiscardsLateReads() async throws {
    let model = LogMonitorModel()
    model.openFile("/previous.log")
    let oldRequest = try unwrap(model.readRequest, "Missing initial log request")
    let started = AsyncStream<Void>.makeStream()
    let finish = AsyncStream<Void>.makeStream()

    let old = Task {
        await model.read(oldRequest) { _ in
            started.continuation.yield(())
            for await _ in finish.stream { break }
            return LogSnapshot(output: "obsolete", lines: [])
        }
    }
    for await _ in started.stream { break }
    model.openFile("/current.log")
    model.lineCount = 50
    let current = try unwrap(model.readRequest, "Missing replacement log request")
    try expect(current.lineCount == 50 && current.path == "/current.log", "Changing the source/line count must create a new request")
    await model.read(current) { _ in LogSnapshot(output: "current", lines: []) }
    finish.continuation.yield(())
    await old.value
    try expect(model.snapshot?.output == "current", "An obsolete SSH reply replaced another source")

    model.liveTail = true
    model.refreshSeconds = 10
    let live = try unwrap(model.readRequest, "Missing live log request")
    let sampled = AsyncStream<Void>.makeStream()
    var reads = 0
    let polling = Task {
        await model.read(live) { _ in
            reads += 1
            sampled.continuation.yield(())
            return LogSnapshot(output: "first sample", lines: [])
        }
    }
    for await _ in sampled.stream { break }
    polling.cancel()
    await polling.value
    try expect(reads == 1, "Cancelling the inspector task must stop live tail")
}
