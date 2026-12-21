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
    /// Bumped when the meaning of `rows` or saved metadata changes, so an old cache is measured again.
    static let currentFormat = 3
    var format: Int? = FolderSizeInventory.currentFormat
    /// Every folder at every depth, keyed by pair and path ("" is the whole pair). Folders the
    /// person unticked are measured too, so changing the selection needs no new scan.
    var rows: [UUID: [String: FolderSizes]] = [:]
    /// Per-pair timestamps so adding or editing one folder keeps other folders' measurements.
    var localMeasuredAtByPair: [UUID: Date] = [:]
    var driveMeasuredAtByPair: [UUID: Date] = [:]
    /// Oldest measurement across every pair in the profile, or nil until all pairs are measured.
    var refreshedAt: Date?
    var localMeasuredAt: Date?
    var selectedLocalBytes: Int64?
    var error: String?
    var isRefreshing = false
    var progressMessage: String?
    /// Pairs queued or running in the active refresh task, per side.
    var measuringLocalPairIDs: Set<UUID> = []
    var measuringDrivePairIDs: Set<UUID> = []

    private enum CodingKeys: String, CodingKey {
        case format, rows, localMeasuredAtByPair, driveMeasuredAtByPair, refreshedAt, localMeasuredAt, selectedLocalBytes, error
    }

    init(format: Int? = FolderSizeInventory.currentFormat,
         rows: [UUID: [String: FolderSizes]] = [:],
         localMeasuredAtByPair: [UUID: Date] = [:],
         driveMeasuredAtByPair: [UUID: Date] = [:],
         refreshedAt: Date? = nil,
         localMeasuredAt: Date? = nil,
         selectedLocalBytes: Int64? = nil,
         error: String? = nil,
         isRefreshing: Bool = false,
         progressMessage: String? = nil) {
        self.format = format
        self.rows = rows
        self.localMeasuredAtByPair = localMeasuredAtByPair
        self.driveMeasuredAtByPair = driveMeasuredAtByPair
        self.refreshedAt = refreshedAt
        self.localMeasuredAt = localMeasuredAt
        self.selectedLocalBytes = selectedLocalBytes
        self.error = error
        self.isRefreshing = isRefreshing
        self.progressMessage = progressMessage
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        format = try c.decodeIfPresent(Int.self, forKey: .format)
        rows = try c.decodeIfPresent([UUID: [String: FolderSizes]].self, forKey: .rows) ?? [:]
        localMeasuredAtByPair = try c.decodeIfPresent([UUID: Date].self, forKey: .localMeasuredAtByPair) ?? [:]
        driveMeasuredAtByPair = try c.decodeIfPresent([UUID: Date].self, forKey: .driveMeasuredAtByPair) ?? [:]
        refreshedAt = try c.decodeIfPresent(Date.self, forKey: .refreshedAt)
        localMeasuredAt = try c.decodeIfPresent(Date.self, forKey: .localMeasuredAt)
        selectedLocalBytes = try c.decodeIfPresent(Int64.self, forKey: .selectedLocalBytes)
        error = try c.decodeIfPresent(String.self, forKey: .error)
    }

    func localMeasuredAt(for pairID: UUID) -> Date? {
        if let date = localMeasuredAtByPair[pairID] { return date }
        return localMeasuredAtByPair.isEmpty ? localMeasuredAt : nil
    }

    func driveMeasuredAt(for pairID: UUID) -> Date? {
        if let date = driveMeasuredAtByPair[pairID] { return date }
        return driveMeasuredAtByPair.isEmpty ? refreshedAt : nil
    }
}

@MainActor @Observable
final class FolderSizeStore {
    private(set) var inventories: [UUID: FolderSizeInventory] = [:]
    private(set) var topLevelFolders: [UUID: [String]] = [:]

    private struct PairScope: Codable, Equatable {
        let pair: FolderPair
        let connection: Connection?
    }

    private struct Scope: Codable, Equatable {
        let pairs: [FolderPair]
        let connections: [Connection]
    }

