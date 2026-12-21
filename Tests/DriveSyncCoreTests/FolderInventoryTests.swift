import Foundation
import Testing
@testable import DriveSyncCore

extension EngineTests {
    @Test func folderInventoryListsOnlyImmediateLocalFoldersInScope() throws {
        try write("root file", "Root.raw", in: source)
        try write("nested file", "Studio/Nested/Take.raw", in: source)
        try write("excluded", "Excluded/Keep.raw", in: source)
        try write("filtered", "Scratch/Keep.raw", in: source)
        try FileManager.default.createDirectory(at: source.appendingPathComponent("空\nEmpty"),
                                                withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: source.appendingPathComponent("Linked"),
                                                   withDestinationURL: source.appendingPathComponent("Studio"))
        var pair = FolderPair(source: source.path, remote: "unconfigured_local_preview", destination: "Archive",
                              excludedSubfolders: ["Excluded"], filters: ["- /Scratch/**"],
                              sourceIdentity: try SourceCheck.identify(source.path))
        // Use the same rclone-normalized keys as the recursive size inventory.
        let names = try FolderInventory.topLevelFolders(pair) { false }
        #expect(names == ["Studio", "空␊Empty"])
        #expect(names == Array(try FolderInventory.scan(pair, onDrive: false) { false }.keys).sorted().filter { !$0.isEmpty })
        pair.includeSubfolders = ["Studio"]
        #expect(try FolderInventory.topLevelFolders(pair) { false } == ["Studio"])
        #expect(throws: CancellationError.self) { try FolderInventory.topLevelFolders(pair) { true } }
    }

    @Test func folderInventoryMatchesBackupScopeAndCountsEmptyBuckets() throws {
        for root in [source, drive.appendingPathComponent("Archive/Photos")] {
            try inventoryFile("Røøt\nfile.raw", bytes: 7, under: root)
            try inventoryFile("Projects/Keep/subdir/take.raw", bytes: 11, under: root)
            try inventoryFile("Projects/Keep/skip.tmp", bytes: 13, under: root)
            try inventoryFile("Projects/Secret [draft]/private.raw", bytes: 17, under: root)
            try inventoryFile("Not selected/extra.raw", bytes: 19, under: root)
            try inventoryFile(".DS_Store", bytes: 23, under: root)
            try FileManager.default.createDirectory(at: root.appendingPathComponent("Empty"), withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("Linked"),
                                                       withDestinationURL: root.appendingPathComponent("Projects"))
        }
        var pair = FolderPair(source: source.path, remote: "testdrive", destination: "Archive/Photos",
                              excludedSubfolders: ["Projects/Secret [draft]"],
                              filters: ["- *.tmp", "+ *.raw"], sourceIdentity: try SourceCheck.identify(source.path))
        for side in [false, true] {
            #expect(try FolderInventory.scan(pair, onDrive: side) { false } ==
                    ["": 7, "Projects": 11, "Not selected": 19, "Empty": 0])
        }

