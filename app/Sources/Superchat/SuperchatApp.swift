import AppKit
import SwiftUI

/// Superchat keeps running in the background like Beeper: closing the window (⌘W) leaves the
/// core syncing and the menu bar icon in place; only Quit (⌘Q, after a confirmation) stops it.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    var model: AppModel?
    /// Opens (or brings back) the main window. Set by the SwiftUI side, which owns windows.
    var openMainWindow: (() -> Void)?
    private var escMonitor: Any?
    private var observers: [NSObjectProtocol] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Esc as a menu shortcut never fires on macOS: the window turns it into "cancel" before
        // the menu bar sees it. So catch it here, before the window does.
        escMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            MainActor.assumeIsolated { self?.handleEscape(event) == true ? nil : event }
        }
        // Show the Dock icon only while the main window is open.
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main) { [weak self] note in
            MainActor.assumeIsolated {
                guard (note.object as? NSWindow)?.isMainSuperchatWindow == true else { return }
                Self.showInDock(true)
                self?.model?.mainWindowBecameKey()
            }
        })
        observers.append(center.addObserver(forName: NSWindow.willCloseNotification, object: nil, queue: .main) { note in
            MainActor.assumeIsolated {
                guard let closing = note.object as? NSWindow, closing.isMainSuperchatWindow else { return }
                let othersOpen = NSApp.windows.contains { $0 !== closing && $0.isMainSuperchatWindow && $0.isVisible }
                if !othersOpen { Self.showInDock(false) }
            }
        })
    }

    static func showInDock(_ show: Bool) {
        let policy: NSApplication.ActivationPolicy = show ? .regular : .accessory
        guard NSApp.activationPolicy() != policy else { return }
        NSApp.setActivationPolicy(policy)
        if show { NSApp.activate() }
    }

    /// Closing the last window keeps the app (and the core) running.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    /// Opening the app again (Finder, Spotlight, Dock) while it runs in the background brings
    /// the window back.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if !hasVisibleWindows { openMainWindow?() }
        return true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // Log out, restart and shut down send a quit reason: never hold those up.
        let quitReason = NSAppleEventManager.shared().currentAppleEvent?
            .attributeDescriptor(forKeyword: AEKeyword(kAEQuitReason))
        if quitReason != nil { return .terminateNow }

        Self.showInDock(true)
        NSApp.activate()
        let alert = NSAlert()
        alert.messageText = "Quit Superchat?"
        alert.informativeText = "Your chats stop syncing and you won't get new messages until you open Superchat again. To keep it running in the background, close the window instead (⌘W)."
        alert.addButton(withTitle: "Quit")
        alert.addButton(withTitle: "Cancel")
        let answer = alert.runModal()
        if answer == .alertFirstButtonReturn { return .terminateNow }
        // Cancelled: if there's no window, go back to running in the background.
        if !NSApp.windows.contains(where: { $0.isMainSuperchatWindow && $0.isVisible }) { Self.showInDock(false) }
        return .terminateCancel
    }

    func applicationWillTerminate(_ notification: Notification) {
        // Stop the core we launched so it shuts the bridges down cleanly.
        model?.core.stopCore()
    }

    /// Runs the model's Esc action for a bare Esc in the main window. Returns whether it did.
    private func handleEscape(_ event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            .subtracting([.capsLock, .numericPad, .function])
        guard event.keyCode == 53, modifiers.isEmpty,
              let window = event.window, window.isKeyWindow,
              window.sheetParent == nil, window.attachedSheet == nil, NSApp.modalWindow == nil,
              let model, model.canEscape
        else { return false }
        // Let an input method that's composing text (e.g. Japanese) use Esc first.
        if let text = window.firstResponder as? NSTextView, text.hasMarkedText() { return false }
        model.escape()
        return true
    }
}

extension NSWindow {
    /// The chat window (not the menu bar extra, alerts or sheets).
    var isMainSuperchatWindow: Bool { identifier?.rawValue.hasPrefix(SuperchatApp.mainWindowID) == true }
}

@main
struct SuperchatApp: App {
    static let mainWindowID = "main"

    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var model = AppModel()

    var body: some Scene {
        Window("Superchat", id: Self.mainWindowID) {
            RootView()
                .environment(model)
                .frame(minWidth: 900, minHeight: 600)
                .background(WindowOpenerBridge(delegate: delegate))
                .task {
                    delegate.model = model
                    model.notifier.openMainWindow = delegate.openMainWindow
                    await model.startIfNeeded()
                }
        }
        .commands {
            CommandGroup(after: .newItem) {
                Button("Add Account…") { model.showingAddAccount = true }
                    .keyboardShortcut("n", modifiers: [.command, .shift])
            }
            CommandGroup(after: .textEditing) {
                Button("Find Chat…") { model.searchFocusRequest += 1 }
                    .keyboardShortcut("f", modifiers: .command)
            }
            CommandGroup(after: .help) {
                Button("Send Test Notification") { model.notifier.sendTest() }
            }
            CommandGroup(after: .windowArrangement) {
                // Esc itself is handled in AppDelegate; this is the menu entry for it.
                Button("Close Chat") { model.escape() }
                    .disabled(!model.canEscape)
            }
        }

        MenuBarExtra {
            MenuBarMenu(delegate: delegate)
                .environment(model)
        } label: {
            MenuBarLabel(unread: model.totalUnread)
        }
        .menuBarExtraStyle(.menu)
    }
}

/// Hands SwiftUI's window opener to the app delegate, which has no access to it otherwise.
private struct WindowOpenerBridge: View {
    @Environment(\.openWindow) private var openWindow
    let delegate: AppDelegate

    var body: some View {
        Color.clear.onAppear {
            let open = {
                openWindow(id: SuperchatApp.mainWindowID)
                AppDelegate.showInDock(true)
            }
            delegate.openMainWindow = open
            delegate.model?.notifier.openMainWindow = open
        }
    }
}

/// The menu bar icon: filled when there are unread chats.
private struct MenuBarLabel: View {
    let unread: Int

    var body: some View {
        Image(systemName: unread > 0 ? "bubble.left.and.bubble.right.fill" : "bubble.left.and.bubble.right")
            .accessibilityLabel(unread > 0 ? "Superchat, \(unread) unread" : "Superchat")
    }
}

/// The menu that opens from the menu bar icon.
private struct MenuBarMenu: View {
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    let delegate: AppDelegate

    var body: some View {
        Button("Open Superchat") { open() }
            .keyboardShortcut("o")
        let unread = model.totalUnread
        Text(unread == 0 ? "No unread chats" : unread == 1 ? "1 unread chat" : "\(unread) unread chats")
        if let sync = model.sync, sync.syncing {
            Text(sync.total > 0 ? "Syncing… \(sync.done) of \(sync.total) chats" : "Connecting…")
        }
        Divider()
        Button("Add Account…") {
            open()
            model.showingAddAccount = true
        }
        Divider()
        Button("Quit Superchat") { NSApp.terminate(nil) }
            .keyboardShortcut("q")
    }

    private func open() {
        openWindow(id: SuperchatApp.mainWindowID)
        AppDelegate.showInDock(true)
        NSApp.activate()
    }
}