    private struct SavedInventory: Codable {
        let scope: Scope
        let pairScopes: [UUID: PairScope]?
        let inventory: FolderSizeInventory
    }

    @ObservationIgnored private var scopes: [UUID: Scope] = [:]
    @ObservationIgnored private var pairScopes: [UUID: [UUID: PairScope]] = [:]
    @ObservationIgnored private var tasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var shallowTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var requests: [UUID: UUID] = [:]
    @ObservationIgnored private var suppressedAutoLocal: Set<UUID> = []
    @ObservationIgnored private var suppressedAutoDrive: Set<UUID> = []
    @ObservationIgnored private var autoLocalFailedPairs: [UUID: Set<UUID>] = [:]
    @ObservationIgnored private var autoDriveFailedAt: [UUID: [UUID: Date]] = [:]

    private func cacheURL(_ id: UUID) throws -> URL {
        try Paths.directory("folder-sizes").appendingPathComponent(id.uuidString + ".json")
    }

    func configure(_ profiles: [Profile], connections: [Connection]) {
        let ids = Set(profiles.map(\.id))
        for id in Array(scopes.keys) where !ids.contains(id) {
            cancelTask(id, suppressAuto: false)
            discardTopLevelFolders(for: id)
            scopes[id] = nil
            pairScopes[id] = nil
            inventories[id] = nil
            clearAutoGuards(for: id)
            if let url = try? cacheURL(id) { try? FileManager.default.removeItem(at: url) }
        }
        for profile in profiles {
            let id = profile.id
            let remoteNames = Set(profile.pairs.map { $0.remote.lowercased() })
            let matchingConnections = connections
                .filter { remoteNames.contains($0.name.lowercased()) }
                .sorted { $0.name < $1.name }
            let scope = Scope(pairs: Self.measuredPairs(profile.pairs), connections: matchingConnections)
            let newPairScopes = Self.makePairScopes(for: profile.pairs, connections: matchingConnections)
            guard scopes[id] != scope else { continue }

            let previousInventory = inventories[id]
            let previousPairScopes = pairScopes[id]
            cancelTask(id, suppressAuto: false)
            discardTopLevelFolders(for: id)
            scopes[id] = scope
            pairScopes[id] = newPairScopes

            let cachedSource: (pairScopes: [UUID: PairScope], inventory: FolderSizeInventory, exactScopeMatch: Bool, upgradedFormat: Bool)?
            if let existing = previousInventory, let existingScopes = previousPairScopes {
                cachedSource = (existingScopes, existing, false, false)
            } else if let url = try? cacheURL(id), let data = try? Data(contentsOf: url),
                      let saved = try? JSONDecoder().decode(SavedInventory.self, from: data),
                      saved.inventory.format == FolderSizeInventory.currentFormat || saved.inventory.format == 2 {
                let savedScopes = saved.pairScopes ?? Self.makePairScopes(for: saved.scope.pairs, connections: saved.scope.connections)
                var migrated = saved.inventory
                let upgraded = migrated.format == 2
                if upgraded {
                    migrated.format = FolderSizeInventory.currentFormat
                    for pair in saved.scope.pairs {
                        if let local = migrated.localMeasuredAt { migrated.localMeasuredAtByPair[pair.id] = local }
                        if let drive = migrated.refreshedAt { migrated.driveMeasuredAtByPair[pair.id] = drive }
                    }
                }
                cachedSource = (savedScopes, migrated, saved.scope == scope, upgraded)
            } else {
                cachedSource = nil
            }

            if let source = cachedSource, source.exactScopeMatch {
                inventories[id] = source.inventory
                if source.upgradedFormat { persist(source.inventory, id: id) }
                continue
            }

            // Pairs changed (added, removed, or edited): allow fresh automatic measurement
            // for any new or modified pairs while keeping unchanged pairs' cached sizes.
            suppressedAutoLocal.remove(id)
            suppressedAutoDrive.remove(id)
            autoLocalFailedPairs[id] = autoLocalFailedPairs[id]?.filter { pairID in
                newPairScopes[pairID] != nil && cachedSource?.pairScopes[pairID] == newPairScopes[pairID]
            }
            autoDriveFailedAt[id] = autoDriveFailedAt[id]?.filter { pairID, _ in
                newPairScopes[pairID] != nil && cachedSource?.pairScopes[pairID] == newPairScopes[pairID]
            }

            guard let source = cachedSource else {
                inventories[id] = nil
                if let url = try? cacheURL(id) { try? FileManager.default.removeItem(at: url) }
                continue
            }

            var carried = FolderSizeInventory()
            for pair in profile.pairs where source.pairScopes[pair.id] == newPairScopes[pair.id] {
                if let rows = source.inventory.rows[pair.id] {
                    carried.rows[pair.id] = rows
                }
                if let local = source.inventory.localMeasuredAt(for: pair.id) {
                    carried.localMeasuredAtByPair[pair.id] = local
                }
                if let drive = source.inventory.driveMeasuredAt(for: pair.id) {
                    carried.driveMeasuredAtByPair[pair.id] = drive
                }
            }

            if carried.rows.isEmpty && carried.localMeasuredAtByPair.isEmpty && carried.driveMeasuredAtByPair.isEmpty {
                inventories[id] = nil
                if let url = try? cacheURL(id) { try? FileManager.default.removeItem(at: url) }
            } else {
                Self.recomputeSummaries(&carried, pairs: profile.pairs)
                inventories[id] = carried
                persist(carried, id: id)
            }
        }
    }

