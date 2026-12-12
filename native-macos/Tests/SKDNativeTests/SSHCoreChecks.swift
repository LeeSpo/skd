import Foundation
import SKDNative

func sshBridgeAgainstLocalPTY() async throws {
    guard let executable = ProcessInfo.processInfo.environment["SKD_FIXTURE"] else {
        throw TestFailure(message: "SSH fixture executable is missing")
    }
    let fixture = try Fixture(executable: executable)
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }

    let first = try NativeSshSession(knownHostsDirectory: directory.path)
    let second = try NativeSshSession(knownHostsDirectory: directory.path)
    guard case .unknownHost(let hash) = try await first.connect(request: fixture.request, columns: 80, rows: 24)
    else { throw TestFailure(message: "New SSH host must require confirmation") }
    try expect(hash == fixture.fingerprint, "Host key fingerprint differs")
    try await first.trustHost()
    var wrong = fixture.request
    wrong.password = "wrong"
    do {
        _ = try await first.connect(request: wrong, columns: 80, rows: 24)
        throw TestFailure(message: "An incorrect password was accepted")
    } catch let error as NativeSshError {
        try expect(sshMessage(error).localizedCaseInsensitiveContains("password"), "Wrong password returned the wrong error")
    }

    guard case .connected = try await first.connect(request: fixture.request, columns: 80, rows: 24),
          case .connected = try await second.connect(request: fixture.request, columns: 90, rows: 27)
    else { throw TestFailure(message: "Trusted SSH host did not connect") }

    try await first.resize(columns: 101, rows: 35)
    try await first.write(bytes: Data("sleep .15; stty size; printf 'skd-%s\\n' 'first'\r".utf8))
    let dimensions = try await readThrough("skd-first", from: first)
    try expect(dimensions.contains("35 101"), "PTY dimensions after resize differ")
    let pendingRead = Task { await first.read() }
    await first.close()
    await first.close()
    _ = await pendingRead.value
    let closedOutput = await first.read()
    try expect(closedOutput == nil, "Closed SSH session still returns output")

    try await second.write(bytes: Data("printf 'skd-%s-%s\\n' '第二' '个'\r".utf8))
    let output = try await readThrough("skd-第二-个", from: second)
    try expect(output.contains("skd-第二-个"), "Unicode input did not arrive intact")
    try await second.write(bytes: Data("exit\r".utf8))
    let eof = await withTaskGroup(of: Bool.self) { group in
        group.addTask {
            while await second.read() != nil {}
            return true
        }
        group.addTask {
            do { try await Task.sleep(for: .seconds(5)) } catch { return false }
            await second.close()
            return false
        }
        let closed = await group.next() ?? false
        group.cancelAll()
        return closed
    }
    try expect(eof, "SSH shell exit did not produce EOF")
    await second.close()

    let reconnect = try NativeSshSession(knownHostsDirectory: directory.path)
    try expect(try await reconnect.connect(request: fixture.request, columns: 80, rows: 24) == .connected, "Reconnect did not establish a new PTY")
    await reconnect.close()

    fixture.stop()
    let changed = try Fixture(executable: executable, port: fixture.request.port)
    let third = try NativeSshSession(knownHostsDirectory: directory.path)
    let challenge = try await third.connect(request: changed.request, columns: 80, rows: 24)
    guard case .hostKeyChanged(let fingerprint, let expectedFingerprint) = challenge else {
        throw TestFailure(message: "A changed host key must ask for confirmation")
    }
    try expect(!fingerprint.isEmpty && !expectedFingerprint.isEmpty,
               "A changed host key must report both fingerprints")
    try await third.trustHost()
    await third.close()

    let fourth = try NativeSshSession(knownHostsDirectory: directory.path)
    try expect(try await fourth.connect(request: changed.request, columns: 80, rows: 24) == .connected,
               "Trusting a changed key must replace the saved entry")
    await fourth.close()
    changed.stop()
}

/// The merged file has to be the format the Rust core reads, so a trusted entry
/// moved from the installed app's file must connect without a trust prompt.
func importedHostKeysAreTrustedByTheRustCore() async throws {
    guard let executable = ProcessInfo.processInfo.environment["SKD_FIXTURE"] else {
        throw TestFailure(message: "SSH fixture executable is missing")
    }
    let fixture = try Fixture(executable: executable)
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let legacy = root.appendingPathComponent("legacy")
    let native = root.appendingPathComponent("native")

    let seeding = try NativeSshSession(knownHostsDirectory: legacy.path)
    guard case .unknownHost = try await seeding.connect(request: fixture.request, columns: 80, rows: 24) else {
        throw TestFailure(message: "New SSH host must require confirmation")
    }
    try await seeding.trustHost()
    await seeding.close()

    try expect(KnownHostsMigration.importFromInstalledApp(into: native,
                                                          from: legacy.appendingPathComponent("known_hosts")) == 1,
               "The installed app's trusted entry should import once")
    let session = try NativeSshSession(knownHostsDirectory: native.path)
    try expect(try await session.connect(request: fixture.request, columns: 80, rows: 24) == .connected,
               "An imported host key must connect without a trust prompt")
    await session.close()
    fixture.stop()
}

private final class StageRecorder: NativeConnectObserver, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [String] = []

    func stage(stage: String) {
        lock.lock()
        recorded.append(stage)
        lock.unlock()
    }

    var stages: [String] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }
}

