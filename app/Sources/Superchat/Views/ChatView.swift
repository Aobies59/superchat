import AVKit
import SwiftUI
import UniformTypeIdentifiers

/// A chat: messages with bubbles, reactions and a composer.
///
/// The view is split so each part redraws only for its own changes: the message list doesn't
/// redraw on every keystroke in the composer (the draft lives in `Composer`), and "typing…"
/// events, which arrive for every chat, only redraw the small rows that show them.
struct ChatView: View {
    @Environment(AppModel.self) private var model
    let room: Room
    let store: ChatStore
    /// Whether this is the chat on screen. Recent chats stay built but hidden, so switching to
    /// one only flips this.
    let isActive: Bool
    /// Images and files pasted or dropped, waiting to be sent.
    @State private var attachments: [Attachment] = []

    /// The contact panel's width. It slides in over the chat; only once it's in place does the
    /// chat narrow to make room, in one step. Animating the chat's width instead re-wraps every
    /// visible bubble and re-follows the bottom on each frame, which made the slide jitter.
    private static let panelWidth: CGFloat = 320
    /// Whether the panel is on screen (it animates).
    @State private var panelShown = false
    /// Whether the chat has made room for the panel (it doesn't animate).
    @State private var panelReserved = false

    var body: some View {
        ZStack(alignment: .trailing) {
            chat
                .padding(.trailing, panelReserved ? Self.panelWidth : 0)
            if panelShown && isActive {
                HStack(spacing: 0) {
                    Divider()
                    ContactPanel(room: room)
                }
                .frame(width: Self.panelWidth)
                .frame(maxHeight: .infinity)
                .background(.background)
                .transition(.move(edge: .trailing))
            }
        }
        .clipped()
        .onAppear {
            // Opening another chat with the panel open shows it at once, without the slide.
            panelShown = model.showingContactInfo
            panelReserved = model.showingContactInfo
        }
        .onChange(of: isActive) { _, active in
            // A hidden chat takes on the panel's state at once when it comes back.
            if active {
                panelShown = model.showingContactInfo
                panelReserved = model.showingContactInfo
            }
        }
        .onChange(of: model.showingContactInfo) { _, show in
            guard isActive else {
                panelShown = show
                panelReserved = show
                return
            }
            if show {
                withAnimation(.snappy(duration: 0.25)) {
                    panelShown = true
                } completion: {
                    if model.showingContactInfo { panelReserved = true }
                }
            } else {
                // Widen the chat under the panel first, then slide the panel away.
                panelReserved = false
                withAnimation(.snappy(duration: 0.25)) { panelShown = false }
            }
        }
    }

    private var chat: some View {
        VStack(spacing: 0) {
            // Only shown once its first page is here (see AppModel.shownRoom), so the list is
            // drawn once, already at the bottom.
            MessageList(roomID: room.id, isDm: room.isDm, store: store, isActive: isActive)
            if let problem = accountProblem {
                AccountProblemBanner(network: room.network, networkName: model.network(room.network)?.name ?? room.network,
                                     message: problem)
            }
            Divider()
            Composer(roomID: room.id, attachments: $attachments, isActive: isActive)
        }
        .onDrop(of: [.fileURL, .data], isTargeted: nil) { providers in
            Attachment.fromDrop(providers) { attachments.append(contentsOf: $0) }
        }
    }

    /// Why this chat's account can't send right now (e.g. Discord wants its new terms
    /// accepted), or nil while it works. Connecting and syncing aren't problems.
    private var accountProblem: String? {
        guard let acct = model.network(room.network)?.accounts.first(where: { $0.id == room.accountId }) else { return nil }
        switch acct.state {
        case "CONNECTED", "BACKFILLING", "CONNECTING", "STARTING", "": return nil
        default: return acct.message?.isEmpty == false ? acct.message : "This account is disconnected."
        }
    }
}

/// The open chat's title and toolbar. Applied outside the chat's per-room identity, so switching
/// chats updates them in place: rebuilding the window's toolbar on every switch was slow.
struct ChatChrome: ViewModifier {
    @Environment(AppModel.self) private var model
    /// The chat on screen, if any.
    let room: Room?

    func body(content: Content) -> some View {
        content
            .navigationTitle(room?.name ?? "")
            .navigationSubtitle(room.map { model.network($0.network)?.name ?? $0.network } ?? "")
            .toolbar {
                if let room {
                    // Keeps the info button at the window's right edge (the sidebar button
                    // before it would otherwise pull it to the left).
                    if #available(macOS 26, *) { ToolbarSpacer(.flexible) }
                    ToolbarItem(placement: .primaryAction) {
                        Button {
                            model.showingContactInfo.toggle()
                        } label: {
                            Label(room.isDm ? "Contact Info" : "Chat Info", systemImage: "info.circle")
                        }
                        .help(room.isDm ? "Show contact info, media, files and links" : "Show chat info, media, files and links")
                        .keyboardShortcut("i", modifiers: [.command])
                    }
                }
            }
    }
}


