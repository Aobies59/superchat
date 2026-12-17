import AppKit
import Foundation
import Observation

enum InboxFilter: Hashable {
    case inbox, lowPriority, archive
    case network(String)
}

@MainActor
@Observable
final class AppModel {
    enum Status: Equatable {
        case starting
        case ready
        case failed(String)
    }

    let core = CoreClient()
    var status: Status = .starting
    var networks: [NetworkInfo] = []
    var sync: SyncStatus?
    private(set) var roomsByID: [String: Room] = [:]
    var filter: InboxFilter = .inbox
    /// Text in the chat list's search field. While it isn't empty, the list shows every chat
    /// whose name matches, from every tab.
    var searchText = ""
    /// Bumped by the Find Chat command to move focus into the search field.
    var searchFocusRequest = 0
    var isSearching: Bool { !searchQuery.isEmpty }
    private var searchQuery: String { searchText.trimmingCharacters(in: .whitespacesAndNewlines) }
    var selectedRoomID: String? {
        didSet {
            guard selectedRoomID != oldValue else { return }
            replyingTo = nil
            editing = nil
            // The previous chat stays on screen until the new one's first page is here, then
            // both swap at once: no blank frame in between.
            earlyMessages = []
            stopTyping()
            Task { await loadMessages() }
        }
    }
    /// Who is typing, per chat.
    private(set) var typing: [String: [TypingPerson]] = [:]
    /// When each person's typing indicator expires, by "room|user".
    @ObservationIgnored private var typingUntil: [String: Date] = [:]
    /// Other members' read positions in the open chat.
    private(set) var receipts: [ReadReceipt] = []
    private var myTyping: (roomID: String, sentAt: Date)?
    private var myTypingStop: Task<Void, Never>?
    /// The message the composer is replying to, if any.
    var replyingTo: Message? {
        didSet { if replyingTo != nil { editing = nil } }
    }
    /// Your message being edited in the composer, if any.
    var editing: Message? {
        didSet { if editing != nil { replyingTo = nil } }
    }
    /// Bumped to put the cursor in the composer (e.g. after choosing Reply on a message).
    var composerFocusRequest = 0
    /// The shown chat's messages (the `loadedRoomID` chat, which lags the selection while the
    /// newly selected chat's first page loads).
    private(set) var messages: [Message] = []
    /// The chat on screen: the one whose first page `messages` holds.
    private(set) var loadedRoomID: String?
    /// Messages of the selected chat that arrived as events before its first page did.
    @ObservationIgnored private var earlyMessages: [Message] = []
    private(set) var hasOlderMessages = true
    /// Whether the contact panel is open beside the chat. It stays open across chats.
    var showingContactInfo = UserDefaults.standard.bool(forKey: "showingContactInfo") {
        didSet { UserDefaults.standard.set(showingContactInfo, forKey: "showingContactInfo") }
    }
    var showingAccounts = false
    var showingAddAccount = false

    /// Whether Esc has something to do in the main window (sheets handle their own Esc).
    var canEscape: Bool {
        !showingAccounts && !showingAddAccount && (isSearching || replyingTo != nil || editing != nil || selectedRoomID != nil)
    }

    /// Esc steps back one level: clears the search, then cancels a reply, then closes the chat
    /// (back to "Select a chat").
    func escape() {
        if !searchText.isEmpty {
            searchText = ""
        } else if replyingTo != nil {
            replyingTo = nil
        } else if editing != nil {
            editing = nil
        } else {
            selectedRoomID = nil
        }
    }
    var lastError: String?

    @ObservationIgnored private(set) var notifier: Notifier!

    init() {
        notifier = Notifier(model: self)
        core.onEvent = { [weak self] event in
            Task { @MainActor in self?.handle(event) }
        }
        core.onDisconnect = { [weak self] in
            Task { @MainActor in self?.status = .failed("Lost connection to the Superchat core.") }
        }
    }

    private var startedOnce = false

    /// Starts the core the first time the app needs it. Reopening the window doesn't restart it.
    func startIfNeeded() async {
        guard !startedOnce else { return }
        startedOnce = true
        await start()
    }

