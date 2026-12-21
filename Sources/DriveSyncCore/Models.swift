import Foundation

/// Update uploads additions and local changes while protecting newer Drive edits.
/// Mirror also makes Drive match the Mac: files gone from the Mac are moved
/// to Google Drive's Trash, never deleted outright.
public enum SyncMode: String, Codable, Sendable, CaseIterable {
    case update, mirror

    public var label: String {
        switch self {
        case .update: "Update"
        case .mirror: "Mirror"
        }
    }
}

public struct SourceIdentity: Codable, Hashable, Sendable {
    public var path: String
    public var inode: UInt64
    public var device: Int32
    public var volumeUUID: String?
}

public enum ExclusionPreset: String, Codable, Hashable, Sendable, CaseIterable {
    case developmentCaches, lightroomCaches, temporaryFiles

    static func ordered(_ presets: [Self]) -> [Self] {
        let selected = Set(presets)
        return allCases.filter(selected.contains)
    }
}

/// Normalizes and validates file extensions (including macOS packages like `.lrdata`).
public enum FileTypeExclusion {
    static let maxLength = 64
    private static let forbiddenScalars = CharacterSet(charactersIn: "/\\:*?[]{}")

    /// Accepts forms like `"lrdata"`, `".lrdata"`, or `"*.LRDATA"` and returns `"lrdata"`,
    /// or `nil` if the input is empty or contains unsafe path/glob characters.
    public static func normalize(_ raw: String) -> String? {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("*.") {
            trimmed.removeFirst(2)
        } else if trimmed.hasPrefix(".") {
            trimmed.removeFirst()
        }
        let lower = trimmed.lowercased()
        guard !lower.isEmpty,
              lower.unicodeScalars.count <= maxLength,
              !lower.hasPrefix("."),
              !lower.hasSuffix("."),
              !lower.contains(".."),
              !lower.unicodeScalars.contains(where: {
                  forbiddenScalars.contains($0)
                      || CharacterSet.controlCharacters.contains($0)
                      || CharacterSet.whitespacesAndNewlines.contains($0)
              }) else {
            return nil
        }
        return lower
    }

    public static func isValid(_ value: String) -> Bool {
        normalize(value) == value
    }

    /// Normalizes valid entries and deduplicates/sorts the list. Invalid entries are kept
    /// untouched so `PairRules.validate` can report them instead of silently dropping them.
    public static func ordered(_ types: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for entry in types {
            let value = normalize(entry) ?? entry
            if seen.insert(value).inserted { result.append(value) }
        }
        return result.sorted()
    }

    /// Splits comma-, semicolon-, or whitespace-separated extension lists from UI or CLI input.
    public static func parseList(_ input: String) -> (valid: [String], invalid: [String]) {
        let separators = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ",;"))
        let tokens = input.unicodeScalars
            .split(whereSeparator: separators.contains)
            .map(String.init)
            .filter { !$0.isEmpty }
        var valid: [String] = []
        var invalid: [String] = []
        for token in tokens {
            if let normalized = normalize(token) {
                valid.append(normalized)
            } else {
                invalid.append(token)
            }
        }
        return (ordered(valid), invalid)
    }
}

public struct FolderPair: Codable, Identifiable, Hashable, Sendable {
    public var id: UUID
    public var name: String
    /// Absolute local folder path.
    public var source: String
    /// Name of a saved Google Drive connection.
    public var remote: String
    /// Folder inside Drive, without leading or trailing slashes.
    public var destination: String
    /// Legacy selection of top-level subfolders. Empty uses the whole source, subject to exclusions.
    public var includeSubfolders: [String]
    /// Source-relative folders excluded from backup. New folders remain in scope by default.
    public var excludedSubfolders: [String]
    /// Optional rules for reproducible caches and temporary files.
    public var exclusionPresets: [ExclusionPreset] {
        didSet { exclusionPresets = ExclusionPreset.ordered(exclusionPresets) }
    }
    /// File extensions (e.g. "lrdata", "mov") skipped as both files and macOS packages, case-insensitively.
    public var excludedFileTypes: [String] {
        didSet { excludedFileTypes = FileTypeExclusion.ordered(excludedFileTypes) }
    }
    /// Extra rclone filter rules, each starting with "+ " or "- ".
    public var filters: [String]
    public var sourceIdentity: SourceIdentity?
    /// Update (never deletes on Drive) or Mirror (Drive matches the Mac).
    public var mode: SyncMode
    public var compareByChecksum: Bool

