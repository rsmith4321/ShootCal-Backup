import DriveSyncCore
import ServiceManagement
import SwiftUI

struct ScheduledBackupCard: View {
    @Environment(AppModel.self) private var model
    let profile: Profile

    private var schedule: Schedule { profile.schedule }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 8) {
                Text("Scheduled Backup")
                    .font(.headline)
                Text(summary)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .lineLimit(1)
                Spacer()
                Toggle("Back up every night", isOn: enabledBinding)
                    .toggleStyle(.switch)
                    .labelsHidden()
                    .controlSize(.small)
                    .help("Back up every night with the app closed")
            }

            if schedule.enabled {
                HStack(alignment: .center, spacing: 16) {
                    HStack(spacing: 8) {
                        Text("Start at")
                            .foregroundStyle(.secondary)
                        DatePicker("Start at", selection: timeBinding, displayedComponents: .hourAndMinute)
                            .labelsHidden()
                    }

                    Divider()
                        .frame(height: 16)

                    HStack(spacing: 8) {
                        Picker("Length", selection: untilDoneBinding) {
                            Text("Stop after time limit").tag(false)
                            Text("Run until done").tag(true)
                        }
                        .labelsHidden()
                        .fixedSize()

                        if let limit = schedule.windowHours {
                            let wholeHours = Int(limit)
                            Stepper(value: hoursBinding, in: 1...20, step: 1) {
                                Text("\(wholeHours) \(wholeHours == 1 ? "hour" : "hours")")
                                    .monospacedDigit()
                            }
                        }
                    }

                    Spacer(minLength: 0)
                }

                HStack(alignment: .center, spacing: 20) {
                    Toggle("Pause on battery power", isOn: pauseOnBatteryBinding)
                    Toggle("Pause when hot or in Low Power Mode", isOn: pauseWhenBusyBinding)
                    Spacer(minLength: 0)
                }

                if model.agentState == .needsApproval {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle")
                            .iconTint(.warning)
                        Text("Allow ShootCal Backup in Login Items so nightly backups can run.")
                            .font(.callout)
                        Spacer()
                        Button("Open Login Items") {
                            SMAppService.openSystemSettingsLoginItems()
                        }
                        .controlSize(.small)
                    }
                } else if model.agentState == .off {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle")
                            .iconTint(.warning)
                        Text("The background agent is off, so nightly backups won't run with the app closed.")
                            .font(.callout)
                        Spacer()
                        Button("Enable Background Agent") {
                            model.enableBackgroundAgent()
                        }
                        .controlSize(.small)
                    }
                }

                Text("Runs with the app closed via System Settings → General → Login Items. If the Mac is asleep at that time, the backup starts when it wakes. Files already uploading can finish past a time limit.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Text("Turn on to back up automatically every night, even with the app closed.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(16)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 10))
    }

    private var summary: String {
        guard schedule.enabled else { return "Off" }
        let window = schedule.windowHours.map {
            let h = Int($0)
            return "up to \(h) \(h == 1 ? "hour" : "hours")"
        } ?? "until done"
        return "Nightly at \(schedule.timeText) · \(window)"
    }

    private var enabledBinding: Binding<Bool> {
        Binding(
            get: { schedule.enabled },
            set: { next in
                guard next != schedule.enabled else { return }
                updateSchedule { $0.enabled = next }
            }
        )
    }

    private var timeBinding: Binding<Date> {
        Binding(
            get: {
                Calendar.current.date(bySettingHour: schedule.hour, minute: schedule.minute, second: 0, of: Date()) ?? Date()
            },
            set: { next in
                let parts = Calendar.current.dateComponents([.hour, .minute], from: next)
                let hour = parts.hour ?? 3
                let minute = parts.minute ?? 0
                guard hour != schedule.hour || minute != schedule.minute else { return }
                updateSchedule {
                    $0.hour = hour
                    $0.minute = minute
                }
            }
        )
    }

    private var untilDoneBinding: Binding<Bool> {
        Binding(
            get: { schedule.windowHours == nil },
            set: { untilDone in
                let next: Double? = untilDone ? nil : (schedule.windowHours ?? 6)
                guard next != schedule.windowHours else { return }
                updateSchedule { $0.windowHours = next }
            }
        )
    }

    private var hoursBinding: Binding<Double> {
        Binding(
            get: { schedule.windowHours ?? 6 },
            set: { next in
                guard next != schedule.windowHours else { return }
                updateSchedule { $0.windowHours = next }
            }
        )
    }

    private var pauseOnBatteryBinding: Binding<Bool> {
        Binding(
            get: { schedule.pauseOnBattery },
            set: { next in
                guard next != schedule.pauseOnBattery else { return }
                updateSchedule { $0.pauseOnBattery = next }
            }
        )
    }

    private var pauseWhenBusyBinding: Binding<Bool> {
        Binding(
            get: { schedule.pauseWhenBusy },
            set: { next in
                guard next != schedule.pauseWhenBusy else { return }
                updateSchedule { $0.pauseWhenBusy = next }
            }
        )
    }

    private func updateSchedule(_ mutate: (inout Schedule) -> Void) {
        var copy = profile
        mutate(&copy.schedule)
        model.save(copy)
    }
}
