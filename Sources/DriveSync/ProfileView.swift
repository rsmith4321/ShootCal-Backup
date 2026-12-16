import AppKit
import DriveSyncCore
import SwiftUI

struct ProfileView: View {
    @Environment(AppModel.self) private var model
    let profile: Profile

    @State private var editingPair: FolderPair?
    @State private var selectedPair: UUID?
    @State private var showSchedule = false
    @State private var mirrorReview: MirrorReview?
    @State private var confirmMirror: FolderPair?
    @State private var recoveryPair: FolderPair?

    var body: some View {
        Group {
            if let pair = model.comparisonPair(for: profile) {
                comparisonPage(for: pair)
                    .navigationTitle("Compare")
                    .navigationSubtitle(profile.name)
            } else {
                backupPage
                    .navigationTitle(Binding(get: { profile.name }, set: { model.rename(profile, to: $0) }))
                    .navigationSubtitle(profile.pairs.isEmpty ? scheduleSummary : "\(scheduleSummary) · \(modeSummary)")
                    .toolbar { toolbar }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .onAppear {
            if selectedPair == nil { selectedPair = profile.pairs.first?.id }
        }
        .sheet(item: $editingPair) { pair in
            PairEditor(profile: profile, pair: pair)
        }
        .sheet(isPresented: $showSchedule) {
            ScheduleEditor(profile: profile)
        }
        .confirmationDialog("Use Mirror for “\(confirmMirror?.displayName ?? "")”?",
                            isPresented: Binding(get: { confirmMirror != nil }, set: { if !$0 { confirmMirror = nil } })) {
            Button("Use Mirror") {
                if let pair = confirmMirror { setMode(.mirror, for: pair) }
            }
        } message: {
            Text(SyncMode.mirror.explanation)
        }
        .sheet(item: $mirrorReview) { review in
            MirrorReviewSheet(review: review) {
                model.startReviewedMirror(profile, pair: review.pair, result: review.result)
            }
        }
        .sheet(item: $recoveryPair) { pair in
            VersionsView(pair: pair)
                .onDisappear { model.cancelCompare(pair.id) }
        }
    }

    private var backupPage: some View {
        VStack(spacing: 0) {
            if profile.pairs.isEmpty {
                emptyState
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        let hasStatusCard = model.liveReport(for: profile.id) != nil || model.lastFinishedReport(for: profile.id) != nil
                        if let live = model.liveReport(for: profile.id) {
                            LiveProgressCard(report: live)
                                .padding([.horizontal, .top], 16)
                        } else if let previous = model.lastFinishedReport(for: profile.id) {
                            LastTransferSummaryCard(report: previous)
                                .padding([.horizontal, .top], 16)
                        }
                        ScheduledBackupCard(profile: profile)
                            .padding(.horizontal, 16)
                            .padding(.top, hasStatusCard ? 0 : 16)
                        FolderActivityDashboard(profile: profile, pairMenu: { AnyView(pairMenu($0)) },
                                                addFolder: model.connections.isEmpty ? nil : { editingPair = newPair() })
                            .padding(.horizontal, 16)
                    }
                    .padding(.bottom, 16)
                }
            }
        }
    }

