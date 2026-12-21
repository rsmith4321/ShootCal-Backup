import Foundation

struct Job: Codable {
    var profile: Profile
    var mode: SyncMode
    /// Pair ID → digest of the removal list the person approved (Mirror only).
    var approvals: [String: String]
    var report: RunReport
    var onlyPair: UUID? = nil
    var notifiedGoogleLimit: Bool? = nil
    var requestRateRetries: Int? = nil
}

private struct ControlFile: Codable {
    var runID: UUID
    var action: String // "pause" or "cancel"
}

/// Runs backups. Every run happens in a background process (this same executable with
/// a hidden command), so closing the app never stops an upload. One run at a time.
public enum RunStore {
    static let runLock = "run.lock"
    static let controlLock = "control.lock"
    static let historyDays = 90
    static let uploadLimitRetryDelay: TimeInterval = 2 * 3600
    static let requestRateRetryDelay: TimeInterval = 5 * 60
    static let startupGrace: TimeInterval = 30

    static var activeURL: URL { get throws { try Paths.directory("runtime").appendingPathComponent("active.json") } }
    static func controlURL(_ id: UUID) throws -> URL { try Paths.directory("runtime").appendingPathComponent("control-\(id.uuidString).json") }
    static func jobURL(_ id: UUID) throws -> URL { try Paths.directory("runtime").appendingPathComponent("job-\(id.uuidString).json") }
    static func retryURL(_ profile: UUID) throws -> URL { try Paths.directory("retries").appendingPathComponent("\(profile.uuidString).json") }
    static func historyURL(_ id: UUID) throws -> URL { try Paths.directory("history").appendingPathComponent("\(id.uuidString).json") }
    static func cursorURL(_ profile: UUID) throws -> URL { try Paths.directory("scheduled").appendingPathComponent("\(profile.uuidString).json") }

    // MARK: Status

    /// The current or most recent run. Repairs a run whose process ended without saying so.
    public static func status() -> RunReport? {
        guard var report = try? activeReport() else { return nil }
        if report.state.isActive, !isStarting(report), let lock = try? FileLock.tryAcquire(runLock) {
            defer { _ = lock }
            Spawn.reapAbandonedEngine()
            guard !Spawn.hasRunningEngine else { return report }
            guard let latest = try? activeReport() else { return nil }
            report = latest
            guard report.state.isActive, !isStarting(report) else { return report }
            report.state = .failed
            report.googleDriveLimit?.retrying = false
            report.message = interruptedMessage(WorkerLife.takeExit(since: report.startedAt))
            for i in report.pairs.indices where report.pairs[i].state.isActive {
                report.pairs[i].state = .failed
            }
            if let url = try? jobURL(report.id) { JSON.remove(url) }
            if let url = try? controlURL(report.id) { JSON.remove(url) }
            try? finish(&report)
        }
        if report.state == .quota, let waiting = waitingStatus(profileID: report.profileID), waiting.id == report.id {
            report = waiting
        } else if report.state.isActive, let current = try? ProfileStore.load(report.profileID),
                  let job = try? JSON.read(Job.self, at: jobURL(report.id)),
                  matchingRetryProfile(current, for: job) == nil {
            report.backupSettingsChanged = true
        }
        return report
    }

    static func interruptedMessage(_ exit: WorkerLife.Exit?) -> String {
        let reason = exit.map { " \($0.reason)" }
            ?? " Its upload process ended without saying why, which usually means another app or macOS closed it."
        return "The backup stopped before it finished.\(reason) Choose Back Up Now to continue; files already on Drive won’t upload again."
    }

    public static func waitingStatus(profileID: UUID) -> RunReport? {
        guard let retry = try? JSON.read(Job.self, at: retryURL(profileID)) else { return nil }
        var report = retry.report
        report.selectedPairID = selectedPairID(for: retry)
        if let current = try? ProfileStore.load(profileID), matchingRetryProfile(current, for: retry) == nil {
            report.backupSettingsChanged = true
            report.resumeAt = nil
            report.message = "A fresh backup is needed because the folder settings changed."
        }
        return report
    }

    static func settingsChangeAffects(_ job: Job, from current: Profile, to proposed: Profile) -> Bool {
        job.profile.id == proposed.id && matchingRetryProfile(proposed, for: job) == nil
            && retryPairs(current, for: job) != retryPairs(proposed, for: job)
    }

