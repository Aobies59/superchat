import AppKit
import AVFoundation
import SwiftUI
import UniformTypeIdentifiers

/// An image or file waiting in the composer.
///
/// Files are sent from a private copy, not from where they were dropped or pasted from:
/// Superchat may read a file you hand it, but its background service, which does the
/// sending, isn't allowed into protected folders like the Desktop (where screen recordings
/// land), so sending from there failed. Copies on the same disk are instant clones.
struct Attachment: Identifiable, Equatable {
    let id = UUID()
    let url: URL
    let name: String
    /// A copy the app made, deleted (with its folder) once sent or removed.
    let isTemporary: Bool

    /// A file to send as it is, without copying it.
    init(file url: URL) {
        self.url = url
        name = url.lastPathComponent
        isTemporary = false
    }

    private init(temporary url: URL, name: String) {
        self.url = url
        self.name = name
        isTemporary = true
    }

    /// A private copy of a file the user dropped or pasted. Falls back to the file itself if it
    /// can't be copied.
    static func copying(_ url: URL, name: String? = nil) -> Attachment {
        let name = name ?? url.lastPathComponent
        guard let dir = newOutgoingFolder() else { return Attachment(file: url) }
        let copy = dir.appendingPathComponent(name)
        do {
            try FileManager.default.copyItem(at: url, to: copy)
            return Attachment(temporary: copy, name: name)
        } catch {
            try? FileManager.default.removeItem(at: dir)
            return Attachment(file: url)
        }
    }

    /// A fresh folder of its own for one outgoing file, so its name can stay as it was.
    private static func newOutgoingFolder() -> URL? {
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Superchat/Outgoing", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            return dir
        } catch {
            return nil
        }
    }

    var isImage: Bool { UTType(filenameExtension: url.pathExtension)?.conforms(to: .image) == true }

    /// The file in a form every network takes. Networks only accept MP4 video (Signal refuses
    /// "video/quicktime"), so other videos, like the .mov files of screen recordings, are
    /// rewrapped as MP4. That copies the video as it is when it can, which is quick; otherwise
    /// it's re-encoded. If neither works the file is sent as it was.
    func preparedForSending() async -> Attachment {
        guard let type = UTType(filenameExtension: url.pathExtension),
              type.conforms(to: .movie), !type.conforms(to: .mpeg4Movie),
              let dir = Self.newOutgoingFolder() else { return self }
        let mp4Name = (name as NSString).deletingPathExtension + ".mp4"
        let out = dir.appendingPathComponent(mp4Name)
        let asset = AVURLAsset(url: url)
        for preset in [AVAssetExportPresetPassthrough, AVAssetExportPresetHighestQuality] {
            guard let session = AVAssetExportSession(asset: asset, presetName: preset) else { continue }
            do {
                try await session.export(to: out, as: .mp4)
                return Attachment(temporary: out, name: mp4Name)
            } catch {
                try? FileManager.default.removeItem(at: out)
            }
        }
        try? FileManager.default.removeItem(at: dir)
        return self
    }

    func discard() {
        guard isTemporary else { return }
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }

    /// Files dropped on the chat. Besides ordinary files, this takes the ones that only exist
    /// once dropped: the floating preview of a screen recording or screenshot hands over a
    /// promise of the file, which the system writes out when asked.
    static func fromDrop(_ providers: [NSItemProvider], completion: @escaping @MainActor ([Attachment]) -> Void) -> Bool {
        let usable = providers.filter { provider in
            provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) || fileType(of: provider) != nil
        }
        guard !usable.isEmpty else { return false }
        let group = DispatchGroup()
        let lock = NSLock()
        var found: [(Int, Attachment)] = []
        for (i, provider) in usable.enumerated() {
            group.enter()
            let done: (Attachment?) -> Void = { a in
                if let a { lock.withLock { found.append((i, a)) } }
                group.leave()
            }
            if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                _ = provider.loadObject(ofClass: URL.self) { url, _ in
                    done(url.flatMap { $0.isFileURL ? copying($0) : nil })
                }
            } else if let type = fileType(of: provider) {
                // The system writes the promised file to a temporary place that's gone once
                // this returns, so it's copied right away.
                provider.loadFileRepresentation(forTypeIdentifier: type) { url, _ in
                    let name = provider.suggestedName.map { n in
                        (n as NSString).pathExtension.isEmpty
                            ? n + "." + (UTType(type)?.preferredFilenameExtension ?? "") : n
                    }
                    done(url.map { copying($0, name: name ?? $0.lastPathComponent) })
                }
            } else {
                done(nil)
            }
        }
        group.notify(queue: .main) {
            let ordered = lock.withLock { found.sorted { $0.0 < $1.0 }.map(\.1) }
            MainActor.assumeIsolated { completion(ordered) }
        }
        return true
    }

    /// The kind of file a dropped item can be written out as. Dragged text and links aren't
    /// files: they're left to whatever they're dropped on.
    private static func fileType(of provider: NSItemProvider) -> String? {
        provider.registeredTypeIdentifiers.first { id in
            guard let type = UTType(id) else { return false }
            return type.conforms(to: .data) && !type.conforms(to: .text) && !type.conforms(to: .url)
        }
    }

    /// Files copied in Finder, or image data copied from anywhere else. Nil for plain text.
    static func fromPasteboard(_ pb: NSPasteboard) -> [Attachment]? {
        if let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
           !urls.isEmpty {
            return urls.map { Attachment.copying($0) }
        }
        let image: (Data, String)?
        if let png = pb.data(forType: .png) {
            image = (png, "png")
        } else if let jpeg = pb.data(forType: NSPasteboard.PasteboardType(UTType.jpeg.identifier)) {
            image = (jpeg, "jpg")
        } else if let tiff = pb.data(forType: .tiff),
                  let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) {
            image = (png, "png")
        } else {
            image = nil
        }
        guard let (data, ext) = image, let dir = newOutgoingFolder() else { return nil }
        let url = dir.appendingPathComponent("image.\(ext)")
        guard (try? data.write(to: url)) != nil else { return nil }
        return [Attachment(temporary: url, name: "image.\(ext)")]
    }
}