/// What one message row shows, worked out once per list update so each row is a plain value
/// and SwiftUI can skip redrawing rows that didn't change.
private struct MessageItem: Identifiable, Equatable {
    let message: Message
    let showsDay: Bool
    let showSender: Bool
    let repliedTo: Message?
    let readers: [ReadReceipt]
    let isRead: Bool
    var id: String { message.id }
}

/// The scrolling list of messages, which follows the newest one unless you scroll up.
private struct MessageList: View {
    @Environment(AppModel.self) private var model
    let roomID: String
    let isDm: Bool
    let store: ChatStore
    let isActive: Bool
    /// Whether you're scrolled far enough up to show the scroll-to-bottom button. Only this
    /// flag is kept, not the scroll offset itself: state that changes on every scrolled frame
    /// would rebuild the whole message list on every frame and make scrolling stutter.
    @State private var showJumpButton = false
    /// Messages that arrived while scrolled up, shown on the scroll-to-bottom button.
    @State private var unseenCount = 0
    /// Whether the chat follows the newest message. Only your own scrolling changes it:
    /// scrolling up turns it off, scrolling back to the bottom turns it on.
    @State private var stickToBottom = true
    @State private var scrollPosition = ScrollPosition(edge: .bottom)
    /// Bookkeeping for following the bottom; a reference so changing it doesn't redraw.
    @State private var follow = FollowState()

    /// Scrolled up further than this shows the scroll-to-bottom button.
    private static let buttonThreshold: CGFloat = 400
    /// Within this of the bottom, new messages scroll into view on their own.
    private static let followThreshold: CGFloat = 80

