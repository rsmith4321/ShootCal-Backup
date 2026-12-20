import Foundation
import IOKit.ps
import IOKit.pwr_mgt
import UserNotifications

enum Power {
    static var onBattery: Bool {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let type = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() else { return false }
        return (type as String) == kIOPMBatteryPowerKey
    }

    /// The Mac is hot or in Low Power Mode, so a long upload should wait.
    static var busy: Bool {
        let info = ProcessInfo.processInfo
        return info.thermalState == .serious || info.thermalState == .critical || info.isLowPowerModeEnabled
    }
}

/// Keeps the Mac from idle-sleeping while a backup runs.
final class SleepAssertion: @unchecked Sendable {
    private let enabled: Bool
    private var id: IOPMAssertionID = 0
    private var active = false
    private let lock = NSLock()

    init(_ enabled: Bool) {
        self.enabled = enabled
        if enabled { acquireLocked() }
    }

    func setPaused(_ paused: Bool) {
        guard enabled else { return }
        lock.lock()
        defer { lock.unlock() }
        if paused {
            releaseLocked()
        } else {
            acquireLocked()
        }
    }

    private func acquireLocked() {
        guard !active else { return }
        active = IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
                                             IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                             "ShootCal Backup is backing up to Google Drive" as CFString, &id) == kIOReturnSuccess
    }

    private func releaseLocked() {
        guard active else { return }
        IOPMAssertionRelease(id)
        id = 0
        active = false
    }

    deinit {
        releaseLocked()
    }
}

enum Notifier {
    static func post(title: String, body: String, id: String = UUID().uuidString) {
        // Only an app bundle can post notifications (not `swift run` builds).
        guard Bundle.main.bundleIdentifier != nil, Bundle.main.bundleURL.pathExtension == "app" else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        let request = UNNotificationRequest(identifier: id, content: content, trigger: nil)
        let done = DispatchSemaphore(value: 0)
        UNUserNotificationCenter.current().add(request) { _ in done.signal() }
        _ = done.wait(timeout: .now() + 5)
    }
}

enum Spawn {
    private struct EngineProcess: Codable {
        var pid: pid_t
        var stamp: String
        var owner: pid_t
        var ownerStamp: String
    }

    private static var engineURL: URL {
        get throws { try Paths.directory("runtime").appendingPathComponent("engine.json") }
    }

    static var protectsEngine: Bool {
        guard let command = CommandLine.arguments.dropFirst().first else { return false }
        return ["run", "__worker", "__nightly", "__agent", "__retry"].contains(command)
    }

    /// Terminate rclone when an executing backup disappears, including after SIGKILL.
    /// Start times keep the watcher from signaling a process that later reused a PID.
    static func protectEngine(_ engine: Process) throws {
        guard engine.isRunning else { throw fail("ShootCal Backup couldn't start the upload process.") }
        let owner = getpid()
        let child = engine.processIdentifier
        guard let ownerStamp = processStamp(owner) else { throw fail("ShootCal Backup couldn't monitor the upload process.") }
        guard let childStamp = processStamp(child) else { throw fail("ShootCal Backup couldn't monitor the upload process.") }
        try JSON.write(EngineProcess(pid: child, stamp: childStamp, owner: owner, ownerStamp: ownerStamp), to: engineURL)
        try detached(["__engine-watch", String(owner), ownerStamp, String(child), childStamp])
    }

    /// Stops a helper rclone (such as a size listing) if the app quits or crashes while it runs.
    /// Only the app bundle does this; command-line and test runs end their helpers themselves.
    static func endWithApp(_ helper: Process) {
        guard Bundle.main.bundleURL.pathExtension == "app", helper.isRunning,
              let ownerStamp = processStamp(getpid()), let childStamp = processStamp(helper.processIdentifier)
        else { return }
        try? detached(["__engine-watch", String(getpid()), ownerStamp, String(helper.processIdentifier), childStamp])
    }

    static func untrackEngine(_ pid: pid_t) {
        guard let url = try? engineURL, let child = try? JSON.read(EngineProcess.self, at: url),
              child.pid == pid else { return }
        JSON.remove(url)
    }

    static var hasRunningEngine: Bool {
        guard let child = try? JSON.read(EngineProcess.self, at: engineURL) else { return false }
        return processStamp(child.pid) == child.stamp
    }

    /// Covers a worker that disappears before it can launch its exit watcher.
    /// Only call under the run lock so a new worker cannot replace the lease.
    static func reapAbandonedEngine() {
        guard let child = try? JSON.read(EngineProcess.self, at: engineURL),
              processStamp(child.owner) != child.ownerStamp else { return }
        terminateEngine(child.pid, stamp: child.stamp)
        if processStamp(child.pid) != child.stamp { untrackEngine(child.pid) }
    }

