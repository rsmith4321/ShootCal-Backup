import Darwin
import Foundation

/// Bytes and files under one folder, including everything in its subfolders.
public struct FolderTotals: Codable, Equatable, Hashable, Sendable {
    public var bytes: Int64 = 0
    public var files: Int64 = 0

    public init(bytes: Int64 = 0, files: Int64 = 0) {
        self.bytes = bytes
        self.files = files
    }
}

/// Paths of every folder that contains `path`, from the pair root ("") down to its parent
/// folder (for a file) or to the folder itself (`includingSelf`).
func folderAncestors(of path: String, includingSelf: Bool) -> [String] {
    var result = [""]
    let parts = PathScalars.split(path, omittingEmptySubsequences: false)
    let count = includingSelf ? parts.count : parts.count - 1
    guard count > 0 else { return result }
    var current = ""
    for part in parts.prefix(count) {
        current = current.isEmpty ? part : current + "/" + part
        result.append(current)
    }
    return result
}

/// Read-only, per-folder byte totals for the same scope used by a backup.
public enum FolderInventory {
    private static let options = [
        "--config", Rclone.emptyConfig, "--use-json-log", "--no-mimetype", "--no-modtime",
        "--drive-skip-gdocs", "--drive-skip-shortcuts", "--contimeout", "20s", "--timeout", "60s",
        "--retries", "1", "--low-level-retries", "5", "--checkers", "8",
    ]

    /// List only immediate local folders without reading their contents: the ones in scope,
    /// or (`includingUnselected`) every folder apart from system clutter.
    public static func topLevelFolders(_ pair: FolderPair, includingUnselected: Bool = false,
                                       cancelled: @escaping () -> Bool) throws -> [String] {
        try checkCancellation(cancelled)
        try PairRules.validate(pair)
        try SourceCheck.verify(pair)
        let buckets = try list(pair, target: pair.source, flags: ["--dirs-only"], environment: [:],
                               rules: includingUnselected ? Engine.defaultExcludes : nil, cancelled: cancelled).buckets
        try SourceCheck.verify(pair)
        try checkCancellation(cancelled)
        return buckets.keys.sorted()
    }

    public static func scan(_ pair: FolderPair, onDrive: Bool,
                            cancelled: @escaping () -> Bool) throws -> [String: Int64] {
        let buckets = try listing(pair, onDrive: onDrive, tree: false, cancelled: cancelled).buckets
        // A successful whole-folder scan can have no entries at all.
        return buckets.isEmpty && pair.includeSubfolders.isEmpty ? ["": 0] : buckets
    }

    /// Totals for every folder in scope at every depth, keyed by path; "" is the whole pair.
    /// With `ignoringFolderSelection`, folders the person unticked are measured too (the
    /// backup's other filters still apply), so a selection change needs no new scan.
    /// With `allowMissingDestination`, a Drive folder that does not exist yet (such as a new
    /// backup folder before its first upload) reports zero bytes and zero files instead of failing.
    public static func tree(_ pair: FolderPair, onDrive: Bool, ignoringFolderSelection: Bool = false,
                            allowMissingDestination: Bool = false,
                            cancelled: @escaping () -> Bool) throws -> [String: FolderTotals] {
        var tree = try listing(pair, onDrive: onDrive, tree: true,
                               rules: ignoringFolderSelection ? Engine.selectionFreeRules(for: pair) : nil,
                               allowMissingDestination: allowMissingDestination,
                               cancelled: cancelled).tree
        if tree[""] == nil { tree[""] = FolderTotals() }
        return tree
    }