    private struct ScrollMetrics: Equatable {
        var distance: CGFloat
        var contentHeight: CGFloat
        var containerHeight: CGFloat
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 2) {
                if store.hasOlderMessages && !store.messages.isEmpty {
                    Button("Load earlier messages") { Task { await model.loadOlderMessages() } }
                        .buttonStyle(.link)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                }
                // One view per message (its day divider and read-by row inside it): the lazy
                // stack can then lay out only what's on screen.
                ForEach(items) { item in
                    MessageCell(item: item, isDm: isDm).equatable()
                }
                TypingFooter(roomID: roomID, isDm: isDm)
                Color.clear.frame(height: 1)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
        .scrollPosition($scrollPosition)
        .defaultScrollAnchor(.bottom, for: .initialOffset)
        .defaultScrollAnchor(.bottom, for: .alignment)
        // Growth keeps the top in place (so what you're reading stays put while scrolled up);
        // following the bottom is done below. The scroll view's own "keep the bottom" anchor
        // isn't used: it ignores a message that grows in place (a transcript, an image
        // loading), and combined with jumps of our own it fought over the position and could
        // loop forever.
        .defaultScrollAnchor(.top, for: .sizeChanges)
        .onScrollGeometryChange(for: ScrollMetrics.self) { geo in
            // The visible rect accounts for the toolbar's inset over the top of the list, which
            // the raw offset doesn't.
            ScrollMetrics(distance: max(0, geo.contentSize.height - geo.visibleRect.maxY),
                          contentHeight: geo.contentSize.height, containerHeight: geo.containerSize.height)
        } action: { old, new in
            // Each state write below is guarded so scrolling only touches state when something
            // actually flips.
            let show = new.distance > Self.buttonThreshold
            if show != showJumpButton { showJumpButton = show }
            if new.contentHeight == old.contentHeight && new.containerHeight == old.containerHeight {
                // Only the scroll position moved, so this is scrolling (yours, or a jump to the
                // bottom). Moving up away from the bottom stops following.
                if new.distance < Self.followThreshold {
                    if !stickToBottom { stickToBottom = true }
                    if unseenCount != 0 { unseenCount = 0 }
                } else if new.distance > old.distance, stickToBottom {
                    stickToBottom = false
                }
            } else if stickToBottom, new.distance > 0.5 {
                // Something grew or shrank (a message, the typing dots, an image or a
                // transcript, the composer) while following: back to the very bottom.
                followBottom()
            }
        }
        .onChange(of: isActive) { _, active in
            // Coming back to a chat opens it at the newest message, like opening it fresh.
            guard active else { return }
            unseenCount = 0
            stickToBottom = true
            scrollPosition.scrollTo(edge: .bottom)
        }
        .onChange(of: store.messages.last?.id) { old, last in
            guard last != nil, old != nil else { return }
            if store.messages.last?.isMine == true {
                // Sending always brings you back down.
                if !stickToBottom {
                    stickToBottom = true
                    scrollPosition.scrollTo(edge: .bottom)
                }
            } else if !stickToBottom {
                unseenCount += 1
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if showJumpButton {
                ScrollToBottomButton(unseen: unseenCount) {
                    stickToBottom = true
                    unseenCount = 0
                    withAnimation { scrollPosition.scrollTo(edge: .bottom) }
                }
                .padding(16)
                .transition(.scale(scale: 0.6).combined(with: .opacity))
            }
        }
        .animation(.snappy(duration: 0.2), value: showJumpButton)
        // Takes whatever space it's given without measuring the messages. The window works out
        // its minimum size from the whole view on every change, and a scroll view answers by
        // measuring its content: slow, and with a lazy stack it once froze the app for good.
        // The stack's size is only an estimate that changes as rows are prefetched; each change
        // moved the window's minimum size, which laid the list out again, which prefetched again.
        .modifier(TakesOfferedSpace())
    }

    /// The rows to show, worked out in one pass over the messages.
    private var items: [MessageItem] {
        let messages = store.messages
        let receipts = store.receipts
        var byID: [String: Message] = [:]
        byID.reserveCapacity(messages.count)
        for m in messages where byID[m.id] == nil { byID[m.id] = m }
        let latestRead = receipts.map(\.ts).max()
        let calendar = Calendar.current
        var items: [MessageItem] = []
        items.reserveCapacity(messages.count)
        for (i, msg) in messages.enumerated() {
            let prev = i > 0 ? messages[i - 1] : nil
            let next = i + 1 < messages.count ? messages[i + 1] : nil
            let readers: [ReadReceipt] = isDm || receipts.isEmpty ? [] : receipts.filter { r in
                r.ts >= msg.ts && (next == nil || r.ts < next!.ts)
            }
            items.append(MessageItem(
                message: msg,
                showsDay: prev == nil || !calendar.isDate(prev!.date, inSameDayAs: msg.date),
                showSender: !isDm && !msg.isMine && prev?.sender != msg.sender,
                repliedTo: msg.replyTo.flatMap { byID[$0] },
                readers: readers,
                isRead: msg.isMine && (latestRead.map { $0 >= msg.ts } ?? false)))
        }
        return items
    }

    /// Scroll to the bottom on the next turn of the run loop, at most once per turn and at most
    /// 30 times a second, so layout passes that keep resizing the list can never start an
    /// endless jump loop (that once froze the app).
    private func followBottom() {
        guard !follow.pending else { return }
        let now = Date()
        follow.recent = follow.recent.filter { now.timeIntervalSince($0) < 1 }
        guard follow.recent.count < 30 else { return }
        follow.recent.append(now)
        follow.pending = true
        DispatchQueue.main.async {
            follow.pending = false
            if stickToBottom { scrollPosition.scrollTo(edge: .bottom) }
        }
    }
}

/// Sizes its content to exactly the space offered, without asking the content how big it wants
/// to be. See `MessageList`.
private struct TakesOfferedSpace: ViewModifier {
    func body(content: Content) -> some View {
        OfferedSpaceLayout { content }
    }
}

private struct OfferedSpaceLayout: Layout {
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        // An open-ended offer (nil or infinite) gets a modest size rather than a measurement.
        CGSize(width: Self.finite(proposal.width, 320), height: Self.finite(proposal.height, 320))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for view in subviews { view.place(at: bounds.origin, proposal: ProposedViewSize(bounds.size)) }
    }

    // No alignment guides of its own. The default works them out by placing the content, which
    // would lay every message out again.
    func explicitAlignment(of guide: HorizontalAlignment, in bounds: CGRect, proposal: ProposedViewSize,
                           subviews: Subviews, cache: inout ()) -> CGFloat? { nil }
    func explicitAlignment(of guide: VerticalAlignment, in bounds: CGRect, proposal: ProposedViewSize,
                           subviews: Subviews, cache: inout ()) -> CGFloat? { nil }

    private static func finite(_ value: CGFloat?, _ fallback: CGFloat) -> CGFloat {
        guard let value, value.isFinite else { return fallback }
        return value
    }
}

/// One message with its day divider above and, in groups, who has read up to it below.
private struct MessageCell: View, Equatable {
    let item: MessageItem
    let isDm: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            if item.showsDay { DayDivider(date: item.message.date) }
            MessageRow(message: item.message, isDm: isDm, showSender: item.showSender,
                       repliedTo: item.repliedTo, isRead: item.isRead)
            if !item.readers.isEmpty { ReadersRow(readers: item.readers) }
        }
    }
}

/// "Alex is typing…" under the last message, while someone is.
private struct TypingFooter: View {
    @Environment(AppModel.self) private var model
    let roomID: String
    let isDm: Bool

