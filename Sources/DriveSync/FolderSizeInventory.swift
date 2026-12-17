import DriveSyncCore
import Foundation
import Observation

struct FolderSizes: Codable, Equatable, Sendable {
    var localBytes: Int64?
    var driveBytes: Int64?
    var localFiles: Int64?
    var driveFiles: Int64?
}

/// Which folders a pair backs up. A pick list (`includeSubfolders`) covers only those top-level
/// folders; otherwise everything except `excludedSubfolders` (at any depth) is included.
enum FolderSelection {
    static func isExcluded(_ path: String, by excludes: some Collection<String>) -> Bool {
        excludes.contains { path == $0 || PathScalars.isStrictDescendant(path, of: $0) }
    }

    static func isIncluded(_ path: String, in pair: FolderPair) -> Bool {
        guard !path.isEmpty else { return true }
        if isExcluded(path, by: pair.excludedSubfolders) { return false }
        guard !pair.includeSubfolders.isEmpty else { return true }
        let top = PathScalars.split(path, maxSplits: 1).first ?? path
        return pair.includeSubfolders.contains(top)
    }

    /// The selected part of a measured tree, from folder totals alone.
    static func selected(_ pair: FolderPair, rows: [String: FolderSizes], value: (FolderSizes) -> Int64?) -> Int64? {
        guard let root = rows[""].flatMap(value) else { return nil }
        var total = root
        if !pair.includeSubfolders.isEmpty {
            total = Set(pair.includeSubfolders).reduce(0) { $0 + (rows[$1].flatMap(value) ?? 0) }
        }
        let excludes = Set(pair.excludedSubfolders)
        for path in excludes where !excludes.contains(where: { PathScalars.isStrictDescendant(path, of: $0) }) {
            let top = PathScalars.split(path, maxSplits: 1).first ?? path
            guard pair.includeSubfolders.isEmpty || pair.includeSubfolders.contains(top) else { continue }
            total -= rows[path].flatMap(value) ?? 0
        }
        return max(0, total)
    }
}

struct FolderSizeInventory: Codable, Equatable, Sendable {
    /// Bumped when the meaning of `rows` changes, so an old cache is measured again.
    static let currentFormat = 2
    var format: Int? = FolderSizeInventory.currentFormat
    /// Every folder at every depth, keyed by pair and path ("" is the whole pair). Folders the
    /// person unticked are measured too, so changing the selection needs no new scan.
    var rows: [UUID: [String: FolderSizes]] = [:]
    var refreshedAt: Date?
    var localMeasuredAt: Date?
    var selectedLocalBytes: Int64?
    var error: String?
    var isRefreshing = false
    var progressMessage: String?

    private enum CodingKeys: String, CodingKey { case format, rows, refreshedAt, localMeasuredAt, selectedLocalBytes, error }
}

@MainActor @Observable
final class FolderSizeStore {
    private(set) var inventories: [UUID: FolderSizeInventory] = [:]
    private(set) var topLevelFolders: [UUID: [String]] = [:]

    private struct Scope: Codable, Equatable {
        let pairs: [FolderPair]
        let connections: [Connection]
    }

    private struct SavedInventory: Codable {
        let scope: Scope
        let inventory: FolderSizeInventory
    }

    @ObservationIgnored private var scopes: [UUID: Scope] = [:]
    @ObservationIgnored private var tasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var shallowTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var requests: [UUID: UUID] = [:]

    private func cacheURL(_ id: UUID) throws -> URL {
        try Paths.directory("folder-sizes").appendingPathComponent(id.uuidString + ".json")
    }

