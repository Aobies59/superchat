import Foundation

/// Bridge text that may be localized; we only show the English text.
struct LocalText: Decodable, Hashable {
    var text: String
    init(_ text: String) { self.text = text }
    init(from decoder: Decoder) throws {
        if let s = try? decoder.singleValueContainer().decode(String.self) {
            text = s
            return
        }
        let c = try decoder.container(keyedBy: CodingKeys.self)
        text = (try? c.decode(String.self, forKey: .text)) ?? ""
    }
    enum CodingKeys: String, CodingKey { case text }
}

// MARK: Networks and accounts

struct NetworkInfo: Decodable, Identifiable, Hashable {
    var id: String
    var name: String
    var url: String
    var available: Bool
    var error: String?
    var needsSetup: Bool
    var setup: NetworkSetup?
    var flows: [LoginFlow]?
    var accounts: [AccountInfo]
}

struct NetworkSetup: Decodable, Hashable {
    var title: String
    var description: String
    var url: String?
    var fields: [SetupField]
}

struct SetupField: Decodable, Hashable, Identifiable {
    var id: String
    var name: String
    var description: String?
    var type: String
    var secret: Bool?
}

struct LoginFlow: Decodable, Hashable, Identifiable {
    var id: String
    var name: LocalText
    var description: LocalText?
}

struct AccountInfo: Decodable, Hashable, Identifiable {
    var id: String
    var name: String
    var state: String
    var message: String?

    var isConnected: Bool { state == "CONNECTED" || state == "BACKFILLING" }
}

// MARK: Login

struct LoginResult: Decodable {
    var processId: String
    var step: LoginStep
}

struct LoginStep: Decodable {
    var type: String
    var stepId: String
    var instructions: LocalText?
    var userInput: UserInputParams?
    var displayAndWait: DisplayAndWaitParams?
    var cookies: CookiesParams?
    var complete: CompleteParams?
}

struct UserInputParams: Decodable {
    var fields: [InputField]
}

struct InputField: Decodable, Identifiable {
    var type: String
    var id: String
    var name: LocalText
    var description: LocalText?
    var defaultValue: String?
    var placeholder: LocalText?
    var optional: Bool?
    var options: [InputOption]?
}

struct InputOption: Decodable, Hashable {
    var value: String
    var label: LocalText
}

struct DisplayAndWaitParams: Decodable {
    var type: String
    var data: String?
}

/// A web sign-in: the page to open and the values to collect from it.
struct CookiesParams: Decodable {
    var url: String
    var userAgent: String?
    var userAgentHints: [String]?
    var initialCookies: [LoginCookie]?
    var fields: [CookieField]?
    var extractJs: String?
    var initJs: String?
    var waitForUrlPattern: String?
    var hidden: Bool?
    var jsRequired: Bool?
}

struct CookieField: Decodable {
    var id: String
    var required: Bool
    var sources: [CookieFieldSource]
    var pattern: String?
}

struct CookieFieldSource: Decodable {
    /// cookie, local_storage, request_header, request_body, redirect_url or special.
    var type: String
    var name: String
    var requestUrlRegex: String?
    var cookieDomain: String?
}

struct LoginCookie: Decodable {
    var name: String
    var value: String
    var domain: String
    var path: String?
    var secure: Bool?
    var httpOnly: Bool?
}

struct CompleteParams: Decodable {
    var userLoginId: String?
}

// MARK: Chats

struct Room: Decodable, Identifiable, Hashable {
    var id: String
    var network: String
    var accountId: String
    var name: String
    var avatar: String?
    var isDm: Bool
    var lastTs: Int64
    var preview: Preview?
    var unread: Int
    var markedUnread: Bool
    var pinned: Bool
    /// Position among pinned chats (lower first); ties fall back to latest activity.
    var pinOrder: Double?
    var lowPriority: Bool
    var archived: Bool
    var muted: Bool
    var tags: [String]
    var deleted: Bool?

    var isUnread: Bool { unread > 0 || markedUnread }
    var lastDate: Date { Date(timeIntervalSince1970: TimeInterval(lastTs) / 1000) }
}

struct Preview: Decodable, Hashable {
    var senderName: String
    var isMine: Bool
    var text: String
}

