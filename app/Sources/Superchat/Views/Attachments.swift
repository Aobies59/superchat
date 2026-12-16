import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// An image or file waiting in the composer.
struct Attachment: Identifiable, Equatable {
    let id = UUID()
    let url: URL
    let name: String
    /// A copy the app wrote (a pasted image), deleted once sent or removed.
    let isTemporary: Bool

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

    var isImage: Bool { UTType(filenameExtension: url.pathExtension)?.conforms(to: .image) == true }

    func discard() {
        if isTemporary { try? FileManager.default.removeItem(at: url) }
    }

    /// Files copied in Finder, or image data copied from anywhere else. Nil for plain text.
    static func fromPasteboard(_ pb: NSPasteboard) -> [Attachment]? {
        if let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
           !urls.isEmpty {
            return urls.map(Attachment.init(file:))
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
        guard let (data, ext) = image else { return nil }
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Superchat/Outgoing", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("\(UUID().uuidString).\(ext)")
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
