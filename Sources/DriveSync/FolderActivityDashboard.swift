import DriveSyncCore
import SwiftUI

struct FolderActivityDashboard: View {
    @Environment(AppModel.self) private var model
    let profile: Profile
    var pairMenu: (FolderPair) -> AnyView = { _ in AnyView(EmptyView()) }
    /// Adds another folder to this backup. Nil hides the button (no Google account yet).
    var addFolder: (() -> Void)?

    private var inventory: FolderSizeInventory? { model.folderSizeInventory(for: profile.id) }

    @State private var showFolders = true

    var body: some View {
        let live = model.liveReport(for: profile.id)
        let active = live?.pairs
            .filter { $0.state == .running }
            .flatMap { pair in pair.currentUploads.map { (pair: pair, file: $0) } }
            // Keep rows in a steady order as files come and go.
            .sorted { $0.file.name.localizedStandardCompare($1.file.name) == .orderedAscending } ?? []
        VStack(alignment: .leading, spacing: 14) {
            if !active.isEmpty {
                uploads(active, finished: recentUploads(live))
                Divider()
            }
            DisclosureGroup(isExpanded: $showFolders) {
                VStack(alignment: .leading, spacing: 8) {
                    if inventory?.isRefreshing == true {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text(inventory?.progressMessage ?? "Measuring folder sizes…")
                        }
                        .font(.caption).foregroundStyle(.secondary)
                        .accessibilityElement(children: .combine)
                    }
                    if let error = inventory?.error {
                        Label {
                            Text(error).textSelection(.enabled)
                        } icon: {
                            Image(systemName: "exclamationmark.triangle").iconTint(.warning)
                        }
                        .font(.caption).foregroundStyle(.secondary)
                    }
                    FolderTreeView(profile: profile, pairMenu: pairMenu)
                }
                .padding(.top, 8)
            } label: {
                HStack(alignment: .firstTextBaseline) {
                    Text("Folders").font(.headline)
                    Text(folderSummary).foregroundStyle(.secondary).monospacedDigit()
                    Spacer()
                    if let addFolder {
                        Button(action: addFolder) {
                            Label("Add Folder…", systemImage: "plus")
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .help("Back up another folder in this backup, on the same schedule")
                    }
                    sizeActions
                }
            }
        }
        .padding(16)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 10))
        .task(id: profile.pairs) {
            model.measureLocalSizeIfNeeded(for: profile)
        }
        .task(id: driveMeasureKey) {
            // After the Mac side, measure Drive so the two columns line up.
            model.measureDriveIfNeeded(for: profile)
        }
    }

    private var driveMeasureKey: String {
        let dates = profile.pairs
            .map { "\($0.id.uuidString):\(inventory?.localMeasuredAtByPair[$0.id]?.timeIntervalSince1970 ?? 0)" }
            .joined(separator: ",")
        return "\(dates)|\(inventory?.isRefreshing == true)"
    }

    private var folderSummary: String {
        guard let bytes = model.selectedLocalBytes(for: profile) else {
            return inventory?.isRefreshing == true ? "Measuring…" : ""
        }
        return "\(byteLabel(bytes)) selected on this Mac"
    }

    private func byteLabel(_ bytes: Int64) -> String { bytes == 0 ? "0 B" : Format.bytes(bytes) }

    @ViewBuilder
    private var sizeActions: some View {
        if inventory?.isRefreshing == true {
            Button("Cancel Size Refresh") { model.cancelFolderSizes(for: profile.id) }
                .controlSize(.small)
        } else {
            Button("Refresh Sizes") { model.refreshFolderSizes(for: profile) }
                .controlSize(.small)
                .help("Measure every selected folder on this Mac and on Google Drive. Large backups take a few minutes.")
        }
    }

    static let uploadRows = 10
    /// With many uploads at once, list this many and count the rest.
    static let shownUploads = 5

    /// Always ten rows: files being sent right now (up to five, then “and N more”), then the
    /// files that just finished, ticked. A fixed height keeps the page from jumping as files
    /// start and finish.
    private func uploads(_ active: [(pair: PairReport, file: CurrentFile)], finished: [RecentUpload]) -> some View {
        let overflow = active.count > Self.shownUploads + 1
        let shown = overflow ? Array(active.prefix(Self.shownUploads)) : active
        let hidden = active.count - shown.count
        let moreRow = hidden > 0 ? 1 : 0
        let used = shown.count + moreRow
        let done = Array(finished.prefix(max(0, Self.uploadRows - used)))
        return VStack(alignment: .leading, spacing: 6) {
            Text(active.count == 1 ? "Sending 1 file" : "Sending \(active.count) files at once")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .accessibilityAddTraits(.isHeader)
            ForEach(0..<max(Self.uploadRows, used), id: \.self) { slot in
                if slot < shown.count {
                    HStack(spacing: 8) {
                        uploadIcon("arrow.up.circle.fill", tone: .mac, label: "Uploading")
                        uploadRow(shown[slot])
                    }
                } else if slot < used {
                    HStack(spacing: 8) {
                        uploadIcon("ellipsis.circle", tone: .mac, label: "")
                        Text("and \(hidden) more uploading").foregroundStyle(.secondary)
                    }
                } else if slot - used < done.count {
                    finishedRow(done[slot - used])
                } else {
                    HStack(spacing: 8) {
                        uploadIcon("arrow.up.circle", tone: .mac, label: "")
                        Text(" ")
                    }
                    .hidden()
                    .accessibilityHidden(true)
                }
            }
        }
        .font(.callout)
    }

    private func finishedRow(_ upload: RecentUpload) -> some View {
        HStack(spacing: 8) {
            uploadIcon("checkmark.circle.fill", tone: .drive, label: "Uploaded")
            transferName(upload.relativePath, pair: profile.pairs.first { $0.id == upload.pairID }?.displayName)
            Spacer()
            Group {
                if let size = upload.size { Text("Sent · \(byteLabel(size))") } else { Text("Sent") }
            }
            .monospacedDigit()
        }
        .foregroundStyle(.secondary)
    }

    /// Files this backup finished most recently, newest first.
    private func recentUploads(_ live: RunReport?) -> [RecentUpload] {
        var seen = Set<UUID>()
        return (live?.recentUploads ?? []).filter { seen.insert($0.id).inserted }
    }

    private func uploadIcon(_ symbol: String, tone: IconTone, label: String) -> some View {
        Image(systemName: symbol).iconTint(tone).frame(width: 16).accessibilityLabel(label)
    }

    private func uploadRow(_ item: (pair: PairReport, file: CurrentFile)) -> some View {
        HStack {
            transferName(item.file.name, pair: item.pair.name)
            Spacer()
            if item.file.size > 0 {
                // Small files go up in one piece and then wait for Google to confirm them.
                Text(item.file.percentage >= 100 ? "Confirming · \(byteLabel(item.file.size))"
                                                 : "\(item.file.percentage)% of \(byteLabel(item.file.size))")
                    .monospacedDigit().foregroundStyle(.secondary)
                    .help(item.file.percentage >= 100 ? "Sent; waiting for Google Drive to confirm the upload." : "")
            }
        }
    }

    private func transferName(_ path: String, pair: String?) -> some View {
        let label = if profile.pairs.count > 1, let pair { "\(pair) · \(path)" } else { path }
        return Text(label).lineLimit(1).truncationMode(.middle).help(label)
    }
}