    static func watchEngine(_ arguments: [String]) -> Int32 {
        guard arguments.count == 4, let owner = pid_t(arguments[0]), let child = pid_t(arguments[2]),
              owner > 1, child > 1, owner != child else { return 2 }
        let ownerStamp = arguments[1]
        let childStamp = arguments[3]
        let queue = kqueue()
        defer { if queue >= 0 { close(queue) } }
        var events = [owner, child].map {
            kevent(ident: UInt($0), filter: Int16(EVFILT_PROC), flags: UInt16(EV_ADD | EV_ONESHOT),
                   fflags: UInt32(NOTE_EXIT), data: 0, udata: nil)
        }
        var useQueue = queue >= 0 && kevent(queue, &events, Int32(events.count), nil, 0, nil) == 0
        var ownerExited = false
        while processStamp(child) == childStamp {
            if ownerExited || processStamp(owner) != ownerStamp {
                terminateEngine(child, stamp: childStamp)
                return 0
            }
            if useQueue {
                var event = kevent()
                let count = kevent(queue, nil, 0, &event, 1, nil)
                if count > 0 {
                    if event.ident == UInt(child) { return 0 }
                    ownerExited = event.ident == UInt(owner)
                } else if count < 0 && errno != EINTR {
                    useQueue = false
                }
            } else {
                usleep(200_000)
            }
        }
        return 0
    }

    private static func terminateEngine(_ child: pid_t, stamp: String) {
        guard processStamp(child) == stamp else { return }
        kill(child, SIGTERM)
        // A suspended child needs to run to handle SIGTERM.
        if processStamp(child) == stamp { kill(child, SIGCONT) }
        let deadline = Date().addingTimeInterval(2)
        while processStamp(child) == stamp, Date() < deadline { usleep(50_000) }
        if processStamp(child) == stamp {
            kill(child, SIGKILL)
            // Recheck before granting a fresh worker permission to use the destination.
            let killDeadline = Date().addingTimeInterval(1)
            while processStamp(child) == stamp, Date() < killDeadline { usleep(50_000) }
        }
    }

    static func processStamp(_ pid: pid_t) -> String? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout.size(ofValue: info))
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size, info.pbi_status != SZOMB else { return nil }
        return "\(info.pbi_start_tvsec).\(info.pbi_start_tvusec)"
    }

    /// Starts this executable in its own session so it keeps running after the app quits.
    static func detached(_ arguments: [String]) throws {
        let path = Paths.executable.path
        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT))
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        // Background processes have no terminal. Keep their messages, so an early stop leaves a reason.
        let log = WorkerLife.openLog()
        defer { if let log { close(log) } }
        for fd: Int32 in [1, 2] {
            if let log {
                posix_spawn_file_actions_adddup2(&actions, log, fd)
            } else {
                posix_spawn_file_actions_addopen(&actions, fd, "/dev/null", O_WRONLY, 0)
            }
        }
        let argv: [UnsafeMutablePointer<CChar>?] = ([path] + arguments).map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) } }
        var pid: pid_t = 0
        let status = posix_spawn(&pid, path, &actions, &attr, argv, environ)
        guard status == 0 else { throw fail("ShootCal Backup couldn't start the background upload (error \(status)).") }
        DispatchQueue.global().async { var s: Int32 = 0; waitpid(pid, &s, 0) }
    }
}

/// Tracks the running desktop app so the background launch agent can silently reopen
/// the menu bar icon if the app exits unexpectedly, after an update, or after login,
/// without fighting an intentional Quit.
public enum DesktopPresence {
    struct RunningRecord: Codable, Equatable {
        var pid: pid_t
        var stamp: String
    }

    struct ExecutableIdentity: Codable, Equatable {
        var path: String
        var inode: UInt64
        var mtimeSec: Int64
        var mtimeNsec: Int64
        var size: Int64
    }

    struct QuitRecord: Codable, Equatable {
        var bootSessionUUID: String?
        var executable: ExecutableIdentity?
        var at: Date
    }

    struct LaunchAttempt: Codable, Equatable {
        var at: Date
    }

    static let launchCooldown: TimeInterval = 30