    public init(id: UUID = UUID(), name: String = "", source: String = "", remote: String = "",
                destination: String = "", includeSubfolders: [String] = [], excludedSubfolders: [String] = [],
                exclusionPresets: [ExclusionPreset] = [], excludedFileTypes: [String] = [], filters: [String] = [],
                sourceIdentity: SourceIdentity? = nil, mode: SyncMode = .update, compareByChecksum: Bool = false) {
        self.id = id
        self.name = name
        self.source = source
        self.remote = remote
        self.destination = destination
        self.includeSubfolders = includeSubfolders
        self.excludedSubfolders = excludedSubfolders
        self.exclusionPresets = ExclusionPreset.ordered(exclusionPresets)
        self.excludedFileTypes = FileTypeExclusion.ordered(excludedFileTypes)
        self.filters = filters
        self.sourceIdentity = sourceIdentity
        self.mode = mode
        self.compareByChecksum = compareByChecksum
    }

    enum CodingKeys: String, CodingKey {
        case id, name, source, remote, destination, includeSubfolders, excludedSubfolders, filters, sourceIdentity, mode, compareByChecksum
        case folderExclusionFilterCount, exclusionPresets, presetExclusionFilterCount, excludedFileTypes, fileTypeExclusionFilterCount, customFilters
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        source = try c.decode(String.self, forKey: .source)
        remote = try c.decode(String.self, forKey: .remote)
        destination = try c.decode(String.self, forKey: .destination)
        includeSubfolders = try c.decodeIfPresent([String].self, forKey: .includeSubfolders) ?? []
        excludedSubfolders = try c.decodeIfPresent([String].self, forKey: .excludedSubfolders) ?? []
        exclusionPresets = ExclusionPreset.ordered(try c.decodeIfPresent([ExclusionPreset].self, forKey: .exclusionPresets) ?? [])
        excludedFileTypes = FileTypeExclusion.ordered(try c.decodeIfPresent([String].self, forKey: .excludedFileTypes) ?? [])
        if let customFilters = try c.decodeIfPresent([String].self, forKey: .customFilters) {
            filters = customFilters
        } else {
            filters = try c.decodeIfPresent([String].self, forKey: .filters) ?? []
            let folderRules = Engine.literalFolderExclusionRules(excludedSubfolders)
            if try c.decodeIfPresent(Int.self, forKey: .folderExclusionFilterCount) == folderRules.count,
               filters.starts(with: folderRules) {
                filters.removeFirst(folderRules.count)
            }
            let presetRules = Engine.presetExclusionRules(exclusionPresets)
            if try c.decodeIfPresent(Int.self, forKey: .presetExclusionFilterCount) == presetRules.count,
               filters.starts(with: presetRules) {
                filters.removeFirst(presetRules.count)
            }
            let fileTypeRules = Engine.fileTypeExclusionRules(excludedFileTypes)
            if try c.decodeIfPresent(Int.self, forKey: .fileTypeExclusionFilterCount) == fileTypeRules.count,
               filters.starts(with: fileTypeRules) {
                filters.removeFirst(fileTypeRules.count)
            }
        }
        sourceIdentity = try c.decodeIfPresent(SourceIdentity.self, forKey: .sourceIdentity)
        mode = try c.decodeIfPresent(SyncMode.self, forKey: .mode) ?? .update
        compareByChecksum = try c.decodeIfPresent(Bool.self, forKey: .compareByChecksum) ?? false
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(name, forKey: .name)
        try c.encode(source, forKey: .source)
        try c.encode(remote, forKey: .remote)
        try c.encode(destination, forKey: .destination)
        try c.encode(includeSubfolders, forKey: .includeSubfolders)
        try c.encode(excludedSubfolders, forKey: .excludedSubfolders)
        let compatibilityRules = Engine.literalFolderExclusionRules(excludedSubfolders)
        let presetRules = Engine.presetExclusionRules(exclusionPresets)
        let fileTypeRules = Engine.fileTypeExclusionRules(excludedFileTypes)
        // Older waiting workers still read filters even when they do not know the new scope fields.
        try c.encode(compatibilityRules + presetRules + fileTypeRules + filters, forKey: .filters)
        if !compatibilityRules.isEmpty {
            try c.encode(compatibilityRules.count, forKey: .folderExclusionFilterCount)
        }
        if !exclusionPresets.isEmpty {
            try c.encode(exclusionPresets, forKey: .exclusionPresets)
        }
        if !excludedFileTypes.isEmpty {
            try c.encode(excludedFileTypes, forKey: .excludedFileTypes)
        }
        if !exclusionPresets.isEmpty || !excludedFileTypes.isEmpty {
            try c.encode(filters, forKey: .customFilters)
        }
        if !presetRules.isEmpty { try c.encode(presetRules.count, forKey: .presetExclusionFilterCount) }
        if !fileTypeRules.isEmpty { try c.encode(fileTypeRules.count, forKey: .fileTypeExclusionFilterCount) }
        try c.encodeIfPresent(sourceIdentity, forKey: .sourceIdentity)
        try c.encode(mode, forKey: .mode)
        try c.encode(compareByChecksum, forKey: .compareByChecksum)
    }