    private func clearAutoGuards(for id: UUID) {
        suppressedAutoLocal.remove(id)
        suppressedAutoDrive.remove(id)
        autoLocalFailedPairs[id] = nil
        autoDriveFailedAt[id] = nil
    }

    /// Sizes don't depend on which folders are ticked, so a selection change keeps them.
    private static func measuredPair(_ pair: FolderPair) -> FolderPair {
        var copy = pair
        copy.includeSubfolders = []
        copy.excludedSubfolders = []
        copy.name = ""
        copy.mode = .update
        copy.compareByChecksum = false
        return copy
    }

    private static func measuredPairs(_ pairs: [FolderPair]) -> [FolderPair] {
        pairs.map(measuredPair)
    }

    private static func makePairScopes(for pairs: [FolderPair], connections: [Connection]) -> [UUID: PairScope] {
        var result: [UUID: PairScope] = [:]
        for pair in pairs {
            let connection = connections.first { $0.name.caseInsensitiveCompare(pair.remote) == .orderedSame }
            result[pair.id] = PairScope(pair: measuredPair(pair), connection: connection)
        }
        return result
    }

    private static func recomputeSummaries(_ inventory: inout FolderSizeInventory, pairs: [FolderPair]) {
        let allLocal = !pairs.isEmpty && pairs.allSatisfy { inventory.localMeasuredAtByPair[$0.id] != nil }
        inventory.localMeasuredAt = allLocal ? pairs.compactMap { inventory.localMeasuredAtByPair[$0.id] }.min() : nil
        if allLocal {
            inventory.selectedLocalBytes = pairs.reduce(0) { total, pair in
                total + (FolderSelection.selected(pair, rows: inventory.rows[pair.id] ?? [:]) { $0.localBytes } ?? 0)
            }
        } else {
            inventory.selectedLocalBytes = nil
        }
        let allDrive = !pairs.isEmpty && pairs.allSatisfy { inventory.driveMeasuredAtByPair[$0.id] != nil }
        inventory.refreshedAt = allDrive ? pairs.compactMap { inventory.driveMeasuredAtByPair[$0.id] }.min() : nil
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
        guard !Task.isCancelled, scopes[profileID]?.pairs.contains(Self.measuredPair(pair)) == true else { return }
        topLevelFolders[pair.id] = names
    }

