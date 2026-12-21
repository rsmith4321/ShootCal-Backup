import Foundation

/// File locations and JSON persistence. Everything lives in
/// `~/Library/Application Support/ShootCal Backup` (or `$DRIVESYNC_HOME` for tests).
/// No token or secret is ever written here; those stay in the Keychain.
public enum Paths {
    public static var home: URL {
        if let custom = ProcessInfo.processInfo.environment["DRIVESYNC_HOME"], !custom.isEmpty {
            return URL(fileURLWithPath: custom, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/\(Brand.supportFolder)", isDirectory: true)
    }

    public static func directory(_ name: String) throws -> URL {
        let url = home.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        return url
    }

    /// The executable of this app. The same binary is the app, the CLI and the background worker.
    public static var executable: URL {
        if let custom = ProcessInfo.processInfo.environment["DRIVESYNC_EXECUTABLE"], !custom.isEmpty {
            return URL(fileURLWithPath: custom)
        }
        return (Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])).resolvingSymlinksInPath()
    }

    /// The bundled rclone engine.
    public static func rclone() throws -> URL {
        let fm = FileManager.default
        var candidates: [URL] = []
        if let custom = ProcessInfo.processInfo.environment["DRIVESYNC_RCLONE"], !custom.isEmpty {
            candidates.append(URL(fileURLWithPath: custom))
        }
        let exe = executable
        candidates.append(exe.deletingLastPathComponent().appendingPathComponent("rclone"))
        candidates.append(exe.deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Helpers/rclone"))
        #if DEBUG
        // Development builds run from .build/; use the checked-out Vendor copy.
        var dir = URL(fileURLWithPath: #filePath)
        for _ in 0..<3 { dir.deleteLastPathComponent() }
        candidates.append(dir.appendingPathComponent("Vendor/rclone"))
        #endif
        if let found = candidates.first(where: { fm.isExecutableFile(atPath: $0.path) }) { return found }
        throw fail("The bundled rclone engine is missing. Reinstall ShootCal Backup.")
    }

    public static var appBundleURL: URL? {
        let macOS = executable.deletingLastPathComponent()
        let contents = macOS.deletingLastPathComponent()
        let bundle = contents.deletingLastPathComponent()
        guard macOS.lastPathComponent == "MacOS",
              contents.lastPathComponent == "Contents",
              bundle.pathExtension == "app" else { return nil }
        return bundle
    }

    public static var isInstalledApp: Bool {
        let path = executable.path
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return PathScalars.containsBytes(path, ".app/Contents/MacOS/")
            && (PathScalars.isStrictDescendant(path, of: "/Applications")
                || PathScalars.isStrictDescendant(path, of: home + "/Applications"))
    }
}

public enum AppSettingsStore {
    static func url() throws -> URL {
        try Paths.directory("settings").appendingPathComponent("app.json")
    }

    public static func load() -> AppSettings {
        (try? JSON.read(AppSettings.self, at: url())) ?? AppSettings()
    }

    @discardableResult
    public static func save(_ settings: AppSettings) throws -> AppSettings {
        let lock = try FileLock.acquire("profiles.lock")
        defer { _ = lock }
        let previous = load()
        try JSON.write(settings, to: url())
        do {
            try Scheduler.syncAgentForSettings(settings)
        } catch {
            try? JSON.write(previous, to: url())
            throw error
        }
        if settings.keepMenuBarRunning {
            DesktopPresence.clearIntentionalQuit()
        }
        return settings
    }
}

enum JSON {
    static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        return e
    }()
    static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()

    static func read<T: Decodable>(_ type: T.Type, at url: URL) throws -> T? {
        let data: Data
        do { data = try Data(contentsOf: url) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
        do {
            return try decoder.decode(type, from: data)
        } catch {
            throw fail("A ShootCal Backup settings file is damaged: \(url.lastPathComponent)")
        }
    }

    static func write<T: Encodable>(_ value: T, to url: URL) throws {
        let data = try encoder.encode(value)
        try data.write(to: url, options: [.atomic])
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    static func remove(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
    }
}

/// An advisory `flock` lock. Held until the object is released.
public final class FileLock {
    private let fd: Int32

    private init(fd: Int32) { self.fd = fd }

    deinit {
        flock(fd, LOCK_UN)
        close(fd)
    }

    /// Returns nil when another process holds the lock.
    public static func tryAcquire(_ name: String) throws -> FileLock? {
        try tryAcquire(at: Paths.directory("runtime").appendingPathComponent(name))
    }

    public static func tryAcquire(at url: URL) throws -> FileLock? {
        let fd = open(url.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw fail("ShootCal Backup could not open its lock file.") }
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            let cause = errno
            if cause == EINTR { continue }
            close(fd)
            if cause == EWOULDBLOCK { return nil }
            throw fail("ShootCal Backup couldn't lock its settings.")
        }
        return FileLock(fd: fd)
    }

    public static func acquire(_ name: String) throws -> FileLock {
        let url = try Paths.directory("runtime").appendingPathComponent(name)
        let fd = open(url.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw fail("ShootCal Backup could not open its lock file.") }
        while flock(fd, LOCK_EX) != 0 {
            if errno == EINTR { continue }
            close(fd)
            throw fail("ShootCal Backup couldn't lock its settings.")
        }
        return FileLock(fd: fd)
    }

    public static func isHeld(_ name: String) -> Bool {
        guard let lock = try? tryAcquire(name) else { return true }
        _ = lock
        return false
    }
}

public enum ProfileStore {
    static func url(_ id: UUID) throws -> URL {
        try Paths.directory("profiles").appendingPathComponent("\(id.uuidString).json")
    }

    public static func all() throws -> [Profile] {
        let dir = try Paths.directory("profiles")
        let files = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
        return try files.filter { $0.pathExtension == "json" }
            .compactMap { try JSON.read(Profile.self, at: $0) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    public static func load(_ id: UUID) throws -> Profile? {
        try JSON.read(Profile.self, at: url(id))
    }

    public static func find(_ nameOrID: String) throws -> Profile {
        let profiles = try all()
        if let match = profiles.first(where: { $0.id.uuidString.caseInsensitiveCompare(nameOrID) == .orderedSame })
            ?? profiles.first(where: { $0.name.caseInsensitiveCompare(nameOrID) == .orderedSame }) {
            return match
        }
        throw fail("No backup named “\(nameOrID)”.")
    }

    /// A saved backup from an older release may overlap another backup. Check each run as well as edits.
    static func validateDestinations(_ profile: Profile, resolvingUnknown: Bool = true) throws {
        let selectedIDs = Set(profile.pairs.map(\.id))
        var others = try all()
        if let index = others.firstIndex(where: { $0.id == profile.id }) {
            others[index].pairs.removeAll { selectedIDs.contains($0.id) }
        }
        try validateDestinations(profile, against: others, resolvingUnknown: resolvingUnknown)
    }

    private static func validateDestinations(_ profile: Profile, against others: [Profile], resolvingUnknown: Bool) throws {
        func overlaps(_ first: String, _ second: String) -> Bool {
            PathScalars.pathsOverlapCaseInsensitive(first, second)
        }

        var namespaces: [String: DriveNamespace] = [:]
        func namespace(_ name: String) -> DriveNamespace {
            if let cached = namespaces[name] { return cached }
            let resolved = Connections.namespace(for: name, resolvingUnknown: resolvingUnknown)
            namespaces[name] = resolved
            return resolved
        }

        var targets = others.flatMap { other in other.pairs.map { (other.name, $0) } }
        for pair in profile.pairs {
            for (name, existing) in targets {
                let pathsOverlap = overlaps(existing.destination, pair.destination)
                let conflict: Bool
                if existing.remote.caseInsensitiveCompare(pair.remote) == .orderedSame {
                    conflict = pathsOverlap
                } else if let left = Connections.localAliasRoot(for: existing.remote),
                          let right = Connections.localAliasRoot(for: pair.remote) {
                    let leftPath = left.appendingPathComponent(existing.destination).resolvingSymlinksInPath().path
                    let rightPath = right.appendingPathComponent(pair.destination).resolvingSymlinksInPath().path
                    conflict = overlaps(leftPath, rightPath)
                } else {
                    switch (namespace(existing.remote), namespace(pair.remote)) {
                    case (.drive(let left, let leftIsWholeDrive), .drive(let right, let rightIsWholeDrive)):
                        if left == right {
                            conflict = pathsOverlap
                        } else if leftIsWholeDrive && rightIsWholeDrive {
                            conflict = false
                        } else {
                            if resolvingUnknown {
                                throw unverifiedOverlap(pair, existing, backupName: name)
                            }
                            conflict = false
                        }
                    case (.local, .drive), (.drive, .local):
                        conflict = false
                    case (.drive(_, let leftWhole), .unresolved(let rightWhole)),
                         (.unresolved(let leftWhole), .drive(_, let rightWhole)),
                         (.unresolved(let leftWhole), .unresolved(let rightWhole)):
                        let bothWholeDrive = leftWhole && rightWhole
                        if resolvingUnknown && (pathsOverlap || !bothWholeDrive) {
                            throw unverifiedOverlap(pair, existing, backupName: name)
                        }
                        conflict = false
                    default:
                        if pathsOverlap && resolvingUnknown { throw unverifiedOverlap(pair, existing, backupName: name) }
                        conflict = false
                    }
                }
                if conflict {
                    throw fail("“\(pair.displayName)” overlaps “\(existing.destination)” in backup “\(name)”. Choose separate Drive folders so one backup cannot change the other's files.")
                }
            }
            targets.append((profile.name, pair))
        }
    }

    private static func unverifiedOverlap(_ pair: FolderPair, _ existing: FolderPair, backupName: String) -> DriveSyncError {
        fail("ShootCal Backup couldn't verify that “\(pair.remote):\(pair.destination)” and “\(existing.remote):\(existing.destination)” in “\(backupName)” are separate Drive folders. Use one connection for folders on the same Drive. If these are different Drives, check both connections or choose different folder paths before running this backup.")
    }

    /// Validates and saves a profile, then installs or removes its nightly schedule.
    @discardableResult
    public static func save(_ input: Profile) throws -> Profile {
        let lock = try FileLock.acquire("profiles.lock")
        defer { _ = lock }
        var profile = input
        profile.name = profile.name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !profile.name.isEmpty else { throw fail("Enter a name for the backup.") }
        let others = try all().filter { $0.id != profile.id }
        if others.contains(where: { $0.name.caseInsensitiveCompare(profile.name) == .orderedSame }) {
            throw fail("Another backup already has this name.")
        }
        let s = profile.schedule
        guard (0...23).contains(s.hour), (0...59).contains(s.minute) else { throw fail("Enter a valid start time.") }
        if let hours = s.windowHours, hours <= 0 { throw fail("Enter a time limit above zero, or choose Run until done.") }
        guard (1...32).contains(profile.transfers) else { throw fail("Use 1 to 32 parallel uploads.") }
        guard [8, 16, 32, 64, 128, 256].contains(profile.chunkSizeMB) else { throw fail("Choose a supported upload chunk size.") }
        if profile.pairs.isEmpty && s.enabled { throw fail("Add a folder before turning on the schedule.") }

        let previous = try load(profile.id)
        for index in profile.pairs.indices {
            var pair = profile.pairs[index]
            pair.name = pair.name.trimmingCharacters(in: .whitespacesAndNewlines)
            pair.destination = pair.destination.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
            try PairRules.validate(pair)
            // Keep the saved identity on ordinary edits. A new, changed, or explicitly re-chosen folder is checked on disk.
            if let explicitIdentity = pair.sourceIdentity,
               let old = previous?.pairs.first(where: { $0.id == pair.id && $0.source == pair.source }),
               let identity = old.sourceIdentity,
               explicitIdentity == identity {
                pair.sourceIdentity = identity
            } else {
                let identified = try SourceCheck.identify(pair.source)
                pair.source = identified.path
                pair.sourceIdentity = identified
            }
            profile.pairs[index] = pair
        }
        try validateDestinations(profile, against: others, resolvingUnknown: false)

        let scheduleChanged = previous?.schedule != profile.schedule
        try JSON.write(profile, to: url(profile.id))
        if scheduleChanged || (profile.schedule.enabled && !Scheduler.isInstalled(profile.id)) {
            do {
                try Scheduler.apply(profile)
            } catch {
                if let previous { try? JSON.write(previous, to: url(profile.id)) } else { JSON.remove(try url(profile.id)) }
                throw error
            }
        }
        return profile
    }

    public static func delete(_ id: UUID) throws {
        guard let lock = try FileLock.tryAcquire(RunStore.runLock), !RunStore.hasLaunchReservation() else {
            throw fail("Wait for the running backup to finish before deleting this backup.")
        }
        defer { _ = lock }
        try Scheduler.remove(id)
        JSON.remove(try RunStore.retryURL(id))
        // Its per-pair upload ledgers and folder-size cache would otherwise stay behind for good.
        if let profile = try? JSON.read(Profile.self, at: url(id)) {
            for pair in profile.pairs { if let ledger = try? PendingFolders.url(pair.id) { JSON.remove(ledger) } }
        }
        JSON.remove(try Paths.directory("folder-sizes").appendingPathComponent(id.uuidString + ".json"))
        JSON.remove(try url(id))
    }
}

public enum PairRules {
    public static let reserved = "_Replaced"

    public static func validate(_ pair: FolderPair) throws {
        guard PathScalars.startsWithBytes(pair.source, "/"), !PathScalars.containsNull(pair.source) else {
            throw fail("Choose a local folder.")
        }
        guard Connections.isValidName(pair.remote) else { throw fail("Choose a Google Drive connection.") }
        guard isSafeDrivePath(pair.destination) else {
            throw fail("Choose a Drive folder (not the top level of Drive and not inside _Replaced).")
        }
        for rule in pair.filters {
            guard (PathScalars.startsWithBytes(rule, "+ ") || PathScalars.startsWithBytes(rule, "- ")),
                  rule.utf8.count > 2,
                  !rule.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else {
                throw fail("Each filter must start with “+ ” or “- ” followed by a pattern, like “- *.tmp”.")
            }
        }
        for name in pair.includeSubfolders where name.isEmpty || name == "." || name == ".." || PathScalars.containsSlash(name) {
            throw fail("A selected subfolder name is not valid.")
        }
        for path in pair.excludedSubfolders {
            _ = try Engine.exclusionRule(for: path, folder: true)
        }
        for fileType in pair.excludedFileTypes {
            guard FileTypeExclusion.isValid(fileType) else {
                throw fail("Each excluded file type must be a file extension like “lrdata” or “mov”.")
            }
        }
    }

    public static func isSafeDrivePath(_ path: String) -> Bool {
        guard !path.isEmpty, !PathScalars.containsColon(path),
              !path.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return false }
        return PathScalars.split(path, omittingEmptySubsequences: false).allSatisfy {
            !$0.isEmpty && $0 != "." && $0 != ".." && $0.caseInsensitiveCompare(reserved) != .orderedSame
        }
    }

    /// Location used by the original daily archive format.
    public static func backupPath(for destination: String, date: Date = Date()) -> String {
        let parts = PathScalars.split(destination)
        let day = ISO8601DateFormatter.string(from: date, timeZone: .current, formatOptions: [.withFullDate])
        let parent = parts.dropLast().joined(separator: "/")
        let base = (parent.isEmpty ? "" : parent + "/") + reserved + "/" + day + "/" + (parts.last ?? "")
        return base
    }

    static func recoveryRoot(for destination: String) -> String {
        (PathScalars.split(destination).dropLast() + [reserved]).joined(separator: "/")
    }

    public static func versionRoot(for destination: String) -> String {
        recoveryRoot(for: destination) + "/Versions/" + (PathScalars.lastComponent(of: destination) ?? "")
    }

    public static func versionBackupPath(for destination: String) -> String {
        let timestamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-", options: .literal)
        return versionRoot(for: destination) + "/" + timestamp + "_" + UUID().uuidString.lowercased()
    }
}

enum SourceCheck {
    static func identify(_ path: String) throws -> SourceIdentity {
        let url = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        var st = stat()
        guard stat(url.path, &st) == 0 else {
            throw fail("The local folder “\(path)” isn't available. Check that its drive is connected.")
        }
        guard (st.st_mode & S_IFMT) == S_IFDIR else { throw fail("“\(path)” is not a folder.") }
        if PathScalars.isStrictDescendant(path, of: "/Volumes") && !PathScalars.isStrictDescendant(url.path, of: "/Volumes") {
            throw fail("The drive for “\(path)” isn't connected.")
        }
        let values = try? url.resourceValues(forKeys: [.volumeUUIDStringKey])
        return SourceIdentity(path: url.path, inode: UInt64(st.st_ino), device: st.st_dev, volumeUUID: values?.volumeUUIDString)
    }

    /// Makes sure the folder is still the one that was chosen, so an unmounted drive
    /// (or an empty folder with the same name) is never treated as "everything was deleted".
    static func verify(_ pair: FolderPair) throws {
        guard let expected = pair.sourceIdentity else { throw fail("Save the folder before running it.") }
        let current = try identify(pair.source)
        let sameVolume = expected.volumeUUID != nil ? current.volumeUUID == expected.volumeUUID : current.device == expected.device
        guard sameVolume, current.inode == expected.inode else {
            throw fail("The local folder “\(pair.source)” has changed or its drive isn't connected. Reconnect the drive, or choose the folder again in the folder's settings.")
        }
    }
}
