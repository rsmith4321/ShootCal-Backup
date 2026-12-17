import Foundation

public struct RecentUpload: Codable, Hashable, Identifiable, Sendable {
    public let id: UUID
    public let pairID: UUID
    public let relativePath: String
    public let size: Int64?
    public let completedAt: Date?
    // Preserve observed order even if rclone did not supply a completion time.
    let observedAt: Date
}

public struct FolderTransferActivity: Hashable, Sendable {
    /// The first path component, or an empty string for files directly in the source.
    public let folder: String
    public let current: [CurrentFile]
    public let completedFiles: Int64
    /// Some earlier file events may be outside the bounded folder activity record.
    public let completedFilesIsPartial: Bool
}

struct TransferActivity: Codable, Hashable, Sendable {
    private(set) var recent: [RecentUpload] = []
    private(set) var folderCounts: [String: Int64] = [:]
    private(set) var folderCountsArePartial = false
    static let recentLimit = 10
    static let folderLimit = 64

    mutating func record(_ event: RecentUpload) {
        recent.insert(event, at: 0)
        if recent.count > Self.recentLimit { recent.removeLast() }
        addCompleted(1, in: Self.folder(for: event.relativePath))
    }

    private mutating func addCompleted(_ count: Int64, in folder: String) {
        if folderCounts[folder] != nil || folderCounts.count < Self.folderLimit {
            folderCounts[folder, default: 0] += count
        } else {
            folderCountsArePartial = true
        }
    }

    /// Merges disjoint attempts or rclone invocations in chronological order.
    func adding(_ later: TransferActivity) -> TransferActivity {
        var result = self
        result.recent = Array((later.recent + recent).prefix(Self.recentLimit))
        result.folderCountsArePartial = folderCountsArePartial || later.folderCountsArePartial
        for (folder, count) in later.folderCounts.sorted(by: { $0.key < $1.key }) {
            result.addCompleted(count, in: folder)
        }
        return result
    }

    static func relativePath(_ path: String) -> String? {
        guard !path.isEmpty, path.utf8.count <= 4096,
              !PathScalars.startsWithBytes(path, "\\"), !PathScalars.containsBytes(path, "://"),
              !path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else { return nil }
        let parts = PathScalars.split(path, omittingEmptySubsequences: false)
        guard parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { return nil }
        // Reject drive-qualified absolute paths alongside POSIX absolute and UNC paths.
        let prefix = Array(path.unicodeScalars.prefix(3))
        if prefix.count == 3, prefix[1] == ":", prefix[2] == "/" || prefix[2] == "\\" { return nil }
        return path
    }

    static func folder(for path: String) -> String {
        PathScalars.firstFolder(of: path)
    }

    static func completionDate(_ value: Any?) -> Date? {
        guard let value = value as? String else { return nil }
        return (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(value))
            ?? (try? Date.ISO8601FormatStyle().parse(value))
    }
}

extension PairReport {
    public var recentUploads: [RecentUpload] { recordedActivity?.recent ?? [] }

    public var currentUploads: [CurrentFile] {
        guard state == .running, let progress, !progress.paused, progress.googleDriveLimit?.retrying != true else { return [] }
        return progress.current.filter { TransferActivity.relativePath($0.name) != nil }
    }

    public var folderActivity: [FolderTransferActivity] {
        let current = Dictionary(grouping: currentUploads) { TransferActivity.folder(for: $0.name) }
        let counts = recordedActivity?.folderCounts ?? [:]
        let partial = recordedActivity?.folderCountsArePartial == true || counts.values.reduce(0, +) < uploadedFiles
        return Set(current.keys).union(counts.keys).sorted().map { folder in
            FolderTransferActivity(folder: folder, current: current[folder] ?? [],
                                   completedFiles: counts[folder] ?? 0, completedFilesIsPartial: partial)
        }
    }
}

extension RunReport {
    public var recentUploads: [RecentUpload] {
        Array(pairs.reversed().flatMap(\.recentUploads)
            .sorted { $0.observedAt > $1.observedAt }.prefix(TransferActivity.recentLimit))
    }
}