    func configure(_ profiles: [Profile], connections: [Connection]) {
        let ids = Set(profiles.map(\.id))
        for id in Array(scopes.keys) where !ids.contains(id) {
            cancel(id)
            discardTopLevelFolders(for: id)
            scopes[id] = nil
            inventories[id] = nil
            if let url = try? cacheURL(id) { try? FileManager.default.removeItem(at: url) }
        }
        for profile in profiles {
            let id = profile.id
            let remoteNames = Set(profile.pairs.map { $0.remote.lowercased() })
            let scope = Scope(pairs: Self.measuredPairs(profile.pairs), connections: connections.filter { remoteNames.contains($0.name.lowercased()) }.sorted { $0.name < $1.name })
            guard scopes[id] != scope else { continue }
            cancel(id)
            discardTopLevelFolders(for: id)
            scopes[id] = scope
            inventories[id] = nil
            guard let url = try? cacheURL(id), let data = try? Data(contentsOf: url),
                  let saved = try? JSONDecoder().decode(SavedInventory.self, from: data) else { continue }
            if saved.scope == scope, saved.inventory.format == FolderSizeInventory.currentFormat {
                inventories[id] = saved.inventory
            } else {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }

    /// Sizes don't depend on which folders are ticked, so a selection change keeps them.
    private static func measuredPairs(_ pairs: [FolderPair]) -> [FolderPair] {
        pairs.map { pair in
            var copy = pair
            copy.includeSubfolders = []
            copy.excludedSubfolders = []
            copy.name = ""
            copy.mode = .update
            return copy
        }
    }

    private func discardTopLevelFolders(for id: UUID) {
        shallowTasks.removeValue(forKey: id)?.cancel()
        for pair in scopes[id]?.pairs ?? [] { topLevelFolders[pair.id] = nil }
    }

    /// Whole-folder backups need only their immediate local directories to draw the dashboard.
    func loadFolderNames(for profile: Profile) {
        let id = profile.id
        let pairs = profile.pairs.filter { $0.includeSubfolders.isEmpty && topLevelFolders[$0.id] == nil }
        guard !pairs.isEmpty, shallowTasks[id] == nil, scopes[id]?.pairs == Self.measuredPairs(profile.pairs) else { return }
        shallowTasks[id] = Task.detached(priority: .utility) { [weak self] in
            for pair in pairs {
                guard !Task.isCancelled else { return }
                if let names = try? FolderInventory.topLevelFolders(pair, cancelled: { Task.isCancelled }) {
                    await self?.storeFolderNames(names, for: pair, profileID: id)
                }
            }
            await self?.finishedFolderNames(for: id)
        }
    }

    private func storeFolderNames(_ names: [String], for pair: FolderPair, profileID: UUID) {
        guard !Task.isCancelled, scopes[profileID]?.pairs.contains(Self.measuredPairs([pair])[0]) == true else { return }
        topLevelFolders[pair.id] = names
    }

    private func finishedFolderNames(for id: UUID) {
        if !Task.isCancelled { shallowTasks[id] = nil }
    }

    func cancel(_ id: UUID) {
        requests[id] = nil
        tasks.removeValue(forKey: id)?.cancel()
        inventories[id]?.isRefreshing = false
        inventories[id]?.progressMessage = nil
    }

    func measureIfNeeded(_ profile: Profile) {
        guard inventories[profile.id]?.selectedLocalBytes == nil, inventories[profile.id]?.error == nil else { return }
        refresh(profile, localOnly: true)
    }

    /// Measure Google Drive when it never has been, or the last measurement is older than `maxAge`.
    /// Listing Drive uses API requests, so this doesn't repeat often.
    func measureDriveIfNeeded(_ profile: Profile, maxAge: TimeInterval) {
        guard let inventory = inventories[profile.id], inventory.localMeasuredAt != nil, !inventory.isRefreshing else { return }
        if let refreshed = inventory.refreshedAt, Date().timeIntervalSince(refreshed) < maxAge { return }
        if inventory.refreshedAt == nil, inventory.error != nil { return }
        refresh(profile, driveOnly: true)
    }

    func refresh(_ profile: Profile, localOnly: Bool = false, driveOnly: Bool = false) {
        let id = profile.id
        guard tasks[id] == nil, !profile.pairs.isEmpty, let scope = scopes[id],
              scope.pairs == Self.measuredPairs(profile.pairs) else { return }
        let request = UUID()
        requests[id] = request
        var initial = inventories[id] ?? FolderSizeInventory()
        initial.isRefreshing = true
        initial.error = nil
        inventories[id] = initial

        tasks[id] = Task.detached(priority: .utility) { [weak self] in
            var failures: [String] = []
            for onDrive in (localOnly ? [false] : driveOnly ? [true] : [false, true]) {
                var measurements: [UUID: [String: FolderTotals]] = [:]
                let side = onDrive ? "Google Drive" : "Mac"
                for pair in profile.pairs {
                    guard !Task.isCancelled else { return }
                    await self?.progress("Measuring \(pair.displayName) on \(side)…", id: id, request: request)
                    do {
                        measurements[pair.id] = try FolderInventory.tree(pair, onDrive: onDrive, ignoringFolderSelection: true,
                                                                         cancelled: { Task.isCancelled })
                    } catch {
                        guard !Task.isCancelled else { return }
                        failures.append("\(pair.displayName) (\(side)): \(error.localizedDescription)")
                    }
                }
                // Date each side independently. A partial scan cannot replace a complete measurement.
                if measurements.count == profile.pairs.count {
                    await self?.publish(measurements, onDrive: onDrive, pairs: profile.pairs, id: id, request: request)
                }
            }
            await self?.finish(errors: failures, id: id, request: request)
        }
    }

    private func publish(_ measurements: [UUID: [String: FolderTotals]], onDrive: Bool, pairs: [FolderPair],
                         id: UUID, request: UUID) {
        guard requests[id] == request, var result = inventories[id] else { return }
        for (pair, sizes) in measurements {
            let previous = result.rows[pair] ?? [:]
            var rows: [String: FolderSizes] = [:]
            for folder in Set(previous.keys).union(sizes.keys) {
                var entry = previous[folder] ?? FolderSizes()
                if onDrive {
                    entry.driveBytes = sizes[folder]?.bytes
                    entry.driveFiles = sizes[folder]?.files
                } else {
                    entry.localBytes = sizes[folder]?.bytes
                    entry.localFiles = sizes[folder]?.files
                }
                if entry.localBytes != nil || entry.driveBytes != nil { rows[folder] = entry }
            }
            result.rows[pair] = rows
        }
        if onDrive { result.refreshedAt = Date() }
        else {
            result.localMeasuredAt = Date()
            result.selectedLocalBytes = pairs.reduce(0) { total, pair in
                total + (FolderSelection.selected(pair, rows: result.rows[pair.id] ?? [:]) { $0.localBytes } ?? 0)
            }
        }
        inventories[id] = result
        persist(result, id: id)
    }

    private func progress(_ message: String, id: UUID, request: UUID) {
        guard requests[id] == request else { return }
        inventories[id]?.progressMessage = message
    }

    private func finish(errors: [String], id: UUID, request: UUID) {
        guard requests[id] == request, var result = inventories[id] else { return }
        requests[id] = nil
        tasks[id] = nil
        result.isRefreshing = false
        result.progressMessage = nil
        result.error = errors.isEmpty ? nil : errors.joined(separator: "\n")
        inventories[id] = result
        persist(result, id: id)
    }

    private func persist(_ result: FolderSizeInventory, id: UUID) {
        guard let scope = scopes[id] else { return }
        if let url = try? cacheURL(id), let data = try? JSONEncoder().encode(SavedInventory(scope: scope, inventory: result)) {
            try? data.write(to: url, options: .atomic)
        }
    }
}
