import CryptoKit
import Foundation

public struct DesktopOAuthClient: Sendable {
    public let clientID: String
    public let clientSecret: String

    public static func load(from url: URL) throws -> DesktopOAuthClient {
        struct Client: Decodable { let client_id: String; let client_secret: String }
        struct Download: Decodable { let installed: Client }
        guard url.isFileURL,
              (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else {
            throw fail("Choose the Desktop app JSON file downloaded from Google Cloud.")
        }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        guard let bytes = try handle.read(upToCount: 1_048_577), bytes.count <= 1_048_576,
              let client = try? JSONDecoder().decode(Download.self, from: bytes).installed,
              !client.client_secret.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              client.client_id.hasSuffix(".apps.googleusercontent.com") else {
            throw fail("Choose a Desktop app OAuth client JSON. Web clients, API keys, and service account files cannot sign in to ShootCal Backup.")
        }
        return DesktopOAuthClient(clientID: client.client_id, clientSecret: client.client_secret)
    }
}

/// "Quick setup with ShootCal": a Desktop app OAuth client in ShootCal's Google Cloud project,
/// shipped in the app as `quick-setup-client.json`. It asks only for `drive.file`, so it sees
/// just the files this app creates. Google treats installed-app client secrets as public; the
/// file is still kept out of the public source repository.
public enum QuickSetup {
    public static var client: DesktopOAuthClient? {
        guard let url = Bundle.main.url(forResource: "quick-setup-client", withExtension: "json") else { return nil }
        return try? DesktopOAuthClient.load(from: url)
    }
}

public struct Connection: Codable, Hashable, Identifiable, Sendable {
    public var name: String
    public var scope: String
    public var addedAt: Date
    public var imported: Bool
    // A hash of a verified canonical My Drive root ID, independent of OAuth client or token.
    var driveRootFingerprint: String? = nil
    public var id: String { name }

    public var accessDescription: String {
        scope == "drive" ? "Full Drive access" : "Only files ShootCal Backup made"
    }
}

public struct DriveFolder: Hashable, Identifiable, Sendable {
    public var name: String
    public var path: String
    public var id: String { path }
}

enum DriveNamespace: Equatable {
    case local(URL)
    case drive(root: String, isWholeDrive: Bool)
    case unresolved(isWholeDrive: Bool)
}

/// Google Drive connections. The list of names lives in `connections.json`;
/// each connection's settings and token live in the Keychain and are handed to
/// rclone through environment variables, so they never touch a config file.
public enum Connections {
    static var listURL: URL { get throws { try Paths.directory("settings").appendingPathComponent("connections.json") } }

    static let allowedKeys: Set<String> = [
        "type", "token", "client_id", "client_secret", "scope", "root_folder_id", "team_drive",
        "shared_with_me", "skip_gdocs", "skip_shortcuts", "use_trash", "chunk_size",
        "acknowledge_abuse", "description", "encoding", "export_formats", "import_formats",
    ]

    public static func isValidName(_ name: String) -> Bool {
        (1...60).contains(name.count) && name.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_") }
    }

    public static func all() throws -> [Connection] {
        try JSON.read([Connection].self, at: listURL) ?? []
    }

    static func settings(_ name: String) throws -> [String: String] {
        guard isValidName(name) else { throw fail("“\(name)” is not a valid connection name.") }
        let data = try Keychain.read(name)
        guard let settings = try? JSONDecoder().decode([String: String].self, from: data) else {
            throw fail("The saved settings for “\(name)” are unreadable. Connect it again.")
        }
        return settings
    }

    /// Lets tests stand in a local folder for Google Drive (an rclone "alias" remote).
    public static var testRemotes: [String: [String: String]] = [:]

    private static func testSettings(for name: String) -> [String: String]? {
        ProcessInfo.processInfo.environment["DRIVESYNC_TEST_REMOTE_\(name.uppercased())"]
            .map { ["type": "alias", "remote": $0] } ?? testRemotes[name]
    }

