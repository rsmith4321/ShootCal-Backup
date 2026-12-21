import CryptoKit
import Foundation

public enum ItemStatus: String, Codable, Sendable, CaseIterable {
    case new, changed, same, newerOnDrive, onlyOnDrive

    public var label: String {
        switch self {
        case .new: "New"
        case .changed: "Changed"
        case .same: "Same"
        case .newerOnDrive: "Newer on Drive"
        case .onlyOnDrive: "Only on Drive"
        }
    }
}

public struct Tally: Codable, Hashable, Sendable {
    public var files: Int64 = 0
    public var bytes: Int64 = 0
    public init(files: Int64 = 0, bytes: Int64 = 0) { self.files = files; self.bytes = bytes }
}

public struct StatusTallies: Codable, Hashable, Sendable {
    public var new = Tally(), changed = Tally(), same = Tally(), onlyOnDrive = Tally()
    public var newerOnDrive = Tally()
    public init() {}

    public subscript(status: ItemStatus) -> Tally {
        get {
            switch status {
            case .new: new
            case .changed: changed
            case .same: same
            case .newerOnDrive: newerOnDrive
            case .onlyOnDrive: onlyOnDrive
            }
        }
        set {
            switch status {
            case .new: new = newValue
            case .changed: changed = newValue
            case .same: same = newValue
            case .newerOnDrive: newerOnDrive = newValue
            case .onlyOnDrive: onlyOnDrive = newValue
            }
        }
    }

    public var upload: Tally { Tally(files: new.files + changed.files, bytes: new.bytes + changed.bytes) }
    public var hasDifferences: Bool { new.files + changed.files + newerOnDrive.files + onlyOnDrive.files > 0 }
}

/// One folder or file in the Compare tree. Files that are the same on both sides are
/// only counted, so a 750,000-file archive stays light.
public struct CompareNode: Identifiable, Hashable, Sendable {
    public var id: String { path.isEmpty ? "/" : path }
    public var name: String
    public var path: String
    public var isFolder: Bool
    public var status: ItemStatus?
    public var size: Int64?
    public var tallies: StatusTallies
    public var children: [CompareNode]?
    /// Files not listed because the folder has very many differences.
    public var hiddenFiles: Int64 = 0
}

public struct CompareResult: Hashable, Sendable {
    public var pairID: UUID
    public var date: Date
    public var root: CompareNode
    public var tallies: StatusTallies { root.tallies }
    public var pendingFolderCreations: Int
    public var googleDriveLimit: GoogleDriveLimit?
    public var hasUpdates: Bool { tallies.upload.files > 0 || pendingFolderCreations > 0 }
    /// Drive files that a Mirror would move to `_Replaced`, in order.
    public var removals: [String]
    public var removalDigest: String
    public var mirrorReady: Bool
    public var mirrorBlockedReason: String?
}

struct PairOutcome {
    var state: RunState
    var message: String?
    var progress: TransferProgress
    var uploadedFiles: Int64 = 0
    var uploadedBytes: Int64 = 0
    var removedFiles: Int64 = 0
    var errors: [String] = []
}

enum CompareInterruption: LocalizedError {
    case cancelled(TransferProgress), timeLimit(TransferProgress), rateLimited(TransferProgress)

    var errorDescription: String? {
        switch self {
        case .cancelled: "Compare was stopped."
        case .timeLimit: "The time limit was reached while comparing the folders."
        case .rateLimited(let progress): progress.googleDriveLimit?.description ?? "Google Drive limited this comparison."
        }
    }
}

public enum Engine {
    static let maxMirrorRemovals = 10_000
    /// A Mirror run nobody reviewed (nightly, Back Up Now, the command line) removes at most
    /// this many files. Above it, the person reviews the list from Compare first.
    public static let unattendedRemovalLimit = 1_000
    static let maxFilesPerFolder = 1_000

    public static let defaultExcludes = [
        "- .DS_Store", "- ._*", "- Icon?", "- .Spotlight-V100/**", "- .Trashes/**", "- .fseventsd/**",
        "- .TemporaryItems/**", "- .drivesync-restore-*/**", "- /\(PairRules.reserved)/**",
    ]

    static func escapeGlob(_ text: String) -> String {
        let metacharacters = "*?[]{}\\".unicodeScalars
        var out = ""
        for scalar in text.unicodeScalars {
            if metacharacters.contains(scalar) { out.append("\\") }
            out.unicodeScalars.append(scalar)
        }
        return out
    }

    static func presetExclusionRules(_ presets: [ExclusionPreset]) -> [String] {
        ExclusionPreset.ordered(presets).flatMap { preset in
            switch preset {
            case .developmentCaches:
                ["node_modules", ".build", "DerivedData", "__pycache__", ".pytest_cache", ".mypy_cache",
                 ".ruff_cache", ".next/cache", ".turbo/cache", ".wrangler/tmp", ".idea/caches",
                 ".parcel-cache"].map { "- \($0)/**" }
            case .lightroomCaches:
                // Both ordinary and Smart Previews have this package suffix.
                ["- * Previews.lrdata/**", "- Camera Raw Cache/**", "- CameraRaw/Cache/**",
                 "- Adobe Camera Raw 2/**", "- Adobe Camera Raw BigTableGroupCache/**"]
            case .temporaryFiles:
                ["- *.tmp", "- *.temp"]
            }
        }
    }

    /// Generates case-insensitive rclone exclude rules covering both regular files (`*.ext`)
    /// and macOS package directories (`*.ext/**`) so bundle extensions like `.lrdata` are pruned.
    static func fileTypeExclusionRules(_ fileTypes: [String]) -> [String] {
        let classUnsafe = CharacterSet(charactersIn: "*?[]{}\\-^!")
        return FileTypeExclusion.ordered(fileTypes).compactMap { FileTypeExclusion.normalize($0) }.flatMap { ext in
            var pattern = ""
            for scalar in ext.unicodeScalars {
                let text = String(scalar)
                let lower = text.lowercased()
                let upper = text.uppercased()
                if lower != upper,
                   lower.unicodeScalars.count == 1,
                   upper.unicodeScalars.count == 1,
                   let l = lower.unicodeScalars.first,
                   let u = upper.unicodeScalars.first,
                   !classUnsafe.contains(l), !classUnsafe.contains(u) {
                    pattern += "[\(lower)\(upper)]"
                } else {
                    pattern += escapeGlob(text)
                }
            }
            return ["- *.\(pattern)", "- *.\(pattern)/**"]
        }
    }

