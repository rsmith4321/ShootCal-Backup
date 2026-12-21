import AppKit
import DriveSyncCore
import SwiftUI

/// One folder in the tree: a folder pair's root ("") or any folder inside it.
struct FolderNode: Identifiable, Hashable {
    let pairID: UUID
    let path: String
    let name: String
    let macBytes: Int64
    var children: [FolderNode]?

    var id: String { pairID.uuidString + "/" + path }
}

enum FolderCheck { case on, off, mixed }

/// The backup's folders as an expandable table. Checkboxes choose what is backed up: a ticked
/// folder includes everything inside it, including folders added later. Changes are staged
/// until Save.
struct FolderTreeView: View {
    @Environment(AppModel.self) private var model
    let profile: Profile
    /// The folder pair's own actions (compare, mode, edit, recover, remove), shown on its top row.
    var pairMenu: (FolderPair) -> AnyView = { _ in AnyView(EmptyView()) }

    @State private var nodes: [FolderNode] = []
    @State private var sortOrder = [KeyPathComparator(\FolderNode.name, comparator: .localizedStandard)]
    /// Unsaved selections: pair → excluded folder paths (whole folder minus these).
    @State private var state = TreeState()
    @State private var selection = Set<String>()

    private var inventory: FolderSizeInventory? { model.folderSizeInventory(for: profile.id) }
    private var draft: [UUID: Set<String>] {
        get { state.draft }
        nonmutating set { state.draft = newValue }
    }
    private var pending: [UUID: PendingFolders] {
        get { state.pending }
        nonmutating set { state.pending = newValue }
    }

