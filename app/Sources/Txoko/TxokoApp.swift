import AppKit
import SwiftUI
import TxokoCore

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // SPM executables launch as background processes; promote to a regular app.
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        NSApp.applicationIconImage = TxokoIcon.image()
        // No-op under `swift run` (no bundle); real banners in the packaged .app.
        NotificationManager.shared.activate()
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
                Button("Next Channel") { model.goChannel(offset: 1) }
                    .keyboardShortcut(.downArrow, modifiers: .option)
                Button("Previous Channel") { model.goChannel(offset: -1) }
                    .keyboardShortcut(.upArrow, modifiers: .option)
                Button("Next Unread Channel") { model.goNextUnread() }
                    .keyboardShortcut(.downArrow, modifiers: [.command, .shift])
                Divider()
                Button(model.compactMode ? "Comfortable View" : "Compact (IRC) View") {
                    model.compactMode.toggle()
                }
                .keyboardShortcut("i", modifiers: [.command, .shift])
                Button("Slash Commands…") { model.showSlashHelp = true }
                    .keyboardShortcut("/", modifiers: .command)
                Divider()
                // ⌘1…⌘9 — Nth channel in sidebar order.
                let jumpable = Array(model.sidebarChannels.prefix(9))
                ForEach(Array(jumpable.enumerated()), id: \.element.id) { idx, ch in
                    Button(ch.kind == .dm ? model.channelTitle(ch) : "#\(ch.name)") {
                        model.activeChannelId = ch.id
                    }
                    .keyboardShortcut(KeyEquivalent(Character("\(idx + 1)")), modifiers: .command)
                }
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

}

/// Programmatic dock icon: flat avatar-palette gradient tile with a "#" punched
/// out of a white speech bubble. No asset catalog needed for an SPM app.
enum TxokoIcon {
    static func image() -> NSImage {
        NSImage(size: NSSize(width: 512, height: 512), flipped: false) { _ in
            let tile = NSRect(x: 40, y: 40, width: 432, height: 432)
            let bg = NSBezierPath(roundedRect: tile, xRadius: 96, yRadius: 96)
            let top = NSColor(calibratedHue: 0.58, saturation: 0.60, brightness: 0.82, alpha: 1)
            let bottom = NSColor(calibratedHue: 0.68, saturation: 0.55, brightness: 0.60, alpha: 1)
            NSGradient(starting: top, ending: bottom)?.draw(in: bg, angle: -90)

            // Speech bubble with a small tail, bottom-left.
            let bubble = NSBezierPath(roundedRect: NSRect(x: 136, y: 168, width: 240, height: 196),
                                      xRadius: 58, yRadius: 58)
            let tail = NSBezierPath()
            tail.move(to: NSPoint(x: 182, y: 186))
            tail.line(to: NSPoint(x: 152, y: 122))
            tail.line(to: NSPoint(x: 242, y: 172))
            tail.close()
            bubble.append(tail)
            NSColor.white.setFill()
            bubble.fill()

            // Punch the glyph through to the gradient.
            if let ctx = NSGraphicsContext.current?.cgContext {
                ctx.saveGState()
                ctx.setBlendMode(.destinationOut)
                let base = NSFont.systemFont(ofSize: 150, weight: .bold)
                let font = base.fontDescriptor.withDesign(.rounded)
                    .flatMap { NSFont(descriptor: $0, size: 150) } ?? base
                let str = NSAttributedString(string: "#", attributes: [
                    .font: font, .foregroundColor: NSColor.black,
                ])
                let size = str.size()
                str.draw(at: NSPoint(x: 256 - size.width / 2, y: 266 - size.height / 2))
                ctx.restoreGState()
            }
            return true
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