    public static func filterRules(for pair: FolderPair) -> [String] {
        // rclone uses the first applicable rule. A selected folder exclusion takes
        // precedence over an include rule that would otherwise copy from that folder.
        let folderExclusions = literalFolderExclusionRules(pair.excludedSubfolders)
        var rules = defaultExcludes + folderExclusions + presetExclusionRules(pair.exclusionPresets)
            + fileTypeExclusionRules(pair.excludedFileTypes) + pair.filters
        if !pair.includeSubfolders.isEmpty {
            if pair.filters.contains(where: { PathScalars.startsWithBytes($0, "+ ") }) {
                // rclone uses the first matching rule. Establish the folder boundary before
                // evaluating custom includes, which otherwise also match outside the picks.
                let outside = SubfolderScope(names: pair.includeSubfolders).outsidePattern
                rules = ["- /*", "- /{{\(outside)}}/**"] + rules
            }
            rules += pair.includeSubfolders.sorted().map { "+ /\(unicodeSpellingPath($0))/**" }
            rules.append("- *")
        }
        return rules
    }

    /// The backup's rules without its folder selection: system clutter, presets, file types and extra filters.
    static func selectionFreeRules(for pair: FolderPair) -> [String] {
        defaultExcludes + presetExclusionRules(pair.exclusionPresets) + fileTypeExclusionRules(pair.excludedFileTypes) + pair.filters
    }

    static func commonArguments(_ profile: Profile, logLevel: String = "DEBUG") -> [String] {
        [
            "--config", Rclone.emptyConfig,
            "--use-json-log", "--log-level", logLevel,
            "--stats", "1s", "--stats-log-level", "NOTICE", "--stats-file-name-length", "0",
            "--fast-list", "--transfers", String(profile.transfers), "--checkers", String(max(8, profile.transfers * 2)),
            "--drive-chunk-size", "\(profile.chunkSizeMB)M",
            "--drive-stop-on-upload-limit", "--drive-skip-gdocs", "--drive-skip-shortcuts",
            // Recreate the whole folder tree on Drive, including folders that are still empty.
            "--create-empty-src-dirs",
        ]
    }

    static func target(_ pair: FolderPair) -> String { "\(pair.remote):\(pair.destination)" }

    static func environment(_ pair: FolderPair) throws -> [String: String] {
        try Connections.environment(for: pair.remote)
    }

    static func comparisonArguments(_ pair: FolderPair, mode: SyncMode) -> [String] {
        var args = mode == .update ? ["--update"] : []
        if pair.compareByChecksum { args.append("--checksum") }
        return args
    }

    private static func isExcluded(_ path: String, by folders: Set<String>) -> Bool {
        guard !folders.isEmpty else { return false }
        if folders.contains(path) { return true }
        let scalars = path.unicodeScalars
        return scalars.indices.contains { scalars[$0] == "/" && folders.contains(String(scalars[..<$0])) }
    }