    private static func listing(_ pair: FolderPair, onDrive: Bool, tree: Bool, rules: [String]? = nil,
                                allowMissingDestination: Bool = false,
                                cancelled: @escaping () -> Bool) throws -> Inventory {
        try checkCancellation(cancelled)
        try PairRules.validate(pair)
        if !onDrive { try SourceCheck.verify(pair) }
        let target = onDrive ? Engine.target(pair) : pair.source
        let environment = onDrive ? try Engine.environment(pair) : [:]

        // lsjson also accepts a file as its target. A destination that has
        // become a file is unavailable for a folder inventory.
        if onDrive {
            var root = Data()
            let stat = try runListing(["lsjson", target, "--stat"] + options, environment: environment, cancelled: cancelled) {
                guard root.count + $0.count <= 1_048_576 else { throw invalidListing() }
                root.append($0)
            }
            if stat.status != 0 {
                if allowMissingDestination, isMissingDestination(status: stat.status, stderr: stat.stderr) {
                    return Inventory(buildsTree: tree)
                }
                if let limit = LogReader.googleLimitMessage(in: stat.stderr) { throw fail(limit) }
                throw invalidListing()
            }
            guard let entry = try? JSONDecoder().decode(Entry.self, from: root), entry.isDir else {
                throw fail("The Drive destination folder isn't available.")
            }
        }

        let flags = onDrive ? ["--recursive", "--fast-list"] : ["--recursive"]
        let inventory = try list(pair, target: target, flags: flags, environment: environment,
                                 rules: rules, tree: tree, cancelled: cancelled)
        if !onDrive { try SourceCheck.verify(pair) }
        try checkCancellation(cancelled)
        return inventory
    }

    private static func list(_ pair: FolderPair, target: String, flags: [String], environment: [String: String],
                             rules: [String]? = nil, tree: Bool = false, cancelled: () -> Bool) throws -> Inventory {
        let args = ["lsjson", target] + flags + options
            + (rules ?? Engine.filterRules(for: pair)).flatMap { ["--filter", $0] }
        var inventory = Inventory(buildsTree: tree)
        let result = try runListing(args, environment: environment, cancelled: cancelled) { chunk in
            try inventory.consume(chunk)
        }
        guard result.status == 0 else {
            if let limit = LogReader.googleLimitMessage(in: result.stderr) { throw fail(limit) }
            throw invalidListing()
        }
        guard inventory.state == .finished, inventory.pending.isEmpty else { throw invalidListing() }
        return inventory
    }

    /// rclone exits with status 3 (directory not found) or 4 (object not found) when a
    /// destination folder does not exist yet on an accessible remote.
    static func isMissingDestination(status: Int32, stderr: Data) -> Bool {
        guard status == 3 || status == 4, LogReader.googleLimitMessage(in: stderr) == nil else { return false }
        for line in stderr.split(separator: 0x0A) {
            guard let record = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                  let message = record["msg"] as? String else { continue }
            let lower = message.lowercased()
            if lower.contains("directory not found") || lower.contains("object not found") {
                return true
            }
        }
        return false
    }

    private struct Entry: Decodable {
        let path: String
        let size: Int64
        let isDir: Bool

        enum CodingKeys: String, CodingKey {
            case path = "Path", size = "Size", isDir = "IsDir"
        }
    }

    private struct Inventory {
        enum State { case start, entries, finished }
        var state = State.start
        var pending = Data()
        var buckets: [String: Int64] = [:]
        var tree: [String: FolderTotals] = [:]
        let buildsTree: Bool
        let decoder = JSONDecoder()

        init(buildsTree: Bool = false) { self.buildsTree = buildsTree }

        mutating func consume(_ chunk: Data) throws {
            // The bundled lsjson writes the opening bracket, one escaped JSON
            // object per line, and the closing bracket. Buffer only one record.
            for line in chunk.split(separator: 0x0A, omittingEmptySubsequences: false).dropLast() {
                pending.append(contentsOf: line)
                guard pending.count <= 1_048_576 else { throw invalidListing() }
                try parseLine()
                pending.removeAll(keepingCapacity: true)
            }
            if let lastNewline = chunk.lastIndex(of: 0x0A) {
                pending.append(contentsOf: chunk[chunk.index(after: lastNewline)...])
            } else {
                pending.append(chunk)
            }
            guard pending.count <= 1_048_576 else { throw invalidListing() }
        }

