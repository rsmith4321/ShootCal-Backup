import CryptoKit
import Darwin
import Foundation

public struct ArchiveSnapshot: Identifiable, Hashable, Sendable {
    public let path: String
    public let date: Date
    public let isDailyArchive: Bool
    public var id: String { path }
}

public struct ArchivedItem: Identifiable, Hashable, Sendable {
    public let name: String
    public let isDirectory: Bool
    public let size: Int64
    let md5: String?
    public var id: String { name }
}

public enum Versions {
    private struct Entry: Decodable {
        let Path: String
        let Name: String
        let IsDir: Bool
        let Size: Int64
        let Hashes: [String: String]?
    }

    private static func listing(_ path: String, pair: FolderPair, options: [String] = [],
                                missingIsEmpty: Bool = false) throws -> [Entry] {
        let args = ["--config", Rclone.emptyConfig, "lsjson", "--use-json-log", "--no-modtime", "--no-mimetype",
                    "--drive-skip-shortcuts", "--drive-skip-gdocs", "--retries", "1"] + options
                   + ["--", "\(pair.remote):\(path)"]
        let result = try Rclone.capture(args, environment: Connections.environment(for: pair.remote))
        try Task.checkCancellation()
        if missingIsEmpty && result.status == 3 { return [] }
        guard result.status == 0 else {
            throw fail(LogReader.googleLimitMessage(in: result.stderr) ?? "Couldn't open the recovery folder. Check the connection and try again.")
        }
        return try JSONDecoder().decode([Entry].self, from: result.stdout)
    }

    public static func snapshots(for pair: FolderPair) async throws -> [ArchiveSnapshot] {
        try PairRules.validate(pair)
        let versionRoot = PairRules.versionRoot(for: pair.destination)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd'T'HH-mm-ss'Z'"
        let runs = try listing(versionRoot, pair: pair, options: ["--dirs-only"], missingIsEmpty: true)
        var snapshots: [ArchiveSnapshot] = runs.compactMap { item in
            let parts = item.Name.split(separator: "_", maxSplits: 1)
            guard parts.count == 2, UUID(uuidString: String(parts[1])) != nil,
                  let date = formatter.date(from: String(parts[0])) else { return nil }
            return ArchiveSnapshot(path: versionRoot + "/" + item.Name, date: date, isDailyArchive: false)
        }
        // Daily archives can contain several sibling pairs. Include a date only when this pair is in it.
        let oldRoot = PairRules.recoveryRoot(for: pair.destination)
        let legacy = try listing(oldRoot, pair: pair, options: ["--dirs-only", "--recursive", "--max-depth", "2",
                                                               "--exclude", "/Versions/**"], missingIsEmpty: true)
        let leaf = PathScalars.lastComponent(of: pair.destination)
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.timeZone = .current
        for item in legacy {
            let parts = PathScalars.split(item.Path)
            guard parts.count == 2, parts[1] == leaf, parts[0].count == 10,
                  let date = formatter.date(from: parts[0]) else { continue }
            snapshots.append(ArchiveSnapshot(path: oldRoot + "/" + item.Path, date: date, isDailyArchive: true))
        }
        guard Set(snapshots.map(\.path)).count == snapshots.count else {
            throw fail("Drive has duplicate recovery folders with the same name. Resolve them in Drive before restoring.")
        }
        return snapshots.sorted { ($0.date, $0.path) > ($1.date, $1.path) }
    }

