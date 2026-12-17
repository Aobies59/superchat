import AVFoundation
import UniformTypeIdentifiers
import SwiftUI

/// The panel beside a chat: who it is with (profile picture and what the network tells about
/// them, or a group's members), then everything shared in it as media, files and links.
struct ContactPanel: View {
    @Environment(AppModel.self) private var model
    let room: Room

    enum Tab: String, CaseIterable, Identifiable {
        case media = "Media", files = "Files", links = "Links"
        var id: Self { self }
        var kind: String { rawValue.lowercased() }
    }

    @State private var info: RoomInfo?
    @State private var refreshing = false
    @State private var tab: Tab = .media
    @State private var items: [Message] = []
    @State private var links: [SharedLink] = []
    @State private var next: SharedCursor?
    @State private var loading = false
    @State private var loadedTab: Tab?
    @State private var showAllMembers = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                header
                details
                if !room.isDm, let members = info?.members, !members.isEmpty {
                    membersSection(members)
                }
                Picker("Shared", selection: $tab) {
                    ForEach(Tab.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                shared
            }
            .padding(16)
        }
        .task(id: room.id) { await loadInfo() }
        .task(id: "\(room.id)|\(tab.rawValue)") { await loadShared(reset: true) }
        .onChange(of: model.messages.last?.id) { _, _ in
            // Something new was sent: show it at the top of the open tab.
            Task { await loadShared(reset: true) }
        }
    }

    // MARK: Profile

    private var name: String { info?.contact?.name ?? info?.name ?? room.name }
    private var avatar: String? { info?.contact?.avatar ?? info?.avatar ?? room.avatar }

    private var header: some View {
        VStack(spacing: 8) {
            AvatarView(name: name, path: avatar, size: 96)
                .onTapGesture { openAvatar() }
                .help(avatar == nil ? "" : "Open the picture")
            Text(name)
                .font(.title2.weight(.semibold))
                .multilineTextAlignment(.center)
                .textSelection(.enabled)
            HStack(spacing: 6) {
                NetworkIcon(network: room.network, size: 16)
                Text(subtitle).foregroundStyle(.secondary)
                if refreshing { ProgressView().controlSize(.mini) }
            }
            .font(.callout)
        }
        .frame(maxWidth: .infinity)
    }

    private var subtitle: String {
        let network = model.network(room.network)?.name ?? room.network
        if info?.contact?.isBot == true { return "\(network) · Bot" }
        if !room.isDm, let n = info?.members.count, n > 0 { return "\(network) · \(n) members" }
        return network
    }

    @ViewBuilder private var details: some View {
        let rows = (info?.contact?.details ?? []) + accountRow
        // In 1:1 chats the topic is the bridge's own filler ("… private chat with …").
        if !room.isDm, let topic = info?.topic, !topic.isEmpty {
            Text(topic)
                .font(.callout)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        if !rows.isEmpty {
            VStack(spacing: 0) {
                ForEach(Array(rows.enumerated()), id: \.element) { i, d in
                    if i > 0 { Divider().padding(.leading, 34) }
                    DetailRow(detail: d)
                }
            }
            .background(RoundedRectangle(cornerRadius: 8).fill(.quaternary.opacity(0.5)))
        }
    }

    /// Which of the user's accounts the chat is on, when there is more than one.
    private var accountRow: [ContactDetail] {
        guard let account = info?.account, !account.isEmpty,
              (model.network(room.network)?.accounts.count ?? 0) > 1 else { return [] }
        return [ContactDetail(kind: "account", label: "Your account", value: account)]
    }

    private func membersSection(_ members: [Member]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Members").font(.headline)
            let shown = showAllMembers ? members : Array(members.prefix(8))
            ForEach(shown) { m in
                HStack(spacing: 8) {
                    AvatarView(name: m.name, path: m.avatar, size: 24)
                    Text(m.name).lineLimit(1)
                    Spacer()
                }
            }
            if members.count > shown.count {
                Button("Show all \(members.count)") { showAllMembers = true }
                    .buttonStyle(.link)
            }
        }
    }

    private func openAvatar() {
        guard let avatar else { return }
        MediaView.open(Media(path: avatar, mime: "image/jpeg", name: name))
    }

    // MARK: Shared items

    @ViewBuilder private var shared: some View {
        let empty = loadedTab == tab && (tab == .links ? links.isEmpty : items.isEmpty)
        if empty && !loading {
            Text(emptyText)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 24)
        } else {
            switch tab {
            case .media: mediaGrid
            case .files: fileList
            case .links: linkList
            }
            if loading {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity)
            } else if next != nil {
                // Reaching the end of the list loads the next page.
                Color.clear.frame(height: 1).onAppear { Task { await loadShared(reset: false) } }
            }
        }
    }

    private var emptyText: String {
        switch tab {
        case .media: "No photos or videos yet"
        case .files: "No files yet"
        case .links: "No links yet"
        }
    }

    private var mediaGrid: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 84, maximum: 140), spacing: 4)], spacing: 4) {
            ForEach(items) { m in
                MediaTile(message: m)
            }
        }
    }

    private var fileList: some View {
        LazyVStack(alignment: .leading, spacing: 10) {
            ForEach(items) { m in
                if let media = m.media {
                    if m.msgtype == "m.audio" {
                        VStack(alignment: .leading, spacing: 4) {
                            AudioPlayerView(media: media, isMine: false)
                            caption(m)
                        }
                    } else {
                        FileRow(message: m, media: media)
                    }
                }
            }
        }
    }

    private var linkList: some View {
        LazyVStack(alignment: .leading, spacing: 10) {
            ForEach(links) { l in
                LinkRow(link: l)
            }
        }
    }

    private func caption(_ m: Message) -> some View {
        Text("\(m.senderName) · \(m.date.formatted(date: .abbreviated, time: .omitted))")
            .font(.caption)
            .foregroundStyle(.secondary)
    }

    // MARK: Loading

    private func loadInfo() async {
        info = nil
        showAllMembers = false
        do {
            info = try await model.core.call("room.info", ["room_id": room.id])
        } catch {
            return
        }
        // Then ask the network for the person's current profile; it may take a moment.
        guard room.isDm else { return }
        refreshing = true
        defer { refreshing = false }
        if let fresh: RoomInfo = try? await model.core.call("room.info", ["room_id": room.id, "refresh": true]),
           fresh.roomId == room.id {
            info = fresh
        }
    }

    private func loadShared(reset: Bool) async {
        if loading && !reset { return }
        let wanted = tab
        var params: [String: Any] = ["room_id": room.id, "kind": wanted.kind]
        if !reset {
            guard let next else { return }
            params["before_ts"] = next.ts
            params["before_row"] = next.row
        }
        loading = true
        defer { loading = false }
        guard let page: SharedPage = try? await model.core.call("room.shared", params), wanted == tab else { return }
        if reset {
            items = page.messages ?? []
            links = page.links ?? []
        } else {
            items += page.messages ?? []
            links += page.links ?? []
        }
        next = page.next
        loadedTab = wanted
    }
}