    private struct BuildKey: Equatable {
        var pairs: [UUID]
        var localMeasured: [UUID: Date]
        var driveMeasured: [UUID: Date]
        var rowCount: Int
        var sort: String
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if hasChanges { saveBar }
            Table(nodes, children: \.children, selection: $selection, sortOrder: $sortOrder) {
                TableColumn("Folder", value: \.name, comparator: .localizedStandard) { node in
                    LiveCell { nameCell(node) }
                }
                .width(min: 200, ideal: 320)
                TableColumn("On Mac", value: \.macBytes) { node in
                    LiveCell { macCell(node) }
                }
                .width(min: 80, ideal: 100, max: 130)
                TableColumn("") { node in
                    LiveCell { arrowCell(node) }
                }
                .width(28)
                TableColumn("On Google Drive") { node in
                    LiveCell { driveCell(node) }
                }
                .width(min: 90, ideal: 110, max: 140)
                TableColumn("Difference") { node in
                    LiveCell { statusCell(node) }
                }
                .width(min: 110, ideal: 150)
            }
            .contextMenu(forSelectionType: String.self) { ids in
                if let id = ids.first, let node = find(id), let pair = pair(node.pairID), node.path.isEmpty {
                    pairMenu(pair)
                } else if let id = ids.first, let node = find(id), let pair = pair(node.pairID) {
                    Button("Show in Finder") {
                        let path = node.path.isEmpty ? pair.source : pair.source + "/" + node.path
                        NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: path)
                    }
                    if !node.path.isEmpty, canToggle(node, pair: pair) {
                        Button(check(node, pair: pair) == .off ? "Include This Folder" : "Exclude This Folder") {
                            toggle(node, pair: pair)
                        }
                    }
                }
            }
            .frame(height: 420)
            footnote
        }
        .task(id: buildKey) { rebuild() }
        .task(id: profile.pairs.map(\.id)) { await watchPending() }
        .onChange(of: profile.pairs) { draft = [:] }
    }

    // MARK: Cells

    private func nameCell(_ node: FolderNode) -> some View {
        let pair = pair(node.pairID)
        let state = pair.map { check(node, pair: $0) } ?? .on
        return HStack(spacing: 6) {
            if let pair, !node.path.isEmpty {
                Button {
                    toggle(node, pair: pair)
                } label: {
                    Image(systemName: state == .on ? "checkmark.square.fill" : state == .mixed ? "minus.square.fill" : "square")
                        .foregroundStyle(state == .off ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tint))
                }
                .buttonStyle(.plain)
                .disabled(!canToggle(node, pair: pair))
                .help(canToggle(node, pair: pair) ? (state == .off ? "Back up this folder" : "Leave this folder out")
                                                  : "Its parent folder is left out")
                .accessibilityLabel("Back up \(node.name)")
                .accessibilityValue(state == .on ? "On" : state == .mixed ? "Partly" : "Off")
            }
            Image(systemName: node.path.isEmpty ? "externaldrive.fill" : "folder.fill")
                .iconTint(state == .off ? nil : .mac)
                .accessibilityHidden(true)
            Text(node.name)
                .lineLimit(1).truncationMode(.middle)
                .foregroundStyle(state == .off ? .secondary : .primary)
                .fontWeight(node.path.isEmpty ? .semibold : .regular)
                .layoutPriority(1)
            if let pair, node.path.isEmpty {
                pairSummary(pair)
                Spacer(minLength: 4)
                Menu {
                    pairMenu(pair)
                } label: {
                    Label("Folder Actions", systemImage: "ellipsis.circle").labelStyle(.iconOnly)
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("Compare, back up, change mode, edit, recover versions, or remove this folder")
            }
        }
        .help(node.path.isEmpty ? (pair.map { "\($0.source) → \($0.remote): \($0.destination)" } ?? node.name) : node.path)
    }

    /// Where the pair goes on Drive, and a badge when it mirrors instead of only adding.
    private func pairSummary(_ pair: FolderPair) -> some View {
        HStack(spacing: 5) {
            Image(systemName: pair.mode == .mirror ? "equal" : "arrow.right")
                .font(.caption.weight(.semibold))
                .accessibilityLabel(pair.mode == .mirror ? "mirrors to" : "uploads to")
            Image(systemName: "icloud.fill").iconTint(.drive).font(.caption)
                .accessibilityHidden(true)
            Text(pair.destination)
                .lineLimit(1).truncationMode(.middle)
            if pair.mode == .mirror {
                Text("Mirror")
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 5).padding(.vertical, 1)
                    .background(.quaternary, in: Capsule())
                    .help(pair.mode.explanation)
            }
        }
        .font(.callout)
        .foregroundStyle(.secondary)
    }

    private func macCell(_ node: FolderNode) -> some View {
        let sizes = sizes(node)
        let pair = pair(node.pairID)
        let shown = pair.map { includedBytes(node, pair: $0) } ?? sizes?.localBytes
        let measuringLocal = inventory?.measuringLocalPairIDs.contains(node.pairID) == true
        return Group {
            if let shown {
                Text(Format.bytes(shown))
                    .foregroundStyle(pair.map { check(node, pair: $0) } == .off ? .secondary : .primary)
                    .help(fileCount(sizes?.localFiles))
            } else {
                Text(measuringLocal ? "Measuring…" : "—").foregroundStyle(.secondary)
            }
        }
        .monospacedDigit()
    }

    private func driveCell(_ node: FolderNode) -> some View {
        let sizes = sizes(node)
        let bytes = pair(node.pairID).flatMap { driveBytes(node, pair: $0) } ?? sizes?.driveBytes
        let driveMeasured = inventory?.driveMeasuredAt(for: node.pairID) != nil
        let measuringDrive = inventory?.measuringDrivePairIDs.contains(node.pairID) == true
        return Group {
            if let bytes {
                Text(Format.bytes(bytes)).help(driveHelp(node, sizes: sizes))
            } else if measuringDrive, !driveMeasured {
                Text("Measuring…").foregroundStyle(.secondary)
            } else {
                Text("—").foregroundStyle(.secondary)
                    .help(driveMeasured ? "Not on Google Drive" : "Google Drive hasn't been measured yet.")
            }
        }
        .monospacedDigit()
    }

    private func driveHelp(_ node: FolderNode, sizes: FolderSizes?) -> String {
        if let pair = pair(node.pairID), currentLedger(pair) != nil { return "Mac size minus what is still waiting to upload" }
        return fileCount(sizes?.driveFiles)
    }

    /// What is on Drive now. During and after a backup, the Mac size minus what is still waiting
    /// to upload stays current as files arrive; otherwise the last Drive measurement.
    private func driveBytes(_ node: FolderNode, pair: FolderPair) -> Int64? {
        let measured = sizes(node)?.driveBytes
        guard let ledger = currentLedger(pair), check(node, pair: pair) != .off,
              let included = includedBytes(node, pair: pair) else { return measured }
        return max(0, included - ledger.left(in: node.path).bytes)
    }

    /// Bytes still to upload in a folder: from the backup's compare when there is one,
    /// otherwise the difference between the two measurements.
    private func bytesToGo(_ node: FolderNode, pair: FolderPair) -> Int64? {
        if let ledger = currentLedger(pair) { return ledger.left(in: node.path).bytes }
        guard let mac = includedBytes(node, pair: pair),
              let drive = sizes(node)?.driveBytes ?? (inventory?.driveMeasuredAt(for: pair.id) != nil ? 0 : nil)
        else { return nil }
        return max(0, mac - drive)
    }

    @ViewBuilder
    private func arrowCell(_ node: FolderNode) -> some View {
        if let pair = pair(node.pairID), check(node, pair: pair) != .off {
            if uploadingFolders(pair).contains(node.path) {
                FlowArrow().accessibilityLabel("Uploading")
            } else {
                let toGo = bytesToGo(node, pair: pair)
                Image(systemName: "arrow.right")
                    .foregroundStyle(toGo.map { $0 > 0 } == true ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tertiary))
                    .accessibilityHidden(true)
            }
        }
    }

    @ViewBuilder
    private func statusCell(_ node: FolderNode) -> some View {
        if let pair = pair(node.pairID) {
            let status = status(node, pair: pair)
            if let status {
                Label {
                    Text(status.text).lineLimit(1)
                } icon: {
                    Image(systemName: status.symbol).iconTint(status.tone)
                }
                .foregroundStyle(.secondary)
                .help(status.help ?? status.text)
            }
        }
    }

    private struct Status {
        let text: String
        let symbol: String
        let tone: IconTone?
        var help: String?
    }

    private func status(_ node: FolderNode, pair: FolderPair) -> Status? {
        if check(node, pair: pair) == .off {
            return Status(text: "Not included", symbol: "minus.circle", tone: nil)
        }
        let uploading = uploadingFolders(pair).contains(node.path)
        if let ledger = currentLedger(pair) {
            let left = ledger.left(in: node.path)
            let asOf = "Counted from the backup's compare on \(ledger.comparedAt.formatted(date: .abbreviated, time: .shortened)); goes down as files upload."
            if left.files > 0 {
                return Status(text: "\(Format.bytes(left.bytes)) to go",
                              symbol: uploading ? "arrow.up.circle.fill" : "clock", tone: uploading ? .mac : .change,
                              help: "\(left.files.formatted()) \(left.files == 1 ? "file" : "files") to go. " + asOf)
            }
            return Status(text: "Backed up", symbol: "checkmark.circle.fill", tone: .drive, help: asOf)
        }
        // No compare recorded yet: compare the two measurements.
        guard let mac = includedBytes(node, pair: pair), inventory?.driveMeasuredAt(for: pair.id) != nil else { return nil }
        let sizes = sizes(node)
        let drive = sizes?.driveBytes ?? 0
        let macFiles = sizes?.localFiles ?? 0
        let driveFiles = sizes?.driveFiles ?? 0
        let help = "From the last size measurements. The next backup's compare gives an exact count."
        if mac > drive {
            var detail = ""
            if check(node, pair: pair) == .on, macFiles > driveFiles { detail = "About \((macFiles - driveFiles).formatted()) files to go. " }
            return Status(text: "\(Format.bytes(mac - drive)) to go", symbol: uploading ? "arrow.up.circle.fill" : "clock",
                          tone: uploading ? .mac : .change, help: detail + help)
        }
        if drive > mac, check(node, pair: pair) == .on, drive - mac > max(mac / 100, 1_000_000) {
            return Status(text: "Matches · \(Format.bytes(drive - mac)) more on Drive", symbol: "checkmark.circle.fill", tone: .drive,
                          help: "Drive also has files that aren't on this Mac (Update mode keeps them).")
        }
        return Status(text: "Matches", symbol: "checkmark.circle.fill", tone: .drive, help: help)
    }

    /// The backup's own count of what is left, unless Google Drive was measured after it last changed.
    private func currentLedger(_ pair: FolderPair) -> PendingFolders? {
        guard let ledger = pending[pair.id] else { return nil }
        if let refreshed = inventory?.driveMeasuredAt(for: pair.id), refreshed > ledger.updatedAt { return nil }
        return ledger
    }

    private func uploadingFolders(_ pair: FolderPair) -> Set<String> {
        guard let live = model.liveReport(for: profile.id),
              let report = live.pairs.first(where: { $0.id == pair.id }) else { return [] }
        // The same conditions as currentUploads, without its per-file path work.
        let progress = report.progress
        let active = report.state == .running && progress?.paused == false && progress?.googleDriveLimit?.retrying != true
        let current = active ? progress?.current ?? [] : []
        if let cached = state.uploading[pair.id], cached.current == current { return cached.folders }
        var folders = Set<String>()
        for file in report.currentUploads {
            var path = ""
            folders.insert("")
            for part in PathScalars.split(file.name).dropLast() {
                path = path.isEmpty ? part : path + "/" + part
                folders.insert(path)
            }
        }
        state.uploading[pair.id] = (current, folders)
        return folders
    }

    private func fileCount(_ files: Int64?) -> String {
        files.map { "\($0.formatted()) \($0 == 1 ? "file" : "files")" } ?? ""
    }

    // MARK: Save bar and footnote

    private var saveBar: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: "checklist").iconTint(.change).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text("Folder selection changed").font(.callout.weight(.semibold))
                Text(changeSummary).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button("Revert") { draft = [:] }
            Button("Save") { save() }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut("s")
        }
        .padding(10)
        .background(.background.tertiary, in: RoundedRectangle(cornerRadius: 8))
    }

    private var changeSummary: String {
        let before = model.selectedLocalBytes(for: profile)
        let after = selectedBytes(for: editedProfile)
        var text = "New folders inside ticked folders are backed up automatically."
        if let before, let after {
            text = "\(Format.bytes(after)) selected (was \(Format.bytes(before))). " + text
        }
        return text
    }

    private var footnote: some View {
        let localDate = inventory?.localMeasuredAt ?? inventory?.localMeasuredAtByPair.values.max()
        let driveDate = inventory?.refreshedAt ?? inventory?.driveMeasuredAtByPair.values.max()
        return HStack(spacing: 4) {
            if let measured = localDate {
                Text("Mac sizes \(measured.formatted(date: .abbreviated, time: .shortened))")
            }
            if let refreshed = driveDate {
                Text("· Drive sizes \(refreshed.formatted(date: .abbreviated, time: .shortened))")
            } else {
                Text("· Choose Refresh Sizes to measure Google Drive")
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }

    // MARK: Selection

    private func pair(_ id: UUID) -> FolderPair? { profile.pairs.first { $0.id == id } }

    /// The pair as it would be saved: whole folder minus the drafted exclusions.
    private func effective(_ pair: FolderPair) -> FolderPair {
        guard let excludes = draft[pair.id] else { return pair }
        var copy = pair
        copy.includeSubfolders = []
        copy.excludedSubfolders = excludes.sorted()
        return copy
    }

    private var editedProfile: Profile {
        var copy = profile
        copy.pairs = copy.pairs.map(effective)
        return copy
    }

    private var hasChanges: Bool {
        profile.pairs.contains { pair in
            guard let excludes = draft[pair.id] else { return false }
            return !pair.includeSubfolders.isEmpty || excludes != Set(pair.excludedSubfolders)
        }
    }

    /// A pick list of top-level folders becomes "everything except the unpicked ones", so
    /// folders added later are included.
    private func startingExcludes(_ pair: FolderPair) -> Set<String> {
        var excludes = Set(pair.excludedSubfolders)
        guard !pair.includeSubfolders.isEmpty else { return excludes }
        let picked = Set(pair.includeSubfolders)
        for path in (inventory?.rows[pair.id] ?? [:]).keys where !path.isEmpty && !PathScalars.containsSlash(path) && !picked.contains(path) {
            excludes.insert(path)
        }
        return excludes
    }

    func check(_ node: FolderNode, pair: FolderPair) -> FolderCheck {
        let pair = effective(pair)
        if node.path.isEmpty {
            return pair.includeSubfolders.isEmpty && pair.excludedSubfolders.isEmpty ? .on : .mixed
        }
        guard FolderSelection.isIncluded(node.path, in: pair) else { return .off }
        return pair.excludedSubfolders.contains { PathScalars.isStrictDescendant($0, of: node.path) } ? .mixed : .on
    }

    private func canToggle(_ node: FolderNode, pair: FolderPair) -> Bool {
        guard !node.path.isEmpty, inventory?.rows[pair.id] != nil,
              pair.includeSubfolders.isEmpty || (inventory?.localMeasuredAt(for: pair.id) != nil && inventory?.isRefreshing == false),
              !Self.hasEncodedName(node.path) else { return false }
        // A folder inside a left-out folder stays out; tick the parent instead.
        let excludes = draft[pair.id] ?? startingExcludes(pair)
        return !excludes.contains { PathScalars.isStrictDescendant(node.path, of: $0) }
    }

    private func toggle(_ node: FolderNode, pair: FolderPair) {
        guard canToggle(node, pair: pair) else { return }
        var excludes = draft[pair.id] ?? startingExcludes(pair)
        let turningOn = check(node, pair: pair) != .on
        excludes = excludes.filter { !PathScalars.isStrictDescendant($0, of: node.path) }
        if turningOn { excludes.remove(node.path) } else { excludes.insert(node.path) }
        draft[pair.id] = excludes
    }

    private func save() {
        model.savePairChanges(editedProfile, onSaved: { draft = [:] })
    }

    /// rclone shows characters macOS allows but Drive doesn't with lookalikes; those paths
    /// wouldn't match an exclusion rule, so they can't be toggled here.
    static func hasEncodedName(_ path: String) -> Bool {
        path.unicodeScalars.contains { (0x2400...0x243F).contains($0.value) || (0xFF01...0xFF5E).contains($0.value) }
    }

    // MARK: Sizes

    private func sizes(_ node: FolderNode) -> FolderSizes? { inventory?.rows[node.pairID]?[node.path] }

    private func includedBytes(_ node: FolderNode, pair: FolderPair) -> Int64? {
        let rows = inventory?.rows[pair.id] ?? [:]
        let pair = effective(pair)
        if node.path.isEmpty { return FolderSelection.selected(pair, rows: rows) { $0.localBytes } }
        guard let full = rows[node.path]?.localBytes else { return nil }
        guard FolderSelection.isIncluded(node.path, in: pair) else { return full }
        let inside = pair.excludedSubfolders.filter { PathScalars.isStrictDescendant($0, of: node.path) }
        let topmost = inside.filter { path in !inside.contains { PathScalars.isStrictDescendant(path, of: $0) } }
        return max(0, full - topmost.reduce(0) { $0 + (rows[$1]?.localBytes ?? 0) })
    }

    private func selectedBytes(for profile: Profile) -> Int64? {
        var total: Int64 = 0
        for pair in profile.pairs {
            guard let bytes = FolderSelection.selected(pair, rows: inventory?.rows[pair.id] ?? [:], value: { $0.localBytes })
            else { return nil }
            total += bytes
        }
        return total
    }

    // MARK: Building

    private var buildKey: BuildKey {
        BuildKey(pairs: profile.pairs.map(\.id),
                 localMeasured: inventory?.localMeasuredAtByPair ?? [:],
                 driveMeasured: inventory?.driveMeasuredAtByPair ?? [:],
                 rowCount: inventory?.rows.values.reduce(0) { $0 + $1.count } ?? 0,
                 sort: sortOrder.map { "\($0.keyPath)\($0.order == .forward)" }.joined())
    }

    private func rebuild() {
        nodes = profile.pairs.map { pair in
            let rows = inventory?.rows[pair.id] ?? [:]
            var children: [String: [String]] = [:]
            for path in rows.keys where !path.isEmpty {
                let parent = PathScalars.parent(of: path)
                children[parent, default: []].append(path)
            }
            func build(_ path: String, name: String) -> FolderNode {
                let kids = (children[path] ?? []).map { child in
                    build(child, name: PathScalars.lastComponent(of: child) ?? child)
                }
                return FolderNode(pairID: pair.id, path: path, name: name, macBytes: rows[path]?.localBytes ?? 0,
                                  children: kids.isEmpty ? nil : kids.sorted(using: sortOrder))
            }
            return build("", name: pair.displayName)
        }
    }

    private func find(_ id: String) -> FolderNode? {
        func search(_ list: [FolderNode]) -> FolderNode? {
            for node in list {
                if node.id == id { return node }
                if let found = node.children.flatMap(search) { return found }
            }
            return nil
        }
        return search(nodes)
    }

    /// Reread each pair's "left to upload" list when the backup saves it.
    private func watchPending() async {
        var seen: [UUID: Date] = [:]
        while !Task.isCancelled {
            for pair in profile.pairs {
                let modified = PendingFolders.modified(pair.id)
                guard modified != seen[pair.id] else { continue }
                seen[pair.id] = modified
                let id = pair.id
                let loaded = await Task.detached(priority: .utility) { PendingFolders.load(id) }.value
                pending[pair.id] = loaded
            }
            try? await Task.sleep(for: .seconds(5))
        }
    }
}

/// Chevrons that light up left to right while files are being sent into a folder.
struct FlowArrow: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if reduceMotion {
            Image(systemName: "arrow.right").foregroundStyle(.tint)
        } else {
            TimelineView(.animation(minimumInterval: 1.0 / 20)) { context in
                let time = context.date.timeIntervalSinceReferenceDate
                HStack(spacing: -4) {
                    ForEach(0..<3, id: \.self) { index in
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.bold))
                            .opacity(Self.opacity(time: time, index: index))
                    }
                }
                .foregroundStyle(.tint)
            }
        }
    }

    static func opacity(time: Double, index: Int) -> Double {
        var phase = (time * 1.4 - Double(index) * 0.22).truncatingRemainder(dividingBy: 1)
        if phase < 0 { phase += 1 }
        return 0.2 + 0.8 * max(0, sin(phase * .pi))
    }
}

/// Selection edits and the backup's "left to upload" counts, kept in an observable object so
/// each table cell redraws when they change.
@Observable
final class TreeState {
    var draft: [UUID: Set<String>] = [:]
    var pending: [UUID: PendingFolders] = [:]
    /// Folders with an upload in progress, per pair, for the transfer list they came from.
    /// Every row asks twice a second during a backup; work it out once per change.
    var uploading: [UUID: (current: [CurrentFile], folders: Set<String>)] = [:]
}

/// Evaluates a table cell in its own view, so the cell tracks the live data it reads (uploads in
/// progress, sizes, counts) and redraws when that changes. Table otherwise redraws a row only
/// when the row's value changes.
struct LiveCell<Content: View>: View {
    @ViewBuilder let content: () -> Content
    var body: some View { content() }
}
