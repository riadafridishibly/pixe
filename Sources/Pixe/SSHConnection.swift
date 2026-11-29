import Foundation

/// Runs commands on a remote host through the system `ssh` binary, so the
/// user's ssh config, agent, keys and known_hosts all apply.
///
/// One master connection per host is opened up front (ControlMaster); every
/// later command reuses it, which keeps per-command cost to a few ms.
///
/// Scripts are sent on stdin to `sh -s` instead of on the command line. The
/// remote login shell (which may be fish, zsh, ...) therefore only ever parses
/// the fixed string `sh -s`, and all user-supplied data is quoted for POSIX sh.
final class SSHConnection {
    let host: RemoteHost
    private let controlPath: String
    private let lock = NSLock()
    private var masterState: MasterState = .notStarted

    private enum MasterState {
        case notStarted
        case running
        case failed
    }

    private static let registryLock = NSLock()
    private static var connections: [RemoteHost: SSHConnection] = [:]

    static func shared(for host: RemoteHost) -> SSHConnection {
        registryLock.lock()
        defer { registryLock.unlock() }
        if let existing = connections[host] {
            return existing
        }
        let connection = SSHConnection(host: host)
        connections[host] = connection
        return connection
    }

    /// Close all master connections. Called on app exit.
    static func closeAll() {
        registryLock.lock()
        let all = Array(connections.values)
        registryLock.unlock()
        for connection in all {
            connection.closeMaster()
        }
    }

    /// The first `ssh` on PATH, so a Homebrew OpenSSH is used when installed.
    static let sshExecutable: String = {
        let envPath = ProcessInfo.processInfo.environment["PATH"] ?? ""
        for dir in envPath.split(separator: ":") where !dir.isEmpty {
            let candidate = (String(dir) as NSString).appendingPathComponent("ssh")
            if FileManager.default.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        return "/usr/bin/ssh"
    }()

    /// Ctrl-C and SIGTERM skip atexit handlers, which would leave the master
    /// running until ControlPersist expires. Close it, then die by the same
    /// signal so the exit status is unchanged.
    private static let signalSources: [DispatchSourceSignal] = [SIGINT, SIGTERM, SIGHUP].map { sig in
        signal(sig, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: sig, queue: .global(qos: .userInitiated))
        source.setEventHandler {
            closeAll()
            signal(sig, SIG_DFL)
            kill(getpid(), sig)
        }
        source.resume()
        return source
    }

    private static let installSignalHandlers: Void = {
        _ = signalSources
    }()

    private static let ignoreSIGPIPE: Void = {
        // Writing a script to an ssh that already exited must not kill pixe.
        signal(SIGPIPE, SIG_IGN)
    }()

    private init(host: RemoteHost) {
        Self.ignoreSIGPIPE
        self.host = host
        // Unix socket paths are limited to ~104 bytes, so keep this short.
        // %C is a 40-char hash of host, port and user.
        let dir = "/tmp/pixe-\(getuid())"
        mkdir(dir, 0o700)
        controlPath = dir + "/%C"
    }

    // MARK: - Master connection

    /// Open the master connection, prompting for a password or host key on the
    /// terminal if needed. Blocks until authenticated. Safe to call repeatedly.
    @discardableResult
    func connect() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        switch masterState {
        case .running:
            return true
        case .failed:
            return false
        case .notStarted:
            break
        }

        if runControlCommand("check") {
            masterState = .running
            return true
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: Self.sshExecutable)
        process.arguments = commonOptions() + [
            "-o", "ControlMaster=yes",
            "-o", "ControlPersist=30m",
            "-o", "ServerAliveInterval=15",
            "-N", "-f",
            host.sshDestination
        ]
        // ssh reads passwords and host-key answers from /dev/tty, so the
        // prompt reaches the terminal pixe was started from. stderr is left
        // attached so connection errors are visible there too.
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            fputs("pixe: ssh: failed to launch \(Self.sshExecutable): \(error.localizedDescription)\n", stderr)
            masterState = .failed
            return false
        }
        process.waitUntilExit()

        if process.terminationStatus == 0 {
            masterState = .running
            Self.installSignalHandlers
            return true
        }
        fputs("pixe: ssh: could not connect to \(host.name)\n", stderr)
        masterState = .failed
        return false
    }

    private func closeMaster() {
        lock.lock()
        let wasRunning = masterState == .running
        masterState = .notStarted
        lock.unlock()
        if wasRunning {
            _ = runControlCommand("exit")
        }
    }

    private func runControlCommand(_ command: String) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: Self.sshExecutable)
        process.arguments = commonOptions() + ["-O", command, host.sshDestination]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return false
        }
        process.waitUntilExit()
        return process.terminationStatus == 0
    }

    private func commonOptions() -> [String] {
        var options = [
            "-o", "ControlPath=\(controlPath)",
            "-o", "ConnectTimeout=10",
        ]
        if let port = host.port {
            options += ["-p", String(port)]
        }
        return options
    }

    // MARK: - Commands

    /// Start `script` on the remote host. Output goes to `stdout`; the caller
    /// waits on the returned process. Returns nil if ssh could not be started.
    func start(script: String, stdout: Any) -> Process? {
        guard connect() else { return nil }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: Self.sshExecutable)
        process.arguments = commonOptions() + [
            // Reuse the master; if it went away, reconnect without prompting.
            "-o", "ControlMaster=auto",
            "-o", "BatchMode=yes",
            "-T",
            host.sshDestination,
            "sh -s"
        ]
        let stdinPipe = Pipe()
        process.standardInput = stdinPipe
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return nil
        }
        // try write(contentsOf:) reports EPIPE as an error; the older
        // write(_:) raises an Objective-C exception instead.
        try? stdinPipe.fileHandleForWriting.write(contentsOf: Data(script.utf8))
        try? stdinPipe.fileHandleForWriting.close()
        return process
    }

    /// Run `script` and collect its stdout.
    func run(script: String) -> (status: Int32, output: Data)? {
        let pipe = Pipe()
        guard let process = start(script: script, stdout: pipe) else { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, data)
    }

    /// Quote a string for POSIX sh.
    static func quote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