    /// A saved edit affects only the folder pairs recorded by the specific run or retry.
    public static func settingsChangeImpact(from current: Profile, to proposed: Profile) throws -> (active: Bool, retry: Bool) {
        var active = false
        if let report = try activeReport(), report.state.isActive, report.profileID == proposed.id {
            if let job = try JSON.read(Job.self, at: jobURL(report.id)) {
                active = settingsChangeAffects(job, from: current, to: proposed)
            } else {
                // Older running processes have no full snapshot. Compare the saved pairs
                // represented by that report and avoid warning about unrelated settings.
                let ids = Set(report.pairs.map(\.id))
                let pairScope = current.pairs.filter { ids.contains($0.id) }
                var baseline = current
                baseline.pairs = pairScope
                var edited = proposed
                edited.pairs = proposed.pairs.filter { ids.contains($0.id) }
                let legacy = Job(profile: baseline, mode: report.mode, approvals: [:], report: report)
                active = matchingRetryProfile(edited, for: legacy) == nil
            }
        }
        let retry = try JSON.read(Job.self, at: retryURL(proposed.id)).map {
            settingsChangeAffects($0, from: current, to: proposed)
        } ?? false
        return (active, retry)
    }

    public static var isRunning: Bool {
        FileLock.isHeld(runLock) || hasStartingRun() || Spawn.hasRunningEngine
    }

    private static func activeReport() throws -> RunReport? {
        try JSON.read(RunReport.self, at: activeURL)
    }

    private static func isStarting(_ report: RunReport) -> Bool {
        report.state == .pending && Date().timeIntervalSince(report.startedAt) < startupGrace
    }

    private static func hasStartingRun() -> Bool {
        (try? activeReport()).map(isStarting) ?? false
    }

    /// Call with the run lock held.
    static func hasLaunchReservation() -> Bool {
        Spawn.reapAbandonedEngine()
        return hasStartingRun() || Spawn.hasRunningEngine
    }

    private static func withControlLock<T>(_ action: () throws -> T) throws -> T {
        let lock = try FileLock.acquire(controlLock)
        defer { _ = lock }
        return try action()
    }

    public static func history(profile: UUID? = nil) -> [RunReport] {
        guard let dir = try? Paths.directory("history"),
              let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { return [] }
        return files.filter { $0.pathExtension == "json" }
            .compactMap { (try? JSON.read(RunReport.self, at: $0)) ?? nil }
            .filter { profile == nil || $0.profileID == profile }
            .map { report in
                if report.state == .quota, let waiting = waitingStatus(profileID: report.profileID), waiting.id == report.id {
                    return waiting
                }
                return report
            }
            .sorted { $0.startedAt > $1.startedAt }
    }

    // MARK: Start and control

    /// Starts a backup in the background and returns right away.
    public static func start(_ profile: Profile, mode: SyncMode = .update, onlyPair: UUID? = nil,
                             approvals: [UUID: String] = [:]) throws {
        _ = status()
        guard let lock = try FileLock.tryAcquire(runLock), !hasLaunchReservation() else {
            throw fail("A backup is already running.")
        }
        defer { _ = lock }
        try ProfileStore.validateDestinations(profile, resolvingUnknown: false)
        var profile = profile
        if let onlyPair { profile.pairs.removeAll { $0.id != onlyPair } }
        var job = try makeJob(profile, mode: mode, trigger: .manual, approvals: approvals)
        job.onlyPair = onlyPair
        job.report.selectedPairID = onlyPair
        try JSON.write(job, to: jobURL(job.report.id))
        try withControlLock {
            do {
                try JSON.write(job.report, to: activeURL)
                try Spawn.detached(["__worker", job.report.id.uuidString])
            } catch {
                JSON.remove(try jobURL(job.report.id))
                job.report.state = .failed
                job.report.message = error.localizedDescription
                try? finish(&job.report)
                throw error
            }
        }
    }