    var body: some View {
        if let text = model.typingText(roomID: roomID, isDm: isDm) {
            TypingRow(text: text)
        }
    }
}

/// The message field, with the reply being written and any files waiting to be sent. The draft
/// lives here so typing redraws only the composer, not the messages above it.
private struct Composer: View {
    @Environment(AppModel.self) private var model
    let roomID: String
    @Binding var attachments: [Attachment]
    let isActive: Bool
    @State private var draft = ""
    @FocusState private var focused: Bool
    @State private var pasteOwner = UUID()

    var body: some View {
        VStack(spacing: 6) {
            if isActive, let editing = model.editing {
                HStack {
                    Rectangle().fill(Color.accentColor).frame(width: 3)
                    VStack(alignment: .leading) {
                        Text("Editing message").font(.caption.bold())
                        Text(editing.body).font(.caption).lineLimit(1).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button { model.editing = nil } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.borderless)
                }
                .frame(height: 32)
            }
            if isActive, let replyTo = model.replyingTo {
                HStack {
                    Rectangle().fill(Color.accentColor).frame(width: 3)
                    VStack(alignment: .leading) {
                        Text("Replying to \(replyTo.senderName)").font(.caption.bold())
                        Text(replyTo.body).font(.caption).lineLimit(1).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button { model.replyingTo = nil } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.borderless)
                }
                .frame(height: 32)
            }
            if !attachments.isEmpty {
                AttachmentStrip(attachments: $attachments)
            }
            HStack(alignment: .bottom, spacing: 8) {
                TextField("Message", text: $draft, axis: .vertical)
                    .textFieldStyle(.plain)
                    .lineLimit(1...8)
                    .focused($focused)
                    .onSubmit(send)
                    .onChange(of: draft) { _, text in model.composerChanged(text) }
                    // ↑ in an empty field edits your last message, as in most chat apps.
                    .onKeyPress(.upArrow) {
                        guard draft.isEmpty, model.editing == nil, let last = model.lastEditableMessage else { return .ignored }
                        model.startEditing(last)
                        return .handled
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(RoundedRectangle(cornerRadius: 18).fill(.quaternary.opacity(0.6)))
                Button(action: send) { Image(systemName: "arrow.up.circle.fill").font(.system(size: 26)) }
                    .buttonStyle(.borderless)
                    .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && attachments.isEmpty)
                    .keyboardShortcut(isActive ? KeyboardShortcut(.return, modifiers: []) : nil)
            }
        }
        .padding(12)
        .onAppear {
            if isActive { activate() }
        }
        .onDisappear {
            if isActive { AudioPlayback.shared.stop() }  // closing the chat stops its voice note
            PasteInterceptor.shared.clearHandler(owner: pasteOwner)
            attachments.forEach { $0.discard() }
            attachments = []
        }
        .onChange(of: isActive) { _, active in
            if active {
                activate()
            } else {
                // Leaving the chat stops its voice note; the draft and attachments stay.
                AudioPlayback.shared.stop()
                focused = false
                PasteInterceptor.shared.clearHandler(owner: pasteOwner)
            }
        }
        // Reply (from a message's menu) puts the cursor here.
        .onChange(of: model.composerFocusRequest) { if isActive { focused = true } }
        // Editing puts the message's text in the field; leaving edit mode clears it.
        .onChange(of: model.editing?.id) { old, new in
            guard isActive else { return }
            if let editing = model.editing {
                draft = editing.body
            } else if old != nil, new == nil {
                draft = ""
            }
        }
    }

    private func activate() {
        focused = true
        installPasteMonitor()
    }

    /// Pasting an image or files (⌘V or Edit ▸ Paste) attaches them; text pastes as usual.
    private func installPasteMonitor() {
        PasteInterceptor.shared.install()
        PasteInterceptor.shared.setHandler(owner: pasteOwner) { pb in
            guard let found = Attachment.fromPasteboard(pb), !found.isEmpty else { return false }
            attachments.append(contentsOf: found)
            focused = true
            return true
        }
    }

    private func send() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        if let editing = model.editing {
            guard !text.isEmpty else { return }
            model.editing = nil  // also clears the field
            if text != editing.body.trimmingCharacters(in: .whitespacesAndNewlines) {
                Task { await model.edit(editing, to: text) }
            }
            return
        }
        let files = attachments
        guard !text.isEmpty || !files.isEmpty else { return }
        draft = ""
        attachments = []
        let reply = model.replyingTo?.id
        model.replyingTo = nil
        let roomID = roomID
        Task {
            if files.isEmpty {
                await model.send(text, replyTo: reply)
                return
            }
            // The text goes with the first file as its caption.
            for (i, file) in files.enumerated() {
                let ready = await file.preparedForSending()
                await model.sendFile(ready, to: roomID, caption: i == 0 && !text.isEmpty ? text : nil,
                                     replyTo: i == 0 ? reply : nil)
                if ready != file { ready.discard() }
                file.discard()
            }
        }
    }
}

