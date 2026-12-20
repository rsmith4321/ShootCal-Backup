import Foundation

/// Records why a backup process ended, so a run that stops early never leaves only a guess.
/// Background processes write to `logs/worker.log` (see `Spawn.detached`); the last exit
/// reason is kept in `runtime/worker-exit.json` for the status repair to show.
enum WorkerLife {
    struct Exit: Codable, Equatable {
        var pid: Int32
        var command: String
        var reason: String
        var at: Date
    }

    static let logLimit: UInt64 = 1_000_000
    private static var sources: [DispatchSourceSignal] = []
    private static let queue = DispatchQueue(label: "DriveSync.worker-signals")
    private static let logLock = NSLock()
    private static var attachedToLog = false

    static var exitURL: URL { get throws { try Paths.directory("runtime").appendingPathComponent("worker-exit.json") } }
    static var logURL: URL { get throws { try Paths.directory("logs").appendingPathComponent("worker.log") } }

    static var command: String { CommandLine.arguments.dropFirst().first ?? "" }

    /// Background commands keep running when a terminal or the app that started them goes away.
    /// `run` in a terminal still stops on hang-up, and records it.
    static func begin() {
        signal(SIGPIPE, SIG_IGN)
        let detached = ["__worker", "__nightly", "__agent", "__retry"].contains(command)
        var stopping: [Int32] = [SIGTERM, SIGINT]
        if detached { signal(SIGHUP, SIG_IGN) } else { stopping.append(SIGHUP) }
        for number in stopping {
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: queue)
            source.setEventHandler {
                record("It was asked to quit (\(name(of: number))) by macOS or another app.")
                _exit(128 + number)
            }
            source.resume()
            sources.append(source)
        }
    }

    static func name(of signal: Int32) -> String {
        switch signal {
        case SIGTERM: "SIGTERM"
        case SIGINT: "SIGINT"
        case SIGHUP: "SIGHUP"
        case SIGKILL: "SIGKILL"
        default: "signal \(signal)"
        }
    }

    static func log(_ message: String) {
        let stamp = ISO8601DateFormatter().string(from: Date())
        let line = Data("\(stamp) [\(getpid()) \(command)] \(message)\n".utf8)
        logLock.withLock {
            if command == "__agent", !attachedToLog {
                attachedToLog = true
                if let fd = openLog() {
                    _ = dup2(fd, STDERR_FILENO)
                    close(fd)
                }
            }
            FileHandle.standardError.write(line)
        }
    }

    /// Call when a backup process is about to end without finishing its run.
    static func record(_ reason: String) {
        log("Stopping: \(reason)")
        guard let url = try? exitURL else { return }
        try? JSON.write(Exit(pid: getpid(), command: command, reason: reason, at: Date()), to: url)
    }

    /// The reason recorded by a process that ended after `date`, removed once read.
    static func takeExit(since date: Date) -> Exit? {
        guard let url = try? exitURL, let exit = try? JSON.read(Exit.self, at: url) else { return nil }
        JSON.remove(url)
        return exit.at >= date ? exit : nil
    }

    /// Opens the shared log for a background process, starting a new file past the size limit.
    static func openLog() -> Int32? {
        guard let url = try? logURL else { return nil }
        let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? UInt64) ?? 0
        if size > logLimit {
            let old = url.deletingPathExtension().appendingPathExtension("1.log")
            try? FileManager.default.removeItem(at: old)
            try? FileManager.default.moveItem(at: url, to: old)
        }
        let fd = open(url.path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return nil }
        if fd < 3 {
            let hi = fcntl(fd, F_DUPFD_CLOEXEC, 3)
            close(fd)
            return hi >= 0 ? hi : nil
        }
        return fd
    }
}
