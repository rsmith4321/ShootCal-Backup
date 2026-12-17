import Foundation
import ServiceManagement

/// Nightly runs go through one background agent bundled in the app
/// (`Contents/Library/LaunchAgents`), registered with `SMAppService` so it shows in
/// System Settings → Login Items and works with the app closed. launchd starts it every
/// two minutes; each time it starts any backup whose nightly time has come (or that a
/// sleeping Mac missed) and then exits.
public enum Scheduler {
    public static let bundleID = Brand.bundleID
    public static let agentLabel = "\(Brand.bundleID).agent"
    static let agentPlist = "\(agentLabel).plist"
    /// How often launchd starts the agent, in seconds.
    static let agentInterval = 120

    static var agent: SMAppService { SMAppService.agent(plistName: agentPlist) }

    /// Registration needs the installed app bundle. Test and development builds skip it.
    static var managesAgent: Bool { Paths.isInstalledApp }

    public enum AgentState: Equatable, Sendable { case on, needsApproval, off }

    public static var agentState: AgentState {
        guard managesAgent else { return .on }
        switch agent.status {
        case .enabled: return .on
        case .requiresApproval: return .needsApproval
        default: return .off
        }
    }

    public static func isInstalled(_ id: UUID) -> Bool { agentState == .on }

    /// The agent's job: start each scheduled backup that is due. Backups run one at a time.
    public static func runDueBackups() throws -> Bool {
        var ok = true
        for profile in try ProfileStore.all() where profile.schedule.enabled {
            do {
                // False means another backup holds the run (this one starts when it's free) or the run
                // ended incomplete, which its report shows. Neither is the agent failing.
                _ = try RunStore.nightly(profile.id)
            } catch {
                WorkerLife.log("Nightly backup \(profile.name) didn't start: \(error.localizedDescription)")
                ok = false
            }
        }
        return ok
    }

    static func apply(_ profile: Profile) throws {
        guard profile.schedule.enabled else {
            try remove(profile.id)
            RunStore.handOffWaitingRetry(profile.id)
            return
        }
        let allowAnyPath = ProcessInfo.processInfo.environment["DRIVESYNC_ALLOW_ANY_PATH"] == "1"
        guard Paths.isInstalledApp || allowAnyPath else {
            throw fail("Move ShootCal Backup to your Applications folder before turning on nightly backups.")
        }
        try registerAgent()
        // A new or changed schedule starts at its next occurrence.
        try JSON.write(RunStore.lastDueDate(profile.schedule, now: Date()), to: RunStore.cursorURL(profile.id))
    }

    static func registerAgent() throws {
        guard managesAgent else { return }
        if agent.status != .enabled {
            do { try agent.register() } catch {
                if agent.status != .requiresApproval { throw fail("macOS didn't allow nightly backups: \(error.localizedDescription)") }
            }
        }
        if agent.status == .requiresApproval {
            SMAppService.openSystemSettingsLoginItems()
            throw fail("Allow ShootCal Backup in System Settings → General → Login Items & Extensions, then turn on the nightly backup again.")
        }
    }

    static func remove(_ id: UUID) throws {
        JSON.remove(try RunStore.cursorURL(id))
        // Keep the agent while any other backup is scheduled, or a quota retry may still need it.
        let others = ((try? ProfileStore.all()) ?? []).filter { $0.id != id && $0.schedule.enabled }
        guard managesAgent, others.isEmpty, agent.status == .enabled else { return }
        try? agent.unregister()
    }

    // MARK: Command-line tool

    public static var cliCandidates: [URL] {
        [URL(fileURLWithPath: "/usr/local/bin/\(Brand.command)"),
         FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/\(Brand.command)")]
    }

    public static var installedCLI: URL? {
        cliCandidates.first { FileManager.default.fileExists(atPath: $0.path) }
    }

    /// Installs a small `shootcal-backup` script that calls this app, for use from other scripts.
    @discardableResult
    public static func installCLI() throws -> URL {
        let header = "#!/bin/sh\n# Installed by ShootCal Backup. Runs ShootCal Backup's command-line mode.\n"
        let path = Paths.executable.path.replacingOccurrences(of: "'", with: "'\\''", options: .literal)
        let script = header + "exec '\(path)' \"$@\"\n"
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        for url in cliCandidates {
            let dir = url.deletingLastPathComponent()
            if !FileManager.default.fileExists(atPath: dir.path) {
                guard PathScalars.isStrictDescendant(url.path, of: home) else { continue }
                try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            }
            guard FileManager.default.isWritableFile(atPath: dir.path) else { continue }
            if FileManager.default.fileExists(atPath: url.path) {
                guard let previous = try? String(contentsOf: url, encoding: .utf8), previous.hasPrefix(header),
                      (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == false else { continue }
            }
            do {
                try Data(script.utf8).write(to: url, options: .atomic)
                try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
                return url
            } catch { continue }
        }
        throw fail("ShootCal Backup couldn't install the command-line tool.")
    }
}