    private func finishedFolderNames(for id: UUID) {
        if !Task.isCancelled { shallowTasks[id] = nil }
    }

    func cancel(_ id: UUID) {
        cancelTask(id, suppressAuto: true)
    }

    private func cancelTask(_ id: UUID, suppressAuto: Bool) {
        if suppressAuto {
            suppressedAutoLocal.insert(id)
            suppressedAutoDrive.insert(id)
        }
        requests[id] = nil
        tasks.removeValue(forKey: id)?.cancel()
        inventories[id]?.isRefreshing = false
        inventories[id]?.progressMessage = nil
        inventories[id]?.measuringLocalPairIDs = []
        inventories[id]?.measuringDrivePairIDs = []
    }

    func measureIfNeeded(_ profile: Profile) {
        let id = profile.id
        guard !suppressedAutoLocal.contains(id), tasks[id] == nil, !profile.pairs.isEmpty else { return }
        let inventory = inventories[id]
        guard inventory?.isRefreshing != true else { return }
        let failed = autoLocalFailedPairs[id] ?? []
        let missing = profile.pairs.filter { pair in
            guard inventory?.localMeasuredAtByPair[pair.id] == nil else { return false }
            if failed.contains(pair.id) { return false }
            if inventory?.localMeasuredAt == nil, inventory?.error != nil, failed.isEmpty { return false }
            return true
        }
        guard !missing.isEmpty else { return }
        refresh(profile, targetPairIDs: Set(missing.map(\.id)), localOnly: true, isAutomatic: true)
    }

    /// Measure Google Drive for pairs that have never been measured, or whose measurement is
    /// older than `maxAge`. Listing Drive uses API requests, so this doesn't repeat often.
    func measureDriveIfNeeded(_ profile: Profile, maxAge: TimeInterval) {
        let id = profile.id
        guard !suppressedAutoDrive.contains(id), tasks[id] == nil,
              let inventory = inventories[id], !inventory.isRefreshing else { return }
        let now = Date()
        let failed = autoDriveFailedAt[id] ?? [:]
        let due = profile.pairs.filter { pair in
            guard inventory.localMeasuredAtByPair[pair.id] != nil else { return false }
            if let failedAt = failed[pair.id], now.timeIntervalSince(failedAt) < maxAge { return false }
            if let measured = inventory.driveMeasuredAtByPair[pair.id], now.timeIntervalSince(measured) < maxAge { return false }
            if inventory.driveMeasuredAtByPair[pair.id] == nil, inventory.error != nil, failed.isEmpty { return false }
            return true
        }
        guard !due.isEmpty else { return }
        refresh(profile, targetPairIDs: Set(due.map(\.id)), driveOnly: true, isAutomatic: true)
    }

    func refresh(_ profile: Profile, localOnly: Bool = false, driveOnly: Bool = false) {
        refresh(profile, targetPairIDs: nil, localOnly: localOnly, driveOnly: driveOnly, isAutomatic: false)
    }