private final class FollowState {
    var pending = false
    var recent: [Date] = []
}

private struct DayDivider: View {
    let date: Date
    var body: some View {
        Text(date.formatted(date: .complete, time: .omitted))
            .font(.caption.weight(.medium))
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
    }
}

private struct MessageRow: View {
    @Environment(AppModel.self) private var model
    let message: Message
    let isDm: Bool
    let showSender: Bool
    let repliedTo: Message?
    /// Whether someone else has read it (your own messages).
    let isRead: Bool

    var body: some View {
        HStack(alignment: .bottom, spacing: 8) {
            if message.isMine { Spacer(minLength: 60) }
            if !message.isMine && !isDm {
                AvatarView(name: message.senderName, path: message.senderAvatar, size: 28)
                    .opacity(showSender ? 1 : 0)
            }
            VStack(alignment: message.isMine ? .trailing : .leading, spacing: 2) {
                if showSender {
                    Text(message.senderName).font(.caption.bold()).foregroundStyle(AvatarView.color(for: message.senderName))
                }
                bubble
                if let problem = message.actionError {
                    Label(problem, systemImage: "exclamationmark.circle.fill")
                        .font(.caption2)
                        .foregroundStyle(.red)
                        .lineLimit(2)
                }
                if !message.reactions.isEmpty {
                    HStack(spacing: 4) {
                        ForEach(message.reactions, id: \.key) { r in
                            Button { Task { await model.toggleReaction(message, key: r.key) } } label: {
                                Text(r.count > 1 ? "\(r.key) \(r.count)" : r.key).font(.caption)
                                    .padding(.horizontal, 6).padding(.vertical, 2)
                                    .background(Capsule().fill(r.mine ? Color.accentColor.opacity(0.25) : Color.secondary.opacity(0.15)))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            if !message.isMine { Spacer(minLength: 60) }
        }
        .padding(.top, showSender ? 8 : 1)
        .contextMenu {
            Button("Reply") {
                model.replyingTo = message
                model.composerFocusRequest += 1
            }
            Menu("React") {
                ForEach(["👍", "❤️", "😂", "😮", "😢", "🙏"], id: \.self) { e in
                    Button(e) { Task { await model.toggleReaction(message, key: e) } }
                }
            }
            if message.isMine && (message.isEditable || message.isDeletable) {
                if message.isEditable {
                    Button("Edit") { model.startEditing(message) }
                }
                if message.isDeletable {
                    Button("Delete for Everyone…", role: .destructive) { model.confirmDelete(message) }
                }
                Divider()
            }
            if message.isMine && message.status == "failed" {
                Button("Retry Sending") { Task { await model.retrySend(message) } }
                Button("Cancel Message", role: .destructive) { Task { await model.cancelSend(message) } }
                Divider()
            }
            if !message.body.isEmpty {
                Button("Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(message.body, forType: .string)
                }
            }
        }
    }

    private var bubble: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let repliedTo {
                VStack(alignment: .leading, spacing: 1) {
                    Text(repliedTo.senderName).font(.caption.bold())
                    Text(repliedTo.body.isEmpty ? "Attachment" : repliedTo.body).font(.caption).lineLimit(2)
                }
                .padding(6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 8).fill(.black.opacity(0.08)))
            }
            if message.deleted {
                Text("Message deleted").italic().foregroundStyle(.secondary)
            } else {
                if let media = message.media {
                    if message.unresolved != nil {
                        UnresolvedMediaView(message: message, media: media)
                    } else if message.msgtype == "m.video" {
                        VideoView(media: media)
                    } else if message.msgtype == "m.audio" {
                        AudioPlayerView(media: media, isMine: message.isMine)
                    } else {
                        MediaView(media: media, msgtype: message.msgtype)
                    }
                }
                if let link = message.externalUrl, let url = URL(string: link) {
                    Link(destination: url) {
                        Label(link.contains("/reel/") ? "Open reel in Instagram" : "Open in Instagram",
                              systemImage: "arrow.up.right.square")
                            .font(.caption)
                    }
                    .foregroundStyle(message.isMine ? AnyShapeStyle(.white) : AnyShapeStyle(.tint))
                }
                // A shared reel's text is just its link, which the button above already opens.
                if !message.body.isEmpty, !(message.externalUrl != nil && message.body.contains("instagram.com/")),
                   !(message.msgtype == "m.audio" && Self.looksLikeFileName(message.body)) {
                    LinkedText(text: message.body, isMine: message.isMine)
                }
            }
            HStack(spacing: 4) {
                if message.edited { Text("edited") }
                Text(message.date.formatted(date: .omitted, time: .shortened))
                if message.isMine { statusIcon }
            }
            .font(.caption2)
            .foregroundStyle(message.isMine ? .white.opacity(0.75) : .secondary)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .foregroundStyle(message.isMine ? .white : .primary)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous)
            .fill(message.isMine ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(.quaternary.opacity(0.7))))
        .help(message.error ?? "")
    }

    /// Some networks put an audio message's file name ("Voice message.ogg",
    /// "audioclip-....mp4") in its text; that isn't worth showing under the player.
    static func looksLikeFileName(_ text: String) -> Bool {
        !text.contains("\n") && text.range(of: #"\.[A-Za-z0-9]{2,4}$"#, options: .regularExpression) != nil
    }

    @ViewBuilder private var statusIcon: some View {
        switch message.status {
        case "pending": Image(systemName: "clock")
        case "failed": Image(systemName: "exclamationmark.circle.fill").foregroundStyle(.red)
        default:
            if isRead {
                // Two overlapping checks: read by the other side.
                HStack(spacing: -5) { Image(systemName: "checkmark"); Image(systemName: "checkmark") }
                    .help("Read")
            } else {
                Image(systemName: "checkmark")
            }
        }
    }
}

struct MediaView: View {
    let media: Media
    let msgtype: String?
    @State private var loaded: NSImage?
    /// The file that couldn't be decoded, if any (shown as a file button instead).
    @State private var failedSource: String?

    private var isImage: Bool { msgtype == "m.image" || msgtype == "m.sticker" }
    private var source: String? { media.path ?? media.thumb }
    private var failed: Bool { failedSource != nil && failedSource == source }

    var body: some View {
        if isImage, !failed, let img = picture {
            Image(nsImage: img)
                .resizable()
                .scaledToFit()
                .frame(maxWidth: 320, maxHeight: 320)
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .onTapGesture { open() }
        } else if isImage, !failed, let w = media.width, let h = media.height, w > 0, h > 0 {
            // The picture's size is known: hold its place while it decodes off the main
            // thread, so the bubble doesn't change size (and scrolling doesn't wait) when it arrives.
            RoundedRectangle(cornerRadius: 10)
                .fill(.quaternary.opacity(0.5))
                .aspectRatio(CGFloat(w) / CGFloat(h), contentMode: .fit)
                .frame(maxWidth: 320, maxHeight: 320)
                .task(id: source) {
                    loaded = await ImageCache.loadThumbnail(source, maxPixels: 640)
                    if loaded == nil { failedSource = source }
                }
        } else {
            Button(action: open) {
                Label(media.name ?? "File", systemImage: icon).lineLimit(1)
            }
            .buttonStyle(.plain)
            .padding(8)
            .background(RoundedRectangle(cornerRadius: 8).fill(.black.opacity(0.08)))
        }
    }

    /// The picture if it's ready. Without a known size there's no placeholder that would keep
    /// the layout steady, so it's decoded right away as before.
    private var picture: NSImage? {
        if let img = ImageCache.cachedThumbnail(source, maxPixels: 640) ?? loaded { return img }
        guard media.width == nil || media.height == nil || media.width == 0 || media.height == 0 else { return nil }
        return ImageCache.thumbnail(source, maxPixels: 640)
    }

    private var icon: String {
        switch msgtype {
        case "m.video": "film"
        case "m.audio": "waveform"
        case "m.image": "photo"
        default: "doc"
        }
    }

    private func open() { Self.open(media) }

    /// Opens a media file in its usual app. Programs and scripts are only shown in Finder.
    static func open(_ media: Media) {
        guard let url = openableURL(media) else { return }
        if isRunnable(url) {
            // Never run a program or script someone sent with one click: show it in Finder.
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else {
            NSWorkspace.shared.open(url)
        }
    }

    /// Files that would run code when opened: apps, programs, scripts, installers.
    static func isRunnable(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        if ["jar", "command", "tool", "pkg", "mpkg", "terminal", "workflow", "scpt", "applescript",
            "app", "exe", "msi", "bat", "cmd", "ps1", "vbs", "dll", "so", "dylib"].contains(ext) { return true }
        guard let type = UTType(filenameExtension: ext) else { return false }
        return [.executable, .script, .shellScript, .application, .applicationBundle, .unixExecutable]
            .contains { type.conforms(to: $0) }
    }

    /// The media file under its real name and extension, for opening in another app. Stored
    /// media files have no extension, so opening them directly picks the wrong app (a photo
    /// opened in a text editor). A hard link in the cache folder carries the name without
    /// copying the data; if linking fails, the file is copied.
    static func openableURL(_ media: Media) -> URL? {
        guard let path = media.path else { return nil }
        let file = URL(fileURLWithPath: path)
        var name = (media.name ?? "").replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
        if name.isEmpty || name.hasPrefix(".") { name = "file" }
        let preferred = media.mime.flatMap { UTType(mimeType: String($0.split(separator: ";")[0])) }?
            .preferredFilenameExtension
        if (name as NSString).pathExtension.isEmpty, let preferred {
            name += "." + preferred
        }
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Superchat/Open", isDirectory: true)
            .appendingPathComponent(file.lastPathComponent, isDirectory: true)
        let target = dir.appendingPathComponent(name)
        if FileManager.default.fileExists(atPath: target.path) { return target }
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            do { try FileManager.default.linkItem(at: file, to: target) }
            catch { try FileManager.default.copyItem(at: file, to: target) }
            return target
        } catch {
            return file
        }
    }
}

/// Shown above the composer when the chat's account can't send, with the network's reason.
private struct AccountProblemBanner: View {
    let network: String
    let networkName: String
    let message: String

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 2) {
                Text("Messages to \(networkName) can't be sent right now").font(.callout.weight(.semibold))
                Text(message).font(.callout).foregroundStyle(.secondary).lineLimit(3)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if network == "discord" {
                Button("Open Discord", action: openDiscord)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity)
        .background(.orange.opacity(0.1))
    }

    /// The Discord app if it's installed, otherwise Discord in the browser.
    private func openDiscord() {
        if let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.hnc.Discord") {
            NSWorkspace.shared.openApplication(at: app, configuration: .init())
        } else if let url = URL(string: "https://discord.com/app") {
            NSWorkspace.shared.open(url)
        }
    }
}