    static func localAliasRoot(for name: String) -> URL? {
        guard let options = testSettings(for: name), options["type"] == "alias",
              let path = options["remote"], PathScalars.startsWithBytes(path, "/") else { return nil }
        return URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath()
    }

    /// Environment variables that define the remote for one rclone run.
    static func environment(for name: String) throws -> [String: String] {
        environment(for: name, settings: try testSettings(for: name) ?? settings(name))
    }

    private static func environment(for name: String, settings: [String: String]) -> [String: String] {
        var env: [String: String] = [:]
        for (key, value) in settings {
            env["RCLONE_CONFIG_\(name.uppercased())_\(key.uppercased())"] = value
        }
        return env
    }

    private static func driveRootFingerprint(_ id: String) -> String? {
        guard (1...512).contains(id.count), id.lowercased() != "root",
              id.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }) else { return nil }
        return SHA256.hash(data: Data(id.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// The pinned Drive backend logs the API's canonical root ID when an unscoped remote is opened.
    /// Its fallback "root" is only a per-account alias and cannot identify a Drive.
    static func rootFingerprint(in stderr: Data) -> String? {
        let prefix = "'root_folder_id = "
        let suffix = "' - save this in the config to speed up startup"
        for line in stderr.split(separator: 0x0A) {
            guard let record = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
                  record["level"] as? String == "debug",
                  let source = record["source"] as? String, source.hasPrefix("drive/drive.go:"),
                  let message = record["msg"] as? String, message.hasPrefix(prefix), message.hasSuffix(suffix) else { continue }
            let id = String(message.dropFirst(prefix.count).dropLast(suffix.count))
            return driveRootFingerprint(id)
        }
        return nil
    }

    static func namespace(for name: String, resolvingUnknown: Bool) -> DriveNamespace {
        if let root = localAliasRoot(for: name) { return .local(root) }
        let test = testSettings(for: name)
        let connection = test == nil ? (try? all().first { $0.name == name }) ?? nil : nil
        if let stored = connection?.driveRootFingerprint { return .drive(root: stored, isWholeDrive: true) }
        guard test != nil || connection != nil,
              var options = test ?? (try? settings(name)), options["type"] == "drive" else {
            return .unresolved(isWholeDrive: false)
        }
        // Shared With Me is a view that can contain folders from other accounts' namespaces,
        // and rclone prioritizes shared_with_me over root_folder_id and team_drive on top-level listings.
        if let shared = options["shared_with_me"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           !shared.isEmpty, !["false", "0", "f", "no", "n", "off"].contains(shared) {
            return .unresolved(isWholeDrive: false)
        }
        if let root = options["root_folder_id"], !root.isEmpty {
            if let fingerprint = driveRootFingerprint(root) {
                return .drive(root: fingerprint, isWholeDrive: root == options["team_drive"])
            }
            guard root == "root", options["team_drive"]?.isEmpty != false else {
                return .unresolved(isWholeDrive: false)
            }
            options.removeValue(forKey: "root_folder_id")
        }
        if let team = options["team_drive"], !team.isEmpty {
            guard let fingerprint = driveRootFingerprint(team) else { return .unresolved(isWholeDrive: false) }
            return .drive(root: fingerprint, isWholeDrive: true)
        }
        guard resolvingUnknown, let fingerprint = resolveRoot(for: name, settings: options) else {
            return .unresolved(isWholeDrive: true)
        }
        if let connection { try? rememberRoot(fingerprint, for: connection) }
        return .drive(root: fingerprint, isWholeDrive: true)
    }

    private static func resolveRoot(for name: String, settings: [String: String]) -> String? {
        let arguments = ["--config", Rclone.emptyConfig, "--use-json-log", "--log-level", "DEBUG",
                         "--low-level-retries", "1", "backend", "get", "\(name):"]
        guard let result = try? Rclone.capture(arguments, environment: environment(for: name, settings: settings), timeout: 5),
              result.status == 0 else { return nil }
        return rootFingerprint(in: result.stderr)
    }

    private static func rememberRoot(_ fingerprint: String, for connection: Connection) throws {
        let lock = try FileLock.acquire("connections.lock")
        defer { _ = lock }
        var current = try all()
        guard let index = current.firstIndex(where: { $0 == connection }) else { return }
        current[index].driveRootFingerprint = fingerprint
        try JSON.write(current, to: listURL)
    }

    static func validate(_ settings: [String: String]) throws {
        guard settings["type"] == "drive" else { throw fail("Choose a Google Drive remote.") }
        guard let token = settings["token"]?.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: token) as? [String: Any],
              let refresh = json["refresh_token"] as? String, !refresh.isEmpty else {
            throw fail("This remote has no saved Google sign-in. Sign in with rclone first, or use Connect Google Drive.")
        }
        for (key, value) in settings {
            guard allowedKeys.contains(key) else {
                throw fail("This remote uses a setting ShootCal Backup doesn't support (\(key)). Use Connect Google Drive instead.")
            }
            guard !PathScalars.containsNull(value) else { throw fail("A remote setting has invalid characters.") }
        }
    }

    static func save(_ name: String, settings: [String: String], imported: Bool) throws {
        guard isValidName(name) else { throw fail("Use 1–60 letters, numbers or underscores for the connection name.") }
        try validate(settings)
        let lock = try FileLock.acquire("connections.lock")
        defer { _ = lock }
        var list = try all()
        guard !list.contains(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) else {
            throw fail("A connection named “\(name)” already exists. Choose a new name and select it for the folder you want to reconnect.")
        }
        let data = try JSONEncoder().encode(settings)
        try Keychain.write(name, data: data)
        list.append(Connection(name: name, scope: settings["scope"] ?? "drive", addedAt: Date(), imported: imported))
        list.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        try JSON.write(list, to: listURL)
    }

    public static func remove(_ name: String) throws {
        let profiles = try ProfileStore.all()
        if let used = profiles.first(where: { $0.pairs.contains { $0.remote == name } }) {
            throw fail("The backup “\(used.name)” uses this connection. Remove its folders first.")
        }
        let lock = try FileLock.acquire("connections.lock")
        defer { _ = lock }
        var list = try all()
        list.removeAll { $0.name == name }
        try JSON.write(list, to: listURL)
        Keychain.delete(name)
    }

    // MARK: Import from an existing rclone setup

    public static var defaultRcloneConfig: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".config/rclone/rclone.conf")
    }

