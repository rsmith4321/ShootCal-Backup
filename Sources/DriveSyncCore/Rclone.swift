import Foundation

public enum RunControl: Equatable, Sendable {
    case run
    case pause(String)
    case cancel
}

/// Runs the bundled rclone as a child process.
enum Rclone {
    /// rclone gets no config file. Remotes come from environment variables built from the Keychain,
    /// so a token is never written to disk.
    static let emptyConfig = "/dev/null"

    static func baseEnvironment(_ extra: [String: String]) -> [String: String] {
        // Global RCLONE_* settings in the person's shell could change what a sync deletes.
        var env = ProcessInfo.processInfo.environment.filter { !$0.key.uppercased().hasPrefix("RCLONE_") }
        for (key, value) in extra { env[key] = value }
        return env
    }

    struct Captured {
        var status: Int32
        var stdout: Data
        var stderr: Data
    }

    /// Runs rclone to completion and returns its output.
    static func capture(_ arguments: [String], environment: [String: String] = [:], timeout: TimeInterval = 300) throws -> Captured {
        let process = Process()
        process.executableURL = try Paths.rclone()
        process.arguments = arguments
        process.environment = baseEnvironment(environment)
        let out = Pipe(), err = Pipe()
        process.standardOutput = out
        process.standardError = err
        process.standardInput = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            try? out.fileHandleForReading.close()
            try? out.fileHandleForWriting.close()
            try? err.fileHandleForReading.close()
            try? err.fileHandleForWriting.close()
            throw error
        }
        try? out.fileHandleForWriting.close()
        try? err.fileHandleForWriting.close()
        Spawn.endWithApp(process)
        let group = DispatchGroup()
        var outData = Data(), errData = Data()
        group.enter()
        DispatchQueue.global().async {
            outData = out.fileHandleForReading.readDataToEndOfFile()
            try? out.fileHandleForReading.close()
            group.leave()
        }
        group.enter()
        DispatchQueue.global().async {
            errData = err.fileHandleForReading.readDataToEndOfFile()
            try? err.fileHandleForReading.close()
            group.leave()
        }
        let deadline = Date().addingTimeInterval(timeout)
        while process.isRunning {
            if Date() > deadline || Task.isCancelled {
                stop(process)
                break
            }
            usleep(50_000)
        }
        process.waitUntilExit()
        group.wait()
        return Captured(status: process.terminationStatus, stdout: outData, stderr: errData)
    }

    struct Streamed {
        var status: Int32
        var cancelled: Bool
        var timedOut = false
    }

    /// Runs rclone with `--use-json-log`, passing each structured log record to `onRecord`.
    /// Raw rclone output is never shown or saved: provider errors can include account details.
    static func stream(_ arguments: [String], environment: [String: String],
                       control: () -> RunControl,
                       onPauseChange: (String?) -> Void,
                       onRecord: ([String: Any]) -> Void,
                       deadline: Date? = nil,
                       allowOverrun: Bool = false,
                       stillValid: () throws -> Void = {},
                       engine engineOverride: URL? = nil) throws -> Streamed {
        let process = Process()
        let engine = try engineOverride ?? Paths.rclone()
        process.environment = baseEnvironment(environment)

        // Wait (without starting rclone or allocating pipes/threads) while paused before the first file.
        var paused: String?
        while true {
            if let deadline, Date() >= deadline {
                return Streamed(status: -1, cancelled: false, timedOut: true)
            }
            switch control() {
            case .run: break
            case .cancel: return Streamed(status: -1, cancelled: true)
            case .pause(let reason):
                if paused != reason { paused = reason; onPauseChange(reason) }
                usleep(500_000)
                continue
            }
            break
        }
        if paused != nil { paused = nil; onPauseChange(nil) }
        try stillValid()

        var invocation = arguments
        if let deadline {
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else { return Streamed(status: -1, cancelled: false, timedOut: true) }
            if allowOverrun, let limit = invocation.firstIndex(of: "--max-duration") {
                let duration = invocation.index(after: limit)
                if duration < invocation.endIndex {
                    // rclone starts its soft timer at launch. A pre-start pause has already used part of the window.
                    invocation[duration] = "\(max(1, Int(remaining * 1_000)))ms"
                }
            }
        }

        let gate = Spawn.protectsEngine ? Pipe() : nil
        let launcher: [String]
        if let gate {
            // EOF from a lost worker must stop the launcher before rclone can touch Drive.
            guard fcntl(gate.fileHandleForWriting.fileDescriptor, F_SETFD, FD_CLOEXEC) == 0 else {
                try? gate.fileHandleForReading.close()
                try? gate.fileHandleForWriting.close()
                throw fail("ShootCal Backup couldn't secure the upload process.")
            }
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            launcher = ["-c", "IFS= read -r start && [ \"$start\" = start ] || exit 1; exec \"$@\" </dev/null",
                        "drivesync-engine", engine.path]
            process.standardInput = gate
        } else {
            process.executableURL = engine
            launcher = []
            process.standardInput = FileHandle.nullDevice
        }
        let err = Pipe()
        process.standardError = err
        process.standardOutput = FileHandle.nullDevice
        process.arguments = launcher + invocation
        do {
            try process.run()
        } catch {
            try? err.fileHandleForReading.close()
            try? err.fileHandleForWriting.close()
            try? gate?.fileHandleForReading.close()
            try? gate?.fileHandleForWriting.close()
            throw error
        }
        defer { Spawn.untrackEngine(process.processIdentifier) }

        let lines = LineQueue()
        let reader = Thread {
            let fd = err.fileHandleForReading.fileDescriptor
            var buffer = [UInt8](repeating: 0, count: 65_536)
            var pending = Data()
            while true {
                let n = read(fd, &buffer, buffer.count)
                if n <= 0 { break }
                pending.append(buffer, count: n)
                var start = pending.startIndex
                while let newline = pending[start...].firstIndex(of: 0x0A) {
                    let line = pending[start..<newline]
                    if Self.wanted(line) { lines.push(Data(line)) }
                    start = pending.index(after: newline)
                }
                pending.removeSubrange(pending.startIndex..<start)
            }
            if !pending.isEmpty, Self.wanted(pending) { lines.push(pending) }
            lines.finish()
        }
        reader.start()
        do {
            if let gate {
                try Spawn.protectEngine(process)
                try gate.fileHandleForWriting.write(contentsOf: Data("start\n".utf8))
                try gate.fileHandleForWriting.close()
            } else {
                Spawn.endWithApp(process)
            }
        } catch {
            try? gate?.fileHandleForWriting.close()
            stop(process)
            throw error
        }
        var cancelled = false
        var timedOut = false
        var lastCheck = Date()
        func drain() {
            for line in lines.popAll() {
                // This loop can run for days. Without a pool per record, every parsed log
                // line stays in memory until the backup ends (about 1 GB for 800,000 files).
                autoreleasepool {
                    if let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any] {
                        onRecord(object)
                    }
                }
            }
        }
        while process.isRunning {
            drain()
            if Date().timeIntervalSince(lastCheck) >= 1 {
                lastCheck = Date()
                do {
                    try autoreleasepool { try stillValid() }
                } catch {
                    stop(process, resumeIfPaused: paused != nil)
                    throw error
                }
            }
            switch autoreleasepool(invoking: control) {
            case .cancel:
                stop(process, resumeIfPaused: paused != nil)
                cancelled = true
            case .pause(let reason):
                if paused == nil { process.suspend() }
                if paused != reason { paused = reason; onPauseChange(reason) }
            case .run:
                if paused != nil { process.resume(); paused = nil; onPauseChange(nil) }
            }
            if cancelled { break }
            if let deadline, Date() >= deadline, !allowOverrun || paused != nil {
                stop(process, resumeIfPaused: paused != nil)
                timedOut = true
                break
            }
            usleep(200_000)
        }
        process.waitUntilExit()
        lines.waitUntilFinished()
        drain()
        if paused != nil { onPauseChange(nil) }
        return Streamed(status: process.terminationStatus, cancelled: cancelled, timedOut: timedOut)
    }

    private static func stop(_ process: Process, resumeIfPaused: Bool = false) {
        guard process.isRunning else { return }
        process.terminate()
        if resumeIfPaused { process.resume() }
        let limit = Date().addingTimeInterval(2)
        while process.isRunning, Date() < limit { usleep(50_000) }
        if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        process.waitUntilExit()
    }
}

