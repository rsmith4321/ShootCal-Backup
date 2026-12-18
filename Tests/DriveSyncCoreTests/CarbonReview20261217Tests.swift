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

    @Test func pass2ExclusionRuleHandlesMultiSpellingTrailingUnicodeWhitespace() throws {
        // U+2000 (EN QUAD) canonically normalizes to U+2002 (EN SPACE) AND is in CharacterSet.whitespaces.
        let path = "Shoots/TrailingQuad\u{2000}"
        let rule = try Engine.exclusionRule(for: path, folder: false)
        #expect(rule == rule.trimmingCharacters(in: .whitespacesAndNewlines))
        let opens = rule.filter { $0 == "{" }.count
        let closes = rule.filter { $0 == "}" }.count
        #expect(opens == closes)

        let (profile, basePair) = try makePair()
        var pair = basePair
        pair.filters = [rule]
        try write("excluded quad", path, in: source)
        try write("kept normal", "Shoots/Keep.jpg", in: source)

        let preview = try Engine.compare(pair, profile: profile, mode: .update)
        #expect(preview.tallies.upload.files == 1)
    }

    @Test func pass2SharedWithMeUnresolvedRemoteBlocksDisjointPathOverlapAtRuntime() throws {
        Connections.testRemotes["whole_team"] = ["type": "drive", "team_drive": "0AWholeTeamDrive"]
        Connections.testRemotes["shared_view"] = ["type": "drive", "shared_with_me": "true"]

        let first = FolderPair(name: "Team", source: source.path, remote: "whole_team",
                               destination: "MyStudio/Archive/Photos", sourceIdentity: try SourceCheck.identify(source.path))
        let second = FolderPair(name: "Shared", source: source.path, remote: "shared_view",
                                destination: "Archive/Photos", sourceIdentity: try SourceCheck.identify(source.path))

        let firstProfile = Profile(name: "TeamProfile", pairs: [first])
        try JSON.write(firstProfile, to: ProfileStore.url(firstProfile.id))

        let secondProfile = Profile(name: "SharedProfile", pairs: [second])
        // Offline save remains allowed, while runtime validation refuses unverified shared_with_me namespace shift.
        try ProfileStore.validateDestinations(secondProfile, resolvingUnknown: false)
        #expect(throws: DriveSyncError.self) {
            try ProfileStore.validateDestinations(secondProfile, resolvingUnknown: true)
        }
    }

    @Test func pass2IncludeSubfolderScopeHandlesMixedNfcNfdSpellingsWithCustomIncludes() throws {
        // Rule authored with mixed NFD + NFC ("Cafe\u{0301}_Résumé"), while remote uses opposite mixed ("Café_Re\u{0301}sumé").
        let authored = "Cafe\u{0301}_Résumé"
        let oppositeMixed = "Café_Re\u{0301}sumé"
        let (_, basePair) = try makePair()
        var pair = basePair
        pair.includeSubfolders = [authored]
        pair.filters = ["+ *.jpg"]

        let rules = Engine.filterRules(for: pair)
        let outsideRule = try #require(rules.first { $0.hasPrefix("- /{{") && $0.hasSuffix("}}/**") })
        let innerRegex = String(outsideRule.dropFirst("- /{{".count).dropLast("}}/**".count))
        let regex = try NSRegularExpression(pattern: "^\(innerRegex)$")
        let mixedRange = NSRange(oppositeMixed.startIndex..<oppositeMixed.endIndex, in: oppositeMixed)
        let outsideName = "Other"
        let outsideRange = NSRange(outsideName.startIndex..<outsideName.endIndex, in: outsideName)
        // Mixed NFC/NFD spelling of the selected subfolder must NOT be treated as outside the scope!
        #expect(regex.firstMatch(in: oppositeMixed, range: mixedRange) == nil)
        #expect(regex.firstMatch(in: outsideName, range: outsideRange) != nil)
    }

    @Test func pass3LongMixedNfcNfdAndPrefixOverlappingSubfolderScopeStaysLinearInRclone() throws {
        // 18+ accented/Hangul characters (would be > 2^18 in unfactored expansion and previously fell back above 8).
        let longNfc = "한국어_웨딩_사진_백업_폴더_Café_Résumé_Été_Ångström_Über"
        let longMixed = "한국어_웨딩_사진_백업_폴더_Cafe\u{0301}_Re\u{0301}sume\u{0301}_E\u{0301}te\u{0301}_A\u{030A}ngstro\u{0308}m_U\u{0308}ber"
        let (profile, basePair) = try makePair()
        var pair = basePair
        pair.includeSubfolders = [longNfc, "Café", "Cafeteria"]
        pair.filters = ["+ \u{0301}*.jpg", "+ *.jpg"]

        let rules = Engine.filterRules(for: pair)
        let outsideRule = try #require(rules.first { $0.hasPrefix("- /{{") && $0.hasSuffix("}}/**") })
        // Must remain compact linear O(L), well below ARG_MAX / RE2 limits.
        #expect(outsideRule.utf8.count < 8_192)

        try write("inside long mixed", "\(longMixed)/keep1.jpg", in: source)
        try write("inside cafe nfd", "Cafe\u{0301}/keep2.jpg", in: source)
        try write("inside cafeteria", "Cafeteria/keep3.jpg", in: source)
        try write("outside cafe plain", "Cafe/skip1.jpg", in: source)
        try write("outside other", "Other/skip2.jpg", in: source)

        let preview = try Engine.compare(pair, profile: profile, mode: .update)
        #expect(preview.tallies.upload.files == 3)
    }

    @Test func pass3CommaWithCombiningMarkInExclusionRuleDoesNotExcludeUnrelatedFile() throws {
        let targetFile = "Shoots/file,\u{0340}.jpg"
        let rule = try Engine.exclusionRule(for: targetFile, folder: false)
        let (profile, basePair) = try makePair()
        var pair = basePair
        pair.filters = [rule]

        try write("excluded target", "Shoots/file,\u{0300}.jpg", in: source)
        try write("must stay included", "Shoots/file.jpg", in: source)

        let preview = try Engine.compare(pair, profile: profile, mode: .update)
        #expect(preview.tallies.upload.files == 1)
    }

    @Test func pass3SharedWithMePrecedesTeamDriveAndRootFolderId() throws {
        Connections.testRemotes["shared_team"] = ["type": "drive", "shared_with_me": "true", "team_drive": "0ATeamDrive"]
        Connections.testRemotes["shared_root"] = ["type": "drive", "shared_with_me": "1", "root_folder_id": "1RootFolder"]
        #expect(Connections.namespace(for: "shared_team", resolvingUnknown: false) == .unresolved(isWholeDrive: false))
        #expect(Connections.namespace(for: "shared_root", resolvingUnknown: false) == .unresolved(isWholeDrive: false))
    }

    @Test func pass3ScalarPathValidationBlocksCombiningMarkSeparatorsAndLeaksNoPreLaunchDescriptors() throws {
        #expect(!PairRules.isSafeDrivePath("_Replaced/\u{0301}Sub"))
        #expect(!PairRules.isSafeDrivePath("Photos:\u{0301}Sub"))
        #expect(!PairRules.isSafeDrivePath("Photos/../\u{0301}Escape"))
        #expect(PathScalars.pathsOverlapCaseInsensitive("Shoots", "Shoots/\u{0301}Notes"))
        #expect(PathScalars.pathsOverlapCaseInsensitive("Backups/Café", "backups/cafe\u{0301}/2026"))
        #expect(!PathScalars.pathsOverlapCaseInsensitive("Backups/Cafe", "Backups/Cafe\u{0301}"))
        #expect(TransferActivity.relativePath("C:/\u{0301}Windows") == nil)
        #expect(TransferActivity.relativePath("https://\u{0301}evil.example/file") == nil)
        #expect(TransferActivity.relativePath("\\\u{0301}server/share") == nil)

        if let fd = WorkerLife.openLog() {
            defer { close(fd) }
            #expect(fd >= 3)
        }

        let cancelled = try Rclone.stream(
            ["version"],
            environment: [:],
            control: { .cancel },
            onPauseChange: { _ in },
            onRecord: { _ in }
        )
        #expect(cancelled.cancelled)
    }

    @Test func pass4ReconvergentDiamondsLongNamesAndRootCombiningMarkCompare() throws {
        let (profile, basePair) = try makePair()

        // 1. Reconvergent accented sibling diamond, accepting-prefix diamond, Hangul Jamo diamond,
        //    and 340-character folder name must all compile in linear size AND pass real rclone RE2!
        let siblingDiamond = (0..<16).map { String(repeating: "é", count: $0) + "e_\($0)" }
            + [String(repeating: "é", count: 16) + "_main"]
        let acceptingDiamond = (0..<16).map { String(repeating: "é", count: $0) + "e" }
            + [String(repeating: "é", count: 16)]
        let hangulDiamond = (0..<12).flatMap { i in
            [String(repeating: "하", count: i) + "한_\(i)",
             String(repeating: "하", count: i) + "하e_\(i)"]
        } + [String(repeating: "하", count: 12) + "하é_end"]
        let veryLongFolder = String(repeating: "a", count: 240) // APFS single component <= 255 bytes

        for folders in [siblingDiamond, acceptingDiamond, hangulDiamond] {
            var p = basePair
            p.includeSubfolders = folders
            p.filters = ["+ *.jpg"]
            let outside = try #require(Engine.filterRules(for: p).first { $0.hasPrefix("- /{{") && $0.hasSuffix("}}/**") })
            #expect(outside.utf8.count < 65_536)
            let check = try Rclone.capture(
                ["--config", Rclone.emptyConfig, "lsf", "--filter", outside, source.path],
                timeout: 15
            )
            #expect(check.status == 0)
        }

        // Also test 350-char synthetic name directly through Engine.filterRules + rclone lsf --filter
        var deepPair = basePair
        deepPair.includeSubfolders = [String(repeating: "a", count: 350)]
        deepPair.filters = ["+ *.jpg"]
        let deepRule = try #require(Engine.filterRules(for: deepPair).first { $0.hasPrefix("- /{{") && $0.hasSuffix("}}/**") })
        #expect(deepRule.utf8.count < 32_768)
        let rcloneCheck = try Rclone.capture(
            ["--config", Rclone.emptyConfig, "lsf", "--filter", deepRule, source.path],
            timeout: 15
        )
        #expect(rcloneCheck.status == 0)

        // 2. Root-level file starting with a Unicode combining mark succeeds in Engine.compare
        try write("combining root file", "\u{0301}root.txt", in: source)
        try write("long folder file", "\(veryLongFolder)/inside.txt", in: source)
        let fullPreview = try Engine.compare(basePair, profile: profile, mode: .update)
        #expect(fullPreview.tallies.upload.files >= 2)

        // 3. Canonical Unicode equivalence in PathScalars.isStrictDescendant
        #expect(PathScalars.isStrictDescendant("Cafe\u{0301}/Raw", of: "Café"))
        #expect(PathScalars.isStrictDescendant("Café/Raw", of: "Cafe\u{0301}"))
        #expect(PathScalars.isStrictDescendant("Shoots/\u{0301}Notes", of: "Shoots"))
        #expect(!PathScalars.isStrictDescendant("Backups/Cafe\u{0301}", of: "Backups/Cafe"))
        #expect(!PathScalars.isStrictDescendant("/Volumes/", of: "/Volumes"))
        #expect(PathScalars.isStrictDescendant("/Volumes/SSD", of: "/Volumes"))
    }

    @Test func pass5PathScalarsHandlesFilesystemRootTrailingSlashesAndEmptyParent() {
        #expect(PathScalars.isStrictDescendant("/Users/ryan/Photos", of: "/"))
        #expect(PathScalars.isStrictDescendant("/\u{0301}Notes", of: "/"))
        #expect(!PathScalars.isStrictDescendant("/", of: "/"))
        #expect(!PathScalars.isStrictDescendant("Photos", of: "/"))
        #expect(PathScalars.isStrictDescendant("/Users/ryan/Photos/2026", of: "/Users/ryan/Photos/"))
        #expect(!PathScalars.isStrictDescendant("/Users/ryan/Photos/", of: "/Users/ryan/Photos"))

        #expect(PathScalars.isCaseInsensitiveDescendant("/Users/ryan/Photos", of: "/"))
        #expect(PathScalars.pathsOverlapCaseInsensitive("/", "/Users/ryan/Photos"))
        #expect(PathScalars.pathsOverlapCaseInsensitive("/Users/ryan/Photos/", "/users/ryan/photos/2026"))
        #expect(PathScalars.isCaseInsensitiveSame("/Users/ryan/Photos/", "/users/ryan/photos"))
        #expect(PathScalars.isCaseInsensitiveSame("/", "///"))
        #expect(!PathScalars.isCaseInsensitiveDescendant("/Photos", of: ""))
        #expect(!PathScalars.pathsOverlapCaseInsensitive("", "/Photos"))
        #expect(!PathScalars.isCaseInsensitiveSame("", "/"))
        #expect(PathScalars.isCaseInsensitiveSame("", ""))
    }
}
