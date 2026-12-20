import AppKit
import DriveSyncCore
import SwiftUI

/// The menu bar menu. A native menu (not a custom panel) so it always draws with the
/// system's background, edge and shadow, and reads well in light and dark mode.
struct MenuBarView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        if let report = model.status {
            status(report)
        } else {
            Text("No backups have run yet")
        }

        let scheduled = model.profiles.filter(\.schedule.enabled)
        if !scheduled.isEmpty {
            Divider()
            ForEach(scheduled) { profile in
                Text("\(profile.name): nightly at \(profile.schedule.timeText)")
            }
            if model.agentState == .needsApproval {
                Text("Background agent needs approval in Login Items")
            } else if model.agentState == .off {
                Text("Background agent is off")
            }
        }

        Divider()
        Button("Open ShootCal Backup") {
            DesktopInstance.shared.showMainWindow(using: openWindow)
        }
        .keyboardShortcut("o")
        SettingsLink {
            Text("Settings…")
        }
        .keyboardShortcut(",")
        Divider()
        Button("Quit ShootCal Backup") { NSApp.terminate(nil) }
            .keyboardShortcut("q")
        Text("Uploads keep running after you quit")
    }

    @ViewBuilder
    private func status(_ report: RunReport) -> some View {
        let active = report.state.isActive || report.state == .quota
        Text(active ? "\(report.profileName): \(report.state.label)" : "\(report.profileName): \(report.outcomeTitle)")
        if active {
            ForEach(progressLines(report), id: \.self) { Text($0) }
            if report.state == .running {
                Button("Pause") { model.pause() }
            } else if report.state == .paused {
                Button("Resume") { model.resume() }
            }
            if report.state != .quota || report.resumeAt != nil {
                Button(report.state == .quota ? "Cancel Retry" : "Stop Backup") {
                    if report.state == .quota { model.cancelRetry(for: report.profileID) } else { model.stop() }
                }
            }
        } else {
            Text(report.startedAt.formatted(date: .abbreviated, time: .shortened))
            Text("Uploaded \(uploadedFileSummary(report.uploadedFiles, bytes: report.uploadedBytes))")
            if [.failed, .cancelled, .timeLimit].contains(report.state), !model.isRunning,
               let profile = model.profile(report.profileID), !profile.pairs.isEmpty {
                Button("Continue Backup") { model.start(profile) }
            }
        }
    }

    private func progressLines(_ report: RunReport) -> [String] {
        if report.state == .quota {
            guard let resume = report.resumeAt else { return ["Waiting for Google's daily upload limit"] }
            return ["Continues at \(resume.formatted(date: .omitted, time: .shortened))"]
        }
        if report.uploadComparisonComplete == false { return ["Comparing selected folders…"] }
        guard let p = report.liveProgress else { return [] }
        var lines: [String] = []
        if let overall = model.backupProgress(report) {
            let percent = Int((overall.fraction * 100).rounded(.down))
            lines.append(overall.wholeSelection ? "\(percent)% on Drive · \(Format.bytes(overall.remaining)) left"
                                                : "\(percent)% · \(Format.bytes(overall.remaining)) left")
        }
        if p.paused {
            lines.append(p.pauseReason ?? "Paused")
        } else if p.speed > 0 {
            lines.append(Format.speed(p.speed))
        }
        return lines
    }
}
