import AppKit
import SwiftUI
import TxokoCore

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // SPM executables launch as background processes; promote to a regular app.
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }
}

@main
struct TxokoApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @State private var model = AppModel()

    var body: some Scene {
        WindowGroup("txoko") {
            RootView()
                .environment(model)
                .frame(minWidth: 860, minHeight: 520)
        }
        .commands {
            CommandGroup(replacing: .printItem) {}
            CommandMenu("Go") {
                Button("Jump to Anything…") { model.showPalette.toggle() }
                    .keyboardShortcut("k", modifiers: .command)
                Button("Catch Up") { model.showCatchUp.toggle() }
                    .keyboardShortcut("a", modifiers: [.command, .shift])
                Button("Search") { model.searchOpen.toggle() }
                    .keyboardShortcut("f", modifiers: .command)
                Divider()
                Button("Next Unread Channel") { goNextUnread() }
                    .keyboardShortcut(.downArrow, modifiers: [.command, .shift])
            }
            CommandGroup(after: .newItem) {
                Button("New Channel…") { model.showNewChannel = true }
                    .keyboardShortcut("n", modifiers: [.command, .shift])
                Button("Invite People…") {
                    model.showInvite = true
                    Task { await model.makeInvite() }
                }
            }
        }

        Settings {
            SettingsView()
                .environment(model)
        }
    }

    private func goNextUnread() {
        let unread = model.unreadChannels
        guard !unread.isEmpty else { return }
        if let current = model.activeChannelId,
           let idx = unread.firstIndex(where: { $0.id == current }) {
            model.activeChannelId = unread[(idx + 1) % unread.count].id
        } else {
            model.activeChannelId = unread[0].id
        }
    }
}

struct RootView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Group {
            if model.session == nil {
                OnboardingView()
            } else if model.workspaces.isEmpty {
                WorkspaceOnboardView()
            } else {
                MainView()
            }
        }
    }
}

struct SettingsView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Form {
            if let s = model.session {
                LabeledContent("Server", value: s.serverURL.absoluteString)
                LabeledContent("Signed in as", value: "@\(s.user.handle)")
                Button("Sign Out", role: .destructive) { model.logout() }
            } else {
                Text("Not signed in.")
            }
        }
        .padding(24)
        .frame(width: 420)
    }
}
