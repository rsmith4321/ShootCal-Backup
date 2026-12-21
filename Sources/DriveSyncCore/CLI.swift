import Foundation

/// `drivesync` command-line mode. The app binary handles these when it is
/// started with a command as its first argument.
public enum CLI {
    static let commands: Set<String> = [
        "run", "status", "report", "compare", "list", "add", "mode", "pause", "resume", "stop", "import-remote", "help",
        "--help", "-h", "__worker", "__nightly", "__agent", "__retry", "__engine-watch",
    ]

    public static func handles(_ args: [String]) -> Bool {
        guard let first = args.dropFirst().first else { return false }
        return commands.contains(first)
    }

    static let usage = """
    Usage: \(Brand.command) <command> [options]

      run --profile NAME          Back up now (each folder in its Update or Mirror mode) and
                                  wait. Uses the backup's time limit. Exit 0 when complete.
      compare --profile NAME      Preview uploads, retained newer Drive files, new
                                  folders, and Mirror removals (dry run).
      status [--json]             The current or most recent run.
      report [--profile NAME] [--days N] [--json]
                                  Past runs (kept for 90 days).
      list                        Backups and Google Drive connections.
      add --profile NAME --source PATH --drive REMOTE:FOLDER [--only SUB1,SUB2] [--exclude-folder PATH] [--exclude-type EXT] [--mirror] [--checksum]
                                  Add a folder to a backup (creates it if needed). Repeat
                                  --exclude-folder for each source-relative folder to skip, and
                                  --exclude-type for each file or package extension to skip.
      mode --profile NAME update|mirror [--pair NAME]
                                  Switch a backup's folders between Update (never deletes
                                  on Drive) and Mirror (files gone from the Mac move to
                                  _Replaced on Drive; more than 1,000 needs a review).
      pause | resume | stop       Control the running backup.
      stop --profile NAME         Stop that backup or cancel its waiting Google Drive retry.
      import-remote NAME [--config FILE] [--as NEWNAME]
                                  Import a Google Drive remote from rclone.conf.
    """