    /// Unread chats across the inbox, for the menu bar icon.
    var totalUnread: Int { unreadCount(.inbox) }

    func start() async {
        status = .starting
        notifier.requestPermission()
        do {
            try await core.start()
            status = .ready
            await refreshNetworks()
            await refreshRooms()
            sync = try? await core.call("sync.status")
        } catch {
            status = .failed(error.localizedDescription)
        }
    }

    // MARK: Data

    var rooms: [Room] {
        if isSearching { return searchResults }
        return roomsByID.values
            .filter { room in
                switch filter {
                case .inbox: !room.archived && !room.lowPriority
                case .lowPriority: room.lowPriority && !room.archived
                case .archive: room.archived
                case .network(let id): room.network == id && !room.archived
                }
            }
            .sorted { a, b in
                if a.pinned != b.pinned { return a.pinned }
                if a.pinned, (a.pinOrder ?? 0) != (b.pinOrder ?? 0) { return (a.pinOrder ?? 0) < (b.pinOrder ?? 0) }
                return a.lastTs > b.lastTs
            }
    }

    /// Chats whose name matches the search, ignoring case and accents. Names that start with
    /// the search come first, then the rest; each group by latest activity.
    private var searchResults: [Room] {
        let query = searchQuery
        let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
        return roomsByID.values
            .filter { $0.deleted != true && $0.name.range(of: query, options: options) != nil }
            .sorted { a, b in
                let aPrefix = a.name.range(of: query, options: options.union(.anchored)) != nil
                let bPrefix = b.name.range(of: query, options: options.union(.anchored)) != nil
                if aPrefix != bPrefix { return aPrefix }
                return a.lastTs > b.lastTs
            }
    }

    var selectedRoom: Room? { selectedRoomID.flatMap { roomsByID[$0] } }
    /// The chat on screen. Lags `selectedRoom` for the few milliseconds its first page takes.
    var shownRoom: Room? { selectedRoomID == nil ? nil : loadedRoomID.flatMap { roomsByID[$0] } }

    func unreadCount(_ filter: InboxFilter) -> Int {
        roomsByID.values.filter { room in
            guard room.isUnread, !room.muted else { return false }
            switch filter {
            case .inbox: return !room.archived && !room.lowPriority
            case .lowPriority: return room.lowPriority && !room.archived
            case .archive: return false
            case .network(let id): return room.network == id && !room.archived
            }
        }.count
    }

    var connectedNetworks: [NetworkInfo] { networks.filter { !$0.accounts.isEmpty } }

    func network(_ id: String) -> NetworkInfo? { networks.first { $0.id == id } }

    func refreshNetworks() async {
        do { networks = try await core.call("networks.list") } catch { report(error) }
    }

    func refreshRooms() async {
        do {
            let list: [Room] = try await core.call("rooms.list")
            roomsByID = Dictionary(uniqueKeysWithValues: list.map { ($0.id, $0) })
        } catch { report(error) }
    }

    func loadMessages() async {
        guard let roomID = selectedRoomID else {
            messages = []
            receipts = []
            loadedRoomID = nil
            return
        }
        do {
            // Messages and read receipts arrive together, so the list is laid out only once.
            async let fetchedReceipts: [ReadReceipt]? = try? core.call("room.receipts", ["room_id": roomID])
            let page: [Message] = try await core.call("messages.list", ["room_id": roomID, "limit": 50])
            let r = await fetchedReceipts
            guard selectedRoomID == roomID else { return }
            if loadedRoomID == roomID {
                messages = page  // a reload (the timeline was reset)
            } else {
                // Keep anything that arrived as an event while the first page was loading.
                let paged = Set(page.map(\.id))
                let early = earlyMessages.filter { !paged.contains($0.id) }
                earlyMessages = []
                messages = early.isEmpty ? page : (page + early).sorted { ($0.ts, $0.row) < ($1.ts, $1.row) }
            }
            hasOlderMessages = page.count == 50
            receipts = r ?? []
            loadedRoomID = roomID
            await markRead(roomID)
        } catch {
            report(error)
            // Show the chat anyway (empty), rather than leaving the previous one up.
            if selectedRoomID == roomID, loadedRoomID != roomID {
                messages = []
                receipts = []
                loadedRoomID = roomID
            }
        }
    }