/// Size for a picture or video in a bubble: keeps its shape within 280 × 420 points.
private func mediaSize(_ media: Media) -> CGSize {
    guard let w = media.width, let h = media.height, w > 0, h > 0 else { return CGSize(width: 240, height: 320) }
    let scale = min(280 / CGFloat(w), 420 / CGFloat(h), 1)
    return CGSize(width: CGFloat(w) * scale, height: CGFloat(h) * scale)
}

/// A video that plays in the chat, looping like Instagram's reels. A frame of it shows until
/// it's clicked; then the system player takes over with its compact "inline" controls (the
/// default "floating" controls are too big for a bubble and overlap each other).
private struct VideoView: View {
    let media: Media
    @State private var playback: Playback?
    @Environment(AppModel.self) private var model
    @State private var poster: NSImage?

    var body: some View {
        let size = mediaSize(media)
        ZStack {
            if let playback {
                SystemPlayerView(player: playback.player)
            } else if let poster {
                Image(nsImage: poster).resizable().scaledToFill()
            } else {
                Color.black
            }
            if playback == nil {
                Image(systemName: "play.circle.fill")
                    .font(.system(size: 40))
                    .foregroundStyle(.white, .black.opacity(0.35))
                    .shadow(radius: 4)
                    .allowsHitTesting(false)
            }
        }
        .frame(width: size.width, height: size.height)
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .contentShape(Rectangle())
        .onTapGesture { if playback == nil { togglePlay() } }
        .task(id: media.path) { poster = await Self.firstFrame(media) }
        .onDisappear {
            playback?.stop()
            playback = nil
        }
        // Switching chats stops it (the chat it's in stays built, hidden). Read here rather than
        // passed down through the environment: a changed environment value reaches every
        // message's text view, which made each switch slow.
        .onChange(of: model.shownRoomID) {
            playback?.stop()
            playback = nil
        }
    }