    /// Google Drive remotes in an rclone config file that DriveSync can import.
    public static func importable(from config: URL = defaultRcloneConfig) throws -> [String] {
        try dump(config).filter { $0.value["type"] == "drive" }.keys.filter(isValidName).sorted()
    }

    static func dump(_ config: URL) throws -> [String: [String: String]] {
        let result = try Rclone.capture(["--config", config.path, "--ask-password=false", "config", "dump"])
        guard result.status == 0 else {
            throw fail("ShootCal Backup couldn't read \(config.path). If the rclone config is encrypted, use Connect Google Drive instead.")
        }
        guard let object = try? JSONSerialization.jsonObject(with: result.stdout) as? [String: [String: Any]] else {
            throw fail("The rclone config file couldn't be read.")
        }
        return object.mapValues { $0.compactMapValues { $0 as? String } }
    }

    /// Copies an existing rclone Google Drive remote (and its own client ID) into DriveSync,
    /// so files already on Drive are recognized and nothing is uploaded again.
    public static func importRemote(_ name: String, from config: URL = defaultRcloneConfig, as newName: String? = nil) throws {
        guard let settings = try dump(config)[name], settings["type"] == "drive" else {
            throw fail("Choose a Google Drive remote from your rclone config.")
        }
        // Importing only some settings can silently point a backup at a different set of files.
        try save(newName ?? name, settings: settings, imported: true)
    }

    // MARK: Sign in with the person's own Google OAuth client

