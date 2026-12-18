import SwiftUI

/// Beeper-style layout: sidebar (inboxes and networks), chat list, chat view.
struct RootView: View {
    @Environment(AppModel.self) private var model
    @State private var columnVisibility: NavigationSplitViewVisibility = .all
    /// The sidebar's width as last laid out; a reference so tracking it doesn't redraw.
    @State private var sidebar = SidebarSize()

    var body: some View {
        @Bindable var model = model
        Group {
            switch model.status {
            case .starting:
                VStack(spacing: 12) {
                    ProgressView()
                    Text("Starting Superchat…").foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .failed(let why):
                ContentUnavailableView {
                    Label("Superchat couldn't start", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(why)
                } actions: {
                    Button("Try again") { Task { await model.start() } }
                }
            case .ready:
                NavigationSplitView(columnVisibility: $columnVisibility) {
                    Sidebar()
                        .toolbar(removing: .sidebarToggle)
                        .navigationSplitViewColumnWidth(min: 190, ideal: 210, max: 260)
                } content: {
                    ChatList()
                        // Where the chat list starts is how wide the sidebar column is.
                        .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).minX } action: { x in
                            if x > 0 { sidebar.width = x }
                        }
                        .toolbar {
                            ToolbarItem(placement: .navigation) {
                                Button(action: toggleSidebar) {
                                    Label(columnVisibility == .all ? "Hide Sidebar" : "Show Sidebar",
                                          systemImage: "sidebar.left")
                                }
                                .help(columnVisibility == .all ? "Hide the sidebar" : "Show the sidebar")
                                .keyboardShortcut("s", modifiers: [.command, .control])
                            }
                        }
                        .navigationSplitViewColumnWidth(min: 280, ideal: 340, max: 460)
                } detail: {
                    // Recent chats stay built, stacked and hidden; switching only changes which
                    // one is visible, so it shows in the same frame as the click. Stable order
                    // (by id), so switching never moves views around.
                    ZStack {
                        ForEach(model.liveRoomIDs.sorted(), id: \.self) { roomID in
                            if let room = model.roomsByID[roomID] {
                                let active = roomID == model.shownRoomID
                                ChatView(room: room, store: model.store(for: roomID), isActive: active)
                                    .opacity(active ? 1 : 0)
                                    .allowsHitTesting(active)
                                    .accessibilityHidden(!active)
                                    .zIndex(active ? 1 : 0)
                            }
                        }
                        if model.shownRoom == nil {
                            ContentUnavailableView("Select a chat", systemImage: "text.bubble")
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                                .background(.background)
                                .zIndex(2)
                        }
                    }
                    .modifier(ChatChrome(room: model.shownRoom))
                }
            }
        }
        .sheet(isPresented: $model.showingAccounts) { AccountsView() }
        .sheet(isPresented: Binding(
            get: { model.showingAddAccount && !model.showingAccounts },
            set: { model.showingAddAccount = $0 }
        )) { AddAccountView() }
        .alert("Something went wrong", isPresented: Binding(
            get: { model.lastError != nil }, set: { if !$0 { model.lastError = nil } }
        )) {
            Button("OK") { model.lastError = nil }
        } message: {
            Text(model.lastError ?? "")
        }
    }
}

/// The sidebar's last laid-out width.
private final class SidebarSize {
    var width: CGFloat = 210
}

extension RootView {
    /// Shows or hides the sidebar by growing or shrinking the window by the sidebar's width
    /// (on its left side), so the chat list and the chat keep their size and place. Squeezing
    /// the chat instead re-wrapped every message on every frame of the slide, which lagged.
    /// Where the screen has no room to grow, the window grows as far as it can.
    private func toggleSidebar() {
        let show = columnVisibility != .all
        if let window = NSApp.windows.first(where: { $0.isMainSuperchatWindow }), let screen = window.screen,
           !window.styleMask.contains(.fullScreen), !window.isZoomed {
            var frame = window.frame
            let visible = screen.visibleFrame
            if show {
                let grow = max(0, min(sidebar.width, visible.width - frame.width))
                frame.size.width += grow
                frame.origin.x -= grow
                if frame.minX < visible.minX { frame.origin.x = visible.minX }
            } else {
                frame.size.width -= sidebar.width
                frame.origin.x += sidebar.width
            }
            window.setFrame(frame, display: true)
        }
        var instant = Transaction()
        instant.disablesAnimations = true
        withTransaction(instant) { columnVisibility = show ? .all : .doubleColumn }
    }
}

