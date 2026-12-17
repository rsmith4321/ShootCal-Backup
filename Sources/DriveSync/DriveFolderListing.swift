import DriveSyncCore
import Foundation
import Observation

@MainActor @Observable
final class DriveFolderListing {
    struct Request: Equatable {
        let path: String
        // A revisit or retry is a new listing, even at the same path.
        private let id = UUID()
    }

    enum Phase {
        case loading
        case loaded([DriveFolder])
        case failed(String)
    }

    private(set) var request: Request
    private(set) var phase = Phase.loading

    init(initialPath: String) {
        request = Request(path: Self.parent(of: initialPath))
    }

    static func parent(of path: String) -> String {
        PathScalars.parent(of: path)
    }

    var isLoaded: Bool {
        if case .loaded = phase { return true }
        return false
    }

    func open(_ path: String) {
        request = Request(path: path)
        phase = .loading
    }

    func load(_ request: Request, folders: (String) async throws -> [DriveFolder]) async {
        guard self.request == request, !Task.isCancelled else { return }
        do {
            let children = try await folders(request.path)
            guard self.request == request, !Task.isCancelled else { return }
            phase = .loaded(children)
        } catch {
            showFailure(error, for: request)
        }
    }

    func showFailure(_ error: Error, for request: Request) {
        guard self.request == request, !Task.isCancelled, !(error is CancellationError) else { return }
        phase = .failed(error.localizedDescription)
    }
}