        pair.includeSubfolders = ["Projects", "Empty"]
        for side in [false, true] {
            #expect(try FolderInventory.scan(pair, onDrive: side) { false } == ["Projects": 11, "Empty": 0])
        }
    }

    @Test func folderInventoryReportsZeroForAnEmptyWholeFolderRoot() throws {
        let destination = drive.appendingPathComponent("Archive/Empty")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let pair = FolderPair(source: source.path, remote: "testdrive", destination: "Archive/Empty",
                              sourceIdentity: try SourceCheck.identify(source.path))
        #expect(try FolderInventory.scan(pair, onDrive: false) { false } == ["": 0])
        #expect(try FolderInventory.scan(pair, onDrive: true) { false } == ["": 0])
        #expect(try FolderInventory.topLevelFolders(pair) { false }.isEmpty)
    }

    @Test func folderInventoryStreamsAcrossMultipleReadBuffers() throws {
        let (_, pair) = try makePair()
        for index in 0..<240 {
            let name = String(repeating: "long-name-", count: 12) + "\(index).raw"
            try inventoryFile("Photos/" + name, bytes: 9, under: source)
        }
        #expect(try FolderInventory.scan(pair, onDrive: false) { false } == ["Photos": 2_160])
    }

    @Test func folderInventoryRejectsMissingDestinationAndChangedSource() throws {
        var pair = FolderPair(source: source.path, remote: "testdrive", destination: "Archive/missing",
                              sourceIdentity: try SourceCheck.identify(source.path))
        #expect(throws: DriveSyncError.self) { try FolderInventory.scan(pair, onDrive: true) { false } }
        #expect(throws: DriveSyncError.self) { try FolderInventory.tree(pair, onDrive: true) { false } }
        try inventoryFile("Archive/not-a-directory", bytes: 7, under: drive)
        pair.destination = "Archive/not-a-directory"
        #expect(throws: DriveSyncError.self) { try FolderInventory.scan(pair, onDrive: true) { false } }
        #expect(throws: DriveSyncError.self) {
            try FolderInventory.tree(pair, onDrive: true, allowMissingDestination: true) { false }
        }
        try FileManager.default.moveItem(at: source, to: source.deletingLastPathComponent().appendingPathComponent("renamed"))
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        #expect(throws: DriveSyncError.self) { try FolderInventory.scan(pair, onDrive: false) { false } }
    }

    @Test func folderTreeTreatsMissingDriveDestinationAsEmptyWhenAllowed() throws {
        let missing = FolderPair(source: source.path, remote: "testdrive", destination: "Archive/brand-new",
                                 sourceIdentity: try SourceCheck.identify(source.path))
        let tree = try FolderInventory.tree(missing, onDrive: true, ignoringFolderSelection: true,
                                            allowMissingDestination: true) { false }
        #expect(tree == ["": FolderTotals(bytes: 0, files: 0)])

        // An unconfigured or unreachable remote must still fail even when missing folders are allowed.
        let disconnected = FolderPair(source: source.path, remote: "disconnected", destination: "Archive/brand-new",
                                      sourceIdentity: try SourceCheck.identify(source.path))
        #expect(throws: DriveSyncError.self) {
            try FolderInventory.tree(disconnected, onDrive: true, ignoringFolderSelection: true,
                                     allowMissingDestination: true) { false }
        }

        let notFoundLog = Data(#"{"level":"notice","msg":"Failed to lsjson: directory not found"}"#.utf8)
        let limitLog = Data(#"{"level":"error","msg":"googleapi: Error 403: User rate limit exceeded., userRateLimitExceeded"}"#.utf8)
        #expect(FolderInventory.isMissingDestination(status: 3, stderr: notFoundLog))
        #expect(!FolderInventory.isMissingDestination(status: 1, stderr: notFoundLog))
        #expect(!FolderInventory.isMissingDestination(status: 3, stderr: limitLog))
    }

    @Test func folderInventoryCancelsAnAlreadyLaunchedListing() throws {
        let pair = FolderPair(source: source.path, remote: "testdrive", destination: "Archive/Photos",
                              sourceIdentity: try SourceCheck.identify(source.path))
        #expect(throws: CancellationError.self) {
            var checks = 0
            return try FolderInventory.scan(pair, onDrive: false) {
                checks += 1
                return checks > 2
            }
        }
    }

    @Test func folderTreeTotalsEveryDepthAndCanIgnoreTheFolderSelection() throws {
        try inventoryFile("root.raw", bytes: 1, under: source)
        try inventoryFile("2024/01-10/a.raw", bytes: 5, under: source)
        try inventoryFile("2024/01-10/b.raw", bytes: 7, under: source)
        try inventoryFile("2024/02-01/c.raw", bytes: 11, under: source)
        try inventoryFile("2025/d.raw", bytes: 13, under: source)
        try FileManager.default.createDirectory(at: source.appendingPathComponent("2024/Empty"), withIntermediateDirectories: true)
        var pair = FolderPair(source: source.path, remote: "testdrive", destination: "Archive/Photos",
                              excludedSubfolders: ["2025"], sourceIdentity: try SourceCheck.identify(source.path))
        let tree = try FolderInventory.tree(pair, onDrive: false) { false }
        #expect(tree[""] == FolderTotals(bytes: 24, files: 4))
        #expect(tree["2024"] == FolderTotals(bytes: 23, files: 3))
        #expect(tree["2024/01-10"] == FolderTotals(bytes: 12, files: 2))
        #expect(tree["2024/Empty"] == FolderTotals())
        #expect(tree["2025"] == nil)
        let everything = try FolderInventory.tree(pair, onDrive: false, ignoringFolderSelection: true) { false }
        #expect(everything[""] == FolderTotals(bytes: 37, files: 5))
        #expect(everything["2025"] == FolderTotals(bytes: 13, files: 1))
        pair.includeSubfolders = ["2024"]
        pair.excludedSubfolders = []
        #expect(try FolderInventory.tree(pair, onDrive: false) { false }[""] == FolderTotals(bytes: 23, files: 3))
        #expect(try FolderInventory.topLevelFolders(pair, includingUnselected: true) { false } == ["2024", "2025"])
    }

    @Test func pendingFoldersCountDownAsFilesUpload() {
        var pending = PendingFolders(runID: UUID(), pairID: UUID())
        pending.add("2024/01-10/a.raw", size: 5)
        pending.add("2024/01-10/b.raw", size: 7)
        pending.add("2024/02-01/c.raw", size: 11)
        pending.add("root.raw", size: 1)
        #expect(pending.left(in: "") == FolderTotals(bytes: 24, files: 4))
        #expect(pending.left(in: "2024") == FolderTotals(bytes: 23, files: 3))
        pending.remove("2024/01-10/a.raw", size: 5)
        pending.remove("2024/01-10/b.raw", size: 7)
        #expect(pending.left(in: "2024/01-10") == FolderTotals())
        #expect(pending.folders["2024/01-10"] == nil)
        #expect(pending.left(in: "2024") == FolderTotals(bytes: 11, files: 1))
        // A file the compare didn't list (changed since) leaves the counts alone.
        pending.remove("2023/new.raw", size: 3)
        #expect(pending.left(in: "") == FolderTotals(bytes: 12, files: 2))
    }

    @Test func aBackupRecordsAndClearsWhatIsLeftByFolder() throws {
        try write("photo", "2024/shoot/photo.dng", in: source)
        try write("other", "2024/other/photo.dng", in: source)
        let (profile, pair) = try makePair()
        let report = try RunStore.runNow(profile)
        #expect(report.state == .complete)
        let pending = try #require(PendingFolders.load(pair.id))
        #expect(pending.runID == report.id)
        #expect(pending.left(in: "") == FolderTotals())
        #expect(pending.folders.keys.sorted() == [""])
    }

    private func inventoryFile(_ path: String, bytes: Int, under root: URL) throws {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 42, count: bytes).write(to: url)
    }
}
