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
        "--config", Rclone.emptyConfig, "--no-mimetype", "--no-modtime",
        "--drive-skip-gdocs", "--drive-skip-shortcuts", "--contimeout", "20s", "--timeout", "30s",
        "--retries", "1", "--low-level-retries", "1", "--checkers", "2",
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
    public static func tree(_ pair: FolderPair, onDrive: Bool, ignoringFolderSelection: Bool = false,
                            cancelled: @escaping () -> Bool) throws -> [String: FolderTotals] {
        var tree = try listing(pair, onDrive: onDrive, tree: true,
                               rules: ignoringFolderSelection ? Engine.selectionFreeRules(for: pair) : nil,
                               cancelled: cancelled).tree
        if tree[""] == nil { tree[""] = FolderTotals() }
        return tree
    }

    private static func listing(_ pair: FolderPair, onDrive: Bool, tree: Bool, rules: [String]? = nil,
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
            try readListing(["lsjson", target, "--stat"] + options, environment: environment, cancelled: cancelled) {
                guard root.count + $0.count <= 1_048_576 else { throw invalidListing() }
                root.append($0)
            }
            guard let entry = try? JSONDecoder().decode(Entry.self, from: root), entry.isDir else {
                throw fail("The Drive destination folder isn't available.")
            }
        }

        let inventory = try list(pair, target: target, flags: ["--recursive"], environment: environment,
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
        try readListing(args, environment: environment, cancelled: cancelled) { chunk in
            try inventory.consume(chunk)
        }
        guard inventory.state == .finished, inventory.pending.isEmpty else { throw invalidListing() }
        return inventory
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

    private static func readListing(_ arguments: [String], environment: [String: String],
                                    cancelled: () -> Bool, consume: (Data) throws -> Void) throws {
        try checkCancellation(cancelled)
        let process = Process()
        process.executableURL = try Paths.rclone()
        process.arguments = arguments
        process.environment = Rclone.baseEnvironment(environment)
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let pipe = Pipe()
        process.standardOutput = pipe
        do {
            try process.run()
        } catch {
            try? pipe.fileHandleForReading.close()
            try? pipe.fileHandleForWriting.close()
            throw error
        }
        try? pipe.fileHandleForWriting.close()
        Spawn.endWithApp(process)
        defer {
            try? pipe.fileHandleForReading.close()
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            process.waitUntilExit()
        }

        let fd = pipe.fileHandleForReading.fileDescriptor
        var event = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        var buffer = [UInt8](repeating: 0, count: 16_384)
        while true {
            try checkCancellation(cancelled)
            let ready = poll(&event, 1, 100)
            if ready == 0 || (ready == -1 && errno == EINTR) { continue }
            guard ready > 0, event.revents & Int16(POLLNVAL | POLLERR) == 0 else { throw invalidListing() }
            let count = read(fd, &buffer, buffer.count)
            if count == 0 { break }
            if count == -1 && errno == EINTR { continue }
            guard count > 0 else { throw invalidListing() }
            try consume(Data(buffer.prefix(count)))
        }

        // If the pipe closes before the process exits, keep honoring cancellation.
        while process.isRunning {
            try checkCancellation(cancelled)
            usleep(50_000)
        }
        try checkCancellation(cancelled)
        guard process.terminationStatus == 0 else { throw invalidListing() }
    }
}