        mutating func parseLine() throws {
            if pending == Data([0x5B]), state == .start {
                state = .entries
                return
            }
            guard state == .entries else { throw invalidListing() }
            if pending == Data([0x5D]) {
                state = .finished
                return
            }
            if pending.last == 0x2C { pending.removeLast() }
            guard let entry = try? decoder.decode(Entry.self, from: pending), !entry.path.isEmpty else {
                throw invalidListing()
            }
            let top = PathScalars.split(entry.path, maxSplits: 1, omittingEmptySubsequences: false)
            guard !top[0].isEmpty else { throw invalidListing() }
            if buildsTree {
                guard entry.isDir || entry.size >= 0 else { throw invalidListing() }
                for folder in folderAncestors(of: entry.path, includingSelf: entry.isDir) {
                    var totals = tree[folder, default: FolderTotals()]
                    if !entry.isDir {
                        let (size, overflow) = totals.bytes.addingReportingOverflow(entry.size)
                        guard !overflow else { throw invalidListing() }
                        totals.bytes = size
                        totals.files += 1
                    }
                    tree[folder] = totals
                }
                return
            }
            if entry.isDir {
                if top.count == 1 { buckets[top[0], default: 0] += 0 }
                return
            }
            guard entry.size >= 0 else { throw invalidListing() }
            let bucket = top.count == 1 ? "" : top[0]
            let (size, overflow) = buckets[bucket, default: 0].addingReportingOverflow(entry.size)
            guard !overflow else { throw invalidListing() }
            buckets[bucket] = size
        }
    }

    private static func checkCancellation(_ cancelled: () -> Bool) throws {
        if cancelled() || Task.isCancelled { throw CancellationError() }
    }

    private static func invalidListing() -> Error {
        fail("ShootCal Backup couldn't read a complete folder inventory.")
    }

    private static func runListing(_ arguments: [String], environment: [String: String],
                                   cancelled: () -> Bool, consume: (Data) throws -> Void) throws -> (status: Int32, stderr: Data) {
        try checkCancellation(cancelled)
        let process = Process()
        process.executableURL = try Paths.rclone()
        process.arguments = arguments
        process.environment = Rclone.baseEnvironment(environment)
        process.standardInput = FileHandle.nullDevice
        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe
        do {
            try process.run()
        } catch {
            try? outPipe.fileHandleForReading.close()
            try? outPipe.fileHandleForWriting.close()
            try? errPipe.fileHandleForReading.close()
            try? errPipe.fileHandleForWriting.close()
            throw error
        }
        try? outPipe.fileHandleForWriting.close()
        try? errPipe.fileHandleForWriting.close()
        Spawn.endWithApp(process)
        defer {
            try? outPipe.fileHandleForReading.close()
            try? errPipe.fileHandleForReading.close()
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            process.waitUntilExit()
        }

        let outFD = outPipe.fileHandleForReading.fileDescriptor
        let errFD = errPipe.fileHandleForReading.fileDescriptor
        var outOpen = true
        var errOpen = true
        var stderrData = Data()
        let maxStderr = 65_536
        var buffer = [UInt8](repeating: 0, count: 16_384)
        while outOpen || errOpen {
            try checkCancellation(cancelled)
            var events = [
                pollfd(fd: outOpen ? outFD : -1, events: Int16(POLLIN), revents: 0),
                pollfd(fd: errOpen ? errFD : -1, events: Int16(POLLIN), revents: 0),
            ]
            let ready = poll(&events, 2, 100)
            if ready == 0 || (ready == -1 && errno == EINTR) { continue }
            guard ready > 0 else { throw invalidListing() }

            if outOpen, events[0].revents != 0 {
                if events[0].revents & Int16(POLLNVAL | POLLERR) != 0 { throw invalidListing() }
                if events[0].revents & Int16(POLLIN | POLLHUP) != 0 {
                    let count = read(outFD, &buffer, buffer.count)
                    if count == 0 {
                        outOpen = false
                    } else if count > 0 {
                        try consume(Data(buffer.prefix(count)))
                    } else if errno != EINTR {
                        throw invalidListing()
                    }
                }
            }

            if errOpen, events[1].revents != 0 {
                if events[1].revents & Int16(POLLNVAL | POLLERR) != 0 {
                    errOpen = false
                } else if events[1].revents & Int16(POLLIN | POLLHUP) != 0 {
                    let count = read(errFD, &buffer, buffer.count)
                    if count == 0 {
                        errOpen = false
                    } else if count > 0 {
                        stderrData.append(buffer, count: count)
                        if stderrData.count > maxStderr {
                            stderrData = Data(stderrData.suffix(maxStderr))
                        }
                    } else if errno != EINTR {
                        errOpen = false
                    }
                }
            }
        }

        // If the pipes close before the process exits, keep honoring cancellation.
        while process.isRunning {
            try checkCancellation(cancelled)
            usleep(50_000)
        }
        try checkCancellation(cancelled)
        return (process.terminationStatus, stderrData)
    }
}