    public var displayName: String {
        name.isEmpty ? URL(fileURLWithPath: source).lastPathComponent : name
    }
}

public struct Schedule: Codable, Hashable, Sendable {
    public var enabled: Bool = false
    public var hour: Int = 3
    public var minute: Int = 0
    /// Stop starting new files after this many hours. Nil means run until done.
    public var windowHours: Double? = 6
    public var preventSleep: Bool = true
    public var pauseOnBattery: Bool = true
    public var pauseWhenBusy: Bool = true

    public init() {}

    public var timeText: String {
        var components = DateComponents()
        components.hour = hour
        components.minute = minute
        let date = Calendar.current.date(from: components) ?? Date()
        return date.formatted(date: .omitted, time: .shortened)
    }
}

public struct AppSettings: Codable, Equatable, Sendable {
    /// When true, the background launch agent reopens ShootCal Backup in the menu bar
    /// if the desktop app closes unexpectedly, after an update, or after login.
    public var keepMenuBarRunning: Bool = false

    public init(keepMenuBarRunning: Bool = false) {
        self.keepMenuBarRunning = keepMenuBarRunning
    }

    enum CodingKeys: String, CodingKey { case keepMenuBarRunning }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        keepMenuBarRunning = try c.decodeIfPresent(Bool.self, forKey: .keepMenuBarRunning) ?? false
    }
}

public struct Profile: Codable, Identifiable, Hashable, Sendable {
    public var id: UUID
    public var name: String
    public var pairs: [FolderPair]
    public var schedule: Schedule
    public var notify: Bool
    public var transfers: Int
    public var chunkSizeMB: Int

    public init(id: UUID = UUID(), name: String, pairs: [FolderPair] = [], schedule: Schedule = Schedule(),
                notify: Bool = true, transfers: Int = 8, chunkSizeMB: Int = 64) {
        self.id = id
        self.name = name
        self.pairs = pairs
        self.schedule = schedule
        self.notify = notify
        self.transfers = transfers
        self.chunkSizeMB = chunkSizeMB
    }

    enum CodingKeys: String, CodingKey { case id, name, pairs, schedule, notify, transfers, chunkSizeMB }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        pairs = try c.decodeIfPresent([FolderPair].self, forKey: .pairs) ?? []
        schedule = try c.decodeIfPresent(Schedule.self, forKey: .schedule) ?? Schedule()
        notify = try c.decodeIfPresent(Bool.self, forKey: .notify) ?? true
        transfers = try c.decodeIfPresent(Int.self, forKey: .transfers) ?? 8
        chunkSizeMB = try c.decodeIfPresent(Int.self, forKey: .chunkSizeMB) ?? 64
    }
}

public struct CurrentFile: Codable, Hashable, Sendable {
    public var name: String
    public var bytes: Int64
    public var size: Int64
    public var percentage: Int
}

public struct GoogleDriveLimit: Codable, Hashable, Sendable {
    public enum Kind: String, Codable, Hashable, Sendable {
        case requestRate, uploadLimit
    }

    public var kind: Kind
    public var firstSeenAt: Date
    public var lastSeenAt: Date
    /// The current engine invocation is still processing or retrying the request.
    public var retrying: Bool

    public var description: String {
        switch kind {
        case .requestRate: "Google Drive rate-limited ShootCal Backup's requests."
        case .uploadLimit: "Google Drive reported an upload limit."
        }
    }

    public func merging(_ later: GoogleDriveLimit) -> GoogleDriveLimit {
        GoogleDriveLimit(kind: later.kind, firstSeenAt: min(firstSeenAt, later.firstSeenAt),
                         lastSeenAt: max(lastSeenAt, later.lastSeenAt), retrying: later.retrying)
    }
}

public struct TransferProgress: Codable, Hashable, Sendable {
    public var bytes: Int64 = 0
    public var totalBytes: Int64 = 0
    public var transfers: Int64 = 0
    public var totalTransfers: Int64 = 0
    public var checks: Int64 = 0
    public var listed: Int64 = 0
    public var deletes: Int64 = 0
    public var errors: Int64 = 0
    public var speed: Double = 0
    public var eta: Double?
    public var current: [CurrentFile] = []
    public var paused: Bool = false
    public var pauseReason: String?
    public var googleDriveLimit: GoogleDriveLimit?
    var confirmedUploads: ConfirmedUploads?
    var transferActivity: TransferActivity?
    var discoveredUploadBytes: Int64?
    var lastRate: TransferRate?