    func loadOlderMessages() async {
        guard let roomID = loadedRoomID, roomID == selectedRoomID, let first = messages.first else { return }
        do {
            let page: [Message] = try await core.call("messages.list", [
                "room_id": roomID, "limit": 50, "before_ts": first.ts, "before_row": first.row,
            ])
            guard selectedRoomID == roomID else { return }
            messages.insert(contentsOf: page, at: 0)
            hasOlderMessages = page.count == 50
        } catch { report(error) }
    }

    func markRead(_ roomID: String) async {
        guard let room = roomsByID[roomID], room.isUnread else { return }
        _ = try? await core.callRaw("room.mark_read", ["room_id": roomID])
    }

    // MARK: Chat list actions

    func markUnread(_ roomID: String) async {
        // An open chat is marked read as soon as a message arrives, so close it first.
        if selectedRoomID == roomID { selectedRoomID = nil }
        await roomAction("room.mark_unread", ["room_id": roomID])
    }

    func forceMarkRead(_ roomID: String) async {
        await roomAction("room.mark_read", ["room_id": roomID])
    }

    func setArchived(_ roomID: String, _ archived: Bool) async {
        if archived, selectedRoomID == roomID { selectedRoomID = nil }
        await roomAction("room.archive", ["room_id": roomID, "archived": archived])
    }

    func setPinned(_ roomID: String, _ pinned: Bool) async {
        await roomAction("room.pin", ["room_id": roomID, "pinned": pinned])
    }

    /// Moves pinned chats within the pinned group, from a drag in the chat list.
    func movePinned(_ pinned: [Room], from source: IndexSet, to destination: Int) {
        var ordered = pinned
        ordered.move(fromOffsets: source, toOffset: destination)
        // Update right away so the row doesn't jump back while the core saves the order.
        for (i, room) in ordered.enumerated() { roomsByID[room.id]?.pinOrder = Double(i) }
        Task { await roomAction("room.reorder_pins", ["room_ids": ordered.map(\.id)]) }
    }

    func setLowPriority(_ roomID: String, _ on: Bool) async {
        if on, selectedRoomID == roomID, filter != .lowPriority { selectedRoomID = nil }
        await roomAction("room.low_priority", ["room_id": roomID, "low_priority": on])
    }

    /// Sends a message that failed once more.
    func retrySend(_ message: Message) async {
        if let i = messages.firstIndex(where: { $0.id == message.id }) {
            messages[i].status = "pending"
            messages[i].error = nil
        }
        await roomAction("message.retry", ["event_id": message.id])
    }

    /// Removes a message that failed to send. It never reached the network.
    func cancelSend(_ message: Message) async {
        messages.removeAll { $0.id == message.id }
        await roomAction("message.cancel", ["event_id": message.id])
    }

    /// Messages whose left-out media was already requested, so scrolling past them again
    /// doesn't ask the network twice. Value: whether the request failed.
    var mediaRequests: [String: Bool] = [:]

    /// Asks the bridge to fetch a reel or post that came in as a preview only. The message
    /// updates itself when the media arrives.
    func resolveMedia(_ messageID: String) {
        guard mediaRequests[messageID] == nil else { return }
        mediaRequests[messageID] = false
        Task {
            do {
                _ = try await core.callRaw("message.resolve_media", ["event_id": messageID])
            } catch {
                mediaRequests[messageID] = true
            }
        }
    }

    private func roomAction(_ method: String, _ params: [String: Any]) async {
        do { _ = try await core.callRaw(method, params) } catch { report(error) }
    }

    /// Whether the user is looking at this chat right now: it's open and the window is in front.
    func isLookingAt(_ roomID: String) -> Bool {
        selectedRoomID == roomID && NSApp.isActive && NSApp.keyWindow?.isMainSuperchatWindow == true
    }

    /// Opens a chat, e.g. from a notification.
    func open(_ roomID: String) {
        searchText = ""
        selectedRoomID = roomID
    }

    /// The main window came to the front: the open chat is now being read.
    func mainWindowBecameKey() {
        guard let roomID = selectedRoomID else { return }
        Task { await markRead(roomID) }
    }