    private func togglePlay() {
        if let asset = Self.asset(media) {
            let new = Playback(asset: asset)
            playback = new
            new.play()
        }
    }

    /// Stored media files have no extension, so the player is told the file type.
    static func asset(_ media: Media) -> AVURLAsset? {
        guard let path = media.path else { return nil }
        var options: [String: Any] = [:]
        if let mime = media.mime { options[AVURLAssetOverrideMIMETypeKey] = mime }
        return AVURLAsset(url: URL(fileURLWithPath: path), options: options)
    }

    static func firstFrame(_ media: Media) async -> NSImage? {
        if let thumb = ImageCache.image(media.thumb) { return thumb }
        guard let asset = asset(media) else { return nil }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 560, height: 840)
        guard let frame = try? await generator.image(at: .zero).image else { return nil }
        return NSImage(cgImage: frame, size: .zero)
    }
}

/// One video's player, looping like Instagram.
@MainActor
private final class Playback {
    let player = AVQueuePlayer()
    private var looper: AVPlayerLooper?

    init(asset: AVURLAsset) {
        looper = AVPlayerLooper(player: player, templateItem: AVPlayerItem(asset: asset))
    }

    func play() { player.play() }

    func stop() {
        player.pause()
        looper?.disableLooping()
        looper = nil
    }
}