    private static func runtimeDirectory(_ override: URL?) throws -> URL {
        if let override {
            try FileManager.default.createDirectory(at: override, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            return override
        }
        return try Paths.directory("runtime")
    }

    static func runningURL(in directory: URL? = nil) throws -> URL {
        try runtimeDirectory(directory).appendingPathComponent("desktop.json")
    }

    static func quitURL(in directory: URL? = nil) throws -> URL {
        try runtimeDirectory(directory).appendingPathComponent("desktop-quit.json")
    }

    static func launchAttemptURL(in directory: URL? = nil) throws -> URL {
        try runtimeDirectory(directory).appendingPathComponent("desktop-launch.json")
    }

    public static func recordRunning(in directory: URL? = nil, pid: pid_t = getpid()) {
        clearIntentionalQuit(in: directory)
        if let launch = try? launchAttemptURL(in: directory) { JSON.remove(launch) }
        guard let stamp = Spawn.processStamp(pid), let url = try? runningURL(in: directory) else { return }
        try? JSON.write(RunningRecord(pid: pid, stamp: stamp), to: url)
    }

    public static func recordIntentionalQuit(in directory: URL? = nil, executable: URL = Paths.executable,
                                             pid: pid_t = getpid(), bootSessionUUID: String? = nil) {
        if let runURL = try? runningURL(in: directory),
           let record = try? JSON.read(RunningRecord.self, at: runURL),
           record.pid == pid {
            JSON.remove(runURL)
        }
        guard let url = try? quitURL(in: directory) else { return }
        let record = QuitRecord(bootSessionUUID: bootSessionUUID ?? currentBootSessionUUID(),
                                executable: executableIdentity(at: executable), at: Date())
        try? JSON.write(record, to: url)
    }

    public static func clearIntentionalQuit(in directory: URL? = nil) {
        if let url = try? quitURL(in: directory) { JSON.remove(url) }
    }

    public static func isRunning(in directory: URL? = nil) -> Bool {
        if let url = try? runningURL(in: directory),
           let record = try? JSON.read(RunningRecord.self, at: url),
           Spawn.processStamp(record.pid) == record.stamp {
            return true
        }
        guard let dir = try? runtimeDirectory(directory) else { return false }
        let lockURL = dir.appendingPathComponent("desktop.lock")
        guard FileManager.default.fileExists(atPath: lockURL.path) else { return false }
        guard let lock = try? FileLock.tryAcquire(at: lockURL) else { return true }
        _ = lock
        return false
    }

    static func isSuppressedByIntentionalQuit(in directory: URL? = nil, executable: URL = Paths.executable,
                                              bootSessionUUID: String? = currentBootSessionUUID()) -> Bool {
        guard let url = try? quitURL(in: directory),
              let record = try? JSON.read(QuitRecord.self, at: url) else { return false }
        if let recordedBoot = record.bootSessionUUID, let currentBoot = bootSessionUUID, recordedBoot != currentBoot {
            JSON.remove(url)
            return false
        }
        let currentExecutable = executableIdentity(at: executable)
        if record.executable != nil || currentExecutable != nil, record.executable != currentExecutable {
            JSON.remove(url)
            return false
        }
        return true
    }

    static func shouldRelaunch(in directory: URL? = nil, now: Date = Date(),
                               executable: URL = Paths.executable,
                               bootSessionUUID: String? = currentBootSessionUUID()) -> Bool {
        guard AppSettingsStore.load().keepMenuBarRunning else { return false }
        guard !isRunning(in: directory) else { return false }
        guard !isSuppressedByIntentionalQuit(in: directory, executable: executable, bootSessionUUID: bootSessionUUID) else {
            return false
        }
        if let url = try? launchAttemptURL(in: directory),
           let attempt = try? JSON.read(LaunchAttempt.self, at: url),
           now.timeIntervalSince(attempt.at) < launchCooldown,
           attempt.at <= now.addingTimeInterval(5) {
            return false
        }
        return true
    }

    static func recordLaunchAttempt(in directory: URL? = nil, at date: Date = Date()) {
        guard let url = try? launchAttemptURL(in: directory) else { return }
        try? JSON.write(LaunchAttempt(at: date), to: url)
    }

    static func launchInMenuBar(bundleURL: URL, in directory: URL? = nil) throws {
        recordLaunchAttempt(in: directory)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        process.arguments = ["-g", "-a", bundleURL.path, "--args", "--background"]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw fail("macOS couldn't reopen ShootCal Backup in the menu bar (exit \(process.terminationStatus)).")
        }
    }

    static func currentBootSessionUUID() -> String? {
        var size = 0
        guard sysctlbyname("kern.bootsessionuuid", nil, &size, nil, 0) == 0, size > 1 else { return nil }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname("kern.bootsessionuuid", &buffer, &size, nil, 0) == 0 else { return nil }
        let uuid = String(cString: buffer).trimmingCharacters(in: .whitespacesAndNewlines)
        return uuid.isEmpty ? nil : uuid
    }

    static func executableIdentity(at url: URL) -> ExecutableIdentity? {
        let resolved = url.resolvingSymlinksInPath().path
        var st = stat()
        guard stat(resolved, &st) == 0 else { return nil }
        return ExecutableIdentity(
            path: resolved,
            inode: UInt64(st.st_ino),
            mtimeSec: Int64(st.st_mtimespec.tv_sec),
            mtimeNsec: Int64(st.st_mtimespec.tv_nsec),
            size: Int64(st.st_size)
        )
    }
}