// MARK: Rows

private struct DetailRow: View {
    let detail: ContactDetail
    @State private var copied = false

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .frame(width: 16)
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 1) {
                Text(detail.label).font(.caption).foregroundStyle(.secondary)
                Text(detail.value).textSelection(.enabled)
            }
            Spacer()
            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(detail.value, forType: .string)
                copied = true
                Task {
                    try? await Task.sleep(for: .seconds(1.2))
                    copied = false
                }
            } label: {
                Image(systemName: copied ? "checkmark" : "doc.on.doc")
            }
            .buttonStyle(.borderless)
            .help("Copy")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
    }

    private var icon: String {
        switch detail.kind {
        case "phone": "phone"
        case "email": "envelope"
        case "timezone": "clock"
        case "account": "person.crop.circle"
        default: "at"
        }
    }
}

/// A square photo or video in the media grid. Clicking opens it in its usual app.
private struct MediaTile: View {
    let message: Message
    @State private var videoThumb: NSImage?
    @State private var loaded: NSImage?

    private var isVideo: Bool {
        message.msgtype == "m.video" || (message.media?.mime ?? "").hasPrefix("video/")
    }

    var body: some View {
        Color.clear
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                if let img = picture {
                    Image(nsImage: img).resizable().scaledToFill()
                } else {
                    Rectangle().fill(.quaternary)
                        .overlay(Image(systemName: isVideo ? "film" : "photo").foregroundStyle(.secondary))
                }
            }
            .overlay(alignment: .bottomLeading) {
                if isVideo {
                    HStack(spacing: 3) {
                        Image(systemName: "play.fill")
                        if let ms = message.media?.duration, ms > 0 { Text(duration(ms)) }
                    }
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.white)
                    .shadow(radius: 2)
                    .padding(5)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
            .onTapGesture { if let media = message.media { MediaView.open(media) } }
            .help("\(message.senderName) · \(message.date.formatted(date: .abbreviated, time: .shortened))")
            .task(id: message.id) {
                // Decoded off the main thread, so the grid scrolls without waiting for pictures.
                if picture == nil {
                    loaded = await ImageCache.loadThumbnail(source, maxPixels: 280)
                }
                guard isVideo, picture == nil, let path = message.media?.path else { return }
                videoThumb = await VideoThumbnails.shared.thumbnail(path)
            }
    }