private struct Sidebar: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        List(selection: $model.filter) {
            Section {
                row("Inbox", "tray.fill", .inbox)
                row("Low Priority", "arrow.down.circle", .lowPriority)
                row("Archive", "archivebox", .archive)
            }
            if !model.connectedNetworks.isEmpty {
                Section("Networks") {
                    ForEach(model.connectedNetworks) { net in
                        HStack(spacing: 8) {
                            NetworkIcon(network: net.id, size: 18)
                            Text(net.name)
                            Spacer()
                            badge(model.unreadCount(.network(net.id)))
                            if net.accounts.contains(where: { !$0.isConnected }) {
                                Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.orange)
                                    .help("An account needs attention")
                            }
                        }
                        .tag(InboxFilter.network(net.id))
                    }
                }
            }
        }
        .safeAreaInset(edge: .bottom) {
            VStack(spacing: 0) {
            if let sync = model.sync, sync.syncing {
                SyncProgress(sync: sync)
                Divider()
            }
            HStack {
                Button { model.showingAddAccount = true } label: { Label("Add account", systemImage: "plus") }
                Spacer()
                Button { model.showingAccounts = true } label: { Image(systemName: "person.2") }
                    .help("Accounts")
            }
            .buttonStyle(.borderless)
            .padding(12)
            }
            .animation(.default, value: model.sync?.syncing)
        }
    }

    private func row(_ title: String, _ symbol: String, _ filter: InboxFilter) -> some View {
        HStack {
            Label(title, systemImage: symbol)
            Spacer()
            badge(model.unreadCount(filter))
        }
        .tag(filter)
    }

    @ViewBuilder private func badge(_ n: Int) -> some View {
        if n > 0 {
            Text("\(n)").font(.caption2.bold()).monospacedDigit()
                .padding(.horizontal, 6).padding(.vertical, 1)
                .background(Capsule().fill(.secondary.opacity(0.25)))
        }
    }
}

private struct ChatList: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        let rooms = model.rooms
        // The search field sits above the list, not over it, so chats never scroll under it.
        VStack(spacing: 0) {
            ChatSearchField(text: $model.searchText, focusRequest: model.searchFocusRequest)
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
            Divider()
            chatListContent(rooms)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .navigationTitle(title)
    }

    @ViewBuilder
    private func chatListContent(_ rooms: [Room]) -> some View {
        @Bindable var model = model
        Group {
            if rooms.isEmpty {
                if model.connectedNetworks.isEmpty {
                    ContentUnavailableView {
                        Label("No chats yet", systemImage: "bubble.left.and.bubble.right")
                    } description: {
                        Text("Connect an account to bring your chats here.")
                    } actions: {
                        Button("Add account") { model.showingAddAccount = true }
                    }
                } else if model.isSearching {
                    ContentUnavailableView.search(text: model.searchText)
                } else {
                    ContentUnavailableView("Nothing here", systemImage: "tray")
                }
            } else {
                ScrollViewReader { proxy in
                    // Pinned chats can be dragged to reorder them (not in search results,
                    // which are ordered by how well they match).
                    let pinned = model.isSearching ? [] : rooms.filter(\.pinned)
                    let others = model.isSearching ? rooms : rooms.filter { !$0.pinned }
                    List(selection: $model.selectedRoomID) {
                        ForEach(pinned) { room in chatRow(room) }
                            .onMove { source, destination in
                                model.movePinned(pinned, from: source, to: destination)
                            }
                        ForEach(others) { room in chatRow(room) }
                    }
                    .listStyle(.inset)
                    // Clicking a chat never puts the keyboard in the list: the composer takes it.
                    // Otherwise the selection shows blue (list focused) for a moment, then grey.
                    .focusable(false)
                    // A new search or tab starts at the top, not where the old list was scrolled.
                    .onChange(of: model.searchText) { scrollToTop(proxy) }
                    .onChange(of: model.filter) { scrollToTop(proxy) }
                }
            }
        }
    }

    private func chatRow(_ room: Room) -> some View {
        ChatRow(room: room, showsLocation: model.isSearching).tag(room.id)
            .contextMenu { ChatActions(room: room) }
            .id(room.id)
    }

    private func scrollToTop(_ proxy: ScrollViewProxy) {
        guard let first = model.rooms.first?.id else { return }
        proxy.scrollTo(first, anchor: .top)
    }

    private var title: String {
        if model.isSearching { return "Search" }
        return switch model.filter {
        case .inbox: "Inbox"
        case .lowPriority: "Low Priority"
        case .archive: "Archive"
        case .network(let id): model.network(id)?.name ?? id
        }
    }
}

private struct ChatRow: View {
    let room: Room
    /// Marks chats that live outside the inbox (archive, low priority), for search results.
    var showsLocation = false

