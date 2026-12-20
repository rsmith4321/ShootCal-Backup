import DriveSyncCore
import Foundation

if CLI.handles(CommandLine.arguments) {
    exit(CLI.main(CommandLine.arguments))
}
let startInMenuBar = CommandLine.arguments.dropFirst().contains("--background")
do {
    let shouldStart = try MainActor.assumeIsolated { try DesktopInstance.shared.claim(startInMenuBar: startInMenuBar) }
    guard shouldStart else { exit(EXIT_SUCCESS) }
} catch {
    FileHandle.standardError.write(Data("ShootCal Backup couldn't start the desktop app: \(error.localizedDescription)\n".utf8))
    exit(EXIT_FAILURE)
}
if #available(macOS 15.0, *) {
    DriveSyncApp15.main()
} else {
    DriveSyncApp.main()
}