    private static func safeName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !PathScalars.containsSlash(name) && !PathScalars.containsNull(name)
    }

    private static func path(for snapshot: ArchiveSnapshot, pair: FolderPair, components: [String]) throws -> String {
        try PairRules.validate(pair)
        guard components.allSatisfy(safeName) else { throw fail("Choose a file inside this recovery folder.") }
        let root = PairRules.recoveryRoot(for: pair.destination)
        guard let tailString = PathScalars.dropDirectoryPrefix(root, from: snapshot.path) else {
            throw fail("Choose a version from this folder.")
        }
        let tail = PathScalars.split(tailString, omittingEmptySubsequences: false)
        let leaf = PathScalars.lastComponent(of: pair.destination) ?? ""
        guard tail.allSatisfy(safeName),
              (tail.count == 3 && tail[0] == "Versions" && tail[1] == leaf) ||
              (tail.count == 2 && tail[0] != "Versions" && tail[1] == leaf) else {
            throw fail("Choose a version from this folder.")
        }
        return ([snapshot.path] + components).joined(separator: "/")
    }

    public static func items(in snapshot: ArchiveSnapshot, pair: FolderPair, folders: [String]) async throws -> [ArchivedItem] {
        let entries = try listing(path(for: snapshot, pair: pair, components: folders), pair: pair,
                                  options: ["--hash-type", "md5"])
        guard entries.allSatisfy({ safeName($0.Name) && $0.Path == $0.Name }),
              Set(entries.map(\.Name)).count == entries.count else {
            throw fail("This recovery folder contains ambiguous file names. Open it in Drive to choose by file ID.")
        }
        return entries.map { entry in
            ArchivedItem(name: entry.Name, isDirectory: entry.IsDir, size: entry.Size,
                         md5: entry.Hashes?.first { $0.key.lowercased() == "md5" && !$0.value.isEmpty }?.value)
        }.sorted {
            if $0.isDirectory != $1.isDirectory { return $0.isDirectory }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    /// Publish the fully downloaded file atomically, without replacing an existing file or symlink.
    public static func restore(_ item: ArchivedItem, from snapshot: ArchiveSnapshot, pair: FolderPair,
                               folders: [String], to output: URL) async throws {
        let source = try path(for: snapshot, pair: pair, components: folders + [item.name])
        guard !item.isDirectory, output.isFileURL, safeName(output.lastPathComponent) else { throw fail("Choose a local filename for the restored file.") }
        let fm = FileManager.default
        guard !fm.fileExists(atPath: output.path) else { throw fail("A file already exists there. Choose another name for the restored copy.") }
        let staging = output.deletingLastPathComponent().appendingPathComponent(".drivesync-restore-" + UUID().uuidString)
        try fm.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: staging) }
        let temporary = staging.appendingPathComponent("download")
        let args = ["--config", Rclone.emptyConfig, "copyto", "--use-json-log", "--drive-skip-shortcuts", "--",
                    "\(pair.remote):\(source)", temporary.path]
        var log = LogReader()
        let result = try Rclone.stream(args, environment: Connections.environment(for: pair.remote),
                                       control: { Task.isCancelled ? .cancel : .run }, onPauseChange: { _ in }, onRecord: { log.observe($0) })
        try Task.checkCancellation()
        if result.status != 0, log.endedRateLimited, let limit = log.progress.googleDriveLimit { throw fail(limit.description) }
        guard result.status == 0, let size = try temporary.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              item.size < 0 || Int64(size) == item.size else { throw fail("The download didn't finish. Try restoring the version again.") }
        if let expected = item.md5 {
            let handle = try FileHandle(forReadingFrom: temporary)
            defer { try? handle.close() }
            var hash = Insecure.MD5()
            while let bytes = try handle.read(upToCount: 1024 * 1024), !bytes.isEmpty {
                try Task.checkCancellation()
                hash.update(data: bytes)
            }
            let actual = hash.finalize().map { String(format: "%02x", $0) }.joined()
            guard actual.caseInsensitiveCompare(expected) == .orderedSame else {
                throw fail("The archived file changed since you opened this folder. Refresh its versions and try again.")
            }
        }
        try Task.checkCancellation()
        guard renamex_np(temporary.path, output.path, UInt32(RENAME_EXCL)) == 0 else {
            if errno == EEXIST { throw fail("A file already exists there. Choose another name for the restored copy.") }
            throw fail("Couldn't save the restored file in that location.")
        }
    }
}