    /// Compare and Mirror write their lists to the temporary folder and remove them when done.
    /// A process that was killed partway leaves its list behind (about 100 MB for a large
    /// archive), so clear any that haven't changed for two days.
    static func sweepTemporaryFiles(now: Date = Date()) {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory
        guard let names = try? fm.contentsOfDirectory(atPath: folder.path) else { return }
        for name in names where name.hasPrefix("drivesync-") {
            let url = folder.appendingPathComponent(name)
            guard let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey]),
                  values.isRegularFile == true, let modified = values.contentModificationDate,
                  now.timeIntervalSince(modified) > 2 * 86_400 else { continue }
            try? fm.removeItem(at: url)
        }
    }

    // MARK: Compare

    public static func compare(_ pair: FolderPair, profile: Profile,
                               mode: SyncMode? = nil, deadline: Date? = nil,
                               control: @escaping () -> RunControl = { .run },
                               progress: (TransferProgress) -> Void = { _ in }) throws -> CompareResult {
        try PairRules.validate(pair)
        try SourceCheck.verify(pair)
        let env = try environment(pair)
        sweepTemporaryFiles()
        let combined = FileManager.default.temporaryDirectory.appendingPathComponent("drivesync-\(UUID().uuidString).txt")
        defer { JSON.remove(combined) }
        var sizes: [String: Int64] = [:]
        var newerOnDrive = Set<String>()
        var foldersToCreate = Set<String>()
        var removalRecords = 0
        var duplicates = false
        var log = LogReader()
        let excludedFolders = Set(pair.excludedSubfolders)
        let effectiveMode = mode ?? pair.mode
        let args = ["sync", pair.source, target(pair), "--dry-run", "--combined", combined.path]
            // rclone reports a newer destination as a combined-file match. Its debug
            // record is what distinguishes that protection from identical content.
            + commonArguments(profile)
            + comparisonArguments(pair, mode: effectiveMode)
            + filterRules(for: pair).flatMap { ["--filter", $0] }
        let result = try Rclone.stream(args, environment: env, control: control, onPauseChange: { reason in
            log.progress.paused = reason != nil
            log.progress.pauseReason = reason
            progress(log.progress)
        }, onRecord: { record in
            let previousLimit = log.progress.googleDriveLimit
            log.observe(record)
            if record["stats"] != nil || log.progress.googleDriveLimit != previousLimit { progress(log.progress) }
            let message = record["msg"] as? String ?? ""
            if message.hasPrefix("Duplicate object found in ") || message.hasPrefix("Duplicate directory found in ") {
                duplicates = true
            }
            guard let object = record["object"] as? String else { return }
            if message == "Destination is newer than source, skipping" { newerOnDrive.insert(object) }
            guard let skipped = record["skipped"] as? String, !isExcluded(object, by: excludedFolders) else { return }
            if skipped == "make directory", !object.isEmpty { foldersToCreate.insert(object) }
            let size = (record["size"] as? NSNumber)?.int64Value ?? 0
            if skipped == "copy" || skipped == "delete" { sizes[object] = size }
            if skipped == "delete" { removalRecords += 1 }
        }, deadline: deadline, stillValid: { try SourceCheck.verify(pair) })
        log.finish()
        if result.timedOut { throw CompareInterruption.timeLimit(log.progress) }
        if result.cancelled { throw CompareInterruption.cancelled(log.progress) }
        if result.status != 0, log.endedRateLimited { throw CompareInterruption.rateLimited(log.progress) }
        guard result.status == 0 else {
            throw fail(log.diagnostic ?? "Compare couldn't finish (rclone exit \(result.status)). Check the connection and folders.")
        }
        return try buildResult(pair: pair, combined: combined, sizes: sizes, newerOnDrive: newerOnDrive,
                               pendingFolderCreations: foldersToCreate.count,
                               removalRecords: removalRecords, duplicates: duplicates, googleDriveLimit: log.progress.googleDriveLimit)
    }

    static func buildResult(pair: FolderPair, combined: URL, sizes: [String: Int64], newerOnDrive: Set<String>,
                            pendingFolderCreations: Int, removalRecords: Int, duplicates: Bool,
                            googleDriveLimit: GoogleDriveLimit?) throws -> CompareResult {
        let builder = TreeBuilder(name: pair.displayName, path: "")
        var removals: [String] = []
        // The deletion list bypasses normal rclone filters. Independently protect the
        // excluded folder and any canonically-equivalent spelling before approving files.
        let excludedFolders = Set(pair.excludedSubfolders)
        guard let handle = FileHandle(forReadingAtPath: combined.path) else {
            throw fail("Compare couldn't read its results.")
        }
        defer { try? handle.close() }
        var pending = Data()
        func handleLine(_ data: Data) throws {
            guard !data.isEmpty else { return }
            let s0 = data.startIndex
            guard data.count > 2, data[data.index(after: s0)] == 0x20,
                  let path = String(data: data[data.index(s0, offsetBy: 2)...], encoding: .utf8),
                  !path.isEmpty else {
                throw fail("Compare found a file name it can't read (it may contain a line break).")
            }
            let status: ItemStatus
            switch data[s0] {
            case UInt8(ascii: "+"): status = .new
            case UInt8(ascii: "*"): status = .changed
            case UInt8(ascii: "="): status = newerOnDrive.contains(path) ? .newerOnDrive : .same
            case UInt8(ascii: "-"): status = .onlyOnDrive
            case UInt8(ascii: "!"): throw fail("rclone couldn't compare one or more files. Try Compare again.")
            default: throw fail("Compare found an entry it doesn't understand.")
            }
            guard !isExcluded(path, by: excludedFolders) else { return }
            if status == .onlyOnDrive { removals.append(path) }
            builder.add(path: path, status: status, size: status == .same ? nil : sizes[path])
        }
        while true {
            // Each chunk is an autoreleased buffer. Free it before reading the next one.
            let chunk = autoreleasepool { handle.readData(ofLength: 1 << 20) }
            if chunk.isEmpty { break }
            pending.append(chunk)
            var start = pending.startIndex
            while let newline = pending[start...].firstIndex(of: 0x0A) {
                try handleLine(pending.subdata(in: start..<newline))
                start = pending.index(after: newline)
            }
            pending.removeSubrange(pending.startIndex..<start)
        }
        try handleLine(pending)

        let root = builder.build()
        // rclone checks files in parallel, so its output order varies between runs.
        removals.sort()
        var blocked: String?
        if duplicates {
            blocked = "Drive has two files with the same name in one folder. Mirror is off until that's fixed in Drive."
        } else if removals.count != removalRecords {
            blocked = "Some file names couldn't be matched exactly, so Mirror is off for this folder."
        } else if removals.count > maxMirrorRemovals {
            blocked = "More than \(maxMirrorRemovals.formatted()) files would be removed. Mirror is off to protect the archive; check that the right folder is selected."
        } else if !removals.isEmpty && root.tallies.same.files + root.tallies.newerOnDrive.files + root.tallies.upload.files == 0 {
            blocked = "The local folder looks empty, so Mirror would remove everything on Drive. Check that the right folder and drive are connected."
        }
        return CompareResult(pairID: pair.id, date: Date(), root: root, pendingFolderCreations: pendingFolderCreations,
                             googleDriveLimit: googleDriveLimit, removals: removals,
                             removalDigest: digest(pair: pair, removals: removals),
                             mirrorReady: blocked == nil, mirrorBlockedReason: blocked)
    }

    static func digest(pair: FolderPair, removals: [String]) -> String {
        var hasher = SHA256()
        for part in [pair.id.uuidString, pair.source, pair.remote, pair.destination, String(pair.compareByChecksum)] + filterRules(for: pair) {
            hasher.update(data: Data(part.utf8)); hasher.update(data: Data([0]))
        }
        for path in removals { hasher.update(data: Data(path.utf8)); hasher.update(data: Data([1])) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    // MARK: Copy and Mirror

    static func run(_ pair: FolderPair, profile: Profile, mode: SyncMode, approvedDigest: String?, deadline: Date?,
                    control: @escaping () -> RunControl, copied: @escaping (String, Int64?) -> Void = { _, _ in },
                    progress: @escaping (TransferProgress) -> Void) throws -> PairOutcome {
        try PairRules.validate(pair)
        try SourceCheck.verify(pair)
        let env = try environment(pair)
        var removals: [String] = []
        var heldBack: String?
        var earlier = TransferProgress()
        if mode == .mirror {
            let fresh: CompareResult
            do {
                fresh = try compare(pair, profile: profile, mode: .mirror, deadline: deadline,
                                    control: control, progress: progress)
            } catch let reason as CompareInterruption {
                switch reason {
                case .timeLimit(let progress):
                    return PairOutcome(state: .timeLimit, message: reason.localizedDescription, progress: progress)
                case .cancelled(let progress):
                    return PairOutcome(state: .cancelled, message: "Stopped.", progress: progress)
                case .rateLimited(let progress):
                    return PairOutcome(state: .quota, message: reason.localizedDescription, progress: progress)
                }
            }
            earlier.googleDriveLimit = fresh.googleDriveLimit
            if let approvedDigest {
                guard fresh.mirrorReady else { throw fail(fresh.mirrorBlockedReason ?? "Mirror is off for this folder.") }
                guard fresh.removalDigest == approvedDigest else {
                    throw fail("The list of files Mirror would remove has changed since you reviewed it. Compare again and review it.")
                }
                removals = fresh.removals
            } else if !fresh.mirrorReady {
                heldBack = fresh.mirrorBlockedReason ?? "Mirror is off for this folder."
            } else if fresh.removals.count > unattendedRemovalLimit {
                heldBack = "\(fresh.removals.count.formatted()) files would be removed, more than the \(unattendedRemovalLimit.formatted()) a Mirror run removes on its own. Compare this folder and review the list to remove them."
            } else {
                removals = fresh.removals
            }
        }
        let backup = "\(pair.remote):\(PairRules.versionBackupPath(for: pair.destination))"
        var args = ["copy", pair.source, target(pair), "--backup-dir", backup] + commonArguments(profile)
            + comparisonArguments(pair, mode: mode)
            + filterRules(for: pair).flatMap { ["--filter", $0] }
        if let deadline {
            let milliseconds = Int(deadline.timeIntervalSinceNow * 1_000)
            if milliseconds < 1 {
                return PairOutcome(state: .timeLimit, message: "The time limit was reached before this folder started.", progress: earlier)
            }
            args += ["--max-duration", "\(milliseconds)ms", "--cutoff-mode", "soft"]
        }
        var outcome = try step(args, env: env, pair: pair, deadline: deadline, allowOverrun: true,
                               control: control, copied: copied) { progress(earlier.adding($0)) }
        outcome.progress = earlier.adding(outcome.progress)
        if outcome.state == .complete, let heldBack {
            outcome.state = .failed
            outcome.message = "New and changed files uploaded, but nothing was removed from Drive. \(heldBack)"
            return outcome
        }
        guard outcome.state == .complete, !removals.isEmpty else { return outcome }

        // Remove only the reviewed files. A file that came back on the Mac since Compare is kept.
        // Turn off rclone's empty-directory pruning for this stage. Drive checks emptiness and
        // trashes a directory in separate requests, so pruning could remove unreviewed children.
        let list = FileManager.default.temporaryDirectory.appendingPathComponent("drivesync-remove-\(UUID().uuidString)")
        defer { JSON.remove(list) }
        var data = Data()
        for path in removals { data.append(Data(path.utf8)); data.append(0) }
        try data.write(to: list)
        let first = outcome
        let syncArgs = removalArguments(pair, profile: profile, list: list.path, count: removals.count)
        var second = try step(syncArgs, env: env, pair: pair, deadline: deadline, control: control, copied: copied) { next in
            progress(first.progress.adding(next))
        }
        second.progress = first.progress.adding(second.progress)
        second.uploadedFiles += first.uploadedFiles
        second.uploadedBytes += first.uploadedBytes
        second.errors = first.errors + second.errors
        outcome = second
        return outcome
    }

    /// Mirror's removal stage. Files gone from the Mac go to Google Drive's Trash, where the person can
    /// restore them from drive.google.com (Google empties the Trash after 30 days). The flag outranks a
    /// connection's own `use_trash` setting, so an imported remote can't turn this into a permanent delete.
    static func removalArguments(_ pair: FolderPair, profile: Profile, list: String, count: Int) -> [String] {
        ["sync", pair.source, target(pair), "--files-from0", list, "--delete-after",
         "--disable", "CanHaveEmptyDirectories", "--max-delete", String(count), "--drive-use-trash=true"]
            + commonArguments(profile) + comparisonArguments(pair, mode: .mirror)
    }

    private static func step(_ args: [String], env: [String: String], pair: FolderPair,
                             deadline: Date?, allowOverrun: Bool = false,
                             control: @escaping () -> RunControl, copied: @escaping (String, Int64?) -> Void = { _, _ in },
                             progress: @escaping (TransferProgress) -> Void) throws -> PairOutcome {
        var log = LogReader(measuresTransfers: true, pairID: pair.id)
        log.copied = copied
        let result = try Rclone.stream(args, environment: env, control: control, onPauseChange: { reason in
            log.progress.paused = reason != nil
            log.progress.pauseReason = reason
            progress(log.progress)
        }, onRecord: { record in
            let previousLimit = log.progress.googleDriveLimit
            let previousCopies = log.progress.confirmedUploads
            log.observe(record)
            if record["stats"] != nil || log.progress.googleDriveLimit != previousLimit || log.progress.confirmedUploads != previousCopies {
                progress(log.progress)
            }
        }, deadline: deadline, allowOverrun: allowOverrun, stillValid: { try SourceCheck.verify(pair) })
        log.finish()
        var outcome = PairOutcome(state: .complete, progress: log.progress, uploadedFiles: log.copiedFiles,
                                  uploadedBytes: log.copiedBytes, removedFiles: log.deletedFiles, errors: log.errors)
        if result.cancelled {
            outcome.state = .cancelled
            outcome.message = "Stopped."
        } else if result.timedOut || result.status == 10 || log.durationLimit {
            outcome.state = .timeLimit
            outcome.message = "The time limit was reached. The next run continues where this one stopped."
        } else if result.status != 0, log.endedRateLimited {
            outcome.state = .quota
            outcome.message = log.progress.googleDriveLimit?.description
        } else if result.status != 0 {
            outcome.state = .failed
            outcome.message = log.diagnostic ?? "Some files didn't upload (rclone exit \(result.status)). The next run tries them again."
        }
        return outcome
    }

    struct RemainingPlan {
        var tally: Tally
        /// True when a real dry-run walked an Update pair and confirmed zero files to upload
        /// and zero directory actions, so the upload phase can skip a second full scan.
        var confirmedUpToDate: Bool
    }

    /// Stream the copy decisions without retaining a file list or repeating a partially counted pass.
    static func remaining(_ pair: FolderPair, profile: Profile, mode: SyncMode? = nil, deadline: Date? = nil,
                          control: @escaping () -> RunControl,
                          file: (String, Int64) -> Void = { _, _ in },
                          progress: (Tally, TransferProgress) -> Void = { _, _ in }) throws -> Tally {
        try planRemaining(pair, profile: profile, mode: mode, deadline: deadline,
                          control: control, file: file, progress: progress).tally
    }

    static func planRemaining(_ pair: FolderPair, profile: Profile, mode: SyncMode? = nil, deadline: Date? = nil,
                              control: @escaping () -> RunControl,
                              file: (String, Int64) -> Void = { _, _ in },
                              progress: (Tally, TransferProgress) -> Void = { _, _ in }) throws -> RemainingPlan {
        try PairRules.validate(pair)
        try SourceCheck.verify(pair)
        let env = try environment(pair)
        let effectiveMode = mode ?? pair.mode
        var tally = Tally()
        var log = LogReader()
        var unknownSize = false
        var hasSkippedAction = false
        var sawNothingToTransfer = false
        let args = ["copy", pair.source, target(pair), "--dry-run", "--retries", "1"] + commonArguments(profile)
            + comparisonArguments(pair, mode: effectiveMode)
            + filterRules(for: pair).flatMap { ["--filter", $0] }
        let result = try Rclone.stream(args, environment: env, control: control, onPauseChange: { reason in
            log.progress.paused = reason != nil
            log.progress.pauseReason = reason
            progress(tally, log.progress)
        }, onRecord: { record in
            let previous = log.progress.googleDriveLimit
            log.observe(record)
            if record["skipped"] != nil { hasSkippedAction = true }
            if record["msg"] as? String == "There was nothing to transfer" { sawNothingToTransfer = true }
            if record["skipped"] as? String == "copy" {
                tally.files += 1
                if let size = (record["size"] as? NSNumber)?.int64Value, size >= 0 {
                    tally.bytes += size
                    if let path = record["object"] as? String { file(path, size) }
                } else { unknownSize = true }
            }
            if record["stats"] != nil || previous != log.progress.googleDriveLimit { progress(tally, log.progress) }
        }, deadline: deadline, stillValid: { try SourceCheck.verify(pair) })
        log.finish()
        progress(tally, log.progress)
        if result.cancelled { throw CompareInterruption.cancelled(log.progress) }
        if result.timedOut { throw CompareInterruption.timeLimit(log.progress) }
        if result.status != 0, log.endedRateLimited { throw CompareInterruption.rateLimited(log.progress) }
        guard result.status == 0, !unknownSize else { throw fail(log.diagnostic ?? "Couldn't count the remaining files.") }
        let confirmedUpToDate = effectiveMode == .update
            && tally.files == 0
            && !hasSkippedAction
            && sawNothingToTransfer
            && (log.progress.checks > 0 || log.progress.listed > 0)
        return RemainingPlan(tally: tally, confirmedUpToDate: confirmedUpToDate)
    }
}

/// Builds a linear-size RE2 expression that matches a first path component outside the selected
/// folders across all canonical NFC/NFD/literal Unicode spellings.
/// RE2 has no negative lookahead. We construct an NFA over per-character scalar spellings,
/// determinize it via subset construction, and factor single-target diamonds so mixed NFC/NFD
/// names of arbitrary length compile in O(L) space without exponential string expansion.
private final class SubfolderScope {
    private struct DFANode {
        var accepting: Bool
        var children: [Unicode.Scalar: Int] = [:]
    }

    private struct CondensedNode {
        var active: Bool = true
        var accepting: Bool
        var exitChoices: [String]
        var edgesOrder: [Int] = []
        var edges: [Int: [String]] = [:]

        /// Splits an edge prefix (a concatenation of `\x{...}` literals and balanced `(?:...)` groups)
        /// into atomic regex tokens so common prefixes/suffixes factor without splitting a group or escape.
        private static func atoms(_ expr: String) -> [String] {
            var result: [String] = []
            let bytes = Array(expr.utf8)
            var i = 0
            while i < bytes.count {
                if bytes[i] == UInt8(ascii: "\\") {
                    var j = i + 1
                    while j < bytes.count && bytes[j] != UInt8(ascii: "}") { j += 1 }
                    if j < bytes.count { j += 1 }
                    result.append(String(decoding: bytes[i..<j], as: UTF8.self))
                    i = j
                } else if bytes[i] == UInt8(ascii: "(") {
                    var depth = 0
                    var j = i
                    while j < bytes.count {
                        if bytes[j] == UInt8(ascii: "(") { depth += 1 }
                        else if bytes[j] == UInt8(ascii: ")") {
                            depth -= 1
                            if depth == 0 {
                                j += 1
                                if j < bytes.count && bytes[j] == UInt8(ascii: "?") { j += 1 }
                                break
                            }
                        }
                        j += 1
                    }
                    result.append(String(decoding: bytes[i..<j], as: UTF8.self))
                    i = j
                } else {
                    result.append(String(decoding: [bytes[i]], as: UTF8.self))
                    i += 1
                }
            }
            return result
        }

        static func combine(_ prefixes: [String]) -> String {
            var unique: [String] = []
            var seen = Set<String>()
            for p in prefixes where seen.insert(p).inserted { unique.append(p) }
            guard unique.count > 1 else { return unique.first ?? "" }
            let tokenized = unique.map(atoms)
            let minLen = tokenized.map(\.count).min() ?? 0
            var pre = 0
            while pre < minLen {
                let tok = tokenized[0][pre]
                if tokenized.allSatisfy({ $0[pre] == tok }) { pre += 1 } else { break }
            }
            var suf = 0
            while suf < (minLen - pre) {
                let tok = tokenized[0][tokenized[0].count - 1 - suf]
                if tokenized.allSatisfy({ $0[$0.count - 1 - suf] == tok }) { suf += 1 } else { break }
            }
            if pre == 0 && suf == 0 {
                return "(?:\(unique.joined(separator: "|")))"
            }
            let prefixPart = tokenized[0][0..<pre].joined()
            let suffixPart = suf > 0 ? tokenized[0][(tokenized[0].count - suf)...].joined() : ""
            var hasEmpty = false
            var nonEmptyMiddles: [String] = []
            var seenMid = Set<String>()
            for seq in tokenized {
                let mid = seq[pre..<(seq.count - suf)].joined()
                if mid.isEmpty {
                    hasEmpty = true
                } else if seenMid.insert(mid).inserted {
                    nonEmptyMiddles.append(mid)
                }
            }
            let middlePart: String
            if nonEmptyMiddles.isEmpty {
                middlePart = ""
            } else if nonEmptyMiddles.count == 1 {
                let single = nonEmptyMiddles[0]
                middlePart = hasEmpty ? "(?:\(single))?" : single
            } else {
                let joined = nonEmptyMiddles.joined(separator: "|")
                middlePart = hasEmpty ? "(?:\(joined))?" : "(?:\(joined))"
            }
            return "\(prefixPart)\(middlePart)\(suffixPart)"
        }
    }

    private let nodes: [CondensedNode]
    private var outsideMemo: [Int: String] = [:]

    init(names: [String]) {
        var nfaTransitions: [[Unicode.Scalar: Set<Int>]] = [[:]]
        var nfaAccepting = Set<Int>()
        func addState() -> Int {
            nfaTransitions.append([:])
            return nfaTransitions.count - 1
        }

        for name in names {
            var current = 0
            for character in name {
                let literal = String(character)
                var seen = Set<Data>()
                let spellings = [literal, literal.precomposedStringWithCanonicalMapping,
                                 literal.decomposedStringWithCanonicalMapping]
                    .filter { seen.insert(Data($0.utf8)).inserted }
                    .map { Array($0.unicodeScalars) }
                    .filter { !$0.isEmpty }
                guard !spellings.isEmpty else { continue }
                let next = addState()
                for scalars in spellings {
                    var step = current
                    for index in 0..<scalars.count {
                        let target = (index == scalars.count - 1) ? next : addState()
                        nfaTransitions[step][scalars[index], default: []].insert(target)
                        step = target
                    }
                }
                current = next
            }
            nfaAccepting.insert(current)
        }

        let startSubset: Set<Int> = [0]
        var dfa: [DFANode] = [DFANode(accepting: !nfaAccepting.isDisjoint(with: startSubset))]
        var subsetToID: [Set<Int>: Int] = [startSubset: 0]
        var queue: [Set<Int>] = [startSubset]
        var head = 0
        while head < queue.count {
            let subset = queue[head]
            head += 1
            let nodeID = subsetToID[subset]!
            var outgoing: [Unicode.Scalar: Set<Int>] = [:]
            for nfaState in subset {
                for (scalar, targets) in nfaTransitions[nfaState] {
                    outgoing[scalar, default: []].formUnion(targets)
                }
            }
            for scalar in outgoing.keys.sorted() {
                let nextSubset = outgoing[scalar]!
                let childID: Int
                if let existing = subsetToID[nextSubset] {
                    childID = existing
                } else {
                    childID = dfa.count
                    subsetToID[nextSubset] = childID
                    dfa.append(DFANode(accepting: !nfaAccepting.isDisjoint(with: nextSubset)))
                    queue.append(nextSubset)
                }
                dfa[nodeID].children[scalar] = childID
            }
        }

        var dag: [CondensedNode] = []
        dag.reserveCapacity(dfa.count)
        var inDegree = [Int](repeating: 0, count: dfa.count)
        for dNode in dfa {
            let scalars = dNode.children.keys.sorted()
            let forbidden = scalars.map(Self.literal).joined()
            var cNode = CondensedNode(accepting: dNode.accepting, exitChoices: ["[^/\(forbidden)][^/]*" ])
            for scalar in scalars {
                let childID = dNode.children[scalar]!
                let lit = Self.literal(scalar)
                if cNode.edges[childID] == nil {
                    cNode.edgesOrder.append(childID)
                    inDegree[childID] += 1
                }
                cNode.edges[childID, default: []].append(lit)
            }
            dag.append(cNode)
        }

        func contract(_ v: Int, into u: Int, flat: Bool) {
            guard let prefixes = dag[u].edges.removeValue(forKey: v) else { return }
            dag[u].edgesOrder.removeAll { $0 == v }
            inDegree[v] = 0
            let pref = CondensedNode.combine(prefixes)
            let vNode = dag[v]
            if flat {
                if !vNode.accepting {
                    dag[u].exitChoices.append(pref)
                }
                for ex in vNode.exitChoices {
                    dag[u].exitChoices.append("\(pref)\(ex)")
                }
            } else {
                let joinedExits = vNode.exitChoices.joined(separator: "|")
                let suffix = vNode.accepting ? "(?:\(joinedExits))" : "(?:\(joinedExits))?"
                dag[u].exitChoices.append("\(pref)\(suffix)")
            }
            for w in vNode.edgesOrder {
                let subPref = CondensedNode.combine(vNode.edges[w]!)
                if dag[u].edges[w] != nil {
                    // v -> w disappears because u already had an edge to w.
                    inDegree[w] -= 1
                } else {
                    dag[u].edgesOrder.append(w)
                }
                dag[u].edges[w, default: []].append("\(pref)\(subPref)")
            }
            dag[v].active = false
            dag[v].edges.removeAll()
            dag[v].edgesOrder.removeAll()
        }

        // Phase 1: Collapse reconvergent Unicode/Hangul spelling diamonds (including accepting
        // intermediate states and multi-branch decomposes) so downstream subgraphs have inDegree 1.
        var changed = true
        while changed {
            changed = false
            var reachableMemo: [Int: Set<Int>] = [:]
            func reachable(_ id: Int) -> Set<Int> {
                if let cached = reachableMemo[id] { return cached }
                var set: Set<Int> = [id]
                for w in dag[id].edgesOrder {
                    set.formUnion(reachable(w))
                }
                reachableMemo[id] = set
                return set
            }

            for u in 0..<dag.count where dag[u].active && dag[u].edgesOrder.count > 1 {
                for v in dag[u].edgesOrder where v != 0 && inDegree[v] == 1 {
                    let pref = CondensedNode.combine(dag[u].edges[v]!)
                    guard pref.utf8.count <= 8_192 else { continue }
                    let vReach = reachable(v)
                    var otherReach = Set<Int>()
                    for other in dag[u].edgesOrder where other != v {
                        otherReach.formUnion(reachable(other))
                    }
                    if !vReach.isDisjoint(with: otherReach) {
                        contract(v, into: u, flat: false)
                        changed = true
                        break
                    }
                }
                if changed { break }
            }
        }

        // Phase 2: Flatten linear single-target chains into bounded 15-step chunks so long folder
        // names (300-1000+ chars) compile well inside Go RE2's maxHeight = 1000 AST depth limit
        // while keeping total expression byte length O(sum |name|).
        var progress = true
        while progress {
            progress = false
            for u in 0..<dag.count where dag[u].active && dag[u].edgesOrder.count == 1 {
                let v = dag[u].edgesOrder[0]
                guard v != 0, inDegree[v] == 1 else { continue }
                let pref = CondensedNode.combine(dag[u].edges[v]!)
                let addedChoices = dag[v].exitChoices.count + (dag[v].accepting ? 0 : 1)
                guard pref.utf8.count <= 96, dag[u].exitChoices.count + addedChoices <= 16 else { continue }
                contract(v, into: u, flat: true)
                progress = true
            }
        }

        self.nodes = dag
    }

    private static func literal(_ scalar: Unicode.Scalar) -> String {
        "\\x{\(String(scalar.value, radix: 16))}"
    }

    private func outside(of id: Int) -> String {
        if let cached = outsideMemo[id] { return cached }
        let node = nodes[id]
        var choices = node.exitChoices
        for targetID in node.edgesOrder {
            let prefixExpr = CondensedNode.combine(node.edges[targetID]!)
            choices.append("\(prefixExpr)\(outside(of: targetID))")
        }
        let expression = "(?:\(choices.joined(separator: "|")))"
        let result = node.accepting ? expression : expression + "?"
        outsideMemo[id] = result
        return result
    }

    var outsidePattern: String {
        outside(of: 0)
    }
}

final class TreeBuilder {
    let name: String
    let path: String
    var folders: [String: TreeBuilder] = [:]
    var files: [CompareNode] = []
    var hidden: Int64 = 0
    var tallies = StatusTallies()

    init(name: String, path: String) { self.name = name; self.path = path }

    func add(path: String, status: ItemStatus, size: Int64?) {
        var node = self
        let parts = PathScalars.split(path, omittingEmptySubsequences: true)
        for (index, part) in parts.enumerated() {
            node.tallies[status].files += 1
            node.tallies[status].bytes += size ?? 0
            if index == parts.count - 1 {
                guard status != .same else { return }
                if node.files.count < Engine.maxFilesPerFolder {
                    var tally = StatusTallies()
                    tally[status] = Tally(files: 1, bytes: size ?? 0)
                    node.files.append(CompareNode(name: String(part), path: path, isFolder: false, status: status,
                                                  size: size, tallies: tally, children: nil))
                } else {
                    node.hidden += 1
                }
                return
            }
            let key = String(part)
            if let next = node.folders[key] {
                node = next
            } else {
                let childPath = node.path.isEmpty ? key : node.path + "/" + key
                let next = TreeBuilder(name: key, path: childPath)
                node.folders[key] = next
                node = next
            }
        }
    }

    func build() -> CompareNode {
        let folderNodes = folders.values.map { $0.build() }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        let fileNodes = files.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        let children = folderNodes + fileNodes
        return CompareNode(name: name, path: path, isFolder: true, status: nil, size: nil, tallies: tallies,
                           children: children.isEmpty ? nil : children, hiddenFiles: hidden)
    }
}

/// Turns rclone's JSON log records into progress, counts and plain-language errors.
struct LogReader {
    private let measuresTransfers: Bool
    private let pairID: UUID?
    var progress = TransferProgress()
    var endedRateLimited = false
    var durationLimit = false
    var diagnostic: String?
    var errors: [String] = []
    private var copies = ConfirmedUploads()
    var copiedFiles: Int64 { copies.files }
    var copiedBytes: Int64 { copies.bytes }
    var deletedFiles: Int64 = 0
    /// Called with the source-relative path and size of each file rclone confirms on Drive.
    var copied: ((String, Int64?) -> Void)?

    init(measuresTransfers: Bool = false, pairID: UUID? = nil) {
        self.measuresTransfers = measuresTransfers
        self.pairID = pairID
    }

    /// Used by read-only Drive commands that capture stderr rather than stream progress.
    static func googleLimitMessage(in stderr: Data) -> String? {
        var log = LogReader()
        for line in stderr.split(separator: 0x0A) {
            guard let parsed = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any] else { continue }
            log.observe(parsed)
        }
        return log.endedRateLimited ? log.progress.googleDriveLimit?.description : nil
    }

    mutating func observe(_ record: [String: Any], now: Date = Date()) {
        if let stats = record["stats"] as? [String: Any] {
            let previous = progress
            progress = Self.progress(from: stats)
            progress.paused = previous.paused
            progress.pauseReason = previous.pauseReason
            progress.googleDriveLimit = previous.googleDriveLimit
            progress.confirmedUploads = previous.confirmedUploads
            progress.transferActivity = previous.transferActivity
            progress.discoveredUploadBytes = previous.discoveredUploadBytes
            progress.lastRate = previous.lastRate
            if measuresTransfers { measure(stats, after: previous, at: now) }
            if progress.bytes > previous.bytes || progress.checks > previous.checks || progress.transfers > previous.transfers {
                progress.googleDriveLimit?.retrying = false
            }
        }
        let message = (record["msg"] as? String) ?? ""
        let lower = message.lowercased()
        let level = (record["level"] as? String) ?? ""
        let object = record["object"] as? String
        if level == "info", let object, lower.hasPrefix("copied (") {
            let rawSize = (record["size"] as? NSNumber)?.int64Value
            let size = rawSize.flatMap { $0 >= 0 ? $0 : nil }
            copied?(object, size)
            copies.files += 1
            if let size {
                copies.bytes += size
            } else {
                copies.sizesIncomplete = true
            }
            if measuresTransfers { progress.confirmedUploads = copies }
            if measuresTransfers, let pairID, let path = TransferActivity.relativePath(object) {
                let event = RecentUpload(id: UUID(), pairID: pairID, relativePath: path, size: size,
                                         completedAt: TransferActivity.completionDate(record["time"]), observedAt: now)
                var activity = progress.transferActivity ?? TransferActivity()
                activity.record(event)
                progress.transferActivity = activity
                progress.current.removeAll { $0.name == path }
            }
        }
        if level == "info", object != nil, lower == "moved into backup dir" || lower == "deleted" {
            deletedFiles += 1
        }
        let isError = ["error", "critical", "fatal"].contains(level)
        if isError && (lower.contains("max transfer duration reached") || lower.contains("max duration reached")) {
            durationLimit = true
        }
        let finalFailure = level == "notice" && object == nil
            && ["failed to copy:", "failed to copy with ", "failed to sync:", "failed to sync with "].contains { lower.hasPrefix($0) }
        let pacerRetry = level == "debug" && object == "pacer" && lower.hasPrefix("low level retry ")
        if isError || finalFailure || pacerRetry, let kind = Self.rateLimitKind(lower) {
            let previous = progress.googleDriveLimit
            let reportedKind: GoogleDriveLimit.Kind = previous?.kind == .uploadLimit ? .uploadLimit : kind
            let limit = GoogleDriveLimit(kind: reportedKind,
                                         firstSeenAt: previous?.firstSeenAt ?? now, lastSeenAt: now,
                                         retrying: !finalFailure && reportedKind == .requestRate)
            progress.googleDriveLimit = limit
            if isError || finalFailure { endedRateLimited = true }
            return
        }
        if finalFailure { endedRateLimited = false }
        guard isError else { return }
        let provider = Self.providerDiagnostic(lower)
        let plain = Self.plain(lower) ?? provider
        if plain != nil { endedRateLimited = false }
        if diagnostic == nil, let plain { diagnostic = plain }
        if errors.count < 50 {
            let context = provider == nil ? object.map { "“\($0)”" } : nil
            let line = [context, plain ?? Self.trimmed(message)].compactMap { $0 }.joined(separator: ": ")
            if !errors.contains(line) { errors.append(line) }
        }
    }

    mutating func finish() {
        progress.googleDriveLimit?.retrying = false
    }

    private mutating func measure(_ stats: [String: Any], after previous: TransferProgress, at now: Date) {
        if !progress.paused, progress.bytes > previous.bytes, progress.speed.isFinite, progress.speed > 0 {
            progress.lastRate = TransferRate(bytesPerSecond: progress.speed, measuredAt: now)
        }
        guard progress.totalBytes > 0 || progress.totalTransfers > 0 else { return }

        // rclone's total includes all wire bytes sent, including retry traffic.
        // Subtract those bytes, then restore active bytes already sent and
        // the full size of confirmed copies. The remainder already includes
        // the bytes still owed for every active transfer.
        let activeBytesSent = (stats["transferring"] as? [[String: Any]] ?? []).reduce(Int64(0)) { sum, item in
            sum + max(0, (item["bytes"] as? NSNumber)?.int64Value ?? 0)
        }
        let pending = max(0, progress.totalBytes - progress.bytes)
        let discovered = copiedBytes + activeBytesSent + pending
        progress.discoveredUploadBytes = max(previous.discoveredUploadBytes ?? 0, discovered)
    }

    private static func rateLimitKind(_ lower: String) -> GoogleDriveLimit.Kind? {
        let otherFailures = ["storagequotaexceeded", "storage quota", "quotaexceeded", "dailylimitexceeded",
                             "teamdrivefilelimitexceeded", "insufficientpermissions", "insufficientfilepermissions",
                             "invalid_grant", "invalid credentials"]
        guard !otherFailures.contains(where: { lower.contains($0) }) else { return nil }
        func includesError(_ prefix: String) -> Bool {
            lower.hasPrefix(prefix) || lower.contains(": " + prefix) || lower.contains("(error " + prefix)
        }
        if includesError("googleapi: error 403:") {
            if lower.contains("uploadlimitexceeded") || lower.hasPrefix("received upload limit error:") &&
                (lower.contains("userratelimitexceeded") || lower.contains("ratelimitexceeded")) {
                return .uploadLimit
            }
            if lower.contains("ratelimitexceeded") || lower.contains("rate limit exceeded") {
                return .requestRate
            }
        }
        if ["googleapi: error 429:", "http error 429", "http 429", "429 too many requests",
            "429 (too many requests)", "status code: 429"].contains(where: includesError) {
            return .requestRate
        }
        return nil
    }

    private static func providerDiagnostic(_ lower: String) -> String? {
        if lower.contains("googleapi: error 401") || lower.contains("oauth2:") {
            return "Google sign-in needs attention. Reconnect this Google Drive account in Connections."
        }
        if lower.contains("googleapi:") {
            return "Google Drive rejected the request. Check the connection and permissions, then try again."
        }
        return nil
    }

    static func trimmed(_ message: String) -> String {
        let firstLine = message.split(separator: "\n").first.map(String.init) ?? message
        return firstLine.count > 200 ? String(firstLine.prefix(200)) + "…" : firstLine
    }

    static func plain(_ lower: String) -> String? {
        if lower.contains("invalid_grant") || lower.contains("token has been expired or revoked")
            || lower.contains("failed to refresh token") || lower.contains("invalid credentials") {
            return "Google sign-in has expired. Reconnect this Google Drive account in Connections."
        }
        if lower.contains("storagequotaexceeded") || lower.contains("storage quota") {
            return "Google Drive is full. Free up space or add storage, then run again."
        }
        if lower.contains("teamdrivefilelimitexceeded") || lower.hasPrefix("received shared drive file limit error:") {
            return "This shared Drive has reached its file limit. Choose another destination or free up space for more files."
        }
        if lower.contains("quotaexceeded") || lower.contains("dailylimitexceeded") || lower.contains("downloadquotaexceeded") {
            return "Google Drive reported a quota error that needs attention."
        }
        if lower.contains("permission denied") || lower.contains("operation not permitted") {
            return "ShootCal Backup couldn't read a file on the Mac. Check Full Disk Access in System Settings → Privacy & Security."
        }
        if lower.contains("insufficientpermissions") || lower.contains("insufficientfilepermissions") || lower.contains("forbidden") {
            return "This connection isn't allowed to change that Drive folder. Use a connection with full Drive access, or pick a folder ShootCal Backup made."
        }
        if lower.contains("no such host") || lower.contains("network is unreachable") || lower.contains("timeout")
            || lower.contains("connection reset") || lower.contains("dial tcp") {
            return "The internet connection dropped. The next run picks up where this one stopped."
        }
        if lower.contains("directory not found") {
            return "A folder couldn't be found. Check that the local drive is connected."
        }
        return nil
    }

    static func progress(from stats: [String: Any]) -> TransferProgress {
        func int(_ key: String) -> Int64 { (stats[key] as? NSNumber)?.int64Value ?? 0 }
        var p = TransferProgress()
        p.bytes = int("bytes")
        p.totalBytes = int("totalBytes")
        p.transfers = int("transfers")
        p.totalTransfers = int("totalTransfers")
        p.checks = int("checks")
        p.listed = int("listed")
        p.deletes = int("deletes")
        p.errors = int("errors")
        p.speed = (stats["speed"] as? NSNumber)?.doubleValue ?? 0
        p.eta = (stats["eta"] as? NSNumber)?.doubleValue
        if let transferring = stats["transferring"] as? [[String: Any]] {
            p.current = transferring.prefix(16).compactMap { item in
                guard let name = item["name"] as? String, let path = TransferActivity.relativePath(name) else { return nil }
                return CurrentFile(name: path,
                            bytes: (item["bytes"] as? NSNumber)?.int64Value ?? 0,
                            size: (item["size"] as? NSNumber)?.int64Value ?? 0,
                            percentage: (item["percentage"] as? NSNumber)?.intValue ?? 0)
            }
        }
        return p
    }
}