    static func makeJob(_ profile: Profile, mode: SyncMode, trigger: RunTrigger, approvals: [UUID: String]) throws -> Job {
        guard !profile.pairs.isEmpty else { throw fail("Add a folder first.") }
        if mode == .mirror {
            for pair in profile.pairs where approvals[pair.id] == nil {
                throw fail("Compare “\(pair.displayName)” and review what Mirror removes before running it.")
            }
        }
        let pairs = profile.pairs.map {
            PairReport(id: $0.id, name: $0.displayName, source: $0.source, destination: "\($0.remote):\($0.destination)",
                       mode: mode == .mirror ? .mirror : $0.mode)
        }
        let report = RunReport(id: UUID(), profileID: profile.id, profileName: profile.name, mode: mode, trigger: trigger,
                               startedAt: Date(), finishedAt: nil, state: .pending, message: nil, resumeAt: nil, pairs: pairs)
        return Job(profile: profile, mode: mode,
                   approvals: Dictionary(uniqueKeysWithValues: approvals.map { ($0.key.uuidString, $0.value) }), report: report)
    }

    public static func pause() throws {
        try withControlLock {
            guard let report = status(), report.state == .running || report.state == .paused else {
                throw fail("Nothing is uploading right now.")
            }
            let url = try controlURL(report.id)
            guard try JSON.read(ControlFile.self, at: url)?.action != "cancel" else { return }
            try JSON.write(ControlFile(runID: report.id, action: "pause"), to: url)
        }
    }

    public static func resume() throws {
        try withControlLock {
            guard let report = status(), report.state.isActive else { return }
            let url = try controlURL(report.id)
            if try JSON.read(ControlFile.self, at: url)?.action == "pause" { JSON.remove(url) }
        }
    }

    /// Stops the running backup, or cancels a retry that is waiting for Google's limit.
    public static func cancel(profileID: UUID? = nil) throws {
        try withControlLock {
            let active = status()
            if let active, active.state.isActive, profileID == nil || profileID == active.profileID {
                let url = try controlURL(active.id)
                try JSON.write(ControlFile(runID: active.id, action: "cancel"), to: url)
                return
            }
            guard let id = profileID ?? active?.profileID,
                  let retry = try JSON.read(Job.self, at: retryURL(id)) else { throw fail("Nothing to stop.") }
            JSON.remove(try retryURL(id))
            var report = retry.report
            report.state = .cancelled
            report.resumeAt = nil
            report.message = "The waiting retry was cancelled."
            for index in report.pairs.indices where report.pairs[index].state == .pending {
                report.pairs[index].state = .cancelled
            }
            if active?.id == report.id {
                try finish(&report)
            } else {
                report.finishedAt = Date()
                try JSON.write(report, to: historyURL(report.id))
            }
        }
    }

    // MARK: Background entry points

    /// `__worker <job>`: runs a backup the app started.
    static func worker(_ id: UUID) throws -> Bool {
        let lock = try FileLock.acquire(runLock)
        let url = try jobURL(id)
        guard let job = try JSON.read(Job.self, at: url),
              let active = try activeReport(), active.id == id, active.state == .pending else {
            JSON.remove(url)
            throw fail("That backup is no longer waiting to start.")
        }
        return try execute(job, lock: lock)
    }

    /// `run --profile`: runs a backup in this process and waits (for scripts, e.g. after FreeFileSync).
    public static func runNow(_ profile: Profile, trigger: RunTrigger = .commandLine) throws -> RunReport {
        _ = status()
        guard let lock = try FileLock.tryAcquire(runLock), !hasLaunchReservation() else { throw fail("A backup is already running.") }
        let job = try makeJob(profile, mode: .update, trigger: trigger, approvals: [:])
        _ = try execute(job, lock: lock)
        return (try? JSON.read(RunReport.self, at: historyURL(job.report.id))) ?? job.report
    }

    /// `__nightly <profile>`: launchd calls this at the scheduled time and every 5 minutes,
    /// so a night missed while the Mac slept runs when it wakes.
    static func nightly(_ profileID: UUID) throws -> Bool {
        if try runRetryIfDue(profileID) { return true }
        guard let lock = try FileLock.tryAcquire(runLock), !hasLaunchReservation() else { return false }
        guard let profile = try ProfileStore.load(profileID), profile.schedule.enabled else { return true }
        // A quota continuation owns this profile until it becomes due or is stopped.
        if try JSON.read(Job.self, at: retryURL(profileID)) != nil { return true }
        let due = lastDueDate(profile.schedule, now: Date())
        if let last = try JSON.read(Date.self, at: cursorURL(profileID)), last >= due { return true }
        let job = try makeJob(profile, mode: .update, trigger: .scheduled, approvals: [:])
        try JSON.write(due, to: cursorURL(profileID))
        return try execute(job, lock: lock)
    }

