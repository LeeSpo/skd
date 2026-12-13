import Foundation
import SKDNative

final class Fixture {
    let process: Process
    let request: NativeConnection
    let fingerprint: String
    let forwardTarget: UInt16?

    init(executable: String, port: UInt16? = nil, sftpDelay: Int? = nil,
         sftpOnly: Bool = false, ftpRoot: URL? = nil, portForwarding: Bool = false,
         execTools: URL? = nil, shellIntegrationHome: URL? = nil) throws {
        let pipe = Pipe()
        let process = Process()
        self.process = process
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = ftpRoot.map { ["--ftp", $0.path] } ?? port.map { [String($0)] } ?? []
        if sftpDelay != nil || sftpOnly || portForwarding || execTools != nil || shellIntegrationHome != nil {
            var environment = ProcessInfo.processInfo.environment
            if let sftpDelay { environment["SKD_FIXTURE_SFTP_DELAY_MS"] = String(sftpDelay) }
            if sftpOnly { environment["SKD_FIXTURE_SFTP_ONLY"] = "1" }
            if portForwarding { environment["SKD_FIXTURE_PORT_FORWARD"] = "1" }
            if let execTools { environment["PATH"] = execTools.path + ":" + (environment["PATH"] ?? "/usr/bin:/bin") }
            if let shellIntegrationHome {
                environment["SKD_FIXTURE_SHELL_INTEGRATION"] = "1"
                environment["SHELL"] = "/bin/zsh"
                environment["HOME"] = shellIntegrationHome.path
                environment["ZDOTDIR"] = shellIntegrationHome.path
            }
            process.environment = environment
        }
        process.standardOutput = pipe
        try process.run()
        do {
            let reader = pipe.fileHandleForReading
            func line() throws -> String {
                var bytes = Data()
                while let byte = try reader.read(upToCount: 1), !byte.isEmpty {
                    if byte == Data([10]) { return String(decoding: bytes, as: UTF8.self) }
                    bytes.append(byte)
                }
                throw TestFailure(message: "SSH fixture did not start")
            }
            let address = try line()
            guard let port = address.split(separator: ":").last.flatMap({ UInt16($0) }) else {
                throw TestFailure(message: "SSH fixture did not print a port")
            }
            if ftpRoot != nil {
                fingerprint = ""
                request = NativeConnection(host: "127.0.0.1", port: port, username: "anonymous", password: "")
            } else {
                let user = String(try line().dropFirst("Username: ".count))
                let password = String(try line().dropFirst("Password: ".count))
                fingerprint = String(try line().dropFirst("Host key: ".count))
                request = NativeConnection(host: "127.0.0.1", port: port, username: user, password: password)
            }
            forwardTarget = portForwarding ? UInt16(try line().dropFirst("Forward target: ".count)) : nil
        } catch {
            process.terminate()
            process.waitUntilExit()
            throw error
        }
    }

    func stop() {
        if process.isRunning {
            process.terminate()
            process.waitUntilExit()
        }
    }

    deinit { stop() }
}

/// Checks that need nothing beyond the default fixture share one process. The
/// suite runs them one at a time, so the single instance needs no locking.
enum SharedFixture {
    nonisolated(unsafe) private static var fixture: Fixture?

    static func get() throws -> Fixture {
        if let fixture { return fixture }
        guard let executable = ProcessInfo.processInfo.environment["SKD_FIXTURE"] else {
            throw TestFailure(message: "SSH fixture executable is missing")
        }
        let created = try Fixture(executable: executable)
        fixture = created
        return created
    }

    static func stop() {
        fixture?.stop()
        fixture = nil
    }
}

func readThrough(_ marker: String, from session: NativeSshSession) async throws -> String {
    try await withThrowingTaskGroup(of: String.self) { group in
        group.addTask {
            var output = Data()
            let expected = Data(marker.utf8)
            while let bytes = await session.read() {
                output.append(bytes)
                if output.range(of: expected) != nil {
                    return String(decoding: output, as: UTF8.self)
                }
                if output.count > 512 * 1024 { break }
            }
            throw TestFailure(message: "No SSH output matched \(marker)")
        }
        group.addTask {
            try await Task.sleep(for: .seconds(5))
            await session.close()
            throw TestFailure(message: "Timed out waiting for \(marker)")
        }
        defer { group.cancelAll() }
        return try await group.next()!
    }
}

/// Connects without a known-hosts entry, so a check only needs the fixture's
/// own credentials.
func connectToFixture(_ fixture: Fixture, knownHosts: URL) async throws -> NativeSshSession {
    let session = try NativeSshSession(knownHostsDirectory: knownHosts.path)
    let options = NativeSshOptions(timeoutSeconds: 20, keepAliveSeconds: 60,
                                   authMethod: .password(password: fixture.request.password),
                                   hostKeyVerification: false)
    let result = try await session.connectWithObserver(request: fixture.request, columns: 80, rows: 24,
                                                       options: options, observer: nil,
                                                       keyboardInteractive: nil)
    try expect(result == .connected, "The fixture did not connect")
    return session
}
