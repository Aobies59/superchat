import AppKit
import OSLog
import UserNotifications

private let log = Logger(subsystem: "local.superchat.Superchat", category: "notifications")

/// Shows a macOS notification for each new incoming message, grouped per chat.
/// Clicking one opens the chat; the Reply action answers from the notification itself.
@MainActor
final class Notifier: NSObject, UNUserNotificationCenterDelegate {
    private let center = UNUserNotificationCenter.current()
    private weak var model: AppModel?
    /// Opens the main window, set by the app (which owns windows).
    var openMainWindow: (() -> Void)?
    /// Messages already notified, so edits and re-deliveries don't notify again.
    private var notified = Set<String>()

    /// Messages older than this when they reach the app are history, not news.
    private static let maxAge: TimeInterval = 120

    private static let category = "message"
    private static let replyAction = "reply"
    private static let markReadAction = "mark-read"

    init(model: AppModel) {
        self.model = model
        super.init()
        center.delegate = self
        let reply = UNTextInputNotificationAction(
            identifier: Self.replyAction, title: "Reply", options: [],
            textInputButtonTitle: "Send", textInputPlaceholder: "Message")
        let markRead = UNNotificationAction(identifier: Self.markReadAction, title: "Mark as Read", options: [])
        center.setNotificationCategories([
            UNNotificationCategory(identifier: Self.category, actions: [reply, markRead], intentIdentifiers: []),
        ])
    }

    func requestPermission() {
        center.requestAuthorization(options: [.alert, .sound, .badge]) { granted, error in
            log.notice("Notification permission: granted=\(granted), error=\(String(describing: error), privacy: .public)")
        }
    }

    /// Called for every message the core pushes. Notifies only new messages from others in
    /// chats that aren't muted and aren't on screen right now.
    func consider(_ msg: Message, in room: Room?) {
        guard !msg.isMine, !msg.deleted, !msg.edited, !notified.contains(msg.id) else { return }
        guard Date().timeIntervalSince(msg.date) < Self.maxAge else { return }
        if room?.muted == true { return }
        if let model, model.isLookingAt(msg.roomId) { return }
        notified.insert(msg.id)

        let content = UNMutableNotificationContent()
        let isDm = room?.isDm ?? true
        content.title = isDm ? (room?.name ?? msg.senderName) : (room?.name ?? "")
        content.body = isDm ? Self.text(of: msg) : "\(msg.senderName): \(Self.text(of: msg))"
        content.sound = .default
        content.threadIdentifier = msg.roomId
        content.categoryIdentifier = Self.category
        content.userInfo = ["room_id": msg.roomId]
        center.add(UNNotificationRequest(identifier: msg.id, content: content, trigger: nil)) { error in
            if let error { log.error("Couldn't post notification: \(error, privacy: .public)") }
            else { log.notice("Posted notification for a new message") }
        }
    }

    /// Posts a sample notification, to check that notifications reach the screen.
    func sendTest() {
        let content = UNMutableNotificationContent()
        content.title = "Superchat"
        content.body = "Notifications are working. New messages will show up like this."
        content.sound = .default
        center.add(UNNotificationRequest(identifier: "test-\(UUID().uuidString)", content: content, trigger: nil)) { error in
            if let error { log.error("Couldn't post test notification: \(error, privacy: .public)") }
            else { log.notice("Posted test notification") }
        }
    }

    /// Removes a chat's notifications once it has been read (here or on another device).
    func clear(roomID: String) {
        center.getDeliveredNotifications { delivered in
            let ids = delivered.filter { $0.request.content.threadIdentifier == roomID }.map(\.request.identifier)
            guard !ids.isEmpty else { return }
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ids)
        }
    }

    private static func text(of msg: Message) -> String {
        switch msg.msgtype {
        case "m.image": return msg.body.isEmpty || msg.body == msg.media?.name ? "📷 Photo" : "📷 \(msg.body)"
        case "m.video": return "🎥 Video"
        case "m.audio": return "🎤 Voice message"
        case "m.file": return "📎 \(msg.media?.name ?? msg.body)"
        case "m.location": return "📍 Location"
        default: return msg.body.isEmpty ? "Sticker" : msg.body
        }
    }

    // MARK: UNUserNotificationCenterDelegate

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        // We only post when the chat isn't on screen, so show it even while the app is active.
        completionHandler([.banner, .list, .sound])
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping () -> Void) {
        let roomID = response.notification.request.content.userInfo["room_id"] as? String
        let action = response.actionIdentifier
        let replyText = (response as? UNTextInputNotificationResponse)?.userText
        Task { @MainActor in
            defer { completionHandler() }
            guard let roomID, let model else { return }
            switch action {
            case Self.replyAction:
                let text = replyText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if !text.isEmpty { await model.send(text, to: roomID) }
                await model.forceMarkRead(roomID)
            case Self.markReadAction:
                await model.forceMarkRead(roomID)
            case UNNotificationDefaultActionIdentifier:
                openMainWindow?()
                model.open(roomID)
            default:
                break
            }
        }
    }
}