    /// `__retry <profile>`: waits until the scheduled attempt after a Google limit.
    static func retryLoop(_ profileID: UUID) throws -> Bool {
        guard let first = try JSON.read(Job.self, at: retryURL(profileID)) else { return false }
        while true {
            guard let job = try JSON.read(Job.self, at: retryURL(profileID)), job.report.id == first.report.id,
                  job.report.resumeAt == first.report.resumeAt else { return false }
            if try runRetryIfDue(profileID) { return true }
            Thread.sleep(forTimeInterval: 60)
        }
    }

    static func runRetryIfDue(_ profileID: UUID) throws -> Bool {
        guard let lock = try FileLock.tryAcquire(runLock), !hasLaunchReservation() else { return false }
        defer { _ = lock }
        let claimed = try withControlLock { () -> Job? in
            let url = try retryURL(profileID)
            guard var job = try JSON.read(Job.self, at: url), (job.report.resumeAt ?? .distantPast) <= Date() else { return nil }
            let current = try ProfileStore.load(profileID)
            if let current, let profile = matchingRetryProfile(current, for: job) {
                job.profile = profile
                job.report.profileName = current.name
                for (index, pair) in profile.pairs.enumerated() where index < job.report.pairs.count {
                    job.report.pairs[index].name = pair.displayName
                }
                job.report.trigger = .retry
                job.report.state = .running
                job.report.resumeAt = nil
                try JSON.write(job, to: jobURL(job.report.id))
                try JSON.write(job.report, to: activeURL)
                JSON.remove(url)
            } else {
                job.report.state = .cancelled
                job.report.selectedPairID = selectedPairID(for: job)
                job.report.resumeAt = nil
                job.report.backupSettingsChanged = true
                job.report.message = "The queued retry ended because the backup's folders changed. Completed files are still on Google Drive."
                for index in job.report.pairs.indices where job.report.pairs[index].state == .pending {
                    job.report.pairs[index].state = .cancelled
                }
                try finish(&job.report)
                JSON.remove(url)
            }
            return job
        }
        guard let claimed else { return false }
        if claimed.report.state == .running { _ = try execute(claimed, lock: lock) }
        return true
    }

    /// Turning off recurring backups leaves an existing continuation intact.
    /// The detached retry takes over the removed launch agent's wake-up.
    static func handOffWaitingRetry(_ profileID: UUID) {
        do {
            try withControlLock {
                let url = try retryURL(profileID)
                guard let job = try JSON.read(Job.self, at: url) else { return }
                do {
                    try Spawn.detached(["__retry", profileID.uuidString])
                } catch {
                    try markRetryForManualRun(job, at: url)
                }
            }
        } catch {
            NSLog("ShootCal Backup could not update the waiting retry after disabling its schedule.")
        }
    }

    /// Called with the control lock held, so a concurrent Cancel cannot be overwritten.
    private static func markRetryForManualRun(_ job: Job, at url: URL) throws {
        var report = job.report
        report.resumeAt = nil
        let notice = report.googleDriveLimit?.description ?? "Google Drive limited this backup."
        report.message = "\(notice) ShootCal Backup couldn't start its automatic retry. Run the backup again when the limit clears."
        if try activeReport()?.id == report.id {
            try finish(&report)
        } else {
            report.finishedAt = Date()
            try JSON.write(report, to: historyURL(report.id))
        }
        JSON.remove(url)
    }

    private static func selectedPairID(for job: Job) -> UUID? {
        // Earlier manual one-pair jobs did not persist the selected pair ID separately.
        let legacyPairID = job.report.trigger == .manual && job.profile.pairs.count == 1 ? job.profile.pairs.first?.id : nil
        return job.onlyPair ?? legacyPairID
    }

    private static func scopedRetryProfile(_ current: Profile, for job: Job) -> Profile {
        var profile = current
        if let onlyPair = selectedPairID(for: job) { profile.pairs.removeAll { $0.id != onlyPair } }
        return profile
    }