    private func refresh(_ profile: Profile, targetPairIDs: Set<UUID>?, localOnly: Bool = false, driveOnly: Bool = false, isAutomatic: Bool) {
        let id = profile.id
        guard tasks[id] == nil, !profile.pairs.isEmpty, let scope = scopes[id],
              scope.pairs == Self.measuredPairs(profile.pairs) else { return }
        let targetPairs = targetPairIDs.map { ids in profile.pairs.filter { ids.contains($0.id) } } ?? profile.pairs
        guard !targetPairs.isEmpty else { return }
        if !isAutomatic {
            clearAutoGuards(for: id)
        }
        let request = UUID()
        requests[id] = request
        let sides = localOnly ? [false] : driveOnly ? [true] : [false, true]
        let targetIDs = Set(targetPairs.map(\.id))
        var initial = inventories[id] ?? FolderSizeInventory()
        initial.isRefreshing = true
        initial.error = nil
        initial.measuringLocalPairIDs = sides.contains(false) ? targetIDs : []
        initial.measuringDrivePairIDs = sides.contains(true) ? targetIDs : []
        inventories[id] = initial

        let totalSteps = sides.count * targetPairs.count
        tasks[id] = Task.detached(priority: .utility) { [weak self] in
            var failures: [String] = []
            var failedLocalPairs: Set<UUID> = []
            var failedDrivePairs: Set<UUID> = []
            var step = 0
            for onDrive in sides {
                let side = onDrive ? "Google Drive" : "Mac"
                for pair in targetPairs {
                    step += 1
                    guard !Task.isCancelled else { return }
                    await self?.progress("Measuring \(pair.displayName) on \(side)…", id: id, request: request)
                    do {
                        let totals = try FolderInventory.tree(
                            pair,
                            onDrive: onDrive,
                            ignoringFolderSelection: true,
                            allowMissingDestination: onDrive,
                            cancelled: { Task.isCancelled }
                        )
                        guard !Task.isCancelled else { return }
                        await self?.publishPair(totals, pairID: pair.id, onDrive: onDrive, pairs: profile.pairs,
                                                persistNow: step < totalSteps, id: id, request: request)
                    } catch {
                        guard !Task.isCancelled else { return }
                        failures.append("\(pair.displayName) (\(side)): \(error.localizedDescription)")
                        if onDrive { failedDrivePairs.insert(pair.id) } else { failedLocalPairs.insert(pair.id) }
                    }
                }
            }
            await self?.finish(errors: failures, failedLocalPairs: failedLocalPairs, failedDrivePairs: failedDrivePairs,
                               id: id, request: request)
        }
    }

    private func publishPair(_ sizes: [String: FolderTotals], pairID: UUID, onDrive: Bool, pairs: [FolderPair],
                             persistNow: Bool, id: UUID, request: UUID) {
        guard requests[id] == request, var result = inventories[id] else { return }
        let previous = result.rows[pairID] ?? [:]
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
        result.rows[pairID] = rows
        let now = Date()
        if onDrive {
            result.driveMeasuredAtByPair[pairID] = now
            result.measuringDrivePairIDs.remove(pairID)
            autoDriveFailedAt[id]?.removeValue(forKey: pairID)
        } else {
            result.localMeasuredAtByPair[pairID] = now
            result.measuringLocalPairIDs.remove(pairID)
            autoLocalFailedPairs[id]?.remove(pairID)
        }
        Self.recomputeSummaries(&result, pairs: pairs)
        inventories[id] = result
        if persistNow { persist(result, id: id) }
    }

    private func progress(_ message: String, id: UUID, request: UUID) {
        guard requests[id] == request else { return }
        inventories[id]?.progressMessage = message
    }

    private func finish(errors: [String], failedLocalPairs: Set<UUID>, failedDrivePairs: Set<UUID>,
                        id: UUID, request: UUID) {
        guard requests[id] == request, var result = inventories[id] else { return }
        requests[id] = nil
        tasks[id] = nil
        result.isRefreshing = false
        result.progressMessage = nil
        result.measuringLocalPairIDs = []
        result.measuringDrivePairIDs = []
        result.error = errors.isEmpty ? nil : errors.joined(separator: "\n")
        if !failedLocalPairs.isEmpty {
            autoLocalFailedPairs[id, default: []].formUnion(failedLocalPairs)
        }
        if !failedDrivePairs.isEmpty {
            let now = Date()
            for pairID in failedDrivePairs {
                autoDriveFailedAt[id, default: [:]][pairID] = now
            }
        }
        inventories[id] = result
        persist(result, id: id)
    }

    private func persist(_ result: FolderSizeInventory, id: UUID) {
        guard let scope = scopes[id] else { return }
        let saved = SavedInventory(scope: scope, pairScopes: pairScopes[id], inventory: result)
        if let url = try? cacheURL(id), let data = try? JSONEncoder().encode(saved) {
            try? data.write(to: url, options: .atomic)
        }
    }
}