func connectStagesArriveInOrder() async throws {
    guard let executable = ProcessInfo.processInfo.environment["SKD_FIXTURE"] else {
        throw TestFailure(message: "SSH fixture executable is missing")
    }
    let fixture = try Fixture(executable: executable)
    defer { fixture.stop() }
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }

    let session = try NativeSshSession(knownHostsDirectory: directory.path)
    let recorder = StageRecorder()
    let options = NativeSshOptions(timeoutSeconds: 20, keepAliveSeconds: 60,
                                   authMethod: .password(password: fixture.request.password),
                                   hostKeyVerification: false)
    let result = try await session.connectWithObserver(request: fixture.request, columns: 80, rows: 24,
                                                       options: options, observer: recorder,
                                                       keyboardInteractive: nil)
    try expect(result == .connected, "The fixture did not connect")
    await session.close()
    try expect(recorder.stages == ["resolvingDns", "establishingTcp", "sshHandshake",
                                   "verifyingHostKey", "authenticating", "requestingPty",
                                   "connected"],
               "Unexpected connect stages: \(recorder.stages)")
}

func execReportsBothStreamsAndTheExitStatus() async throws {
    guard let executable = ProcessInfo.processInfo.environment["SKD_FIXTURE"] else {
        throw TestFailure(message: "SSH fixture executable is missing")
    }
    let fixture = try Fixture(executable: executable)
    defer { fixture.stop() }
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }

    let session = try await connectToFixture(fixture, knownHosts: directory)
    let failed = try await session.exec(
        command: "printf 'out-%s\\n' ok; printf 'err-%s\\n' bad >&2; exit 3", timeoutSeconds: 20)
    try expect(failed.stdout.contains("out-ok"), "exec lost stdout: \(failed.stdout)")
    try expect(failed.stderr.contains("err-bad"), "exec lost stderr: \(failed.stderr)")
    try expect(failed.exitCode == 3, "exec reported \(failed.exitCode.map(String.init) ?? "nil") instead of 3")

    let succeeded = try await session.exec(command: "printf 'only-stdout'", timeoutSeconds: 20)
    try expect(succeeded.exitCode == 0, "A successful command did not exit 0")
    try expect(succeeded.stdout == "only-stdout" && succeeded.stderr.isEmpty,
               "A successful command mixed its streams: \(succeeded)")

    let host = try await session.hostInfo()
    try expect(host.family != .unknown, "The remote OS family was not detected")
    try expect(!host.id.isEmpty && !host.prettyName.isEmpty, "The remote OS probe returned no identity")
    await session.close()
}

func sftpRoundTripsFiles() async throws {
    guard let executable = ProcessInfo.processInfo.environment["SKD_FIXTURE"] else {
        throw TestFailure(message: "SSH fixture executable is missing")
    }
    let fixture = try Fixture(executable: executable)
    defer { fixture.stop() }
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }

    let session = try await connectToFixture(fixture, knownHosts: directory)
    let sftp = try await session.sftp()

    let root = FileManager.default.temporaryDirectory
        .appending(path: "skd-sftp-\(UUID().uuidString)", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let nested = root.appending(path: "nested", directoryHint: .isDirectory)
    try await sftp.createDir(path: nested.path)

    let payload = Data("skd sftp 往返 ✓".utf8)
    let file = root.appending(path: "hello.txt")
    let written = try await sftp.writeFile(path: file.path, data: payload)
    try expect(written == UInt64(payload.count), "writeFile reported \(written) bytes")
    try expect((try await sftp.readFile(path: file.path)) == payload, "readFile returned different bytes")

    let entry = try await sftp.stat(path: file.path)
    try expect(entry.name == "hello.txt" && !entry.isDir && entry.size == UInt64(payload.count),
               "stat returned \(entry)")
    try expect(entry.modifiedUnix != nil, "stat must carry a Unix timestamp")

    let listing = try await sftp.listDir(path: root.path)
    try expect(Set(listing.map(\.name)) == ["hello.txt", "nested"],
               "listDir returned \(listing.map(\.name).sorted())")
    try expect(listing.first { $0.name == "nested" }?.isDir == true, "listDir did not mark the directory")

    let deep = nested.appending(path: "deep.txt")
    _ = try await sftp.writeFile(path: deep.path, data: Data("deep".utf8))
    let recursive = try await sftp.listRecursive(path: root.path, maxDepth: 2)
    try expect(Set(recursive.map(\.relativePath)) == ["hello.txt", "nested", "nested/deep.txt"],
               "listRecursive returned \(recursive.map(\.relativePath).sorted())")
    try expect(recursive.allSatisfy { $0.mtimeUnix != nil }, "listRecursive must carry timestamps")

    let renamed = root.appending(path: "renamed.txt")
    try await sftp.rename(oldPath: file.path, newPath: renamed.path)
    try expect(FileManager.default.fileExists(atPath: renamed.path), "rename did not move the file")

    try await sftp.deleteFile(path: renamed.path)
    try expect(!FileManager.default.fileExists(atPath: renamed.path), "deleteFile left the file behind")
    try await sftp.deleteFile(path: deep.path)
    try await sftp.deleteDir(path: nested.path)
    try expect(!FileManager.default.fileExists(atPath: nested.path), "deleteDir left the directory behind")

    await session.close()
}
