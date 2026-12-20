import Foundation
import Testing
@testable import DriveSync
import DriveSyncCore

@MainActor
struct DesktopInstanceTests {
    @Test func oneDesktopOwnsTheLockUntilItExits() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let lockDirectory = root.appendingPathComponent("runtime", isDirectory: true)
        var first: DesktopInstance? = DesktopInstance(lockDirectory: lockDirectory)
        let second = DesktopInstance(lockDirectory: lockDirectory)

        #expect(try first?.claim() == true)
        #expect(try second.claim() == false)

        first = nil
        #expect(try second.claim() == true)
    }

    @Test func backgroundLaunchFlagControlsInitialMenuBarStartup() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let lockDirectory = root.appendingPathComponent("runtime", isDirectory: true)
        var first: DesktopInstance? = DesktopInstance(lockDirectory: lockDirectory)
        let second = DesktopInstance(lockDirectory: lockDirectory)

        #expect(try first?.claim(startInMenuBar: true) == true)
        #expect(first?.startInMenuBar == true)
        #expect(try second.claim(startInMenuBar: true) == false)

        first = nil
        #expect(try second.claim(startInMenuBar: false) == true)
        #expect(second.startInMenuBar == false)
    }

    @Test func backgroundCommandsAreRecognizedBeforeDesktopStartup() {
        for command in ["__worker", "__nightly", "__agent", "__retry", "__engine-watch", "list", "run", "--help"] {
            #expect(CLI.handles(["DriveSync", command]))
        }
        #expect(!CLI.handles(["DriveSync"]))
        #expect(!CLI.handles(["DriveSync", "--background"]))
    }
}