/// Thumbnails of the waiting attachments, each with a remove button.
struct AttachmentStrip: View {
    @Binding var attachments: [Attachment]

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(attachments) { a in
                    thumbnail(a)
                        .frame(width: 64, height: 64)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(.quaternary))
                        .overlay(alignment: .topTrailing) {
                            Button {
                                a.discard()
                                attachments.removeAll { $0.id == a.id }
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .symbolRenderingMode(.palette)
                                    .foregroundStyle(.white, .black.opacity(0.6))
                            }
                            .buttonStyle(.borderless)
                            .padding(3)
                            .help("Remove")
                        }
                        .help(a.name)
                }
            }
            .padding(.vertical, 2)
        }
        .frame(height: 70)
    }

    @ViewBuilder private func thumbnail(_ a: Attachment) -> some View {
        if a.isImage, let img = NSImage(contentsOf: a.url) {
            Image(nsImage: img).resizable().scaledToFill()
        } else {
            VStack(spacing: 2) {
                Image(nsImage: NSWorkspace.shared.icon(forFile: a.url.path)).resizable().frame(width: 32, height: 32)
                Text(a.name).font(.system(size: 9)).lineLimit(1).truncationMode(.middle).padding(.horizontal, 4)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(.quaternary.opacity(0.5))
        }
    }
}

/// Routes Edit ▸ Paste (and ⌘V, which goes through that menu item) to the open chat when the
/// clipboard holds an image or files; anything else pastes as usual.
@MainActor
final class PasteInterceptor: NSObject, NSMenuItemValidation {
    static let shared = PasteInterceptor()
    /// Set by the open chat while its composer is showing; returns false if it didn't take the paste.
    private(set) var handler: ((NSPasteboard) -> Bool)?
    private var owner: UUID?

    func setHandler(owner: UUID, _ handler: @escaping (NSPasteboard) -> Bool) {
        self.owner = owner
        self.handler = handler
    }

    /// Removes the handler, unless another chat has set its own since.
    func clearHandler(owner: UUID) {
        guard self.owner == owner else { return }
        self.owner = nil
        handler = nil
    }

    private var keyMonitor: Any?

    /// Points the Paste menu item at this object, and catches ⌘V before the text field
    /// handles it (SwiftUI sends that key straight to the field, bypassing the menu item).
    /// Safe to call repeatedly.
    func install() {
        if keyMonitor == nil {
            keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
                      event.charactersIgnoringModifiers?.lowercased() == "v" else { return event }
                if let handler = self?.handler, handler(.general) { return nil }
                return event
            }
        }
        let item = Self.pasteItem(in: NSApp.mainMenu)
        guard let item, item.target !== self else { return }
        item.target = self
        item.action = #selector(paste(_:))
    }

    @objc func paste(_ sender: Any?) {
        if let handler, handler(.general) { return }
        NSApp.sendAction(#selector(NSText.paste(_:)), to: nil, from: sender)
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if handler != nil, Attachment.hasAttachments(.general) { return true }
        return NSApp.target(forAction: #selector(NSText.paste(_:))) != nil
    }

    private static func pasteItem(in menu: NSMenu?) -> NSMenuItem? {
        for item in menu?.items ?? [] {
            if item.keyEquivalent == "v", item.keyEquivalentModifierMask == .command { return item }
            if let found = pasteItem(in: item.submenu) { return found }
        }
        return nil
    }
}

extension Attachment {
    /// Whether the clipboard holds files or an image (without writing anything).
    static func hasAttachments(_ pb: NSPasteboard) -> Bool {
        if pb.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) { return true }
        return pb.availableType(from: [.png, .tiff, NSPasteboard.PasteboardType(UTType.jpeg.identifier)]) != nil
    }
}
