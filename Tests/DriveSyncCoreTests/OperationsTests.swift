import Foundation
import Testing
@testable import DriveSyncCore

struct OperationsTests {
    @Test func modeTreatsProfileNameAsAnOptionValue() throws {
        try withFixture { fixture in
            var profile = try fixture.profile(name: "update")
            try fixture.save(profile)
            let result = try fixture.command(["mode", "--profile", profile.name, "mirror"])
            #expect(result == 0)
            let saved = try JSON.read(Profile.self, at: fixture.profileURL(profile.id))
            profile = try #require(saved)
            #expect(profile.pairs.first?.mode == .mirror)
        }
    }

    @Test func compareShowsNewerDriveFilesAndMissingFolders() throws {
        try withFixture { fixture in
            let profile = try fixture.profile()
            try fixture.save(profile)
            try FileManager.default.createDirectory(at: fixture.targetFile.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            try Data("newer on Drive".utf8).write(to: fixture.targetFile)
            try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-3600)],
                                                  ofItemAtPath: fixture.source.appendingPathComponent("file.txt").path)
            let empty = fixture.source.appendingPathComponent("Empty")
            try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
            let populated = fixture.source.appendingPathComponent("Populated")
            try FileManager.default.createDirectory(at: populated, withIntermediateDirectories: true)
            try Data("new file".utf8).write(to: populated.appendingPathComponent("another-file.txt"))
            let output = Pipe()
            let process = try fixture.start(["compare", "--profile", profile.name], output: output)
            defer { fixture.stopProcess(process) }
            try #require(fixture.wait { !process.isRunning })
            let comparison = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            #expect(process.terminationStatus == 0)
            #expect(comparison.contains("Newer on Drive (kept): 1\n"))
            #expect(comparison.contains("Folders to create: 2\n"))
        }
    }

    @Test func comparesEveryPairBeforeFirstWrite() throws {
        try withFixture { fixture in
            var profile = try fixture.profile()
            profile.pairs.append(try fixture.secondPair())
            try fixture.save(profile)
            let shim = try fixture.engine("""
                for arg in "$@"; do
                  if [ "$arg" = "--dry-run" ]; then exec "$DRIVESYNC_OPS_REAL_RCLONE" "$@"; fi
                done
                printf %s "$$" > "$DRIVESYNC_OPS_MARKER"
                while [ ! -e "$DRIVESYNC_OPS_CONTINUE" ]; do /bin/sleep .05; done
                exec "$DRIVESYNC_OPS_REAL_RCLONE" "$@"
                """)
            let worker = try fixture.start(["run", "--profile", profile.name], engine: shim)
            defer { fixture.stopProcess(worker) }
            try #require(fixture.wait { fixture.enginePID != nil })
            let plan = try fixture.report()
            #expect(plan.uploadComparisonComplete == true)
            #expect(plan.remainingBytes == 8)
            #expect(plan.remainingFiles == 2)
            #expect(plan.uploadedBytes == 0)
            #expect(!FileManager.default.fileExists(atPath: fixture.targetFile.path))
            try Data().write(to: fixture.continueFile)
            try #require(fixture.wait { !worker.isRunning })
            #expect(try fixture.report().remainingBytes == 0)
            #expect(try fixture.report().uploadedBytes == 8)
        }
    }

    @Test func skipsRedundantUploadScanForUnchangedUpdatePairWhileStillCreatingEmptyFolders() throws {
        try withFixture { fixture in
            var profile = try fixture.profile()
            // Sync the first pair once so it is already up to date.
            try fixture.save(profile)
            #expect(try fixture.command(["run", "--profile", profile.name]) == 0)

            // Add a second pair with its own source directory and a new file to upload.
            let secondSource = fixture.root.appendingPathComponent("SecondSource", isDirectory: true)
            try FileManager.default.createDirectory(at: secondSource, withIntermediateDirectories: true)
            try Data("more".utf8).write(to: secondSource.appendingPathComponent("second.txt"))
            let second = FolderPair(source: secondSource.path, remote: "operationstest", destination: "Second",
                                    sourceIdentity: try SourceCheck.identify(secondSource.path))
            profile.pairs.append(second)
            try fixture.save(profile)

            let shim = try fixture.engine("""
                dry=0
                for arg in "$@"; do
                  if [ "$arg" = "--dry-run" ]; then dry=1; fi
                done
                if [ "$dry" -eq 0 ]; then
                  printf '%s\\n' "$3" >> "$DRIVESYNC_OPS_MARKER"
                fi
                exec "$DRIVESYNC_OPS_REAL_RCLONE" "$@"
                """)
            #expect(try fixture.command(["run", "--profile", profile.name], engine: shim) == 0)
            let report = try fixture.report()
            #expect(report.state == .complete)
            #expect(report.uploadedBytes == 4)
            let executedDestinations = try String(contentsOf: fixture.marker, encoding: .utf8)
                .split(separator: "\n").map(String.init)
            // Only the second pair needed an upload invocation; the unchanged first pair skipped rescanning.
            #expect(executedDestinations == ["operationstest:Second"])

            // Adding a new empty folder to the first pair must NOT skip its upload step (while the unchanged second pair is skipped).
            try? FileManager.default.removeItem(at: fixture.marker)
            let emptyFolder = fixture.source.appendingPathComponent("NewEmptyFolder", isDirectory: true)
            try FileManager.default.createDirectory(at: emptyFolder, withIntermediateDirectories: true)
            #expect(try fixture.command(["run", "--profile", profile.name], engine: shim) == 0)
            let executedForEmpty = try String(contentsOf: fixture.marker, encoding: .utf8)
                .split(separator: "\n").map(String.init)
            #expect(executedForEmpty == ["operationstest:Archive"])
            let remoteEmpty = fixture.drive.appendingPathComponent("Archive/NewEmptyFolder")
            var isDir: ObjCBool = false
            #expect(FileManager.default.fileExists(atPath: remoteEmpty.path, isDirectory: &isDir) && isDir.boolValue)
        }
    }

    @Test func incompleteSecondComparisonLeavesBothDestinationsUntouched() throws {
        try withFixture { fixture in
            var profile = try fixture.profile()
            var second = try fixture.secondPair()
            second.source = fixture.root.appendingPathComponent("Unavailable").path
            profile.pairs.append(second)
            try fixture.save(profile)
            #expect(try fixture.command(["run", "--profile", profile.name]) == 1)
            let report = try fixture.report()
            #expect(report.state == .failed)
            #expect(report.uploadComparisonComplete == false)
            #expect(report.remainingBytes == 4)
            #expect(report.uploadedBytes == 0)
            #expect(!FileManager.default.fileExists(atPath: fixture.targetFile.path))
        }
    }

    @Test func pendingWorkerReservesItsRunBeforeItAcquiresTheRunLock() throws {
        try withFixture { fixture in
            let profile = try fixture.profile()
            try fixture.save(profile)
            let job = try RunStore.makeJob(profile, mode: .update, trigger: .manual, approvals: [:])
            try fixture.write(job, to: "runtime/job-\(job.report.id.uuidString).json")
            try fixture.write(job.report, to: "runtime/active.json")
            #expect(try fixture.command(["run", "--profile", profile.name]) == 1)
            #expect(try fixture.report().id == job.report.id)
            #expect(try fixture.command(["stop"]) == 0)
            #expect(try fixture.command(["resume"]) == 0)
            #expect(try fixture.command(["__worker", job.report.id.uuidString]) == 1)
            #expect(try fixture.report().state == .cancelled)
            #expect(!FileManager.default.fileExists(atPath: fixture.targetFile.path))
        }
    }

    @Test func waitingBeforeCopyUsesPartOfTheSoftTimeLimit() throws {
        try withFixture { fixture in
            var profile = try fixture.profile()
            profile.schedule.windowHours = 6.0 / 3600
            try fixture.save(profile)
            let job = try RunStore.makeJob(profile, mode: .update, trigger: .scheduled, approvals: [:])
            try fixture.write(job, to: "runtime/job-\(job.report.id.uuidString).json")
            try fixture.write(job.report, to: "runtime/active.json")
            try fixture.write(["runID": job.report.id.uuidString, "action": "pause"],
                              to: "runtime/control-\(job.report.id.uuidString).json")

            let shim = try fixture.engine("""
                for arg in "$@"; do [ "$arg" != "--dry-run" ] || exit 0; done
                while [ "$#" -gt 1 ]; do
                  if [ "$1" = "--max-duration" ]; then
                    printf %s "${2%ms}" > "$DRIVESYNC_OPS_MARKER"
                    exit 0
                  fi
                  shift
                done
                exit 2
                """)
            let worker = try fixture.start(["__worker", job.report.id.uuidString], engine: shim)
            defer { fixture.stopProcess(worker) }
            try #require(fixture.wait { try fixture.report().state == .paused })
            Thread.sleep(forTimeInterval: 1.3)
            #expect(try fixture.command(["resume"]) == 0)
            try #require(fixture.wait { !worker.isRunning })
            let remaining = try #require(fixture.enginePID)
            #expect(remaining > 0 && remaining < 5_000)
            #expect(try fixture.report().state == .complete)
        }
    }

    @Test func stopInMirrorPreflightKeepsCancellationAndPublishesPauseChanges() throws {
        try withFixture { fixture in
            let profile = try fixture.profile(mode: .mirror)
            try fixture.save(profile)
            let shim = try fixture.engine("""
                printf %s "$$" > "$DRIVESYNC_OPS_MARKER"
                exec /bin/sleep 60
                """)
            let worker = try fixture.start(["run", "--profile", profile.name], engine: shim)
            defer { fixture.stopProcess(worker) }
            try #require(fixture.wait { fixture.enginePID != nil })
            #expect(try fixture.command(["pause"]) == 0)
            #expect(try fixture.wait { try fixture.report().state == .paused })
            #expect(try fixture.command(["resume"]) == 0)
            #expect(try fixture.wait { try fixture.report().state == .running })
            #expect(try fixture.command(["stop"]) == 0)
            try #require(fixture.wait { !worker.isRunning })
            #expect(try fixture.report().state == .cancelled)
        }
    }

    @Test func requestRateDuringComparisonBacksOffWithoutUploadingAndKeepsItsNotice() throws {
        try withFixture { fixture in
            var profile = try fixture.profile()
            profile.schedule.enabled = true
            profile.notify = true
            try fixture.save(profile)
            let shim = try fixture.engine("""
                for arg in "$@"; do
                  if [ "$arg" = "--dry-run" ]; then
                    printf '%s\n' '{"level":"error","msg":"googleapi: Error 403: User rate limit exceeded., userRateLimitExceeded"}' >&2
                    exit 1
                  fi
                done
                printf %s "$$" > "$DRIVESYNC_OPS_MARKER"
                exit 1
                """)
            let firstStart = Date()
            #expect(try fixture.command(["__nightly", profile.id.uuidString], engine: shim) == 1)
            let firstReport = try fixture.report()
            #expect(firstReport.state == .quota)
            #expect(firstReport.googleDriveLimit?.kind == .requestRate)
            #expect(firstReport.googleDriveLimit?.retrying == false)
            #expect(firstReport.message?.contains("try again automatically") == true)
            let firstRetryAt = try #require(firstReport.resumeAt)
            #expect(abs(firstRetryAt.timeIntervalSince(firstStart) - 300) < 5)
            #expect(fixture.enginePID == nil)

            let retryPath = "retries/\(profile.id.uuidString).json"
            var retry = try fixture.retry(profile.id)
            #expect(retry.notifiedGoogleLimit == true)
            #expect(retry.requestRateRetries == 1)
            retry.report.resumeAt = Date().addingTimeInterval(-30)
            try fixture.write(retry, to: retryPath)

            let secondStart = Date()
            #expect(try fixture.command(["__nightly", profile.id.uuidString], engine: shim) == 0)
            let secondReport = try fixture.report()
            #expect(secondReport.id == firstReport.id)
            #expect(secondReport.googleDriveLimit?.firstSeenAt == firstReport.googleDriveLimit?.firstSeenAt)
            let secondRetryAt = try #require(secondReport.resumeAt)
            #expect(abs(secondRetryAt.timeIntervalSince(secondStart) - 600) < 5)
            retry = try fixture.retry(profile.id)
            #expect(retry.notifiedGoogleLimit == true)
            #expect(retry.requestRateRetries == 2)
            retry.report.resumeAt = Date().addingTimeInterval(-30)
            try fixture.write(retry, to: retryPath)

            #expect(try fixture.command(["__nightly", profile.id.uuidString]) == 0)
            let complete = try fixture.report()
            #expect(complete.id == firstReport.id)
            #expect(complete.state == .complete)
            #expect(complete.googleDriveLimit == secondReport.googleDriveLimit)
            #expect(complete.resumeAt == nil)
            #expect(!FileManager.default.fileExists(atPath: fixture.retryURL(profile.id).path))
            #expect(FileManager.default.fileExists(atPath: fixture.targetFile.path))
        }
    }

    @Test func cliStatusShowsLiveRateLimitAndRetainsRecoveredNotice() throws {
        try withFixture { fixture in
            let profile = try fixture.profile()
            try fixture.save(profile)
            let shim = try fixture.engine("""
                printf '%s\n' '{"level":"debug","object":"pacer","msg":"low level retry 1/10 (error googleapi: Error 429: Too Many Requests)"}' >&2
                printf %s "$$" > "$DRIVESYNC_OPS_MARKER"
                while [ ! -e "$DRIVESYNC_OPS_CONTINUE" ]; do /bin/sleep .05; done
                exec "$DRIVESYNC_OPS_REAL_RCLONE" "$@"
                """)
            let worker = try fixture.start(["run", "--profile", profile.name], engine: shim)
            defer { fixture.stopProcess(worker) }
            try #require(fixture.wait { fixture.enginePID != nil })
            try #require(fixture.wait { try fixture.report().googleDriveLimit?.retrying == true })
            let output = Pipe()
            let status = try fixture.start(["status"], output: output)
            defer { fixture.stopProcess(status) }
            try #require(fixture.wait { !status.isRunning })
            let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            let limit = try #require(try fixture.report().googleDriveLimit)
            #expect(text.contains(limit.description))
            #expect(text.contains("The upload engine is retrying."))
            try Data().write(to: fixture.continueFile)
            try #require(fixture.wait { !worker.isRunning })
            let report = try fixture.report()
            #expect(report.state == .complete)
            #expect(report.googleDriveLimit?.kind == .requestRate)
            #expect(report.googleDriveLimit?.retrying == false)
            #expect(report.resumeAt == nil)
        }
    }

    @Test func quotaRetryPersistsMeasuredTotalsWithoutCountingPartialWireBytes() throws {
        try withFixture { fixture in
            var profile = try fixture.profile()
            profile.schedule.enabled = true
            try fixture.save(profile)
            let initialEngine = try fixture.engine("""
                for arg in "$@"; do [ "$arg" != "--dry-run" ] || exit 0; done
                printf '%s\n' '{"level":"info","msg":"Copied (new)","object":"2024/Nested/Completed.jpg","size":100,"time":"2026-12-02T11:40:04.12-05:00"}' >&2
                printf '%s\n' '{"stats":{"bytes":500,"totalBytes":1600,"totalTransfers":3,"speed":120,"transferring":[{"name":"Still Uploading.jpg","bytes":150,"size":500}]}}' >&2
                printf '%s\n' '{"level":"error","msg":"Failed to copy: googleapi: Error 403: User rate limit exceeded., userRateLimitExceeded"}' >&2
                exit 1
                """)
            #expect(try fixture.command(["__nightly", profile.id.uuidString], engine: initialEngine) == 1)
            let stopped = try fixture.report()
            #expect(stopped.state == .quota)
            #expect(stopped.transferSummary.totalBytes == 1_350)
            #expect(stopped.transferSummary.totalIsPartial)
            #expect(stopped.transferSummary.uploadedBytes == 100)
            #expect(stopped.transferSummary.lastRate?.bytesPerSecond == 120)
            #expect(stopped.transferSummary.lastRate?.measuredAt != nil)
            #expect(stopped.recentUploads.map(\.relativePath) == ["2024/Nested/Completed.jpg"])
            #expect(stopped.recentUploads.first?.completedAt != nil)
            #expect(stopped.pairs[0].currentUploads.isEmpty)
            #expect(stopped.pairs[0].folderActivity.first?.folder == "2024")

            let retryPath = "retries/\(profile.id.uuidString).json"
            var retry = try fixture.retry(profile.id)
            #expect(retry.report.transferSummary == stopped.transferSummary)
            retry.report.resumeAt = Date().addingTimeInterval(-60)
            try fixture.write(retry, to: retryPath)
            let blockedEngine = try fixture.engine("""
                printf '%s\n' '{"stats":{"bytes":0,"totalBytes":0,"speed":0}}' >&2
                printf '%s\n' '{"level":"error","msg":"Failed to copy: googleapi: Error 403: User rate limit exceeded., userRateLimitExceeded"}' >&2
                exit 1
                """)
            _ = try fixture.command(["__nightly", profile.id.uuidString], engine: blockedEngine)
            #expect(try fixture.report().transferSummary == stopped.transferSummary)
            #expect(try fixture.report().recentUploads == stopped.recentUploads)

            retry = try fixture.retry(profile.id)
            retry.report.resumeAt = Date().addingTimeInterval(-60)
            try fixture.write(retry, to: retryPath)
            #expect(try fixture.command(["__nightly", profile.id.uuidString]) == 0)
            let finished = try fixture.report()
            #expect(finished.state == .complete)
            #expect(finished.transferSummary.totalBytes == 104)
            #expect(!finished.transferSummary.totalIsPartial)
            #expect(finished.transferSummary.uploadedBytes == 104)
            #expect(finished.transferSummary.lastRate == stopped.transferSummary.lastRate)
            #expect(finished.recentUploads.map(\.relativePath) == ["file.txt", "2024/Nested/Completed.jpg"])
            #expect(finished.recentUploads.first?.completedAt != nil)
            #expect(finished.recentUploads.last?.id == stopped.recentUploads.first?.id)
        }
    }

    @Test func uploadLimitHasItsOwnRetryDelayAndFollowsNotificationSetting() throws {
        try withFixture { fixture in
            var profile = try fixture.profile()
            profile.schedule.enabled = true
            try fixture.save(profile)
            let shim = try fixture.engine("""
                printf '%s\n' '{"level":"fatal","msg":"Received upload limit error: googleapi: Error 403: User rate limit exceeded., userRateLimitExceeded"}' >&2
                exit 1
                """)
            let started = Date()
            #expect(try fixture.command(["__nightly", profile.id.uuidString], engine: shim) == 1)
            let report = try fixture.report()
            #expect(report.state == .quota)
            #expect(report.googleDriveLimit?.kind == .uploadLimit)
            #expect(report.message?.contains("750 GB") == false)
            let retryAt = try #require(report.resumeAt)
            #expect(abs(retryAt.timeIntervalSince(started) - 7200) < 5)
            #expect(try fixture.retry(profile.id).notifiedGoogleLimit != true)
        }
    }

    @Test func reviewedMirrorNeedsFreshReviewAfterRateLimit() throws {
        try withFixture { fixture in
            let profile = try fixture.profile(mode: .mirror)
            try fixture.save(profile)
            let pair = try #require(profile.pairs.first)
            let job = try RunStore.makeJob(profile, mode: .mirror, trigger: .manual, approvals: [pair.id: "review-marker"])
            try fixture.write(job, to: "runtime/job-\(job.report.id.uuidString).json")
            try fixture.write(job.report, to: "runtime/active.json")
            let shim = try fixture.engine("""
                printf '%s\n' '{"level":"error","msg":"googleapi: Error 429: Too many requests"}' >&2
                exit 1
                """)
            #expect(try fixture.command(["__worker", job.report.id.uuidString], engine: shim) == 1)
            let report = try fixture.report()
            #expect(report.state == .quota)
            #expect(report.googleDriveLimit?.kind == .requestRate)
            #expect(report.resumeAt == nil)
            #expect(report.message?.contains("review the Mirror changes again") == true)
            #expect(!FileManager.default.fileExists(atPath: fixture.retryURL(profile.id).path))
        }
    }

    @Test func storageQuotaIsAnActionableFailureWithoutARateRetry() throws {
        try withFixture { fixture in
            let profile = try fixture.profile()
            try fixture.save(profile)
            let shim = try fixture.engine("""
                printf '%s\n' '{"level":"fatal","msg":"Received upload limit error: googleapi: Error 403: storage quota exceeded, storageQuotaExceeded"}' >&2
                exit 1
                """)
            #expect(try fixture.command(["run", "--profile", profile.name], engine: shim) == 1)
            let report = try fixture.report()
            #expect(report.state == .failed)
            #expect(report.googleDriveLimit == nil)
            #expect(report.resumeAt == nil)
            #expect(report.message?.contains("Google Drive is full") == true)
            #expect(!FileManager.default.fileExists(atPath: fixture.retryURL(profile.id).path))
        }
    }

    @Test(arguments: [true, false])
    func retryUsesOnlyTheChosenPairAndAllowsDisplayNameEdits(hasStoredPairID: Bool) throws {
        try withFixture { fixture in
            var current = try fixture.profile()
            current.pairs.append(try fixture.secondPair())
            var original = current
            original.pairs.removeLast()
            var retry = try RunStore.makeJob(original, mode: .update, trigger: .manual, approvals: [:])
            if hasStoredPairID { retry.onlyPair = original.pairs[0].id }
            retry.report.state = .quota
            retry.report.resumeAt = Date().addingTimeInterval(-60)
            current.pairs[0].name = "Updated display name"
            try fixture.save(current)
            try fixture.write(retry, to: "retries/\(current.id.uuidString).json")
            #expect(try fixture.command(["__nightly", current.id.uuidString]) == 0)
            let result = try fixture.report()
            #expect(result.state == .complete)
            #expect(result.trigger == .retry)
            #expect(result.pairs.map(\.name) == ["Updated display name"])
            #expect(FileManager.default.fileExists(atPath: fixture.targetFile.path))
            #expect(!FileManager.default.fileExists(atPath: fixture.drive.appendingPathComponent("Second").path))
        }
    }

    @Test func runningAnotherPairPreservesTheRetryAndStopLeavesTheNewerReportIntact() throws {
        try withFixture { fixture in
            var profile = try fixture.profile()
            profile.pairs.append(try fixture.secondPair())
            try fixture.save(profile)
            var firstPair = profile
            firstPair.pairs.removeLast()
            var retry = try RunStore.makeJob(firstPair, mode: .update, trigger: .manual, approvals: [:])
            retry.onlyPair = firstPair.pairs[0].id
            retry.report.state = .quota
            retry.report.resumeAt = Date().addingTimeInterval(3600)
            try fixture.write(retry, to: "retries/\(profile.id.uuidString).json")

            var secondPair = profile
            secondPair.pairs.removeFirst()
            var job = try RunStore.makeJob(secondPair, mode: .update, trigger: .manual, approvals: [:])
            job.onlyPair = secondPair.pairs[0].id
            try fixture.write(job, to: "runtime/job-\(job.report.id.uuidString).json")
            try fixture.write(job.report, to: "runtime/active.json")
            #expect(try fixture.command(["__worker", job.report.id.uuidString]) == 0)
            #expect(FileManager.default.fileExists(atPath: fixture.retryURL(profile.id).path))

            #expect(try fixture.command(["stop", "--profile", profile.name]) == 0)
            #expect(!FileManager.default.fileExists(atPath: fixture.retryURL(profile.id).path))
            let stoppedURL = fixture.state.appendingPathComponent("history/\(retry.report.id.uuidString).json")
            let stopped = try JSON.read(RunReport.self, at: stoppedURL)
            #expect(stopped?.state == .cancelled)
            #expect(try fixture.report().id == job.report.id)
            #expect(try fixture.report().state == .complete)
        }
    }

    @Test func watcherStopsAnEngineWhenItsWorkerIsKilled() throws {
        try withFixture { fixture in
            let profile = try fixture.profile()
            try fixture.save(profile)
            let shim = try fixture.engine("""
                printf %s "$$" > "$DRIVESYNC_OPS_MARKER"
                exec /bin/sleep 60
                """)
            let worker = try fixture.start(["run", "--profile", profile.name], engine: shim)
            defer { fixture.stopProcess(worker) }
            try #require(fixture.wait {
                fixture.enginePID != nil
                    && FileManager.default.fileExists(atPath: fixture.state.appendingPathComponent("runtime/engine.json").path)
            })
            let child = try #require(fixture.enginePID)
            kill(worker.processIdentifier, SIGKILL)
            worker.waitUntilExit()
            #expect(fixture.wait { kill(child, 0) != 0 })
            #expect(try fixture.command(["status"]) == 0)
            #expect(try fixture.report().state == .failed)
            #expect(try fixture.command(["run", "--profile", profile.name]) == 0)
        }
    }

    @Test func aWorkerAskedToQuitRecordsWhyTheBackupStopped() throws {
        try withFixture { fixture in
            let profile = try fixture.profile()
            try fixture.save(profile)
            let shim = try fixture.engine("""
                printf %s "$$" > "$DRIVESYNC_OPS_MARKER"
                exec /bin/sleep 60
                """)
            let worker = try fixture.start(["run", "--profile", profile.name], engine: shim)
            defer { fixture.stopProcess(worker) }
            try #require(fixture.wait {
                fixture.enginePID != nil
                    && FileManager.default.fileExists(atPath: fixture.state.appendingPathComponent("runtime/engine.json").path)
            })
            let child = try #require(fixture.enginePID)
            kill(worker.processIdentifier, SIGTERM)
            worker.waitUntilExit()
            #expect(worker.terminationStatus == 128 + SIGTERM)
            #expect(fixture.wait { kill(child, 0) != 0 })
            #expect(try fixture.command(["status"]) == 0)
            let report = try fixture.report()
            #expect(report.state == .failed)
            #expect(report.message?.contains("asked to quit (SIGTERM)") == true)
            #expect(!FileManager.default.fileExists(atPath: fixture.state.appendingPathComponent("runtime/worker-exit.json").path))
        }
    }

    @Test func aWorkerThatVanishesSaysSoInsteadOfGuessingARestart() {
        let message = RunStore.interruptedMessage(nil)
        #expect(message.contains("ended without saying why"))
        #expect(!message.contains("restarted"))
    }

    private func withFixture(_ test: (Fixture) throws -> Void) throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        try test(fixture)
    }

    private struct Fixture {
        let root: URL
        let state: URL
        let source: URL
        let drive: URL
        let binary: URL
        let bundledEngine: URL
        var marker: URL { root.appendingPathComponent("engine.pid") }
        var continueFile: URL { root.appendingPathComponent("continue") }
        var targetFile: URL { drive.appendingPathComponent("Archive/file.txt") }

        init() throws {
            var package = URL(fileURLWithPath: #filePath)
            for _ in 0..<3 { package.deleteLastPathComponent() }
            binary = try builtDriveSyncExecutable()
            bundledEngine = package.appendingPathComponent("Vendor/rclone")
            try #require(FileManager.default.isExecutableFile(atPath: binary.path), "Build DriveSync before testing.")
            try #require(FileManager.default.isExecutableFile(atPath: bundledEngine.path), "Prepare the bundled rclone engine before testing.")
            root = FileManager.default.temporaryDirectory.appendingPathComponent("drivesync-operations-\(UUID())")
            state = root.appendingPathComponent("state")
            source = root.appendingPathComponent("Source")
            drive = root.appendingPathComponent("Drive")
            try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: drive, withIntermediateDirectories: true)
            try Data("test".utf8).write(to: source.appendingPathComponent("file.txt"))
        }

        func profile(name: String = "Fixture", mode: SyncMode = .update) throws -> Profile {
            let pair = FolderPair(source: source.path, remote: "operationstest", destination: "Archive",
                                  sourceIdentity: try SourceCheck.identify(source.path), mode: mode)
            var schedule = Schedule()
            schedule.preventSleep = false
            schedule.pauseOnBattery = false
            schedule.pauseWhenBusy = false
            return Profile(name: name, pairs: [pair], schedule: schedule, notify: false)
        }

        func secondPair() throws -> FolderPair {
            FolderPair(source: source.path, remote: "operationstest", destination: "Second",
                       sourceIdentity: try SourceCheck.identify(source.path))
        }

        func write<T: Encodable>(_ value: T, to path: String) throws {
            let file = state.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSON.write(value, to: file)
        }

        func save(_ profile: Profile) throws { try write(profile, to: "profiles/\(profile.id.uuidString).json") }
        func profileURL(_ id: UUID) -> URL { state.appendingPathComponent("profiles/\(id.uuidString).json") }
        func retryURL(_ id: UUID) -> URL { state.appendingPathComponent("retries/\(id.uuidString).json") }
        func retry(_ id: UUID) throws -> Job {
            let job = try JSON.read(Job.self, at: retryURL(id))
            return try #require(job)
        }

        func report() throws -> RunReport {
            let report = try JSON.read(RunReport.self, at: state.appendingPathComponent("runtime/active.json"))
            return try #require(report)
        }

        func engine(_ script: String) throws -> URL {
            let file = root.appendingPathComponent("engine")
            try Data(("#!/bin/sh\n" + script + "\n").utf8).write(to: file)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
            return file
        }

        func start(_ arguments: [String], engine: URL? = nil, output: Pipe? = nil) throws -> Process {
            let process = Process()
            process.executableURL = binary
            process.arguments = arguments
            var env = ProcessInfo.processInfo.environment
            env["DRIVESYNC_HOME"] = state.path
            env["DRIVESYNC_EXECUTABLE"] = binary.path
            env["DRIVESYNC_RCLONE"] = (engine ?? bundledEngine).path
            env["DRIVESYNC_TEST_REMOTE_OPERATIONSTEST"] = drive.path
            env["DRIVESYNC_OPS_MARKER"] = marker.path
            env["DRIVESYNC_OPS_CONTINUE"] = continueFile.path
            env["DRIVESYNC_OPS_REAL_RCLONE"] = bundledEngine.path
            process.environment = env
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = output ?? FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try process.run()
            return process
        }

        func command(_ arguments: [String], engine: URL? = nil) throws -> Int32 {
            let process = try start(arguments, engine: engine)
            defer { stopProcess(process) }
            try #require(wait { !process.isRunning })
            return process.terminationStatus
        }

        var enginePID: pid_t? {
            (try? String(contentsOf: marker, encoding: .utf8)).flatMap { pid_t($0) }
        }

        func stopProcess(_ process: Process) {
            if process.isRunning {
                kill(process.processIdentifier, SIGKILL)
                process.waitUntilExit()
            }
        }

        func wait(_ predicate: () throws -> Bool) rethrows -> Bool {
            let deadline = Date().addingTimeInterval(6)
            while Date() < deadline {
                if try predicate() { return true }
                Thread.sleep(forTimeInterval: 0.05)
            }
            return try predicate()
        }
    }
}