    public static func main(_ arguments: [String]) -> Int32 {
        guard let command = arguments.dropFirst().first else { return 2 }
        let args = Array(arguments.dropFirst(2))
        func option(_ name: String) -> String? {
            guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
            return args[i + 1]
        }
        let json = args.contains("--json")
        let runsBackups = ["run", "__worker", "__nightly", "__agent", "__retry"].contains(command)
        if runsBackups { WorkerLife.begin() }
        do {
            switch command {
            case "help", "--help", "-h":
                print(usage)
                return 0
            case "__worker":
                guard let id = args.first.flatMap(UUID.init) else { return 2 }
                return try RunStore.worker(id) ? 0 : 1
            case "__nightly":
                guard let id = args.first.flatMap(UUID.init) else { return 2 }
                return try RunStore.nightly(id) ? 0 : 1
            case "__agent":
                return try Scheduler.runDueBackups() ? 0 : 1
            case "__retry":
                guard let id = args.first.flatMap(UUID.init) else { return 2 }
                return try RunStore.retryLoop(id) ? 0 : 1
            case "__engine-watch":
                return Spawn.watchEngine(args)
            case "run":
                var name: String?
                var remaining = args[...]
                while let token = remaining.popFirst() {
                    if token == "--json" {
                        continue
                    } else if token == "--profile" {
                        guard name == nil, let next = remaining.popFirst(), !next.isEmpty, !next.hasPrefix("--") else {
                            fputs(usage + "\n", stderr); return 2
                        }
                        name = next
                    } else if PathScalars.startsWithBytes(token, "--profile=") {
                        let val = String(decoding: token.utf8.dropFirst("--profile=".utf8.count), as: UTF8.self)
                        guard name == nil, !val.isEmpty else {
                            fputs(usage + "\n", stderr); return 2
                        }
                        name = val
                    } else {
                        fputs(usage + "\n", stderr); return 2
                    }
                }
                guard let name else { fputs(usage + "\n", stderr); return 2 }
                let profile = try ProfileStore.find(name)
                let report = try RunStore.runNow(profile)
                try printReport(report, json: json)
                return report.state == .complete ? 0 : 1
            case "compare":
                guard let name = option("--profile") else { fputs(usage + "\n", stderr); return 2 }
                let profile = try ProfileStore.find(name)
                for pair in profile.pairs {
                    let result = try Engine.compare(pair, profile: profile)
                    let t = result.tallies
                    print("\(pair.displayName): \(pair.source) → \(pair.remote):\(pair.destination)")
                    print("  New:           \(Format.count(t.new.files)) files, \(Format.bytes(t.new.bytes))")
                    print("  Changed:       \(Format.count(t.changed.files)) files, \(Format.bytes(t.changed.bytes))")
                    print("  Same:          \(Format.count(t.same.files)) files")
                    if pair.mode == .update {
                        print("  Newer on Drive (kept): \(Format.count(t.newerOnDrive.files))")
                    }
                    let label = pair.mode == .mirror ? "To remove:    " : "Only on Drive:"
                    print("  \(label) \(Format.count(t.onlyOnDrive.files)) files, \(Format.bytes(t.onlyOnDrive.bytes))")
                    print("  Folders to create: \(Format.count(Int64(result.pendingFolderCreations)))")
                    if let limit = result.googleDriveLimit { print("  Google Drive notice: \(limit.description)") }
                    if pair.mode == .mirror, let reason = result.mirrorBlockedReason { print("  Mirror is held back: \(reason)") }
                }
                return 0
            case "status":
                guard let report = RunStore.status() else { print(json ? "null" : "No backups have run yet."); return 0 }
                try printReport(report, json: json)
                return 0
            case "report":
                let days = Double(option("--days") ?? "90") ?? 90
                var reports = RunStore.history().filter { $0.startedAt > Date().addingTimeInterval(-days * 86_400) }
                if let name = option("--profile") {
                    let profile = try ProfileStore.find(name)
                    reports = reports.filter { $0.profileID == profile.id }
                }
                if json {
                    print(String(decoding: try JSON.encoder.encode(reports), as: UTF8.self))
                } else {
                    for report in reports { try printReport(report, json: false); print("") }
                    if reports.isEmpty { print("No reports.") }
                }
                return 0
            case "list":
                for profile in try ProfileStore.all() {
                    let schedule = profile.schedule.enabled ? "nightly at \(profile.schedule.timeText)" : "manual"
                    print("\(profile.name) (\(schedule))")
                    for pair in profile.pairs {
                        print("  \(pair.source) → \(pair.remote):\(pair.destination) [\(pair.mode.label)]")
                    }
                }
                for connection in try Connections.all() { print("Connection: \(connection.name) (\(connection.accessDescription))") }
                return 0
            case "add":
                guard try addFolderPair(args) else { fputs(usage + "\n", stderr); return 2 }
                return 0
            case "mode":
                var name: String?, only: String?, mode: SyncMode?
                var remaining = args[...]
                while let token = remaining.popFirst() {
                    switch token {
                    case "--profile":
                        name = remaining.popFirst()
                    case "--pair":
                        only = remaining.popFirst()
                        guard only != nil else { fputs(usage + "\n", stderr); return 2 }
                    default:
                        guard mode == nil, let parsed = SyncMode(rawValue: token.lowercased()) else {
                            fputs(usage + "\n", stderr)
                            return 2
                        }
                        mode = parsed
                    }
                }
                guard let name, let mode else {
                    fputs(usage + "\n", stderr); return 2
                }
                var profile = try ProfileStore.find(name)
                var changed = 0
                for i in profile.pairs.indices where only == nil || profile.pairs[i].displayName == only {
                    profile.pairs[i].mode = mode
                    changed += 1
                }
                guard changed > 0 else { throw fail("“\(name)” has no folder called “\(only ?? "")”.") }
                try ProfileStore.save(profile)
                print("\(changed == 1 ? "1 pair uses" : "\(changed) pairs use") \(mode.label) in “\(profile.name)”.")
                return 0
            case "pause": try RunStore.pause(); return 0
            case "resume": try RunStore.resume(); return 0
            case "stop":
                if args.isEmpty {
                    try RunStore.cancel()
                } else {
                    guard args.count == 2, args.first == "--profile", let name = option("--profile") else {
                        fputs(usage + "\n", stderr)
                        return 2
                    }
                    try RunStore.cancel(profileID: ProfileStore.find(name).id)
                }
                return 0
            case "import-remote":
                guard let name = args.first, !name.hasPrefix("--") else { fputs(usage + "\n", stderr); return 2 }
                let config = option("--config").map { URL(fileURLWithPath: $0) } ?? Connections.defaultRcloneConfig
                try Connections.importRemote(name, from: config, as: option("--as"))
                print("Imported “\(option("--as") ?? name)”.")
                return 0
            default:
                fputs(usage + "\n", stderr)
                return 2
            }
        } catch {
            if runsBackups {
                WorkerLife.record("It ended with an error: \(error.localizedDescription)")
            } else {
                fputs("shootcal-backup: \(error.localizedDescription)\n", stderr)
            }
            return 1
        }
    }