    /// The still to show: a video's preview image, or the photo itself.
    private var source: String? {
        isVideo ? message.media?.thumb : message.media?.path ?? message.media?.thumb
    }

    private var picture: NSImage? {
        videoThumb ?? loaded ?? ImageCache.cachedThumbnail(source, maxPixels: 280)
    }

    private func duration(_ ms: Int) -> String {
        let s = ms / 1000
        return String(format: "%d:%02d", s / 60, s % 60)
    }
}

private struct FileRow: View {
    let message: Message
    let media: Media

    var body: some View {
        Button { MediaView.open(media) } label: {
            HStack(spacing: 10) {
                Image(nsImage: NSWorkspace.shared.icon(for: type))
                    .resizable()
                    .frame(width: 32, height: 32)
                VStack(alignment: .leading, spacing: 2) {
                    Text(media.name ?? "File").lineLimit(1).truncationMode(.middle)
                    Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button("Show in Finder") {
                if let url = MediaView.openableURL(media) { NSWorkspace.shared.activateFileViewerSelecting([url]) }
            }
        }
    }

    private var type: UTType {
        if let ext = media.name.map({ ($0 as NSString).pathExtension }), !ext.isEmpty,
           let t = UTType(filenameExtension: ext) { return t }
        if let mime = media.mime, let t = UTType(mimeType: mime) { return t }
        return .data
    }

    private var subtitle: String {
        var parts: [String] = []
        if let size = media.size, size > 0 {
            parts.append(ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file))
        }
        parts.append(message.senderName)
        parts.append(message.date.formatted(date: .abbreviated, time: .omitted))
        return parts.joined(separator: " · ")
    }
}

private struct LinkRow: View {
    let link: SharedLink

    var body: some View {
        Button {
            if let url = URL(string: link.url), ["http", "https"].contains(url.scheme?.lowercased()) {
                NSWorkspace.shared.open(url)
            }
        } label: {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "link")
                    .frame(width: 32, height: 32)
                    .background(RoundedRectangle(cornerRadius: 6).fill(.quaternary))
                VStack(alignment: .leading, spacing: 2) {
                    Text(host).fontWeight(.medium).lineLimit(1)
                    Text(link.url).font(.caption).foregroundStyle(.tint).lineLimit(1).truncationMode(.middle)
                    Text("\(link.senderName) · \(link.date.formatted(date: .abbreviated, time: .omitted))")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(link.text)
        .contextMenu {
            Button("Copy Link") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(link.url, forType: .string)
            }
        }
    }

    private var host: String {
        let h = URL(string: link.url)?.host() ?? link.url
        return h.hasPrefix("www.") ? String(h.dropFirst(4)) : h
    }
}

/// First frames of video files, made once in the background and kept.
@MainActor
final class VideoThumbnails {
    static let shared = VideoThumbnails()
    private var cache: [String: NSImage] = [:]

    func thumbnail(_ path: String) async -> NSImage? {
        if let img = cache[path] { return img }
        // Stored media has no extension; give the reader a typed copy (a hard link).
        let url = MediaView.openableURL(Media(path: path, mime: "video/mp4", name: "video")) ?? URL(fileURLWithPath: path)
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 280, height: 280)
        guard let (cg, _) = try? await generator.image(at: .zero) else { return nil }
        let img = NSImage(cgImage: cg, size: NSSize(width: CGFloat(cg.width) / 2, height: CGFloat(cg.height) / 2))
        cache[path] = img
        return img
    }
}
