import Foundation
import Testing
@testable import DriveSyncCore

@Suite(.serialized)
struct MenuBarPersistenceTests {
    @Test func relaunchRespectsSettingRunningStateIntentionalQuitRebootAndUpdates() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("drivesync-menubar-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let runtime = root.appendingPathComponent("runtime", isDirectory: true)
        let appBinary = root.appendingPathComponent("ShootCal Backup")
        try Data("v1".utf8).write(to: appBinary)

        let previousHome = ProcessInfo.processInfo.environment["DRIVESYNC_HOME"]
        let previousAllow = ProcessInfo.processInfo.environment["DRIVESYNC_ALLOW_ANY_PATH"]
        setenv("DRIVESYNC_HOME", root.path, 1)
        setenv("DRIVESYNC_ALLOW_ANY_PATH", "1", 1)
        defer {
            if let previousHome { setenv("DRIVESYNC_HOME", previousHome, 1) } else { unsetenv("DRIVESYNC_HOME") }
            if let previousAllow { setenv("DRIVESYNC_ALLOW_ANY_PATH", previousAllow, 1) } else { unsetenv("DRIVESYNC_ALLOW_ANY_PATH") }
        }

        // Default is off.
        #expect(AppSettingsStore.load().keepMenuBarRunning == false)
        #expect(!DesktopPresence.shouldRelaunch(in: runtime, executable: appBinary, bootSessionUUID: "boot-1"))

        // Turning it on enables relaunch when nothing is running.
        try AppSettingsStore.save(AppSettings(keepMenuBarRunning: true))
        #expect(AppSettingsStore.load().keepMenuBarRunning == true)
        #expect(Scheduler.needsAgent == true)
        #expect(DesktopPresence.shouldRelaunch(in: runtime, executable: appBinary, bootSessionUUID: "boot-1"))

        // While a live desktop process is recorded, do not relaunch.
        DesktopPresence.recordRunning(in: runtime)
        #expect(DesktopPresence.isRunning(in: runtime))
        #expect(!DesktopPresence.shouldRelaunch(in: runtime, executable: appBinary, bootSessionUUID: "boot-1"))

        // Intentional quit suppresses relaunch for the same boot and binary.
        DesktopPresence.recordIntentionalQuit(in: runtime, executable: appBinary, bootSessionUUID: "boot-1")
        #expect(!DesktopPresence.isRunning(in: runtime))
        #expect(!DesktopPresence.shouldRelaunch(in: runtime, executable: appBinary, bootSessionUUID: "boot-1"))

        // A reboot clears the intentional quit suppression.
        #expect(DesktopPresence.shouldRelaunch(in: runtime, executable: appBinary, bootSessionUUID: "boot-2"))

        // Re-record intentional quit, then replace the binary (simulating an app update).
        DesktopPresence.recordIntentionalQuit(in: runtime, executable: appBinary, bootSessionUUID: "boot-2")
        #expect(!DesktopPresence.shouldRelaunch(in: runtime, executable: appBinary, bootSessionUUID: "boot-2"))
        let replacement = root.appendingPathComponent("ShootCal Backup.new")
        try Data("v2-updated".utf8).write(to: replacement)
        try FileManager.default.removeItem(at: appBinary)
        try FileManager.default.moveItem(at: replacement, to: appBinary)
        #expect(DesktopPresence.shouldRelaunch(in: runtime, executable: appBinary, bootSessionUUID: "boot-2"))

        // Launch cooldown prevents rapid double-launches.
        let bundle = root.appendingPathComponent("ShootCal Backup.app")
        var launched: [URL] = []
        #expect(Scheduler.ensureMenuBarAppRunning(in: runtime, bundleURL: bundle) { launched.append($0) } == true)
        #expect(launched == [bundle])
        #expect(Scheduler.ensureMenuBarAppRunning(in: runtime, bundleURL: bundle) { launched.append($0) } == false)
        #expect(launched.count == 1)

        // After cooldown expires, relaunch is allowed again if the app didn't start.
        let past = Date().addingTimeInterval(-(DesktopPresence.launchCooldown + 5))
        DesktopPresence.recordLaunchAttempt(in: runtime, at: past)
        #expect(DesktopPresence.shouldRelaunch(in: runtime, executable: appBinary, bootSessionUUID: "boot-2"))

        // Turning the setting off disables relaunch.
        try AppSettingsStore.save(AppSettings(keepMenuBarRunning: false))
        #expect(!DesktopPresence.shouldRelaunch(in: runtime, executable: appBinary, bootSessionUUID: "boot-2"))
    }

    @Test func agentLogsScheduledRunsToWorkerLogWithoutTouchingItWhenIdle() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("drivesync-agentlog-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let state = root.appendingPathComponent("state")
        let source = root.appendingPathComponent("Source")
        let drive = root.appendingPathComponent("Drive")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: drive, withIntermediateDirectories: true)
        try Data("hello".utf8).write(to: source.appendingPathComponent("photo.jpg"))

        let binary = try builtDriveSyncExecutable()
        var package = URL(fileURLWithPath: #filePath)
        for _ in 0..<3 { package.deleteLastPathComponent() }
        let rclone = package.appendingPathComponent("Vendor/rclone")

        func runAgent() throws -> Int32 {
            let process = Process()
            process.executableURL = binary
            process.arguments = ["__agent"]
            var env = ProcessInfo.processInfo.environment
            env["DRIVESYNC_HOME"] = state.path
            env["DRIVESYNC_EXECUTABLE"] = binary.path
            env["DRIVESYNC_RCLONE"] = rclone.path
            env["DRIVESYNC_TEST_REMOTE_AGENTLOGTEST"] = drive.path
            process.environment = env
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus
        }

        let logURL = state.appendingPathComponent("logs/worker.log")

        // Idle tick: no scheduled profiles → worker.log must not be created.
        #expect(try runAgent() == 0)
        #expect(!FileManager.default.fileExists(atPath: logURL.path))

        // Add a due scheduled profile and run __agent → worker.log records start & end.
        let pair = FolderPair(source: source.path, remote: "agentlogtest", destination: "Archive",
                              sourceIdentity: try SourceCheck.identify(source.path))
        var schedule = Schedule()
        schedule.enabled = true
        schedule.preventSleep = false
        schedule.pauseOnBattery = false
        schedule.pauseWhenBusy = false
        let profile = Profile(name: "AgentLog", pairs: [pair], schedule: schedule, notify: false)
        let profileURL = state.appendingPathComponent("profiles/\(profile.id.uuidString).json")
        try FileManager.default.createDirectory(at: profileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSON.write(profile, to: profileURL)

        #expect(try runAgent() == 0)
        #expect(FileManager.default.fileExists(atPath: logURL.path))
        let contents = try String(contentsOf: logURL, encoding: .utf8)
        #expect(contents.contains("[") && contents.contains("__agent] Backup "))
        #expect(contents.contains("ended: complete."))
    }
}