public enum PathScalars {
    public static func split(_ path: String, maxSplits: Int = .max, omittingEmptySubsequences: Bool = true) -> [String] {
        path.unicodeScalars.split(
            separator: "/",
            maxSplits: maxSplits,
            omittingEmptySubsequences: omittingEmptySubsequences
        ).map(String.init)
    }

    public static func lastComponent(of path: String) -> String? {
        split(path).last
    }

    public static func parent(of path: String) -> String {
        split(path).dropLast().joined(separator: "/")
    }

    public static func firstFolder(of path: String) -> String {
        let scalars = path.unicodeScalars
        guard let slash = scalars.firstIndex(of: "/") else { return "" }
        return String(scalars[..<slash])
    }

    public static func containsSlash(_ text: String) -> Bool {
        text.unicodeScalars.contains("/")
    }

    public static func containsColon(_ text: String) -> Bool {
        text.unicodeScalars.contains(":")
    }

    public static func containsNull(_ text: String) -> Bool {
        text.unicodeScalars.contains("\0")
    }

    public static func startsWithBytes(_ text: String, _ prefix: String) -> Bool {
        text.utf8.starts(with: prefix.utf8)
    }

    public static func containsBytes(_ text: String, _ needle: String) -> Bool {
        guard !needle.isEmpty else { return true }
        let hay = Array(text.utf8)
        let sub = Array(needle.utf8)
        guard hay.count >= sub.count else { return false }
        for i in 0...(hay.count - sub.count) where hay[i..<(i + sub.count)].elementsEqual(sub) {
            return true
        }
        return false
    }

    private static func normalizedSegments(_ path: String) -> (rooted: Bool, segments: [String])? {
        guard !path.isEmpty else { return nil }
        return (rooted: path.unicodeScalars.first == "/", segments: split(path, omittingEmptySubsequences: true))
    }

    /// True when `child` is strictly inside `parent` across scalar `/` boundaries and canonical Unicode segment equality.
    public static func isStrictDescendant(_ child: String, of parent: String) -> Bool {
        guard let p = normalizedSegments(parent), let c = normalizedSegments(child),
              p.rooted == c.rooted, c.segments.count > p.segments.count else { return false }
        return zip(p.segments, c.segments).allSatisfy(==)
    }

    public static func dropDirectoryPrefix(_ directory: String, from path: String) -> String? {
        let d = Array(directory.utf8)
        let p = Array(path.utf8)
        guard p.count >= d.count + 1, p[0..<d.count].elementsEqual(d), p[d.count] == 0x2F else {
            return nil
        }
        return String(decoding: p[(d.count + 1)...], as: UTF8.self)
    }

    public static func isCaseInsensitiveSame(_ first: String, _ second: String) -> Bool {
        if first.isEmpty || second.isEmpty { return first.isEmpty && second.isEmpty }
        guard let left = normalizedSegments(first), let right = normalizedSegments(second),
              left.rooted == right.rooted, left.segments.count == right.segments.count else { return false }
        return zip(left.segments, right.segments).allSatisfy {
            $0.compare($1, options: [.caseInsensitive]) == .orderedSame
        }
    }

    public static func isCaseInsensitiveDescendant(_ child: String, of parent: String) -> Bool {
        guard let p = normalizedSegments(parent), let c = normalizedSegments(child),
              p.rooted == c.rooted, c.segments.count > p.segments.count else { return false }
        return zip(p.segments, c.segments).allSatisfy {
            $0.compare($1, options: [.caseInsensitive]) == .orderedSame
        }
    }

    public static func pathsOverlapCaseInsensitive(_ first: String, _ second: String) -> Bool {
        isCaseInsensitiveSame(first, second)
            || isCaseInsensitiveDescendant(first, of: second)
            || isCaseInsensitiveDescendant(second, of: first)
    }
}

public enum Format {
    public static func bytes(_ value: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: value, countStyle: .file)
    }

    public static func speed(_ bytesPerSecond: Double) -> String {
        bytes(Int64(bytesPerSecond)) + "/s"
    }

    public static func duration(_ seconds: Double) -> String {
        let f = DateComponentsFormatter()
        f.allowedUnits = seconds >= 86_400 ? [.day, .hour] : seconds >= 3600 ? [.hour, .minute] : [.minute, .second]
        f.unitsStyle = .abbreviated
        f.maximumUnitCount = 2
        return f.string(from: max(0, seconds)) ?? ""
    }

    public static func count(_ value: Int64) -> String { value.formatted() }

    /// Days of uploading left, given Google's 750 GB daily limit and the current speed.
    public static func daysLeft(remainingBytes: Int64, speed: Double) -> Double? {
        guard remainingBytes > 0 else { return 0 }
        let perDay = min(Double(googleDailyUploadLimit), speed > 0 ? speed * 86_400 : Double(googleDailyUploadLimit))
        return Double(remainingBytes) / perDay
    }
}