extension Rclone {
    /// rclone's debug log has several lines for every file it checks. Only two kinds matter:
    /// Google's pacer retries (rate limits) and Compare's "Destination is newer" note.
    /// Dropping the rest before parsing keeps a run over a large archive cheap.
    static func wanted(_ line: Data) -> Bool {
        guard line.range(of: debugLevel, in: line.startIndex..<min(line.endIndex, line.startIndex + 64)) != nil else { return true }
        return keptDebug.contains { line.range(of: $0) != nil }
    }

    private static let debugLevel = Data(#""level":"debug""#.utf8)
    private static let keptDebug = [Data(#""object":"pacer""#.utf8), Data("Destination is newer than source".utf8)]
}

private final class LineQueue: @unchecked Sendable {
    private var items: [Data] = []
    private var finished = false
    private let condition = NSCondition()

    func push(_ line: Data) {
        condition.lock(); items.append(line); condition.unlock()
    }

    func finish() {
        condition.lock(); finished = true; condition.broadcast(); condition.unlock()
    }

    func popAll() -> [Data] {
        condition.lock(); defer { condition.unlock() }
        let out = items
        items.removeAll(keepingCapacity: true)
        return out
    }

    func waitUntilFinished() {
        condition.lock()
        let deadline = Date().addingTimeInterval(5)
        while !finished && condition.wait(until: deadline) {}
        condition.unlock()
    }
}