    private func backButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: "chevron.left")
                .lineLimit(1)
        }
        .buttonStyle(.borderless)
    }

    private func requestMode(_ mode: SyncMode, for pair: FolderPair) {
        guard mode != pair.mode else { return }
        if mode == .mirror { confirmMirror = pair } else { setMode(.update, for: pair) }
    }

    private func setMode(_ mode: SyncMode, for pair: FolderPair) {
        var copy = profile
        guard let index = copy.pairs.firstIndex(where: { $0.id == pair.id }) else { return }
        copy.pairs[index].mode = mode
        model.savePairChanges(copy)
    }

    /// This backup's run while it's going.
    private var activeRun: RunReport? {
        guard let live = model.liveReport(for: profile.id), live.state.isActive else { return nil }
        return live
    }

    /// While this backup runs, the greyed button says what it's doing instead of looking broken.
    private var backUpTitle: String {
        guard let run = activeRun else { return "Back Up Now" }
        return run.uploadComparisonComplete == false ? "Comparing Folders…" : "Backing Up…"
    }

    private var backUpHelp: String {
        if let run = activeRun {
            return run.uploadComparisonComplete == false
                ? "This backup has started. It's comparing your folders with Google Drive first, and uploads start on their own when that's done."
                : "This backup is running. Use Pause or Stop to control it."
        }
        if model.isRunning { return "Another backup is running. You can start this one when it finishes." }
        let modes = Set(profile.pairs.map(\.mode))
        if modes == [.update] { return "Upload new files and changes from the Mac. Keep Drive-only files and newer Drive copies." }
        if modes == [.mirror] { return "Apply Mac changes to Drive and move files that aren't on the Mac to Google Drive's Trash." }
        return "Run each folder now in its own mode (Update or Mirror)."
    }

    private var modeSummary: String {
        let modes = Set(profile.pairs.map(\.mode))
        return modes.count == 1 ? modes.first!.label : "Update and Mirror"
    }

    private var scheduleSummary: String {
        guard profile.schedule.enabled else { return "Runs when you start it" }
        let window = profile.schedule.windowHours.map { "up to \(Int($0)) hours" } ?? "until done"
        return "Nightly at \(profile.schedule.timeText), \(window)"
    }

    private var emptyState: some View {
        ContentUnavailableView {
            Label("Add a Folder", systemImage: "folder.badge.plus")
        } description: {
            Text(model.profiles.count > 1
                 ? "Choose a folder on your Mac and a backup folder in Google Drive. Each backup has its own schedule and settings. To back up another folder on an existing backup's schedule, add it to that backup instead."
                 : "Choose a folder on your Mac and a backup folder in Google Drive. Start with Update to upload changes and keep existing Drive files.")
        } actions: {
            if model.connections.isEmpty {
                Button("Connect Google Drive…") { model.selection = .connections }
                    .buttonStyle(.borderedProminent)
            } else {
                Button("Add Folder…") { editingPair = newPair() }
                    .buttonStyle(.borderedProminent)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            Button {
                editingPair = newPair()
            } label: {
                Label("Add Folder", systemImage: "folder.badge.plus")
                    .labelStyle(.titleAndIcon)
            }
            .help(model.connections.isEmpty ? "Connect Google Drive first" : "Back up another folder in this backup, on the same schedule")
            .disabled(model.connections.isEmpty)

            Button {
                showSchedule = true
            } label: {
                Label("Options", systemImage: "slider.horizontal.3")
                    .labelStyle(.titleAndIcon)
            }
            .help("Update or Mirror, uploads at a time, and other options for this backup.")

            Button {
                model.openComparison(profile, pairID: selectedPair, compareAll: true)
            } label: {
                Label("Compare", systemImage: "arrow.left.arrow.right.square")
                    .labelStyle(.titleAndIcon)
            }
            .help("Open the preview for this backup and compare any folder without results")
            .disabled(profile.pairs.isEmpty || (model.isRunning && !profile.pairs.contains { model.compares[$0.id] != nil }))

            Button {
                model.start(profile)
            } label: {
                Label(backUpTitle, systemImage: "icloud.and.arrow.up")
                    .labelStyle(.titleAndIcon)
            }
            .help(backUpHelp)
            .disabled(profile.pairs.isEmpty || model.isRunning)

            Menu {
                Button("Add Folder…") { editingPair = newPair() }
                    .disabled(model.connections.isEmpty)
                Divider()
                Button("Delete Backup…", role: .destructive) { model.confirmDelete = profile }
            } label: {
                Label("More", systemImage: "ellipsis.circle")
            }
            .help("More actions")
        }
    }

    /// A new folder starts on the same Google account as the backup's other folders.
    private func newPair() -> FolderPair {
        let remote = profile.pairs.last.map(\.remote).flatMap { name in model.connections.first { $0.name == name }?.name }
        return FolderPair(remote: remote ?? model.connections.first?.name ?? "")
    }

    // MARK: Pairs

    @ViewBuilder
    private func pairMenu(_ pair: FolderPair) -> some View {
        Button(model.compares[pair.id] == nil ? "Compare" : "View Comparison") {
            selectedPair = pair.id
            model.openComparison(profile, pairID: pair.id)
        }
        .disabled(model.isRunning && model.compares[pair.id] == nil)
        Button("Back Up This Folder Now") { model.start(profile, onlyPair: pair.id) }
            .disabled(model.isRunning)
        Picker("Mode", selection: Binding(get: { pair.mode }, set: { requestMode($0, for: pair) })) {
            ForEach(SyncMode.allCases, id: \.self) { Text($0.label).tag($0) }
        }
        Divider()
        Button("Recover Versions…") { recoveryPair = pair }
            .disabled(model.isRunning)
        Button("Edit…") { editingPair = pair }
        Button("Show in Finder") { NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: pair.source) }
        Divider()
        Button("Remove from Backup", role: .destructive) {
            var copy = profile
            copy.pairs.removeAll { $0.id == pair.id }
            model.savePairChanges(copy)
        }
    }

    // MARK: Compare

    private func comparisonPage(for pair: FolderPair) -> some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    backButton("Back to \(profile.name)") { model.openProfile(profile.id) }
                    Spacer()
                    if profile.pairs.count > 1 {
                        Button("Compare All Again") { model.compareAll(profile) }
                            .disabled(model.isRunning || model.isComparing(profile))
                    }
                }
                HStack(alignment: .center) {
                    if profile.pairs.count > 1 {
                        Picker("Folder", selection: Binding(
                            get: { pair.id },
                            set: { next in
                                selectedPair = next
                                model.openComparison(profile, pairID: next)
                            }
                        )) {
                            ForEach(profile.pairs) { candidate in
                                Text(candidate.displayName).tag(candidate.id)
                            }
                        }
                        .fixedSize(horizontal: true, vertical: false)
                    } else {
                        Text(pair.displayName)
                            .font(.headline)
                            .lineLimit(1)
                    }
                    Spacer()
                    if case .done(let result) = model.compares[pair.id] {
                        let planned = result.tallies.upload
                        VStack(alignment: .trailing, spacing: 2) {
                            Text("Planned Upload")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Text("\(Format.bytes(planned.bytes)) · \(Format.count(planned.files)) \(planned.files == 1 ? "file" : "files")")
                                .font(.title3.weight(.semibold))
                                .monospacedDigit()
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
            }
            .padding(16)
            Divider()
            compareArea(for: pair)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    @ViewBuilder
    private func compareArea(for pair: FolderPair) -> some View {
        switch model.compares[pair.id] {
        case .none:
            ContentUnavailableView {
                Label("Compare “\(pair.displayName)”", systemImage: "arrow.left.arrow.right.square")
            } description: {
                Text("See what's new, changed, the same, and only on Drive before anything uploads.")
            } actions: {
                Button("Compare") { model.compare(pair, in: profile) }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.isRunning)
            }
        case .running(let progress):
            VStack(spacing: 12) {
                ProgressView()
                    .controlSize(.large)
                Text("Comparing “\(pair.displayName)”…")
                    .font(.headline)
                if let limit = progress.googleDriveLimit, limit.retrying {
                    Label(limit.description, systemImage: "clock.badge.exclamationmark")
                        .foregroundStyle(.orange)
                }
                Text("Listed \(Format.count(progress.listed)) items · checked \(Format.count(progress.checks))")
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .contentTransition(.numericText())
                Button("Stop Comparison") { model.cancelCompare(pair.id) }
            }
        case .failed(let message):
            ContentUnavailableView {
                Label("Compare Didn't Finish", systemImage: "exclamationmark.triangle")
            } description: {
                Text(message)
            } actions: {
                Button("Try Again") { model.compare(pair, in: profile) }
            }
        case .done(let result):
            CompareView(pair: pair, result: result,
                        onMirror: {
                            if result.removals.isEmpty {
                                model.startReviewedMirror(profile, pair: pair, result: result)
                            } else {
                                mirrorReview = MirrorReview(pair: pair, result: result)
                            }
                        },
                        onUpdate: { model.start(profile, onlyPair: pair.id) },
                        onCompare: { model.compare(pair, in: profile) },
                        onRecover: { recoveryPair = pair },
                        onExclude: { model.excludeFromCompare($0, pair: pair, profileID: profile.id) },
                        running: model.isRunning)
                .id(pair.id)
        }
    }
}

/// An icon on a tinted rounded tile, like the endpoints in System Settings.
struct IconTile: View {
    let symbol: String
    let tone: IconTone
    var size: CGFloat = 30

    @Environment(\.backgroundProminence) private var background
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        let glyph = Image(systemName: symbol)
            .font(.system(size: size * 0.5, weight: .semibold))
            .frame(width: size, height: size)
            .accessibilityHidden(true)
        if isEnabled, background == .standard {
            glyph.foregroundStyle(.white)
                .background(tone.tileColor, in: RoundedRectangle(cornerRadius: size * 0.24))
        } else {
            glyph
        }
    }
}
