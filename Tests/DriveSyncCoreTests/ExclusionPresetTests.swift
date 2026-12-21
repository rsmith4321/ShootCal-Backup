import Foundation
import Testing
@testable import DriveSyncCore

extension EngineTests {
    @Test func exclusionPresetsRoundTripWithoutChangingCustomRules() throws {
        let (_, legacy) = try makePair()
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        #expect(try decoder.decode(FolderPair.self, from: encoder.encode(legacy)).exclusionPresets.isEmpty)
        var pair = legacy
        pair.excludedSubfolders = ["Confidential [archive]"]
        pair.filters = ["+ *.db", "- *.bak"]
        pair.exclusionPresets = [.temporaryFiles, .developmentCaches]
        let bytes = try encoder.encode(pair)
        let actual = try decoder.decode(FolderPair.self, from: bytes)
        #expect(actual == pair)
        #expect(actual.filters == pair.filters)
        #expect(Engine.digest(pair: actual, removals: []) != Engine.digest(pair: legacy, removals: []))

        // A previous worker ignores the preset field but reads the compatibility rules.
        var oldPayload = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        oldPayload.removeValue(forKey: "presetExclusionFilterCount")
        oldPayload.removeValue(forKey: "exclusionPresets")
        oldPayload.removeValue(forKey: "customFilters")
        let oldBytes = try JSONSerialization.data(withJSONObject: oldPayload)
        let legacyView = try decoder.decode(FolderPair.self, from: oldBytes)
        #expect(legacyView.filters == Engine.presetExclusionRules(pair.exclusionPresets) + pair.filters)
    }