    public init() {}

    public var fraction: Double? {
        totalBytes > 0 ? min(1, Double(bytes) / Double(totalBytes)) : nil
    }

    /// Adds the totals of a finished rclone step to this one (used when Mirror runs two steps).
    public func adding(_ other: TransferProgress) -> TransferProgress {
        var next = other
        next.bytes += bytes
        next.totalBytes += totalBytes
        next.transfers += transfers
        next.totalTransfers += totalTransfers
        next.checks += checks
        next.deletes += deletes
        next.errors += errors
        if let limit = googleDriveLimit {
            next.googleDriveLimit = other.googleDriveLimit.map { limit.merging($0) } ?? limit
        }
        if let confirmedUploads {
            next.confirmedUploads = confirmedUploads.adding(other.confirmedUploads ?? ConfirmedUploads())
        }
        if let transferActivity {
            next.transferActivity = transferActivity.adding(other.transferActivity ?? TransferActivity())
        }
        if let discoveredUploadBytes {
            next.discoveredUploadBytes = discoveredUploadBytes + (other.discoveredUploadBytes ?? 0)
        }
        if next.lastRate == nil { next.lastRate = lastRate }
        return next
    }
}

public enum RunState: String, Codable, Sendable {
    case pending, running, paused, complete, quota, timeLimit, cancelled, failed

    public var isActive: Bool { self == .pending || self == .running || self == .paused }

    public var label: String {
        switch self {
        case .pending: "Starting"
        case .running: "Uploading"
        case .paused: "Paused"
        case .complete: "Complete"
        case .quota: "Google Drive limit"
        case .timeLimit: "Stopped at the time limit"
        case .cancelled: "Stopped"
        case .failed: "Needs a look"
        }
    }
}

public enum RunTrigger: String, Codable, Sendable {
    case manual, scheduled, commandLine, retry
}

public struct PairReport: Codable, Hashable, Identifiable, Sendable {
    public var id: UUID
    public var name: String
    public var source: String
    public var destination: String
    public var mode: SyncMode?
    public var state: RunState = .pending
    public var message: String?
    public var uploadedFiles: Int64 = 0
    public var uploadedBytes: Int64 = 0
    public var removedFiles: Int64 = 0
    public var errors: [String] = []
    public var progress: TransferProgress?
    /// What a dry run found still waiting after an incomplete run.
    public var remainingFiles: Int64?
    public var remainingBytes: Int64?
    var discoveredUploadTotalBytes: Int64?
    var uploadSizesIncomplete: Bool?
    var lastTransferRate: TransferRate?
    var recordedActivity: TransferActivity?
}

public struct RunReport: Codable, Hashable, Identifiable, Sendable {
    public var id: UUID
    public var profileID: UUID
    public var profileName: String
    public var mode: SyncMode
    public var trigger: RunTrigger
    public var startedAt: Date
    public var finishedAt: Date?
    public var state: RunState
    public var message: String?
    public var resumeAt: Date?
    public var backupSettingsChanged: Bool?
    /// Nil for runs recorded before the compare-first upload plan.
    public var uploadComparisonComplete: Bool?
    public var selectedPairID: UUID?
    public var pairs: [PairReport]
    public var googleDriveLimit: GoogleDriveLimit? = nil

    public var headline: String {
        switch state {
        case .complete: return "All backups complete"
        case .pending, .running, .paused: return state.label
        default:
            let detail = message ?? pairs.compactMap(\.message).first ?? state.label
            return "Needs a look: \(detail)"
        }
    }

    public var uploadedBytes: Int64 { pairs.reduce(0) { $0 + $1.uploadedBytes } }
    public var uploadedFiles: Int64 { pairs.reduce(0) { $0 + $1.uploadedFiles } }
    public var remainingBytes: Int64? {
        let values = pairs.compactMap(\.remainingBytes)
        return values.isEmpty ? nil : values.reduce(0, +)
    }
    public var remainingFiles: Int64? {
        let values = pairs.compactMap(\.remainingFiles)
        return values.isEmpty ? nil : values.reduce(0, +)
    }

    /// The progress for the pair that is uploading now, or the last pair that reported.
    public var liveProgress: TransferProgress? {
        pairs.first(where: { $0.state == .running || $0.state == .paused })?.progress
            ?? pairs.last(where: { $0.progress != nil })?.progress
    }
}

/// Google's published Google Workspace upload cap, used to estimate large backup timelines.
public let googleDailyUploadLimit: Int64 = 750_000_000_000

public enum DriveSyncError: LocalizedError, Equatable {
    case message(String)

    public var errorDescription: String? {
        switch self { case .message(let text): text }
    }
}

func fail(_ text: String) -> DriveSyncError { .message(text) }