    func send(_ text: String, to roomID: String) async {
        do { _ = try await core.callRaw("message.send", ["room_id": roomID, "text": text]) } catch { report(error) }
    }

    func send(_ text: String, replyTo: String? = nil) async {
        guard let roomID = shownRoom?.id else { return }
        stopTyping()
        var params: [String: Any] = ["room_id": roomID, "text": text]
        if let replyTo { params["reply_to"] = replyTo }
        do { _ = try await core.callRaw("message.send", params) } catch { report(error) }
    }

    func sendFile(_ file: Attachment, to roomID: String, caption: String?, replyTo: String?) async {
        stopTyping()
        var params: [String: Any] = ["room_id": roomID, "path": file.url.path, "name": file.name]
        if let caption { params["caption"] = caption }
        if let replyTo { params["reply_to"] = replyTo }
        do { _ = try await core.callRaw("message.send_file", params) } catch { report(error) }
    }

    /// Puts your message in the composer to be edited.
    func startEditing(_ message: Message) {
        guard message.isEditable else { return }
        editing = message
        composerFocusRequest += 1
    }

    /// Your latest message that can still be edited (for ↑ in an empty composer).
    var lastEditableMessage: Message? {
        messages.last { $0.isMine && $0.isEditable }
    }

    func edit(_ message: Message, to text: String) async {
        stopTyping()
        do {
            _ = try await core.callRaw("message.edit", ["room_id": message.roomId, "event_id": message.id, "text": text])
        } catch { report(error) }
    }

    /// Asks, then deletes your message for everyone in the chat, on the network too.
    func confirmDelete(_ message: Message) {
        let alert = NSAlert()
        alert.messageText = "Delete this message for everyone?"
        let networkName = roomsByID[message.roomId].flatMap { network($0.network)?.name }
        alert.informativeText = "It will also be deleted on \(networkName ?? "the network")."
        alert.addButton(withTitle: "Delete").hasDestructiveAction = true
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        if editing?.id == message.id { editing = nil }
        Task {
            do {
                _ = try await core.callRaw("message.delete", ["room_id": message.roomId, "event_id": message.id])
            } catch { report(error) }
        }
    }

    func toggleReaction(_ message: Message, key: String) async {
        let mine = message.reactions.contains { $0.key == key && $0.mine }
        do {
            _ = try await core.callRaw("message.react", [
                "room_id": message.roomId, "event_id": message.id, "key": key, "remove": mine,
            ])
        } catch { report(error) }
    }

    func logout(network: String, account: String) async {
        do {
            _ = try await core.callRaw("logout", ["network": network, "account_id": account])
            await refreshNetworks()
        } catch { report(error) }
    }

    func report(_ error: Error) {
        lastError = error.localizedDescription
    }

    // MARK: Events

    private func handle(_ event: CoreEvent) {
        switch event.type {
        case "rooms":
            for room in event.rooms ?? [] {
                if room.deleted == true {
                    roomsByID.removeValue(forKey: room.id)
                    if selectedRoomID == room.id { selectedRoomID = nil }
                } else {
                    let current = roomsByID[room.id]
                    if current?.isUnread == true, !room.isUnread { notifier.clear(roomID: room.id) }
                    // An update that changes nothing shouldn't redraw the chat list.
                    if current != room { roomsByID[room.id] = room }
                }
            }
        case "messages":
            for msg in event.messages ?? [] {
                notifier.consider(msg, in: roomsByID[msg.roomId])
                // A message from someone ends their typing indicator.
                if typing[msg.roomId]?.contains(where: { $0.id == msg.sender }) == true {
                    typing[msg.roomId]?.removeAll { $0.id == msg.sender }
                    if typing[msg.roomId]?.isEmpty == true { typing[msg.roomId] = nil }
                }
            }
            guard let roomID = event.roomId, roomID == selectedRoomID else { return }
            guard loadedRoomID == roomID else {
                // Its first page is still loading: hold these until it's here.
                for msg in event.messages ?? [] {
                    earlyMessages.removeAll { $0.id == msg.id }
                    earlyMessages.append(msg)
                }
                return
            }
            var changed = false
            for msg in event.messages ?? [] {
                if let i = messages.lastIndex(where: { $0.id == msg.id }) {
                    if messages[i] != msg { messages[i] = msg }
                } else {
                    messages.append(msg)
                    changed = true
                }
            }
            if changed {
                // New messages almost always arrive in order, so check before sorting.
                let inOrder = zip(messages, messages.dropFirst()).allSatisfy { ($0.ts, $0.row) <= ($1.ts, $1.row) }
                if !inOrder { messages.sort { ($0.ts, $0.row) < ($1.ts, $1.row) } }
                // Only counts as read if the window is in front; otherwise it waits until it is.
                if isLookingAt(roomID) { Task { await markRead(roomID) } }
            }
        case "typing":
            if let roomID = event.roomId, let t = event.typing { updateTyping(t, in: roomID) }
        case "receipts":
            if let roomID = event.roomId, roomID == selectedRoomID, roomID == loadedRoomID { receipts = event.receipts ?? [] }
        case "timeline_reset":
            if event.roomId == selectedRoomID { Task { await loadMessages() } }
        case "networks":
            if let nets = event.networks { networks = nets }
        case "sync":
            sync = event.sync
        default:
            break
        }
    }
}

