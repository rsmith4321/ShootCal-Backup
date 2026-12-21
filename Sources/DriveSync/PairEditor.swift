import AppKit
import DriveSyncCore
import SwiftUI
import UniformTypeIdentifiers

struct PairEditor: View {
    @State private var pendingPairSave: PairSettingsSaveWarning?
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let profile: Profile
    @State var pair: FolderPair

    @State private var filtersText = ""
    @State private var fileTypeInput = ""
    @State private var fileTypeError: String?
    @State private var browsing = false
    @State private var dropTargeted = false

    /// The Mac folder when the sheet opened.
    private let savedSource: String

    init(profile: Profile, pair: FolderPair) {
        self.profile = profile
        savedSource = pair.source
        _pair = State(initialValue: pair)
    }

    var isNew: Bool { !profile.pairs.contains { $0.id == pair.id } }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            Form {
                Section("Folders") {
                    LabeledContent("On this Mac") {
                        HStack {
                            Text(pair.source.isEmpty ? "No folder chosen" : (pair.source as NSString).abbreviatingWithTildeInPath)
                                .foregroundStyle(pair.source.isEmpty ? .secondary : .primary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Button(pair.source.isEmpty ? "Choose…" : "Change…") { chooseFolder() }
                        }
                    }
                    if let sourceConflict {
                        Label {
                            Text(sourceConflict).fixedSize(horizontal: false, vertical: true)
                        } icon: {
                            Image(systemName: "exclamationmark.triangle.fill").iconTint(.warning)
                        }
                        .font(.callout)
                    }
                    Picker("Google account", selection: $pair.remote) {
                        ForEach(model.connections) { c in Text(c.name).tag(c.name) }
                    }
                    LabeledContent("Folder in Drive") {
                        HStack {
                            TextField("Folder in Drive", text: $pair.destination, prompt: Text("Backups/Photos"))
                                .labelsHidden()
                            Button("Browse…") { browsing = true }
                                .disabled(pair.remote.isEmpty)
                        }
                    }
                    TextField("Name", text: $pair.name,
                              prompt: Text(pair.source.isEmpty ? "Photos" : URL(fileURLWithPath: pair.source).lastPathComponent))
                }

                Section {
                    Picker("Mode", selection: $pair.mode) {
                        ForEach(SyncMode.allCases, id: \.self) { Text($0.label).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    Label {
                        Text(pair.mode.explanation)
                            .fixedSize(horizontal: false, vertical: true)
                    } icon: {
                        Image(systemName: pair.mode == .mirror ? "exclamationmark.triangle.fill" : "checkmark.shield.fill")
                            .iconTint(pair.mode == .mirror ? .warning : .drive)
                    }
                    .font(.callout)
                } header: {
                    Text("Sync Mode")
                }

                Section {
                    LabeledContent("Scope") {
                        Text(scopeSummary)
                    }
                } header: {
                    Text("Folders to Back Up")
                } footer: {
                    Text(isNew
                         ? "The whole folder is backed up. After adding it, untick folders to leave out in the Folders list on the backup page."
                         : "Tick and untick folders in the Folders list on the backup page. New folders inside ticked folders are backed up automatically.")
                        .foregroundStyle(.secondary)
                }

                Section {
                    exclusionToggle(.developmentCaches, title: "Development caches",
                                    detail: "Skip generated folders such as node_modules, .build, and DerivedData.")
                    exclusionToggle(.lightroomCaches, title: "Lightroom previews and Camera Raw cache",
                                    detail: "Skip standard and Smart Previews and Camera Raw cache. Lightroom needs your original photos to rebuild previews.")
                    exclusionToggle(.temporaryFiles, title: "Temporary files",
                                    detail: "Skip files ending in .tmp or .temp.")
                } header: {
                    Text("Exclusion Presets")
                }

                Section {
                    HStack(spacing: 8) {
                        TextField("Add file extensions", text: $fileTypeInput, prompt: Text("lrdata, mov, tmp"))
                            .labelsHidden()
                            .onSubmit { addFileTypes() }
                            .onChange(of: fileTypeInput) { fileTypeError = nil }
                        Button("Add") { addFileTypes() }
                            .disabled(fileTypeInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                    if let fileTypeError {
                        Label {
                            Text(fileTypeError).fixedSize(horizontal: false, vertical: true)
                        } icon: {
                            Image(systemName: "exclamationmark.triangle.fill").iconTint(.warning)
                        }
                        .font(.callout)
                    }
                    if !pair.excludedFileTypes.isEmpty {
                        FileTypeChipFlow(spacing: 6) {
                            ForEach(pair.excludedFileTypes, id: \.self) { ext in
                                HStack(spacing: 4) {
                                    Text(".\(ext)")
                                        .font(.callout.monospaced())
                                    Button {
                                        pair.excludedFileTypes.removeAll { $0 == ext }
                                    } label: {
                                        Image(systemName: "xmark.circle.fill")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel("Remove .\(ext) exclusion")
                                    .help("Stop excluding .\(ext) files")
                                }
                                .padding(.leading, 8)
                                .padding(.trailing, 5)
                                .padding(.vertical, 3)
                                .background(.quaternary, in: Capsule())
                            }
                        }
                    }
                } header: {
                    Text("Exclude File Types")
                } footer: {
                    Text("Optional. Skip files and macOS packages ending in these extensions, regardless of case. Separate multiple extensions with commas or spaces. Excluded files already on Drive stay in place.")
                        .foregroundStyle(.secondary)
                }

                Section {
                    Toggle("Verify file contents with checksums", isOn: $pair.compareByChecksum)
                } header: {
                    Text("Comparison")
                } footer: {
                    Text("Compares file hashes when available, catching changes that keep the same size and modification time. Checking a large folder may take longer.")
                        .foregroundStyle(.secondary)
                }

                Section {
                    TextEditor(text: $filtersText)
                        .font(.system(.body, design: .monospaced))
                        .frame(height: 56)
                        .accessibilityLabel("Extra filter rules")
                } header: {
                    Text("Extra Filters")
                } footer: {
                    Text("Optional. One rule per line, like “- *.tmp” to skip or “+ *.jpg” to include. .DS_Store, ._ files, Icon files and macOS system folders are always skipped.")
                        .foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
            .onDrop(of: [.fileURL], isTargeted: $dropTargeted) { providers in
                guard let provider = providers.first else { return false }
                _ = provider.loadObject(ofClass: URL.self) { url, _ in
                    guard let url, (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { return }
                    DispatchQueue.main.async { setSource(url) }
                }
                return true
            }

            Divider()
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(isNew ? "Add Folder" : "Save") { save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(pair.source.isEmpty || pair.destination.isEmpty || pair.remote.isEmpty || sourceConflict != nil)
            }
            .padding(16)
        }
        .frame(width: 640, height: 680)
        .sheetAlert(model)
        .confirmPairSettingsSave($pendingPairSave)
        .onAppear {
            filtersText = pair.filters.joined(separator: "\n")
            if pair.remote.isEmpty { pair.remote = model.connections.first?.name ?? "" }
        }
        .sheet(isPresented: $browsing) {
            DriveBrowser(remote: pair.remote, initialPath: pair.destination) { path in
                pair.destination = path
            }
        }
    }

    /// The pair at a glance: Mac folder, mode, Drive folder. Also a drop target for a folder.
    private var header: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(isNew ? "Add a Folder to “\(profile.name)”" : "Edit Folder").font(.headline)
            HStack(spacing: 14) {
                endpoint(IconTile(symbol: pair.source.isEmpty ? "folder.badge.plus" : "folder.fill", tone: .mac, size: 40),
                         title: pair.source.isEmpty ? "Choose or drop a folder" : URL(fileURLWithPath: pair.source).lastPathComponent,
                         detail: "On this Mac")
                VStack(spacing: 2) {
                    Image(systemName: pair.mode.symbol)
                        .font(.title2.weight(.semibold))
                        .iconTint(pair.mode == .mirror ? .change : .mac)
                    Text(pair.mode.label).font(.caption).foregroundStyle(.secondary)
                }
                .frame(width: 60)
                endpoint(IconTile(symbol: "icloud.fill", tone: .drive, size: 40),
                         title: pair.destination.isEmpty ? "Choose a Drive folder" : (PathScalars.lastComponent(of: pair.destination) ?? pair.destination),
                         detail: pair.remote.isEmpty ? "Google Drive" : "Google Drive · \(pair.remote)")
            }
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 18)
        .frame(maxWidth: .infinity)
        .background(dropTargeted ? Color.accentColor.opacity(0.12) : Color(nsColor: .controlBackgroundColor))
        .navigationTitle(isNew ? "Add Folder" : "Edit Folder")
    }

    private func endpoint(_ tile: IconTile, title: String, detail: String) -> some View {
        HStack(spacing: 10) {
            tile
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.headline).lineLimit(1).truncationMode(.middle)
                Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose"
        panel.message = "Choose the folder to back up to Google Drive"
        if !pair.source.isEmpty { panel.directoryURL = URL(fileURLWithPath: pair.source) }
        if panel.runModal() == .OK, let url = panel.url { setSource(url) }
    }

    private var scopeSummary: String {
        if !pair.includeSubfolders.isEmpty {
            let selected = "Selected subfolders (\(pair.includeSubfolders.count))"
            return pair.excludedSubfolders.isEmpty ? selected : selected + ", \(pair.excludedSubfolders.count) excluded"
        }
        if !pair.excludedSubfolders.isEmpty {
            return "Whole folder, \(pair.excludedSubfolders.count) excluded"
        }
        return "Whole folder"
    }

    private func exclusionToggle(_ preset: ExclusionPreset, title: String, detail: String) -> some View {
        Toggle(isOn: Binding(get: {
            pair.exclusionPresets.contains(preset)
        }, set: { enabled in
            if enabled {
                guard !pair.exclusionPresets.contains(preset) else { return }
                pair.exclusionPresets.append(preset)
            } else {
                pair.exclusionPresets.removeAll { $0 == preset }
            }
        })) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .toggleStyle(.checkbox)
    }

    private func setSource(_ url: URL) {
        let resolved = url.resolvingSymlinksInPath().path
        let changed = pair.source != resolved
        // Clear cached volume/inode identity whenever the person explicitly re-chooses a folder,
        // so a replaced drive or recreated folder at the same path repairs cleanly on Save.
        pair.sourceIdentity = nil
        guard changed else { return }
        let suggested = suggestedDestination(for: pair.source)
        pair.source = resolved
        // Fill in a new folder's Drive folder unless the person typed their own. An existing
        // folder keeps its Drive folder: changing it would start a second copy on Drive.
        if pair.destination.isEmpty || (isNew && pair.destination == suggested) {
            pair.destination = suggestedDestination(for: resolved)
        }
    }

    /// Beside this backup's other Drive folders: “Backups/Photos” suggests “Backups/<name>”.
    private func suggestedDestination(for source: String) -> String {
        guard !source.isEmpty else { return "" }
        let name = URL(fileURLWithPath: source).lastPathComponent
        let others = profile.pairs.filter { $0.id != pair.id && $0.remote == pair.remote }
        let parents = Set(others.map { PathScalars.parent(of: $0.destination) })
        guard parents.count == 1, let parent = parents.first, !parent.isEmpty else { return name }
        return parent + "/" + name
    }

    /// The same Mac folder twice in one backup would upload it twice.
    private var sourceConflict: String? {
        // Only a folder being chosen now, so an older backup can still be edited.
        guard !pair.source.isEmpty, isNew || pair.source != savedSource else { return nil }
        for other in profile.pairs where other.id != pair.id {
            if PathScalars.isCaseInsensitiveSame(pair.source, other.source) {
                return "“\(other.displayName)” in this backup already backs up this folder."
            }
            if PathScalars.isCaseInsensitiveDescendant(pair.source, of: other.source) {
                return "This folder is inside “\(other.displayName)”, which this backup already includes. Tick or untick its folders in the Folders list instead."
            }
            if PathScalars.isCaseInsensitiveDescendant(other.source, of: pair.source) {
                return "This folder contains “\(other.displayName)”, already in this backup. Remove that one from the backup first, or choose another folder."
            }
        }
        return nil
    }

    @discardableResult
    private func addFileTypes() -> Bool {
        let trimmed = fileTypeInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            fileTypeError = nil
            return true
        }
        let parsed = FileTypeExclusion.parseList(trimmed)
        if !parsed.valid.isEmpty {
            pair.excludedFileTypes = FileTypeExclusion.ordered(pair.excludedFileTypes + parsed.valid)
        }
        if parsed.invalid.isEmpty {
            fileTypeInput = ""
            fileTypeError = nil
            return true
        }
        fileTypeInput = parsed.invalid.joined(separator: ", ")
        fileTypeError = "Enter file extensions without slashes or wildcards, like lrdata or mov."
        return false
    }

    private func save() {
        guard addFileTypes() else { return }
        pair.filters = filtersText.unicodeScalars
            .split(whereSeparator: CharacterSet.newlines.contains)
            .map { String($0).trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        var copy = profile
        if let index = copy.pairs.firstIndex(where: { $0.id == pair.id }) {
            copy.pairs[index] = pair
        } else {
            copy.pairs.append(pair)
        }
        model.savePairChanges(copy, onWarning: { pendingPairSave = $0 }, onSaved: {
            dismiss()
        })
    }
}

struct DriveBrowser: View {
    @Environment(\.dismiss) private var dismiss
    let remote: String
    let onChoose: (String) -> Void

    @State private var listing: DriveFolderListing
    @State private var newFolderName = ""
    @State private var showNewFolder = false
    @State private var selected: String?

    init(remote: String, initialPath: String, onChoose: @escaping (String) -> Void) {
        self.remote = remote
        self.onChoose = onChoose
        _listing = State(initialValue: DriveFolderListing(initialPath: initialPath))
    }

    private var path: String { listing.request.path }

    var body: some View {
        let request = listing.request
        VStack(alignment: .leading, spacing: 0) {
            FolderDialogHeading(title: "Choose a Drive Folder", detail: remote,
                                symbol: "icloud.fill", tone: .drive)
            Divider()
            HStack(spacing: 8) {
                Button {
                    open(DriveFolderListing.parent(of: path))
                } label: {
                    Image(systemName: "chevron.left")
                }
                .disabled(path.isEmpty)
                .accessibilityLabel("Go to parent folder")
                .help("Go to parent folder")
                breadcrumbs
                Spacer()
                Button {
                    showNewFolder = true
                } label: {
                    Label("New Folder", systemImage: "folder.badge.plus")
                }
                .disabled(!listing.isLoaded)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 10)
            Divider()
            Group {
                switch listing.phase {
                case .loading:
                    ProgressView("Loading \(path.isEmpty ? "My Drive" : path)…").frame(maxWidth: .infinity, maxHeight: .infinity)
                case .failed(let message):
                    ContentUnavailableView {
                        Label("Can't open this folder", systemImage: "exclamationmark.icloud")
                    } description: {
                        Text(message)
                    } actions: {
                        Button("Try Again") { open(path) }
                    }
                case .loaded(let folders) where folders.isEmpty:
                    ContentUnavailableView("No folders here", systemImage: "folder", description: Text("Choose this folder, or make a new one."))
                case .loaded(let folders):
                    List(folders, id: \.path, selection: $selected) { folder in
                        Label {
                            Text(folder.name)
                        } icon: {
                            Image(systemName: "folder.fill").iconTint(.drive)
                        }
                    }
                    .listStyle(.inset)
                    .environment(\.defaultMinListRowHeight, 29)
                    .contextMenu(forSelectionType: String.self) { items in
                        if let item = items.first { Button("Open") { open(item) } }
                    } primaryAction: { items in
                        if let item = items.first { open(item) }
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            HStack(spacing: 10) {
                Text("Double-click to open a folder.").font(.callout).foregroundStyle(.secondary)
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Choose “\(leaf(choice))”") {
                    onChoose(choice)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(choice.isEmpty || !listing.isLoaded)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
        }
        .frame(width: 560, height: 460)
        .task(id: request) {
            await listing.load(request) { path in try await Connections.folders(remote, path: path) }
        }
        .alert("New Folder", isPresented: $showNewFolder) {
            TextField("Name", text: $newFolderName)
            Button("Create") { makeFolder(in: request) }
            Button("Cancel", role: .cancel) {}
        }
    }

    private var breadcrumbs: some View {
        let parts = PathScalars.split(path)
        return HStack(spacing: 2) {
            Button("My Drive") { open("") }.buttonStyle(.link)
            ForEach(Array(parts.enumerated()), id: \.offset) { index, part in
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                Button(part) { open(parts[0...index].joined(separator: "/")) }.buttonStyle(.link)
            }
        }
        .lineLimit(1)
    }

    /// The highlighted folder, or the open one when nothing is highlighted.
    private var choice: String {
        if let selected, case .loaded(let folders) = listing.phase, folders.contains(where: { $0.path == selected }) {
            return selected
        }
        return path
    }

    private func leaf(_ value: String) -> String {
        value.isEmpty ? "My Drive" : (PathScalars.lastComponent(of: value) ?? value)
    }

    private func open(_ path: String) {
        selected = nil
        listing.open(path)
    }

    private func makeFolder(in request: DriveFolderListing.Request) {
        let name = newFolderName.trimmingCharacters(in: .whitespaces)
        newFolderName = ""
        guard !name.isEmpty, listing.request == request else { return }
        let target = request.path.isEmpty ? name : request.path + "/" + name
        Task {
            do {
                try await Connections.makeFolder(remote, path: target)
                guard listing.request == request else { return }
                open(target)
            } catch {
                listing.showFailure(error, for: request)
            }
        }
    }
}

/// Wraps excluded file-type chips across rows inside the grouped form.
private struct FileTypeChipFlow: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        var usedWidth: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0, x + size.width > maxWidth {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            usedWidth = max(usedWidth, x + size.width)
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
        return CGSize(width: proposal.width ?? usedWidth, height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        var y = bounds.minY
        var rowHeight: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > bounds.minX, x + size.width > bounds.maxX {
                x = bounds.minX
                y += rowHeight + spacing
                rowHeight = 0
            }
            subview.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}