    var body: some View {
        HStack(spacing: 10) {
            AvatarView(name: room.name, path: room.avatar, network: room.network, size: 42)
            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Text(room.name).font(.body.weight(room.isUnread ? .semibold : .regular)).lineLimit(1)
                    if room.muted { Image(systemName: "bell.slash").font(.caption).foregroundStyle(.secondary) }
                    Spacer()
                    if showsLocation, room.archived {
                        Image(systemName: "archivebox").font(.caption).foregroundStyle(.secondary)
                            .help("Archived")
                    } else if showsLocation, room.lowPriority {
                        Image(systemName: "arrow.down.circle").font(.caption).foregroundStyle(.secondary)
                            .help("Low priority")
                    }
                    Text(Self.shortTime(room.lastDate)).font(.caption).foregroundStyle(.secondary)
                }
                HStack {
                    ChatRowPreview(roomID: room.id, isDm: room.isDm, preview: previewText)
                    Spacer()
                    if room.pinned { Image(systemName: "pin.fill").font(.caption2).foregroundStyle(.secondary) }
                    if room.unread > 0 {
                        Text("\(room.unread)").font(.caption2.bold()).monospacedDigit().foregroundStyle(.white)
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(Capsule().fill(room.muted ? Color.secondary : Color.accentColor))
                    } else if room.markedUnread {
                        Circle().fill(Color.accentColor).frame(width: 9, height: 9)
                    }
                }
            }
        }
        .padding(.vertical, 4)
    }

    private var previewText: String {
        guard let p = room.preview else { return "" }
        if p.isMine { return "You: \(p.text)" }
        return room.isDm ? p.text : "\(p.senderName): \(p.text)"
    }

    static func shortTime(_ date: Date) -> String {
        let cal = Calendar.current
        if cal.isDateInToday(date) { return date.formatted(date: .omitted, time: .shortened) }
        if cal.isDateInYesterday(date) { return "Yesterday" }
        if let days = cal.dateComponents([.day], from: date, to: .now).day, days < 7 {
            return date.formatted(.dateTime.weekday(.abbreviated))
        }
        return date.formatted(date: .numeric, time: .omitted)
    }
}

/// A chat's last message under its name, or "typing…" while someone is. Kept apart so a
/// typing event (they come for every chat) redraws only this line, not every row.
private struct ChatRowPreview: View {
    @Environment(AppModel.self) private var model
    let roomID: String
    let isDm: Bool
    let preview: String

    var body: some View {
        if let typing = model.typingText(roomID: roomID, isDm: isDm) {
            Text(typing).font(.callout).italic().foregroundStyle(.tint).lineLimit(2)
        } else {
            Text(preview).font(.callout).foregroundStyle(.secondary).lineLimit(2)
        }
    }
}

/// Shows history sync progress at the bottom of the sidebar while any network is syncing.
private struct SyncProgress: View {
    let sync: SyncStatus

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                ProgressView().controlSize(.mini)
                Text(title).font(.caption.weight(.medium)).lineLimit(1)
            }
            if sync.total > 0 {
                ProgressView(value: Double(sync.done), total: Double(sync.total))
                    .progressViewStyle(.linear)
                Text("\(sync.done) of \(sync.total) chats synced")
                    .font(.caption2).foregroundStyle(.secondary).monospacedDigit()
            } else {
                ProgressView().progressViewStyle(.linear)
                Text("Fetching your chats…").font(.caption2).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .help(sync.networks.map { n in
            guard n.total > 0 else { return "\(n.name): connecting" }
            let waiting = n.waiting ?? 0
            let retry = waiting == 0 ? "" : waiting == 1
                ? " (1 chat will retry later)" : " (\(waiting) chats will retry later)"
            return "\(n.name): \(n.done) of \(n.total) chats\(retry)"
        }.joined(separator: "\n"))
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }

    private var title: String {
        let names = sync.networks.map(\.name)
        switch names.count {
        case 0: return "Syncing…"
        case 1: return sync.networks[0].connecting && sync.networks[0].total == 0
            ? "Connecting to \(names[0])…" : "Syncing \(names[0])…"
        default: return "Syncing \(names.count) networks…"
        }
    }
}

/// The right-click menu of a chat in the list.
private struct ChatActions: View {
    @Environment(AppModel.self) private var model
    let room: Room

    var body: some View {
        if room.isUnread {
            Button("Mark as Read", systemImage: "envelope.open") {
                Task { await model.forceMarkRead(room.id) }
            }
        } else {
            Button("Mark as Unread", systemImage: "envelope.badge") {
                Task { await model.markUnread(room.id) }
            }
        }
        if room.pinned {
            Button("Unpin", systemImage: "pin.slash") {
                Task { await model.setPinned(room.id, false) }
            }
        } else {
            Button("Pin", systemImage: "pin") {
                Task { await model.setPinned(room.id, true) }
            }
        }
        Divider()
        if room.archived {
            Button("Move to Inbox", systemImage: "tray.and.arrow.up") {
                Task { await model.setArchived(room.id, false) }
            }
        } else {
            Button("Archive", systemImage: "archivebox") {
                Task { await model.setArchived(room.id, true) }
            }
        }
        if room.lowPriority {
            Button("Remove from Low Priority", systemImage: "arrow.up.circle") {
                Task { await model.setLowPriority(room.id, false) }
            }
        } else {
            Button("Move to Low Priority", systemImage: "arrow.down.circle") {
                Task { await model.setLowPriority(room.id, true) }
            }
        }
    }
}

/// The search field at the top of the chat list. Esc clears it.
private struct ChatSearchField: View {
    @Binding var text: String
    let focusRequest: Int
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("Search chats", text: $text)
                .textFieldStyle(.plain)
                .focused($focused)
                .onExitCommand { text = ""; focused = false }
            if !text.isEmpty {
                Button { text = "" } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Clear search")
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(RoundedRectangle(cornerRadius: 8).fill(.quaternary.opacity(0.6)))
        .onChange(of: focusRequest) { focused = true }
    }
}