    @Test func presetRuleChangesAndToggleOrderDoNotTurnCompatibilityRulesIntoCustomFilters() throws {
        let (_, original) = try makePair()
        var pair = original
        pair.filters = ["+ *.xmp", "- *.bak"]
        pair.exclusionPresets = [.developmentCaches, .temporaryFiles]
        var reselected = pair
        reselected.exclusionPresets.removeFirst()
        reselected.exclusionPresets.append(.developmentCaches)
        #expect(reselected == pair)

        var payload = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(pair)) as? [String: Any])
        payload["exclusionPresets"] = ["temporaryFiles", "developmentCaches", "temporaryFiles"]
        payload["filters"] = ["- older-generated-cache/**"] + pair.filters
        payload["presetExclusionFilterCount"] = 1
        var loaded = try JSONDecoder().decode(FolderPair.self, from: JSONSerialization.data(withJSONObject: payload))
        #expect(loaded == pair)
        loaded.exclusionPresets = []
        #expect(loaded.filters == pair.filters)
        #expect(!Engine.filterRules(for: loaded).contains("- older-generated-cache/**"))
    }

    @Test func exclusionPresetsEachChangeOnlyTheirOwnScope() throws {
        let (_, original) = try makePair()
        try write("012", "Project/.build/cache.db", in: source)
        try write("01234", "Lightroom/Catalog Smart Previews.lrdata/preview.db", in: source)
        try write("0123456", "Temporary/scratch.tmp", in: source)
        var pair = original
        let allSizes: [String: Int64] = ["Project": 3, "Lightroom": 5, "Temporary": 7]
        #expect(try FolderInventory.scan(pair, onDrive: false) { false } == allSizes)
        for (preset, folder) in [(ExclusionPreset.developmentCaches, "Project"),
                                 (.lightroomCaches, "Lightroom"), (.temporaryFiles, "Temporary")] {
            pair.exclusionPresets = [preset]
            var expected = allSizes
            expected[folder] = 0
            #expect(try FolderInventory.scan(pair, onDrive: false) { false } == expected)
        }
    }

    @Test func exclusionPresetsProtectExistingDriveFilesDuringRealUpdateAndMirror() throws {
        let (profile, original) = try makePair()
        let remote = drive.appendingPathComponent("Archive/Photos")
        var pair = original
        pair.exclusionPresets = ExclusionPreset.allCases
        pair.filters = ["+ *.db"]
        let excluded = [
            "Work/node_modules/compiled.db", "Work/DerivedData/cache.db", "Work/.wrangler/tmp/build.db",
            "Work/.next/cache/pack.db", "Work/.idea/caches/pack.db", "Work/.parcel-cache/pack.db",
            "Catalog/Catalog Previews.lrdata/preview.db",
            "Catalog/Catalog Smart Previews.lrdata/preview.db", "Catalog/CameraRaw/Cache/cache.db",
            "Catalog/Camera Raw Cache/cache.db", "User/Library/Caches/Adobe Camera Raw 2/cache.db",
            "User/Library/Caches/Adobe Camera Raw BigTableGroupCache/cache.db",
        ]
        let temporary = ["Work/edit.tmp", "Work/edit.temp"]
        let kept = [
            "Work/Original.dng", "Work/.git/keep.db", "Work/package-lock.json", "Work/.wrangler/state/content.db",
            "Work/.next/content.db", "Work/.idea/project.xml", "Work/archive.zip", "Work/node_modules.txt", "Catalog/Catalog.lrcat",
            "Catalog/Catalog.lrcat-data/catalog.db", "Catalog/Sync.lrdata/sync.db",
            "Catalog/CameraRaw/Settings/preset.xmp", "Catalog/CameraRaw/CameraProfiles/profile.dcp",
        ]
        for path in excluded {
            try write("kept on Drive", path + ".existing.db", in: remote)
            try write("local cache", path, in: source)
        }
        for path in temporary {
            try write("kept on Drive", path, in: remote)
            try write("local cache", path, in: source)
        }
        for path in kept { try write("original", path, in: source) }
        let obsolete = "Work/obsolete.dng"
        try write("obsolete", obsolete, in: remote)

        let localSizes = try FolderInventory.scan(pair, onDrive: false) { false }
        #expect(localSizes.values.reduce(0, +) == Int64(kept.count * "original".utf8.count))
        let preview = try Engine.compare(pair, profile: profile, mode: .mirror)
        #expect(preview.tallies.upload.files == kept.count)
        #expect(preview.removals == [obsolete])
        let update = try Engine.run(pair, profile: profile, mode: .update, approvedDigest: nil, deadline: nil,
                                    control: { .run }, progress: { _ in })
        #expect(update.uploadedFiles == kept.count)
        let fresh = try Engine.compare(pair, profile: profile, mode: .mirror)
        let mirror = try Engine.run(pair, profile: profile, mode: .mirror, approvedDigest: fresh.removalDigest,
                                    deadline: nil, control: { .run }, progress: { _ in })
        #expect(mirror.state == .complete)
        #expect(mirror.removedFiles == 1)
        #expect(try contentsOfVersions(obsolete).isEmpty)
        for path in excluded {
            #expect(!FileManager.default.fileExists(atPath: remote.appendingPathComponent(path).path))
            #expect(try String(contentsOf: remote.appendingPathComponent(path + ".existing.db"), encoding: .utf8) == "kept on Drive")
        }
        for path in temporary {
            #expect(try String(contentsOf: remote.appendingPathComponent(path), encoding: .utf8) == "kept on Drive")
        }
        #expect(try FolderInventory.scan(pair, onDrive: true) { false } == localSizes)
    }

    @Test func fileTypeExclusionNormalizationValidationAndRoundTrip() throws {
        #expect(FileTypeExclusion.normalize("lrdata") == "lrdata")
        #expect(FileTypeExclusion.normalize(".LRDATA") == "lrdata")
        #expect(FileTypeExclusion.normalize("*.MOV") == "mov")
        #expect(FileTypeExclusion.normalize("tar.gz") == "tar.gz")
        #expect(FileTypeExclusion.normalize("lrcat-data") == "lrcat-data")
        for bad in ["", ".", "*.", "..lrdata", ".*lrdata", "*lrdata", "a/b", "a\\b", "a:b", "a?b", "a[b]", "a.b.", "a..b", String(repeating: "a", count: 65)] {
            #expect(FileTypeExclusion.normalize(bad) == nil)
        }
        let parsed = FileTypeExclusion.parseList(" .MOV, *.lrdata; tmp  a/b  .mov ")
        #expect(parsed.valid == ["lrdata", "mov", "tmp"])
        #expect(parsed.invalid == ["a/b"])

        let (_, legacy) = try makePair()
        var pair = legacy
        pair.exclusionPresets = [.temporaryFiles]
        pair.excludedFileTypes = [".MOV", "lrdata", "*.mov"]
        pair.filters = ["+ *.xmp"]
        #expect(pair.excludedFileTypes == ["lrdata", "mov"])
        try PairRules.validate(pair)

        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        let bytes = try encoder.encode(pair)
        let decoded = try decoder.decode(FolderPair.self, from: bytes)
        #expect(decoded == pair)
        #expect(decoded.filters == ["+ *.xmp"])
        #expect(Engine.digest(pair: decoded, removals: []) != Engine.digest(pair: legacy, removals: []))

        // Older workers that ignore excludedFileTypes and customFilters still enforce the compatibility rules.
        var oldPayload = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        oldPayload.removeValue(forKey: "excludedFileTypes")
        oldPayload.removeValue(forKey: "fileTypeExclusionFilterCount")
        oldPayload.removeValue(forKey: "presetExclusionFilterCount")
        oldPayload.removeValue(forKey: "exclusionPresets")
        oldPayload.removeValue(forKey: "customFilters")
        let legacyView = try decoder.decode(FolderPair.self, from: JSONSerialization.data(withJSONObject: oldPayload))
        #expect(legacyView.filters == Engine.presetExclusionRules(pair.exclusionPresets)
            + Engine.fileTypeExclusionRules(pair.excludedFileTypes) + pair.filters)

        var invalidPair = legacy
        invalidPair.excludedFileTypes = ["bad/ext"]
        #expect(throws: DriveSyncError.self) { try PairRules.validate(invalidPair) }
    }

    @Test func excludedFileTypesSkipFilesAndMacPackagesCaseInsensitivelyAndProtectDrive() throws {
        let (profile, original) = try makePair()
        let remote = drive.appendingPathComponent("Archive/Photos")
        var pair = original
        pair.excludedFileTypes = [".LRDATA", "*.mov"]
        pair.filters = ["+ *.jpg"]

        let excluded = [
            "Catalog Previews.lrdata/0/preview.jpg",
            "Nested/Smart.LRDATA/inner/smart.jpg",
            "standalone.lrdata",
            "clip.MOV",
            "Nested/clip.mov",
        ]
        let kept = [
            "Catalog.lrcat",
            "Catalog.lrcat-data/ai.db",
            "keep.lrdata2",
            "remove.jpg",
        ]
        for path in excluded {
            try write("kept on Drive", path, in: remote)
            try write("local skipped", path, in: source)
        }
        try FileManager.default.createDirectory(at: source.appendingPathComponent("Empty Package.lrdata"), withIntermediateDirectories: true)
        for path in kept { try write("original", path, in: source) }
        let obsolete = "obsolete.dng"
        try write("obsolete", obsolete, in: remote)

        let localSizes = try FolderInventory.scan(pair, onDrive: false) { false }
        #expect(localSizes.values.reduce(0, +) == Int64(kept.count * "original".utf8.count))

        let preview = try Engine.compare(pair, profile: profile, mode: .mirror)
        #expect(preview.tallies.upload.files == kept.count)
        #expect(preview.removals == [obsolete])

        let update = try Engine.run(pair, profile: profile, mode: .update, approvedDigest: nil, deadline: nil,
                                    control: { .run }, progress: { _ in })
        #expect(update.uploadedFiles == kept.count)
        #expect(!FileManager.default.fileExists(atPath: remote.appendingPathComponent("Empty Package.lrdata").path))

        let fresh = try Engine.compare(pair, profile: profile, mode: .mirror)
        let mirror = try Engine.run(pair, profile: profile, mode: .mirror, approvedDigest: fresh.removalDigest,
                                    deadline: nil, control: { .run }, progress: { _ in })
        #expect(mirror.state == .complete)
        #expect(mirror.removedFiles == 1)
        for path in excluded {
            #expect(try String(contentsOf: remote.appendingPathComponent(path), encoding: .utf8) == "kept on Drive")
        }
        for path in kept {
            #expect(try String(contentsOf: remote.appendingPathComponent(path), encoding: .utf8) == "original")
        }
        #expect(!FileManager.default.fileExists(atPath: remote.appendingPathComponent(obsolete).path))
    }

    @Test func cliAddSupportsExcludeTypeAndRejectsInvalidValues() throws {
        #expect(CLI.main(["shootcal-backup", "add", "--profile", "CLI File Types",
                          "--source", source.path, "--drive", "testdrive:Archive/Typed",
                          "--exclude-type", ".MOV,lrdata", "--exclude-type=*.tmp"]) == 0)
        let saved = try ProfileStore.find("CLI File Types")
        #expect(saved.pairs.first?.excludedFileTypes == ["lrdata", "mov", "tmp"])

        #expect(CLI.main(["shootcal-backup", "add", "--profile", "CLI Bad Types",
                          "--source", source.path, "--drive", "testdrive:Archive/Bad",
                          "--exclude-type", "foo/bar"]) == 1)
        #expect((try? ProfileStore.find("CLI Bad Types")) == nil)
    }
}