    private static func retryPairs(_ current: Profile, for job: Job) -> [FolderPair] {
        scopedRetryProfile(current, for: job).pairs.map { pair in
            var copy = pair
            copy.name = ""
            return copy
        }
    }

    private static func matchingRetryProfile(_ current: Profile, for job: Job) -> Profile? {
        guard retryPairs(current, for: job) == retryPairs(job.profile, for: job) else { return nil }
        return scopedRetryProfile(current, for: job)
    }

    static func lastDueDate(_ schedule: Schedule, now: Date) -> Date {
        let calendar = Calendar.current
        let today = calendar.date(bySettingHour: schedule.hour, minute: schedule.minute, second: 0, of: now) ?? now
        return today <= now ? today : calendar.date(byAdding: .day, value: -1, to: today) ?? today
    }

    private static func recordGoogleLimit(_ incoming: GoogleDriveLimit?, in report: inout RunReport) {
        guard let incoming else { return }
        if let previous = report.googleDriveLimit {
            guard incoming.lastSeenAt >= previous.lastSeenAt else { return }
            report.googleDriveLimit = previous.merging(incoming)
        } else {
            report.googleDriveLimit = incoming
        }
    }

    // MARK: The run itself

    private static func control(for job: Job) -> () -> RunControl {
        let unattended = job.report.trigger != .manual
        let schedule = job.profile.schedule
        let url = try? controlURL(job.report.id)
        let runID = job.report.id
        return {
            if let url, let file = try? JSON.read(ControlFile.self, at: url), file.runID == runID {
                return file.action == "cancel" ? .cancel : .pause("Paused")
            }
            if unattended && schedule.pauseOnBattery && Power.onBattery { return .pause("Paused while on battery power") }
            if unattended && schedule.pauseWhenBusy && Power.busy { return .pause("Paused while the Mac is busy or hot") }
            return .run
        }
    }

    /// Complete a read-only pass over the entire selection before any pair can write to Drive.
    /// Returns Update pairs that the dry-run already confirmed need no uploads or folder changes.
    private static func compareSelectedFolders(in job: inout Job, deadline: Date?, sleep: SleepAssertion? = nil, control: @escaping () -> RunControl) throws -> Set<UUID> {
        var upToDatePairs: Set<UUID> = []
        job.report.uploadComparisonComplete = false
        for index in job.report.pairs.indices {
            job.report.pairs[index].remainingBytes = 0
            job.report.pairs[index].remainingFiles = 0
            job.report.pairs[index].progress = nil
        }
        try JSON.write(job.report, to: activeURL)
        guard job.profile.pairs.map(\.id) == job.report.pairs.map(\.id) else {
            job.report.state = .failed
            job.report.message = "The backup's folders changed. Start a fresh backup."
            return upToDatePairs
        }
        for (index, pair) in job.profile.pairs.enumerated() where job.report.pairs[index].state != .complete {
            do {
                job.report.pairs[index].state = .running
                var pending = PendingFolders(runID: job.report.id, pairID: pair.id)
                let plan = try Engine.planRemaining(pair, profile: job.profile, mode: job.mode == .mirror ? .mirror : pair.mode,
                                                    deadline: deadline, control: control,
                                                    file: { pending.add($0, size: $1) }) { tally, observation in
                    job.report.pairs[index].remainingBytes = tally.bytes
                    job.report.pairs[index].remainingFiles = tally.files
                    sleep?.setPaused(observation.paused)
                    job.report.state = observation.paused ? .paused : .running
                    job.report.pairs[index].state = job.report.state
                    recordGoogleLimit(observation.googleDriveLimit, in: &job.report)
                    try? JSON.write(job.report, to: activeURL)
                }
                job.report.pairs[index].remainingBytes = plan.tally.bytes
                job.report.pairs[index].remainingFiles = plan.tally.files
                job.report.pairs[index].state = .pending
                if plan.confirmedUpToDate { upToDatePairs.insert(pair.id) }
                pending.comparedAt = Date()
                pending.updatedAt = pending.comparedAt
                pending.save()
            } catch {
                switch error {
                case CompareInterruption.cancelled: job.report.state = .cancelled
                case CompareInterruption.timeLimit: job.report.state = .timeLimit
                case CompareInterruption.rateLimited: job.report.state = .quota
                default: job.report.state = .failed
                }
                job.report.pairs[index].state = job.report.state
                job.report.pairs[index].message = error.localizedDescription
                job.report.message = error.localizedDescription
                break
            }
        }
        job.report.uploadComparisonComplete = job.report.state == .running
        try JSON.write(job.report, to: activeURL)
        return upToDatePairs
    }