    /// Opens Google sign-in in the browser through `rclone authorize` and saves the token.
    public static func connect(name: String, clientID: String, clientSecret: String, fullAccess: Bool) async throws {
        let name = name.trimmingCharacters(in: .whitespaces)
        let id = clientID.trimmingCharacters(in: .whitespacesAndNewlines)
        let secret = clientSecret.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isValidName(name) else { throw fail("Use 1–60 letters, numbers or underscores for the connection name.") }
        guard id.hasSuffix(".apps.googleusercontent.com"), !secret.isEmpty else {
            throw fail("Enter the client ID (it ends in .apps.googleusercontent.com) and client secret of a Desktop app OAuth client.")
        }
        if try all().contains(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
            throw fail("A connection named “\(name)” already exists.")
        }
        let scope = fullAccess ? "drive" : "drive.file"
        // Secrets go through the environment, never the command line, so `ps` can't see them.
        let env = ["RCLONE_DRIVE_CLIENT_ID": id, "RCLONE_DRIVE_CLIENT_SECRET": secret, "RCLONE_DRIVE_SCOPE": scope]
        var arguments = ["--config", Rclone.emptyConfig, "authorize", "drive"]
        // Our own page for the browser tab when sign-in finishes, instead of rclone's.
        if let page = Bundle.main.url(forResource: "sign-in-page", withExtension: "html") {
            arguments += ["--template", page.path]
        }
        let result = try Rclone.capture(arguments, environment: env, timeout: 600)
        try Task.checkCancellation()
        guard result.status == 0 else {
            throw fail("Google sign-in didn't finish. Check that the client is a Desktop app with the Google Drive API turned on, then try again.")
        }
        let output = String(decoding: result.stdout, as: UTF8.self)
        guard let token = output.split(separator: "\n").map({ $0.trimmingCharacters(in: .whitespaces) })
            .first(where: { $0.hasPrefix("{") && $0.contains("refresh_token") }) else {
            throw fail("Google didn't return a sign-in token. Try again.")
        }
        try save(name, settings: ["type": "drive", "client_id": id, "client_secret": secret, "scope": scope, "token": token],
                 imported: false)
    }

    // MARK: Browsing

    public static func folders(_ name: String, path: String) async throws -> [DriveFolder] {
        if !path.isEmpty {
            let valid = !path.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
                && PathScalars.split(path, omittingEmptySubsequences: false).allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
            if !valid {
                throw fail("That isn't a valid Drive folder.")
            }
        }
        let env = try environment(for: name)
        let result = try Rclone.capture(["--config", Rclone.emptyConfig, "lsjson", "--use-json-log", "--dirs-only", "--no-modtime", "--no-mimetype",
                                         "--drive-skip-shortcuts", "--retries", "1", "--", "\(name):\(path)"],
                                        environment: env, timeout: 120)
        try Task.checkCancellation()
        guard result.status == 0 else {
            if let limit = LogReader.googleLimitMessage(in: result.stderr) { throw fail(limit) }
            if path.isEmpty {
                throw fail("ShootCal Backup couldn't list your Drive. Check your internet connection, or reconnect “\(name)”.")
            }
            throw fail("ShootCal Backup couldn't open that folder. It may have been moved, or this connection can't see it.")
        }
        struct Entry: Decodable { let Name: String; let Path: String }
        let entries = try JSONDecoder().decode([Entry].self, from: result.stdout)
        return entries.filter { $0.Name.caseInsensitiveCompare(PairRules.reserved) != .orderedSame }
            .map { DriveFolder(name: $0.Name, path: path.isEmpty ? $0.Name : path + "/" + $0.Name) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    public static func makeFolder(_ name: String, path: String) async throws {
        guard PairRules.isSafeDrivePath(path) else { throw fail("Enter a valid folder name.") }
        let env = try environment(for: name)
        let result = try Rclone.capture(["--config", Rclone.emptyConfig, "mkdir", "--use-json-log", "--", "\(name):\(path)"],
                                        environment: env, timeout: 60)
        try Task.checkCancellation()
        guard result.status == 0 else {
            throw fail(LogReader.googleLimitMessage(in: result.stderr) ?? "ShootCal Backup couldn't create that folder.")
        }
    }
}
