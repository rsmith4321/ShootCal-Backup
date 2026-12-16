import AppKit
import DriveSyncCore
import SwiftUI

struct ScheduleEditor: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let profile: Profile

    @State private var preventSleep = true
    @State private var notify = true
    @State private var transfers = 8
    @State private var chunk = 64
    @State private var cliPath: String?
    @State private var showAdvanced = false
    /// nil while the folders use different modes and nothing has been picked.
    @State private var mode: SyncMode?
    @State private var confirmMirror = false
    @State private var pendingPairSave: PairSettingsSaveWarning?

    var body: some View {
        VStack(spacing: 0) {
            FolderDialogHeading(title: "Backup Options", detail: profile.name,
                                symbol: "slider.horizontal.3", tone: .mac)
            Divider()
            Form {
                if !profile.pairs.isEmpty {
                    modeSection
                }

                Section {
                    LabeledContent("Uploads at a time") {
                        HStack(spacing: 10) {
                            Slider(value: Binding(get: { Double(transfers) }, set: { transfers = Int($0.rounded()) }),
                                   in: 1...32, step: 1) {
                                Text("Uploads at a time")
                            } minimumValueLabel: {
                                Text("1")
                            } maximumValueLabel: {
                                Text("32")
                            }
                            .labelsHidden()
                            Text("\(transfers)")
                                .monospacedDigit()
                                .frame(minWidth: 22, alignment: .trailing)
                        }
                    }
                } header: {
                    Text("Speed")
                } footer: {
                    Text("More files at once speeds up backups of many small files on a fast connection. Google Drive accepts only a few new files a second, so going past about 16 rarely helps. Each upload can hold one chunk in memory (up to \(chunk) MB). A change applies the next time this backup starts.")
                        .foregroundStyle(.secondary)
                }

                Section("While it runs") {
                    Toggle("Keep the Mac awake", isOn: $preventSleep)
                    Toggle("Notify me when a backup finishes", isOn: $notify)
                }

                Section {
                    LabeledContent("Command") {
                        Text("shootcal-backup run --profile \"\(profile.name)\"")
                            .font(.system(.body, design: .monospaced))
                            .textSelection(.enabled)
                    }
                    HStack {
                        Button("Copy Command") {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString("shootcal-backup run --profile \"\(profile.name)\"", forType: .string)
                        }
                        Button(cliPath == nil ? "Install Command-Line Tool" : "Reinstall Command-Line Tool") { installCLI() }
                        if let cliPath { Text("Installed at \(cliPath)").font(.caption).foregroundStyle(.secondary) }
                    }
                } header: {
                    Text("Run after another job")
                } footer: {
                    Text("To start this backup when another job finishes (for example, a FreeFileSync batch), run this command at the end of that job. It waits until the upload is done and exits with 0 when everything is complete.")
                        .foregroundStyle(.secondary)
                }

                Section {
                    DisclosureGroup("Advanced", isExpanded: $showAdvanced) {
                        Picker("Upload chunk size", selection: $chunk) {
                            ForEach([8, 16, 32, 64, 128, 256], id: \.self) { Text("\($0) MB").tag($0) }
                        }
                    }
                }
            }
            .formStyle(.grouped)
            Divider()
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") { save() }.keyboardShortcut(.defaultAction)
            }
            .padding(16)
        }
        .frame(width: 600, height: 500)
        .sheetAlert(model)
        .confirmPairSettingsSave($pendingPairSave)
        .confirmationDialog("Use Mirror for every folder in “\(profile.name)”?", isPresented: $confirmMirror) {
            Button("Use Mirror", role: .destructive) { commit() }
        } message: {
            Text(SyncMode.mirror.explanation)
        }
        .onAppear {
            preventSleep = profile.schedule.preventSleep
            notify = profile.notify
            transfers = profile.transfers
            chunk = profile.chunkSizeMB
            cliPath = Scheduler.installedCLI?.path
            let modes = Set(profile.pairs.map(\.mode))
            mode = modes.count == 1 ? modes.first : nil
        }
    }

    private var modeSection: some View {
        Section {
            Picker("Mode", selection: $mode) {
                ForEach(SyncMode.allCases, id: \.self) { Text($0.label).tag(Optional($0)) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            Label {
                Text(mode?.explanation ?? mixedSummary)
                    .fixedSize(horizontal: false, vertical: true)
            } icon: {
                Image(systemName: mode == .mirror ? "exclamationmark.triangle.fill" : (mode == nil ? "square.split.2x1" : "checkmark.shield.fill"))
                    .iconTint(mode == .mirror ? .warning : .drive)
            }
            .font(.callout)
        } header: {
            Text("Mode")
        } footer: {
            Text("Applies to every folder in this backup. Use Compare to see what a run would upload or remove before it runs.")
                .foregroundStyle(.secondary)
        }
    }

    private var mixedSummary: String {
        let mirrors = profile.pairs.filter { $0.mode == .mirror }.count
        let updates = profile.pairs.count - mirrors
        return "Folders in this backup use different modes (\(updates) Update, \(mirrors) Mirror). Pick one to use it for every folder."
    }

    private func installCLI() {
        do {
            cliPath = try Scheduler.installCLI().path
        } catch {
            model.alert = error.localizedDescription
        }
    }

    private func save() {
        if mode == .mirror, profile.pairs.contains(where: { $0.mode != .mirror }) {
            confirmMirror = true
        } else {
            commit()
        }
    }

    private func commit() {
        var copy = profile
        copy.schedule.preventSleep = preventSleep
        copy.notify = notify
        copy.transfers = transfers
        copy.chunkSizeMB = chunk
        if let mode {
            for index in copy.pairs.indices { copy.pairs[index].mode = mode }
        }
        model.savePairChanges(copy, onWarning: { pendingPairSave = $0 }, onSaved: { dismiss() })
    }
}
