import Foundation
import Testing
@testable import DriveSyncCore

extension EngineTests {
    @Test func sb1IncludeSubfoldersAndFileExclusionsMatchAcrossUnicodeNormalizationForms() throws {
        let nfcFolder = "Café"
        let nfdFolder = "Cafe\u{0301}"
        let (profile, basePair) = try makePair()
        var pair = basePair
        pair.includeSubfolders = [nfcFolder]
        let fileExclusion = try Engine.exclusionRule(for: "\(nfcFolder)/Re\u{0301}sume\u{0301}.txt", folder: false)
        #expect(fileExclusion.contains("{"))
        pair.filters = [fileExclusion, "+ *.jpg"]

        // Write local folder/files using NFD spelling while rules were authored with NFC/mixed spelling.
        try write("keep me", "\(nfdFolder)/keep.jpg", in: source)
        try write("skip me", "\(nfdFolder)/Résumé.txt", in: source)
        try write("outside", "Other/out.jpg", in: source)

        let preview = try Engine.compare(pair, profile: profile, mode: .update)
        #expect(preview.tallies.upload.files == 1)
    }

    @Test func sb2SubfolderRootedDriveConnectionRefusesDisjointRelativePathWithoutProof() throws {
        Connections.testRemotes["whole_drive"] = ["type": "drive", "team_drive": "0AWholeSharedDrive"]
        Connections.testRemotes["subfolder_drive"] = ["type": "drive", "root_folder_id": "1SubfolderInsideDrive"]

        let first = FolderPair(name: "Whole", source: source.path, remote: "whole_drive",
                               destination: "Archive/Photos", sourceIdentity: try SourceCheck.identify(source.path))
        let second = FolderPair(name: "Sub", source: source.path, remote: "subfolder_drive",
                                destination: "Photos", sourceIdentity: try SourceCheck.identify(source.path))

        try JSON.write(Profile(name: "First", pairs: [first]), to: ProfileStore.url(UUID()))
        // Note: reload from disk via ProfileStore.all() by writing under ProfileStore.url(firstProfile.id)
        let firstProfile = Profile(name: "FirstProfile", pairs: [first])
        try JSON.write(firstProfile, to: ProfileStore.url(firstProfile.id))

        let secondProfile = Profile(name: "SecondProfile", pairs: [second])
        // Offline save is permitted, but runtime validation must refuse unverified subfolder-rooted overlap even with non-overlapping relative strings.
        try ProfileStore.validateDestinations(secondProfile, resolvingUnknown: false)
        let err = #expect(throws: DriveSyncError.self) {
            try ProfileStore.validateDestinations(secondProfile, resolvingUnknown: true)
        }
        #expect(err?.localizedDescription.contains("couldn't verify") == true)
    }

    @Test func sb3RecreatedFolderAtSamePathReidentifiesWhenIdentityClearedAndCliResolvesLeafSymlink() throws {
        let realFolder = root.appendingPathComponent("RealPhotos")
        try FileManager.default.createDirectory(at: realFolder, withIntermediateDirectories: true)
        let linkFolder = root.appendingPathComponent("PhotosSymlink")
        try FileManager.default.createSymbolicLink(at: linkFolder, withDestinationURL: realFolder)

        Connections.testRemotes["local_drive"] = ["type": "alias", "remote": drive.path]
        let rc = CLI.main(["shootcal-backup", "add", "--profile", "SymlinkTest", "--source", linkFolder.path, "--drive", "local_drive:Dest"])
        #expect(rc == 0)
        var saved = try ProfileStore.find("SymlinkTest")
        #expect(saved.pairs.first?.source == realFolder.resolvingSymlinksInPath().path)

        // Delete & recreate realFolder at the exact same path (new inode) and clear sourceIdentity (as PairEditor.setSource now does).
        try FileManager.default.removeItem(at: realFolder)
        let otherDummy = root.appendingPathComponent("InodeBumper")
        try FileManager.default.createDirectory(at: otherDummy, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: realFolder, withIntermediateDirectories: true)

        saved.pairs[0].sourceIdentity = nil
        let resaved = try ProfileStore.save(saved)
        // Must verify cleanly against the recreated folder's new inode!
        try SourceCheck.verify(resaved.pairs[0])
    }

    @Test func sb6AndSb7CliRunRejectsUnknownFlagsAndDeleteHonorsLaunchReservation() throws {
        let (profile, _) = try makePair()
        // Unknown flag like --dry-run on `run` must fail closed with exit 2 instead of starting a live upload!
        let badExit = CLI.main(["shootcal-backup", "run", "--profile", profile.name, "--dry-run"])
        #expect(badExit == 2)

        // Simulate a pending launch reservation (within startupGrace before worker acquires run.lock).
        let pendingReport = RunReport(
            id: UUID(), profileID: profile.id, profileName: profile.name, mode: .update, trigger: .manual,
            startedAt: Date(), finishedAt: nil, state: .pending, message: nil, resumeAt: nil, pairs: []
        )
        try JSON.write(pendingReport, to: RunStore.activeURL)
        defer { try? JSON.remove(RunStore.activeURL) }

        #expect(throws: DriveSyncError.self) {
            try ProfileStore.delete(profile.id)
        }
    }
}
