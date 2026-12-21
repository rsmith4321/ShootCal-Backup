import Foundation
import Testing
@testable import DriveSync
@testable import DriveSyncCore

extension EngineTests {
    @MainActor
    @Test func localSelectionIsMeasuredOfflineAndSurvivesAnUnavailableDrive() async throws {
        var (profile, pair) = try makePair(["2024"])
        pair.remote = "disconnected"
        profile.pairs = [pair]
        try write("photo", "2024/shoot/photo.dng", in: source)
        try write("untouched", "2025/other.dng", in: source)
        let store = FolderSizeStore()
        store.configure([profile], connections: [])
        func finish() async throws {
            let limit = ContinuousClock.now.advanced(by: .seconds(15))
            while store.inventories[profile.id]?.isRefreshing == true, ContinuousClock.now < limit {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(store.inventories[profile.id]?.isRefreshing == false)
        }
        store.measureIfNeeded(profile)
        try await finish()
        #expect(store.inventories[profile.id]?.selectedLocalBytes == 5)
        #expect(store.inventories[profile.id]?.error == nil)
        #expect(store.inventories[profile.id]?.refreshedAt == nil)
        try write("larger photo", "2024/shoot/photo.dng", in: source)
        store.refresh(profile)
        try await finish()
        #expect(store.inventories[profile.id]?.error != nil)
        #expect(store.inventories[profile.id]?.selectedLocalBytes == 12)
        let reopened = FolderSizeStore()
        reopened.configure([profile], connections: [])
        #expect(reopened.inventories[profile.id]?.selectedLocalBytes == 12)
    }

    @Test func folderSelectionMathMatchesPickListsAndExclusions() {
        let rows: [String: FolderSizes] = [
            "": FolderSizes(localBytes: 100), "2024": FolderSizes(localBytes: 60), "2024/a": FolderSizes(localBytes: 25),
            "2024/a/x": FolderSizes(localBytes: 5), "2025": FolderSizes(localBytes: 30),
        ]
        var pair = FolderPair(source: "/tmp", remote: "r", destination: "d", includeSubfolders: ["2024"])
        #expect(FolderSelection.selected(pair, rows: rows) { $0.localBytes } == 60)
        #expect(FolderSelection.isIncluded("2024/a", in: pair))
        #expect(!FolderSelection.isIncluded("2025", in: pair))
        pair.excludedSubfolders = ["2024/a", "2024/a/x"]
        #expect(FolderSelection.selected(pair, rows: rows) { $0.localBytes } == 35)
        pair.includeSubfolders = []
        pair.excludedSubfolders = ["2025"]
        // Whole folder: root files (100 - 60 - 30 = 10) and folders added later are included.
        #expect(FolderSelection.selected(pair, rows: rows) { $0.localBytes } == 70)
        #expect(FolderSelection.isIncluded("2026", in: pair))
        #expect(FolderTreeView.hasEncodedName("空␊Empty"))
        #expect(!FolderTreeView.hasEncodedName("2024/01-10"))
    }

    @MainActor
    @Test func sizeRefreshIsOnDemandAndCacheBelongsToTheSavedScope() async throws {
        let (profile, pair) = try makePair(["2024"])
        try write("local", "2024/shoot/photo.dng", in: source)
        try write("remote file", "Archive/Photos/2024/shoot/photo.dng", in: drive)
        try write("excluded", "2025/extra.dng", in: source)
        let store = FolderSizeStore()
        store.configure([profile], connections: [])
        #expect(store.inventories[profile.id] == nil)
        store.refresh(profile)
        let deadline = ContinuousClock.now.advanced(by: .seconds(15))
        while store.inventories[profile.id]?.isRefreshing == true, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        let snapshot = try #require(store.inventories[profile.id])
        #expect(!snapshot.isRefreshing && snapshot.refreshedAt != nil)
        #expect(snapshot.rows[pair.id]?["2024"] == FolderSizes(localBytes: 5, driveBytes: 11, localFiles: 1, driveFiles: 1))
        #expect(snapshot.rows[pair.id]?["2024/shoot"]?.localBytes == 5)
        // Unticked folders are measured too, so ticking them needs no new scan.
        #expect(snapshot.rows[pair.id]?["2025"] == FolderSizes(localBytes: 8, localFiles: 1))
        #expect(snapshot.selectedLocalBytes == 5)
        let reopened = FolderSizeStore()
        reopened.configure([profile], connections: [])
        #expect(reopened.inventories[profile.id] == snapshot)
        var revised = profile
        revised.pairs[0].includeSubfolders = []
        revised.pairs[0].excludedSubfolders = ["2024/shoot"]
        reopened.configure([revised], connections: [])
        #expect(reopened.inventories[profile.id] == snapshot)
        let rows = try #require(snapshot.rows[pair.id])
        #expect(FolderSelection.selected(revised.pairs[0], rows: rows) { $0.localBytes } == 8)
        revised.pairs[0].destination = "Archive/Elsewhere"
        reopened.configure([revised], connections: [])
        #expect(reopened.inventories[profile.id] == nil)
        reopened.refresh(revised)
        reopened.cancel(revised.id)
        #expect(reopened.inventories[profile.id]?.isRefreshing == false)
        reopened.configure([], connections: [])
        #expect(reopened.inventories[profile.id] == nil)
    }

    @MainActor
    @Test func addingNewFolderPreservesExistingSizesAndMeasuresMissingDriveFolderAsZero() async throws {
        var (profile, firstPair) = try makePair()
        try write("photo", "2024/photo.dng", in: source)
        try write("remote", "Archive/Photos/2024/photo.dng", in: drive)

        let store = FolderSizeStore()
        store.configure([profile], connections: [])
        func waitForFinish() async throws {
            let limit = ContinuousClock.now.advanced(by: .seconds(15))
            while store.inventories[profile.id]?.isRefreshing == true, ContinuousClock.now < limit {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(store.inventories[profile.id]?.isRefreshing == false)
        }

        store.refresh(profile)
        try await waitForFinish()
        let firstLocalDate = try #require(store.inventories[profile.id]?.localMeasuredAt(for: firstPair.id))
        let firstDriveDate = try #require(store.inventories[profile.id]?.driveMeasuredAt(for: firstPair.id))
        #expect(store.inventories[profile.id]?.rows[firstPair.id]?[""] == FolderSizes(localBytes: 5, driveBytes: 6, localFiles: 1, driveFiles: 1))

        // Change files inside the first pair on disk: adding a second pair should NOT rescan the first pair.
        try write("changed-after-cache", "2024/extra.dng", in: source)
        try write("changed-remote-after-cache", "Archive/Photos/2024/extra.dng", in: drive)

        let secondSource = root.appendingPathComponent("catalog", isDirectory: true)
        try FileManager.default.createDirectory(at: secondSource, withIntermediateDirectories: true)
        try write("catalog-data", "Library/main.lrcat", in: secondSource)
        let secondPair = FolderPair(
            source: secondSource.path,
            remote: "testdrive",
            destination: "Archive/BrandNewCatalog",
            sourceIdentity: try SourceCheck.identify(secondSource.path)
        )
        profile.pairs.append(secondPair)

        store.configure([profile], connections: [])
        // First pair's cached Mac and Drive measurements survive intact.
        #expect(store.inventories[profile.id]?.localMeasuredAt(for: firstPair.id) == firstLocalDate)
        #expect(store.inventories[profile.id]?.driveMeasuredAt(for: firstPair.id) == firstDriveDate)
        #expect(store.inventories[profile.id]?.localMeasuredAt(for: secondPair.id) == nil)
        #expect(store.inventories[profile.id]?.driveMeasuredAt(for: secondPair.id) == nil)

        store.measureIfNeeded(profile)
        try await waitForFinish()
        // First pair kept its cached local size (5, not 24); second pair was measured locally (12).
        #expect(store.inventories[profile.id]?.rows[firstPair.id]?[""]?.localBytes == 5)
        #expect(store.inventories[profile.id]?.rows[secondPair.id]?[""]?.localBytes == 12)
        #expect(store.inventories[profile.id]?.selectedLocalBytes == 17)
        #expect(store.inventories[profile.id]?.localMeasuredAt != nil)

        store.measureDriveIfNeeded(profile, maxAge: 6 * 3600)
        try await waitForFinish()
        let final = try #require(store.inventories[profile.id])
        #expect(final.error == nil)
        #expect(final.refreshedAt != nil)
        // First pair kept its cached Drive size (6, not 32); missing Drive folder for second pair reported 0 B.
        #expect(final.rows[firstPair.id]?[""]?.driveBytes == 6)
        #expect(final.rows[secondPair.id]?[""] == FolderSizes(localBytes: 12, driveBytes: 0, localFiles: 1, driveFiles: 0))

        let reopened = FolderSizeStore()
        reopened.configure([profile], connections: [])
        #expect(reopened.inventories[profile.id] == final)
    }

    @MainActor
    @Test func cancellingOrFailingAutoDriveMeasureDoesNotRestartInALoop() async throws {
        var (profile, firstPair) = try makePair()
        try write("one", "a.dng", in: source)
        try write("one", "Archive/Photos/a.dng", in: drive)

        let secondSource = root.appendingPathComponent("second", isDirectory: true)
        try FileManager.default.createDirectory(at: secondSource, withIntermediateDirectories: true)
        try write("two", "b.dng", in: secondSource)
        let brokenPair = FolderPair(
            source: secondSource.path,
            remote: "disconnected",
            destination: "Archive/Second",
            sourceIdentity: try SourceCheck.identify(secondSource.path)
        )
        profile.pairs = [firstPair, brokenPair]

        let store = FolderSizeStore()
        store.configure([profile], connections: [])
        func waitForFinish() async throws {
            let limit = ContinuousClock.now.advanced(by: .seconds(15))
            while store.inventories[profile.id]?.isRefreshing == true, ContinuousClock.now < limit {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(store.inventories[profile.id]?.isRefreshing == false)
        }

        store.measureIfNeeded(profile)
        try await waitForFinish()
        #expect(store.inventories[profile.id]?.localMeasuredAt != nil)

        // Start automatic Drive measurement and cancel it immediately.
        store.measureDriveIfNeeded(profile, maxAge: 6 * 3600)
        #expect(store.inventories[profile.id]?.isRefreshing == true)
        store.cancel(profile.id)
        #expect(store.inventories[profile.id]?.isRefreshing == false)

        // Automatic calls after Cancel must stay stopped instead of looping.
        store.measureDriveIfNeeded(profile, maxAge: 6 * 3600)
        #expect(store.inventories[profile.id]?.isRefreshing == false)

        // A manual Refresh Sizes clears the cancel guard and publishes healthy pairs even if another fails.
        store.refresh(profile)
        try await waitForFinish()
        let afterError = try #require(store.inventories[profile.id])
        #expect(afterError.error != nil)
        #expect(afterError.rows[firstPair.id]?[""]?.driveBytes == 3)
        #expect(afterError.driveMeasuredAt(for: firstPair.id) != nil)
        #expect(afterError.driveMeasuredAt(for: brokenPair.id) == nil)

        // Subsequent automatic Drive checks must not retry the failed pair in a tight loop.
        store.measureDriveIfNeeded(profile, maxAge: 6 * 3600)
        #expect(store.inventories[profile.id]?.isRefreshing == false)
    }
}