    static func execute(_ input: Job, lock: FileLock) throws -> Bool {
        var job = input
        let snapshotURL = try jobURL(job.report.id)
        try JSON.write(job, to: snapshotURL)
        defer { JSON.remove(snapshotURL) }
        let control = control(for: job)
        let unattended = job.report.trigger != .manual
        let deadline = unattended ? job.profile.schedule.windowHours.map { Date().addingTimeInterval($0 * 3600) } : nil
        let sleep = SleepAssertion(job.profile.schedule.preventSleep)
        defer { _ = sleep; _ = lock }
        WorkerLife.log("Backup \(job.report.id.uuidString) (\(job.report.trigger.rawValue)) started.")
        defer { WorkerLife.log("Backup \(job.report.id.uuidString) ended: \(job.report.state.rawValue).") }
        job.report.state = .running
        job.report.message = nil
        job.report.resumeAt = nil
        job.report.finishedAt = nil
        job.report.googleDriveLimit?.retrying = false
        try withControlLock {
            try JSON.write(job.report, to: activeURL)
        }
        do {
            try ProfileStore.validateDestinations(job.profile)
        } catch {
            job.report.state = .failed
            job.report.message = error.localizedDescription
            for index in job.report.pairs.indices {
                job.report.pairs[index].state = .failed
                job.report.pairs[index].message = error.localizedDescription
            }
            try withControlLock {
                try finish(&job.report)
                if let url = try? controlURL(job.report.id) { JSON.remove(url) }
            }
            return false
        }
        if job.report.trigger == .manual || job.report.trigger == .commandLine {
            try withControlLock {
                let url = try retryURL(job.profile.id)
                let runningPairIDs = Set(job.profile.pairs.map(\.id))
                if let superseded = try JSON.read(Job.self, at: url),
                   Set(superseded.profile.pairs.map(\.id)).isSubset(of: runningPairIDs) {
                    var old = superseded.report
                    old.state = .cancelled
                    old.resumeAt = nil
                    old.finishedAt = Date()
                    old.message = "A new run replaced this waiting retry."
                    for index in old.pairs.indices where old.pairs[index].state == .pending {
                        old.pairs[index].state = .cancelled
                    }
                    try JSON.write(old, to: historyURL(old.id))
                    JSON.remove(url)
                }
            }
        }

        let upToDatePairs = try compareSelectedFolders(in: &job, deadline: deadline, sleep: sleep, control: control)
        sleep.setPaused(false)
        var lastSave = Date.distantPast
        for (index, pair) in job.profile.pairs.enumerated() {
            guard job.report.uploadComparisonComplete == true else { break }
            guard index < job.report.pairs.count else { break }
            if job.report.pairs[index].state == .complete { continue }
            if control() == .cancel {
                job.report.state = .cancelled
                job.report.message = "Stopped."
                break
            }
            if let deadline, deadline <= Date() {
                job.report.state = .timeLimit
                job.report.message = "The time limit was reached before every folder finished."
                break
            }
            if upToDatePairs.contains(pair.id) {
                let uploadedBeforeAttempt = job.report.pairs[index].beginTransferAttempt()
                do {
                    try SourceCheck.verify(pair)
                    job.report.pairs[index].state = .complete
                    job.report.pairs[index].message = nil
                    job.report.pairs[index].remainingFiles = 0
                    job.report.pairs[index].remainingBytes = 0
                } catch {
                    job.report.pairs[index].state = .failed
                    job.report.pairs[index].message = error.localizedDescription
                    job.report.pairs[index].recordTransferProgress(TransferProgress(), after: uploadedBeforeAttempt, planned: Tally())
                }
                job.report.state = .running
                try? JSON.write(job.report, to: activeURL)
                continue
            }
            let uploadedBeforeAttempt = job.report.pairs[index].beginTransferAttempt()
            job.report.pairs[index].state = .running
            job.report.pairs[index].message = nil
            let planned = Tally(files: job.report.pairs[index].remainingFiles ?? 0, bytes: job.report.pairs[index].remainingBytes ?? 0)
            try? JSON.write(job.report, to: activeURL)
            let outcome: PairOutcome
            var latestProgress = TransferProgress()
            // Folder-level "left to upload", from this run's compare. Saved every few seconds.
            var pending = PendingFolders.load(pair.id).flatMap { $0.runID == job.report.id ? $0 : nil }
            var pendingSaved = Date()
            defer { pending?.save() }
            do {
                outcome = try Engine.run(pair, profile: job.profile, mode: job.mode == .mirror ? .mirror : pair.mode,
                                         approvedDigest: job.approvals[pair.id.uuidString], deadline: deadline,
                                         control: control, copied: { path, size in
                                             guard pending != nil else { return }
                                             pending?.remove(path, size: size)
                                             if Date().timeIntervalSince(pendingSaved) >= 10 {
                                                 pendingSaved = Date()
                                                 pending?.save()
                                             }
                                         }) { progress in
                    latestProgress = progress
                    sleep.setPaused(progress.paused)
                    job.report.pairs[index].recordTransferProgress(progress, after: uploadedBeforeAttempt, planned: planned)
                    let state: RunState = progress.paused ? .paused : .running
                    let stateChanged = job.report.state != state
                    let previousLimit = job.report.googleDriveLimit
                    recordGoogleLimit(progress.googleDriveLimit, in: &job.report)
                    let newLimit = job.report.googleDriveLimit
                    let limitChanged = previousLimit?.kind != newLimit?.kind || previousLimit?.retrying != newLimit?.retrying
                    job.report.pairs[index].state = state
                    job.report.state = state
                    if stateChanged || limitChanged || Date().timeIntervalSince(lastSave) >= 0.5 {
                        lastSave = Date()
                        try? JSON.write(job.report, to: activeURL)
                    }
                }
            } catch {
                outcome = PairOutcome(state: .failed, message: error.localizedDescription,
                                      progress: latestProgress)
            }
            var item = job.report.pairs[index]
            item.state = outcome.state
            item.message = outcome.message
            item.recordTransferProgress(outcome.progress, after: uploadedBeforeAttempt, planned: planned)
            item.removedFiles += outcome.removedFiles
            item.errors = Array((item.errors + outcome.errors).suffix(50))
            recordGoogleLimit(outcome.progress.googleDriveLimit, in: &job.report)
            job.report.googleDriveLimit?.retrying = false
            if outcome.state == .complete { item.remainingFiles = 0; item.remainingBytes = 0 }
            job.report.pairs[index] = item
            job.report.state = .running
            try? JSON.write(job.report, to: activeURL)
            if [.cancelled, .quota, .timeLimit].contains(outcome.state) {
                job.report.state = outcome.state
                job.report.message = outcome.message
                break
            }
        }
        if job.report.state == .running || job.report.state == .paused {
            if job.report.pairs.allSatisfy({ $0.state == .complete }) {
                job.report.state = .complete
                job.report.message = nil
            } else {
                job.report.state = .failed
                job.report.message = job.report.pairs.compactMap(\.message).first ?? "One or more folders need a look."
            }
        }

        // For the morning report: what is still waiting after a run that stopped early.
        // A remaining-file scan would immediately issue more requests to a rate-limited account.
        if job.report.state == .timeLimit, job.report.uploadComparisonComplete == true, job.report.googleDriveLimit == nil {
            let tallyDeadline = Date().addingTimeInterval(30)
            for (index, pair) in job.profile.pairs.enumerated() where job.report.pairs[index].state != .complete {
                if control() == .cancel || Date() >= tallyDeadline { break }
                if let tally = try? Engine.remaining(pair, profile: job.profile, mode: job.mode == .mirror ? .mirror : pair.mode,
                                                     deadline: tallyDeadline, control: { control() == .cancel ? .cancel : .run }) {
                    job.report.pairs[index].remainingFiles = tally.files
                    job.report.pairs[index].remainingBytes = tally.bytes
                }
            }
        }

        var notifyGoogleLimit = false
        let queuedRetry = try withControlLock {
            if control() == .cancel, job.report.state != .complete {
                job.report.state = .cancelled
                job.report.message = "Stopped."
            }
            if job.report.state == .cancelled {
                for index in job.report.pairs.indices where job.report.pairs[index].state.isActive {
                    job.report.pairs[index].state = .cancelled
                }
            }
            defer { if let url = try? controlURL(job.report.id) { JSON.remove(url) } }
            guard job.report.state == .quota else {
                try finish(&job.report)
                return false
            }
            let limitMessage = job.report.googleDriveLimit?.description ?? "Google Drive limited this backup."
            if job.profile.notify, job.report.trigger != .commandLine, job.notifiedGoogleLimit != true {
                job.notifiedGoogleLimit = true
                notifyGoogleLimit = true
            }
            if job.approvals.isEmpty {
                if let current = try ProfileStore.load(job.profile.id), matchingRetryProfile(current, for: job) == nil {
                    job.report.backupSettingsChanged = true
                    job.report.message = "\(limitMessage) A fresh backup is needed because the folder settings changed."
                    try finish(&job.report)
                    return false
                }
                let retryFile = try retryURL(job.profile.id)
                if try JSON.read(Job.self, at: retryFile) != nil {
                    job.report.message = "\(limitMessage) A separate retry is already waiting for this backup. Run this selection again after it finishes."
                    try finish(&job.report)
                    return false
                }
                let retryDelay: TimeInterval
                if job.report.googleDriveLimit?.kind == .requestRate {
                    let retries = min(max(job.requestRateRetries ?? 0, 0), 4)
                    retryDelay = min(requestRateRetryDelay * Double(1 << retries), 3600)
                    job.requestRateRetries = min(retries + 1, 4)
                } else {
                    retryDelay = uploadLimitRetryDelay
                    job.requestRateRetries = nil
                }
                job.report.resumeAt = Date().addingTimeInterval(retryDelay)
                job.report.message = "\(limitMessage) ShootCal Backup will try again automatically."
                for i in job.report.pairs.indices where job.report.pairs[i].state != .complete {
                    job.report.pairs[i].state = .pending
                }
                job.report.finishedAt = Date()
                try JSON.write(job, to: retryFile)
                try JSON.write(job.report, to: activeURL)
                try? JSON.write(job.report, to: historyURL(job.report.id))
                return true
            }
            job.report.message = "\(limitMessage) When the limit clears, compare and review the Mirror changes again before continuing."
            try finish(&job.report)
            return false
        }
        if queuedRetry && (job.report.trigger == .manual || !job.profile.schedule.enabled) {
            do {
                try Spawn.detached(["__retry", job.profile.id.uuidString])
            } catch {
                if !job.profile.schedule.enabled {
                    try withControlLock {
                        let url = try retryURL(job.profile.id)
                        guard try JSON.read(Job.self, at: url)?.report.id == job.report.id else { return }
                        try markRetryForManualRun(job, at: url)
                        if let latest = try activeReport(), latest.id == job.report.id { job.report = latest }
                    }
                }
            }
        }
        if notifyGoogleLimit {
            Notifier.post(title: "Google Drive limited \(job.report.profileName)",
                          body: summary(job.report), id: "drivesync.google-limit.\(job.report.id.uuidString)")
        } else if job.profile.notify && job.report.state != .quota {
            Notifier.post(title: job.report.profileName, body: summary(job.report))
        }
        return job.report.state == .complete
    }

    static func finish(_ report: inout RunReport) throws {
        report.finishedAt = Date()
        try JSON.write(report, to: historyURL(report.id))
        try JSON.write(report, to: activeURL)
        let cutoff = Date().addingTimeInterval(-Double(historyDays) * 86_400)
        for old in history() where old.startedAt < cutoff {
            JSON.remove(try historyURL(old.id))
        }
    }

    public static func summary(_ report: RunReport) -> String {
        var parts = [report.state == .quota ? report.message ?? report.state.label : report.headline]
        if let resume = report.resumeAt {
            parts.append("Next retry after \(resume.formatted(date: .abbreviated, time: .shortened)).")
        }
        if report.uploadedFiles > 0 {
            parts.append("Uploaded \(Format.count(report.uploadedFiles)) files (\(Format.bytes(report.uploadedBytes))).")
        }
        if let left = report.remainingBytes, left > 0 {
            parts.append(report.uploadComparisonComplete == false ? "\(Format.bytes(left)) found so far." : "\(Format.bytes(left)) still to upload.")
        }
        return parts.joined(separator: " ")
    }
}
