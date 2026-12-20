import AppKit
import DriveSyncCore
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        !DesktopInstance.shared.reopen()
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        if DesktopInstance.shared.startInMenuBar {
            NSApp.setActivationPolicy(.accessory)
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // `swift run` builds aren't bundled; make them behave like a normal app.
        if Bundle.main.bundleURL.pathExtension != "app", !DesktopInstance.shared.startInMenuBar {
            NSApp.setActivationPolicy(.regular)
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        DesktopInstance.shared.recordIntentionalQuit()
    }
}

struct DriveSyncApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var model = AppModel()

    var body: some Scene {
        Window("ShootCal Backup", id: "main") {
            DesktopMainWindow()
                .environment(model)
                .confirmPairSettingsSave(Binding(get: { model.pendingPairSave }, set: { model.pendingPairSave = $0 }))
                .frame(minWidth: 900, minHeight: 560)
                .alert("ShootCal Backup", isPresented: Binding(get: { model.alert != nil }, set: { if !$0 { model.alert = nil } })) {
                    Button("OK") { model.alert = nil }
                } message: {
                    Text(model.alert ?? "")
                }
        }
        .defaultSize(width: 1100, height: 720)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("New Backup") { model.newProfile() }.keyboardShortcut("n")
            }
        }

        Settings {
            SettingsView()
                .environment(model)
                .onAppear { NSApp.activate(ignoringOtherApps: true) }
        }

        MenuBarExtra {
            MenuBarView().environment(model)
        } label: {
            MenuBarIcon(symbol: menuBarSymbol(for: model.status))
        }
        .menuBarExtraStyle(.menu)
    }
}

@available(macOS 15.0, *)
struct DriveSyncApp15: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var model = AppModel()

    var body: some Scene {
        Window("ShootCal Backup", id: "main") {
            DesktopMainWindow()
                .environment(model)
                .confirmPairSettingsSave(Binding(get: { model.pendingPairSave }, set: { model.pendingPairSave = $0 }))
                .frame(minWidth: 900, minHeight: 560)
                .alert("ShootCal Backup", isPresented: Binding(get: { model.alert != nil }, set: { if !$0 { model.alert = nil } })) {
                    Button("OK") { model.alert = nil }
                } message: {
                    Text(model.alert ?? "")
                }
        }
        .defaultSize(width: 1100, height: 720)
        .defaultLaunchBehavior(DesktopInstance.shared.startInMenuBar ? .suppressed : .presented)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("New Backup") { model.newProfile() }.keyboardShortcut("n")
            }
        }

        Settings {
            SettingsView()
                .environment(model)
                .onAppear { NSApp.activate(ignoringOtherApps: true) }
        }

        MenuBarExtra {
            MenuBarView().environment(model)
        } label: {
            MenuBarIcon(symbol: menuBarSymbol(for: model.status))
        }
        .menuBarExtraStyle(.menu)
    }
}

private func menuBarSymbol(for status: RunReport?) -> String {
    if status?.state == .running, status?.googleDriveLimit?.retrying == true {
        return "clock.badge.exclamationmark"
    }
    return switch status?.state {
    case .running, .pending: "arrow.triangle.2.circlepath.icloud"
    case .paused, .quota: "pause.circle"
    case .failed: "exclamationmark.icloud"
    default: "icloud"
    }
}

private struct MenuBarIcon: View {
    @Environment(\.openWindow) private var openWindow
    let symbol: String

    var body: some View {
        Image(systemName: symbol)
            .onAppear { DesktopInstance.shared.attachMainWindow(openWindow) }
    }
}

private struct DesktopMainWindow: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        ContentView()
            .onAppear { DesktopInstance.shared.attachMainWindow(openWindow) }
            .background(LegacyBackgroundWindowSuppressor())
    }
}

/// On macOS 14 (before `defaultLaunchBehavior(.suppressed)`), closes the auto-opened
/// initial window once when launched with `--background`.
private struct LegacyBackgroundWindowSuppressor: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        if #unavailable(macOS 15.0), DesktopInstance.shared.startInMenuBar {
            DispatchQueue.main.async {
                if DesktopInstance.shared.startInMenuBar {
                    view.window?.close()
                }
            }
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {}
}
