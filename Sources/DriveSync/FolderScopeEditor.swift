import DriveSyncCore
import Foundation
import SwiftUI

struct FolderScopeSelection: Equatable {
    enum Mode: String, CaseIterable {
        case whole = "Whole Folder"
        case selected = "Only Selected Subfolders"
    }

    var mode: Mode
    let originalMode: Mode
    var includes: Set<String>
    var excludes: Set<String>

    init(includes: [String], excludes: [String]) {
        originalMode = includes.isEmpty ? .whole : .selected
        mode = originalMode
        self.includes = Set(includes)
        self.excludes = Set(excludes)
    }

    var canSave: Bool { mode == .whole || !includes.isEmpty }
    var broadensLegacyScope: Bool { originalMode == .selected && mode == .whole }
    var savedIncludes: [String] { mode == .whole ? [] : includes.sorted() }
    var savedExcludes: [String] { excludes.sorted() }

    func parentExcludes(_ path: String) -> Bool {
        excludes.contains { PathScalars.isStrictDescendant(path, of: $0) }
    }

    func hasExcludedDescendants(_ path: String) -> Bool {
        excludes.contains { PathScalars.isStrictDescendant($0, of: path) }
    }

    func isIncluded(_ path: String) -> Bool {
        guard !excludes.contains(path), !parentExcludes(path) else { return false }
        return mode == .whole || includes.contains(path)
    }

    mutating func setIncluded(_ included: Bool, path: String) {
        if mode == .selected {
            if included { includes.insert(path) } else { includes.remove(path) }
        } else if !parentExcludes(path) {
            if included { excludes.remove(path) } else { excludes.insert(path) }
        }
    }
}

struct LocalFolderEntry: Identifiable, Sendable {
    let name: String
    let path: String
    var id: String { path }
}

/// File I/O runs on this actor's executor. Each request reads just one level.
actor LocalFolderListing {
    func children(of parent: String, under source: URL) throws -> [LocalFolderEntry] {
        try Task.checkCancellation()
        let directory = parent.isEmpty ? source : source.appendingPathComponent(parent, isDirectory: true)
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey]
        let urls = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys))
        var folders: [LocalFolderEntry] = []
        for url in urls {
            try Task.checkCancellation()
            guard let properties = try? url.resourceValues(forKeys: keys),
                  properties.isDirectory == true, properties.isSymbolicLink != true else { continue }
            let name = url.lastPathComponent
            folders.append(LocalFolderEntry(name: name, path: parent.isEmpty ? name : parent + "/" + name))
        }
        return folders.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}