    private static func addFolderPair(_ arguments: [String]) throws -> Bool {
        var values: [String: String] = [:]
        var exclusions = [String]()
        var fileTypes = [String]()
        var mode = SyncMode.update
        var checksum = false
        var remaining = arguments[...]
        while let argument = remaining.popFirst() {
            let parts = argument.unicodeScalars.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
            guard let key = parts.first else { return false }
            switch key {
            case "--mirror", "--checksum", "--json":
                guard parts.count == 1 else { return false }
                if key == "--mirror" { mode = .mirror }
                if key == "--checksum" { checksum = true }
            case "--profile", "--source", "--drive", "--only", "--exclude-folder", "--exclude-type":
                let value: String
                if parts.count == 2 {
                    value = String(parts[1])
                } else {
                    guard let next = remaining.popFirst(), !next.hasPrefix("--") else { return false }
                    value = next
                }
                guard !value.isEmpty else { return false }
                if key == "--exclude-folder" {
                    exclusions.append(value)
                } else if key == "--exclude-type" {
                    let parsed = FileTypeExclusion.parseList(value)
                    guard parsed.invalid.isEmpty, !parsed.valid.isEmpty else {
                        throw fail("Each excluded file type must be a file extension like “lrdata” or “mov”.")
                    }
                    fileTypes.append(contentsOf: parsed.valid)
                } else {
                    guard values.updateValue(value, forKey: key) == nil else { return false }
                }
            default:
                return false
            }
        }
        guard let name = values["--profile"], let source = values["--source"], let drive = values["--drive"],
              let colon = drive.unicodeScalars.firstIndex(of: ":") else { return false }
        let only = values["--only"]?.unicodeScalars.split(separator: ",", omittingEmptySubsequences: false).map(String.init) ?? []
        guard !only.contains("") else { return false }
        var profile = (try? ProfileStore.find(name)) ?? Profile(name: name)
        let afterColon = drive.unicodeScalars.index(after: colon)
        let pair = FolderPair(source: URL(fileURLWithPath: source).resolvingSymlinksInPath().path,
                              remote: String(drive.unicodeScalars[..<colon]), destination: String(drive.unicodeScalars[afterColon...]),
                              includeSubfolders: only, excludedSubfolders: exclusions, excludedFileTypes: fileTypes, mode: mode,
                              compareByChecksum: checksum)
        profile.pairs.append(pair)
        try ProfileStore.save(profile)
        print("Added \(source) → \(drive) to “\(name)”.")
        return true
    }

    static func printReport(_ report: RunReport, json: Bool) throws {
        if json {
            print(String(decoding: try JSON.encoder.encode(report), as: UTF8.self))
            return
        }
        let date = report.startedAt.formatted(date: .abbreviated, time: .shortened)
        print("\(report.profileName) — \(date) — \(report.headline)")
        if let limit = report.googleDriveLimit, report.state != .quota {
            let lastSeen = limit.lastSeenAt.formatted(date: .abbreviated, time: .shortened)
            let retrying = limit.retrying ? " The upload engine is retrying." : ""
            print("  Google Drive notice (\(lastSeen)): \(limit.description)\(retrying)")
        }
        for pair in report.pairs {
            var line = "  \(pair.name): \(pair.state.label), \(Format.count(pair.uploadedFiles)) files (\(Format.bytes(pair.uploadedBytes))) uploaded"
            if pair.removedFiles > 0 { line += ", \(pair.removedFiles) moved to Drive's Trash" }
            if let left = pair.remainingBytes, left > 0, let files = pair.remainingFiles {
                line += ", \(Format.count(files)) files (\(Format.bytes(left)))"
                line += report.uploadComparisonComplete == false ? " found so far" : " left"
            }
            print(line)
            if let message = pair.message { print("    \(message)") }
            for error in pair.errors.prefix(5) { print("    • \(error)") }
        }
        if let resume = report.resumeAt {
            print("  Next retry after \(resume.formatted(date: .abbreviated, time: .shortened)).")
        }
    }
}