/// The system player with its compact "inline" controls: a bar along the bottom edge.
private struct SystemPlayerView: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.player = player
        view.controlsStyle = .inline
        view.videoGravity = .resizeAspectFill
        view.showsFullScreenToggleButton = true
        return view
    }

    func updateNSView(_ view: AVPlayerView, context: Context) {
        if view.player !== player { view.player = player }
    }

    static func dismantleNSView(_ view: AVPlayerView, coordinator: ()) {
        view.player?.pause()
        view.player = nil
    }
}

/// A reel or post that came in as a preview image only (history sync leaves the media out).
/// It's fetched from the network when it scrolls into view, as Beeper does, and the message
/// then turns into the real video or picture.
private struct UnresolvedMediaView: View {
    @Environment(AppModel.self) private var model
    let message: Message
    let media: Media
    @State private var preview: NSImage?

    var body: some View {
        let size = mediaSize(media)
        let failed = model.mediaRequests[message.id] == true
        ZStack {
            if let img = ImageCache.cachedThumbnail(media.path ?? media.thumb, maxPixels: 640) ?? preview {
                Image(nsImage: img).resizable().scaledToFill()
            } else {
                Color.black
            }
            VStack(spacing: 6) {
                if failed {
                    Image(systemName: "exclamationmark.triangle.fill").font(.title2)
                    Text(message.unresolved == "video" ? "Couldn't load the reel" : "Couldn't load the post")
                        .font(.caption.weight(.medium))
                } else {
                    ProgressView().controlSize(.small).tint(.white)
                    Text(message.unresolved == "video" ? "Loading reel…" : "Loading…").font(.caption.weight(.medium))
                }
            }
            .foregroundStyle(.white)
            .padding(10)
            .background(.black.opacity(0.45), in: RoundedRectangle(cornerRadius: 10))
        }
        .frame(width: size.width, height: size.height)
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .onAppear { model.resolveMedia(message.id) }
        .task(id: media.path ?? media.thumb) {
            preview = await ImageCache.loadThumbnail(media.path ?? media.thumb, maxPixels: 640)
        }
    }
}

/// The round button that jumps back to the newest message, with a count of new ones.
/// Small avatars of the people who have read up to a message (group chats).
private struct ReadersRow: View {
    let readers: [ReadReceipt]

    var body: some View {
        HStack(spacing: -4) {
            Spacer()
            ForEach(readers.prefix(8), id: \.userId) { r in
                AvatarView(name: r.name, path: r.avatar, size: 14)
                    .overlay(Circle().stroke(.background, lineWidth: 1))
            }
            if readers.count > 8 {
                Text("+\(readers.count - 8)").font(.caption2).foregroundStyle(.secondary).padding(.leading, 6)
            }
        }
        .help("Read by " + readers.map(\.name).joined(separator: ", "))
        .padding(.top, 1)
    }
}

/// "Alex is typing…" with bouncing dots, under the last message.
private struct TypingRow: View {
    let text: String

    var body: some View {
        HStack(spacing: 6) {
            TimelineView(.animation(minimumInterval: 0.15)) { ctx in
                let phase = Int(ctx.date.timeIntervalSinceReferenceDate / 0.3) % 3
                HStack(spacing: 3) {
                    ForEach(0..<3) { i in
                        Circle().frame(width: 5, height: 5).opacity(i == phase ? 0.9 : 0.35)
                    }
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 9)
            .background(Capsule().fill(.quaternary.opacity(0.7)))
            Text(text).font(.caption).foregroundStyle(.secondary)
        }
        .foregroundStyle(.secondary)
        .padding(.top, 4)
        .transition(.opacity)
    }
}

private struct ScrollToBottomButton: View {
    let unseen: Int
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "chevron.down")
                .font(.system(size: 14, weight: .semibold))
                .frame(width: 36, height: 36)
                .background(.regularMaterial, in: Circle())
                .overlay(Circle().strokeBorder(.separator, lineWidth: 0.5))
                .shadow(color: .black.opacity(0.15), radius: 4, y: 2)
                .overlay(alignment: .topTrailing) {
                    if unseen > 0 {
                        Text(unseen > 99 ? "99+" : "\(unseen)")
                            .font(.caption2.bold()).monospacedDigit()
                            .foregroundStyle(.white)
                            .padding(.horizontal, 5).padding(.vertical, 1)
                            .background(Capsule().fill(Color.accentColor))
                            .offset(x: 6, y: -6)
                    }
                }
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help("Scroll to the newest message")
    }
}