extension EngineTests {
    @Test func disablingNightlyScheduleHandsOffAnAlreadyWaitingRetry() throws {
        let binary = try builtDriveSyncExecutable()
        let previousExecutable = ProcessInfo.processInfo.environment["DRIVESYNC_EXECUTABLE"]
        setenv("DRIVESYNC_EXECUTABLE", binary.path, 1)
        defer {
            if let previousExecutable {
                setenv("DRIVESYNC_EXECUTABLE", previousExecutable, 1)
            } else {
                unsetenv("DRIVESYNC_EXECUTABLE")
            }
        }

        try write("retry copy", "waiting.txt", in: source)
        var (profile, _) = try makePair()
        profile.schedule.enabled = true
        try JSON.write(profile, to: ProfileStore.url(profile.id))
        var waiting = try RunStore.makeJob(profile, mode: .update, trigger: .scheduled, approvals: [:])
        waiting.report.state = .quota
        waiting.report.resumeAt = Date().addingTimeInterval(-60)
        try JSON.write(waiting, to: RunStore.retryURL(profile.id))

        profile.schedule.enabled = false
        _ = try ProfileStore.save(profile)
        let deadline = Date().addingTimeInterval(8)
        while Date() < deadline, RunStore.status()?.state != .complete {
            Thread.sleep(forTimeInterval: 0.1)
        }
        let report = try #require(RunStore.status())
        #expect(report.id == waiting.report.id)
        #expect(report.state == .complete)
        #expect(report.trigger == .retry)
        #expect(try ProfileStore.load(profile.id)?.schedule.enabled == false)
        #expect(try !FileManager.default.fileExists(atPath: RunStore.retryURL(profile.id).path))
        #expect(try String(contentsOf: drive.appendingPathComponent("Archive/Photos/waiting.txt"), encoding: .utf8) == "retry copy")
    }
}