struct Message: Decodable, Identifiable, Hashable {
    var id: String
    var roomId: String
    var sender: String
    var senderName: String
    var senderAvatar: String?
    var isMine: Bool
    var ts: Int64
    var row: Int64
    var msgtype: String?
    var body: String
    var html: String?
    var media: Media?
    /// Media the network left out (Instagram reels and posts from history sync): "video",
    /// "image" or "media". Only a preview image is there until it's fetched.
    var unresolved: String?
    /// Link to the original post, for shared reels and posts.
    var externalUrl: String?
    var replyTo: String?
    var edited: Bool
    var deleted: Bool
    var reactions: [Reaction]
    var status: String
    var error: String?
    /// Whether the network lets you edit or delete your own message, and until when
    /// (milliseconds since the epoch; none when nil).
    var canEdit: Bool?
    var editDeadline: Int64?
    var canDelete: Bool?
    var deleteDeadline: Int64?
    /// Why your last edit or delete of this message failed.
    var actionError: String?

    var date: Date { Date(timeIntervalSince1970: TimeInterval(ts) / 1000) }

    /// Whether Edit should be offered now.
    var isEditable: Bool { canEdit == true && !deleted && Self.before(editDeadline) }
    /// Whether Delete should be offered now.
    var isDeletable: Bool { canDelete == true && !deleted && Self.before(deleteDeadline) }

    private static func before(_ deadline: Int64?) -> Bool {
        guard let deadline, deadline > 0 else { return true }
        return Date().timeIntervalSince1970 * 1000 < Double(deadline)
    }
}

struct Media: Decodable, Hashable {
    var path: String?
    var mime: String?
    var name: String?
    var size: Int?
    var width: Int?
    var height: Int?
    var duration: Int?
    var thumb: String?
}

struct Reaction: Decodable, Hashable {
    var key: String
    var count: Int
    var mine: Bool
}

// MARK: Contact panel

struct RoomInfo: Decodable {
    var roomId: String
    var network: String
    var account: String?
    var name: String
    var avatar: String?
    var isDm: Bool
    var topic: String?
    /// The other person, in 1:1 chats.
    var contact: Contact?
    var members: [Member]
}

struct Contact: Decodable {
    var id: String
    var name: String
    var avatar: String?
    var isBot: Bool
    var details: [ContactDetail]
}

struct ContactDetail: Decodable, Hashable {
    /// phone, username, email or timezone.
    var kind: String
    var label: String
    var value: String
}

struct Member: Decodable, Identifiable, Hashable {
    var userId: String
    var name: String
    var avatar: String?
    var isMe: Bool
    var id: String { userId }
}

struct SharedPage: Decodable {
    var messages: [Message]?
    var links: [SharedLink]?
    var next: SharedCursor?
}

struct SharedCursor: Decodable {
    var ts: Int64
    var row: Int64
}

struct SharedLink: Decodable, Identifiable, Hashable {
    var url: String
    var messageId: String
    var ts: Int64
    var row: Int64
    var senderName: String
    var text: String
    var id: String { messageId + "|" + url }
    var date: Date { Date(timeIntervalSince1970: TimeInterval(ts) / 1000) }
}

struct SyncStatus: Decodable, Equatable {
    var syncing: Bool
    var total: Int
    var done: Int
    var networks: [NetworkSync]
}

struct NetworkSync: Decodable, Equatable, Identifiable {
    var network: String
    var name: String
    var connecting: Bool
    var total: Int
    var done: Int
    var waiting: Int?
    var id: String { network }
}

/// The params of a pushed "event" notification.
/// How far another member of a chat has read (only some networks report this).
struct ReadReceipt: Decodable, Hashable {
    var userId: String
    var name: String
    var avatar: String?
    var eventId: String
    var ts: Int64
}

/// Someone started or stopped typing in a chat.
struct TypingUpdate: Decodable {
    var userId: String
    var name: String?
    var typing: Bool
    /// Seconds the indicator stays without another update.
    var timeout: Int?
}

struct CoreEvent: Decodable {
    var type: String
    var typing: TypingUpdate?
    var receipts: [ReadReceipt]?
    var sync: SyncStatus?
    var rooms: [Room]?
    var messages: [Message]?
    var roomId: String?
    var networks: [NetworkInfo]?
}