// MARK: - Typing

struct TypingPerson: Identifiable, Equatable {
    var id: String
    var name: String
}

extension AppModel {
    fileprivate func updateTyping(_ t: TypingUpdate, in roomID: String) {
        var people = typing[roomID] ?? []
        people.removeAll { $0.id == t.userId }
        let key = roomID + "|" + t.userId
        if t.typing {
            // Networks resend typing while it continues; drop it if they go quiet. The deadline
            // is kept outside the observed list, so a repeat only redraws if who is typing changed.
            let seconds = min(max(t.timeout ?? 6, 3), 30)
            let until = Date().addingTimeInterval(TimeInterval(seconds))
            typingUntil[key] = until
            people.append(TypingPerson(id: t.userId, name: t.name ?? ""))
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(seconds))
                guard let self, let deadline = self.typingUntil[key], deadline <= Date() else { return }
                self.typingUntil[key] = nil
                self.typing[roomID]?.removeAll { $0.id == t.userId }
                if self.typing[roomID]?.isEmpty == true { self.typing[roomID] = nil }
            }
        } else {
            typingUntil[key] = nil
        }
        let new = people.isEmpty ? nil : people
        if typing[roomID]?.sorted(by: { $0.id < $1.id }) != new?.sorted(by: { $0.id < $1.id }) {
            typing[roomID] = new
        }
    }

    /// "Alex is typing…", or nil when nobody is.
    func typingText(roomID: String, isDm: Bool) -> String? {
        guard let people = typing[roomID], !people.isEmpty else { return nil }
        if isDm { return "typing…" }
        let names = people.map(\.name).filter { !$0.isEmpty }
        switch names.count {
        case 0: return "Someone is typing…"
        case 1: return "\(names[0]) is typing…"
        case 2: return "\(names[0]) and \(names[1]) are typing…"
        default: return "Several people are typing…"
        }
    }

    /// Called as the composer's text changes: tells the network you're typing, and that you
    /// stopped once the text is cleared or you pause for a few seconds.
    func composerChanged(_ text: String) {
        guard let roomID = shownRoom?.id else { return }
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            stopTyping()
            return
        }
        if myTyping?.roomID != roomID || Date().timeIntervalSince(myTyping!.sentAt) > 4 {
            myTyping = (roomID, Date())
            sendTyping(true, in: roomID)
        }
        myTypingStop?.cancel()
        myTypingStop = Task { [weak self] in
            try? await Task.sleep(for: .seconds(6))
            guard !Task.isCancelled else { return }
            self?.stopTyping()
        }
    }

    func stopTyping() {
        myTypingStop?.cancel()
        myTypingStop = nil
        guard let current = myTyping else { return }
        myTyping = nil
        sendTyping(false, in: current.roomID)
    }

    private func sendTyping(_ on: Bool, in roomID: String) {
        Task { _ = try? await core.callRaw("room.typing", ["room_id": roomID, "typing": on]) }
    }
}
