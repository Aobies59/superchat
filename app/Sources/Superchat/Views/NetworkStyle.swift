import AppKit
import SwiftUI

/// Colour and symbol for each network. Generic system symbols, except where the network's
/// own logo is embedded (see NetworkLogos).
struct NetworkStyle {
    let color: Color
    let symbol: String
    /// The network's own logo, drawn white instead of the symbol.
    var logo: NSImage? { NetworkLogos.image(for: network) }
    private(set) var network = ""

    /// The square behind the logo: Instagram's own gradient, a soft gradient of the colour otherwise.
    var background: AnyShapeStyle {
        if network == "instagram" {
            return AnyShapeStyle(LinearGradient(
                colors: [Color(red: 1.0, green: 0.80, blue: 0.30), Color(red: 0.98, green: 0.33, blue: 0.27),
                         Color(red: 0.86, green: 0.15, blue: 0.48), Color(red: 0.52, green: 0.23, blue: 0.80)],
                startPoint: .bottomLeading, endPoint: .topTrailing))
        }
        return AnyShapeStyle(color.gradient)
    }

    static func of(_ network: String) -> NetworkStyle {
        var style = base(network)
        style.network = network
        return style
    }

    private static func base(_ network: String) -> NetworkStyle {
        switch network {
        case "telegram": NetworkStyle(color: Color(red: 0.16, green: 0.63, blue: 0.89), symbol: "paperplane.fill")
        case "whatsapp": NetworkStyle(color: Color(red: 0.15, green: 0.78, blue: 0.40), symbol: "phone.fill")
        case "signal": NetworkStyle(color: Color(red: 0.23, green: 0.46, blue: 0.94), symbol: "bubble.left.fill")
        case "instagram": NetworkStyle(color: Color(red: 0.88, green: 0.19, blue: 0.51), symbol: "camera.fill")
        case "discord": NetworkStyle(color: Color(red: 0.35, green: 0.40, blue: 0.95), symbol: "gamecontroller.fill")
        case "slack": NetworkStyle(color: Color(red: 0.29, green: 0.08, blue: 0.29), symbol: "number")
        default: NetworkStyle(color: .gray, symbol: "bubble.left.and.bubble.right.fill")
        }
    }
}

struct NetworkIcon: View {
    let network: String
    var size: CGFloat = 28

    var body: some View {
        let style = NetworkStyle.of(network)
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.28, style: .continuous).fill(style.background)
            if let logo = style.logo {
                Image(nsImage: logo)
                    .renderingMode(.template)
                    .resizable()
                    .scaledToFit()
                    .frame(width: size * 0.6, height: size * 0.6)
                    .foregroundStyle(.white)
            } else {
                Image(systemName: style.symbol)
                    .font(.system(size: size * 0.5, weight: .semibold))
                    .foregroundStyle(.white)
            }
        }
        .frame(width: size, height: size)
    }
}

/// Loads local image files once and keeps them in memory.
@MainActor
enum ImageCache {
    private static var cache: [String: NSImage] = [:]

    static func image(_ path: String?) -> NSImage? {
        guard let path, !path.isEmpty else { return nil }
        if let img = cache[path] { return img }
        guard let img = NSImage(contentsOfFile: path) else { return nil }
        cache[path] = img
        return img
    }

    private static var thumbs: [String: NSImage] = [:]

    private static func key(_ path: String, _ maxPixels: Int) -> String { "\(maxPixels)|\(path)" }

    /// The image at `path` shrunk so its longer side is at most `maxPixels`, decoded once and
    /// kept. Drawing a full-size photo into a small bubble makes it decode and scale the whole
    /// picture as it scrolls into view, which stutters; a small ready-made copy doesn't.
    /// This decodes on the calling (main) thread when it isn't cached yet: prefer
    /// `loadThumbnail` where the view can show a placeholder of the right size meanwhile.
    static func thumbnail(_ path: String?, maxPixels: Int) -> NSImage? {
        guard let path, !path.isEmpty else { return nil }
        let k = key(path, maxPixels)
        if let img = thumbs[k] { return img }
        return store(Decoded(Self.decode(path, maxPixels: maxPixels)), key: k, path: path)
    }

    /// The thumbnail if it's already decoded, without doing any work.
    static func cachedThumbnail(_ path: String?, maxPixels: Int) -> NSImage? {
        guard let path, !path.isEmpty else { return nil }
        return thumbs[key(path, maxPixels)]
    }

    /// Like `thumbnail`, but decodes off the main thread so scrolling never waits for it.
    static func loadThumbnail(_ path: String?, maxPixels: Int) async -> NSImage? {
        guard let path, !path.isEmpty else { return nil }
        let k = key(path, maxPixels)
        if let img = thumbs[k] { return img }
        let decoded = await Task.detached(priority: .userInitiated) {
            Decoded(Self.decode(path, maxPixels: maxPixels))
        }.value
        return store(decoded, key: k, path: path)
    }

    private static func store(_ decoded: Decoded, key k: String, path: String) -> NSImage? {
        if let img = thumbs[k] { return img }
        let img: NSImage
        if let cg = decoded.image {
            // Report the size in points at 2x so it lays out like the original would at this size.
            img = NSImage(cgImage: cg, size: NSSize(width: CGFloat(cg.width) / 2, height: CGFloat(cg.height) / 2))
        } else if let full = image(path) {
            img = full  // e.g. formats ImageIO can't thumbnail; fall back to the original
        } else {
            return nil
        }
        thumbs[k] = img
        return img
    }

    /// A decoded picture handed from the background decoder to the main thread.
    private struct Decoded: @unchecked Sendable {
        let image: CGImage?
        init(_ image: CGImage?) { self.image = image }
    }

    private nonisolated static func decode(_ path: String, maxPixels: Int) -> CGImage? {
        let url = URL(fileURLWithPath: path) as CFURL
        guard let src = CGImageSourceCreateWithURL(url, nil) else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixels,
        ]
        return CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary)
    }
}

/// A round avatar with initials as fallback and an optional network badge. The picture is
/// decoded at the size it's shown (not the full photo) and off the main thread.
struct AvatarView: View {
    let name: String
    let path: String?
    var network: String? = nil
    var size: CGFloat = 40
    @State private var loaded: NSImage?

    /// Decoded size: enough for a sharp Retina avatar, in a few steps so sizes share copies.
    private var pixels: Int { size <= 32 ? 64 : size <= 64 ? 128 : 256 }

    var body: some View {
        let picture = ImageCache.cachedThumbnail(path, maxPixels: pixels) ?? loaded
        ZStack(alignment: .bottomTrailing) {
            Group {
                if let picture {
                    Image(nsImage: picture).resizable().scaledToFill()
                } else {
                    ZStack {
                        Circle().fill(Self.color(for: name).gradient)
                        Text(Self.initials(name))
                            .font(.system(size: size * 0.38, weight: .semibold))
                            .foregroundStyle(.white)
                    }
                }
            }
            .frame(width: size, height: size)
            .clipShape(Circle())
            if let network {
                NetworkIcon(network: network, size: size * 0.42)
                    .overlay(RoundedRectangle(cornerRadius: size * 0.42 * 0.28, style: .continuous)
                        .stroke(Color(nsColor: .windowBackgroundColor), lineWidth: 2))
                    .offset(x: 3, y: 3)
            }
        }
        .task(id: path) {
            loaded = nil
            guard ImageCache.cachedThumbnail(path, maxPixels: pixels) == nil else { return }
            loaded = await ImageCache.loadThumbnail(path, maxPixels: pixels)
        }
    }

    static func initials(_ name: String) -> String {
        let parts = name.split(whereSeparator: { $0 == " " || $0 == "-" }).prefix(2)
        let letters = parts.compactMap { $0.first.map(String.init) }.joined()
        return letters.isEmpty ? "?" : letters.uppercased()
    }

    static func color(for name: String) -> Color {
        let palette: [Color] = [.blue, .purple, .pink, .orange, .teal, .indigo, .green, .red]
        let hash = name.unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) & 0xFFFF }
        return palette[hash % palette.count]
    }
}

/// Networks' own logos, as single-colour vector shapes from Simple Icons (CC0,
/// https://simpleicons.org). Drawn as templates, so they take the surrounding colour.
/// Arc commands must have every number and flag separated: the system SVG renderer misreads
/// compact flags like "a.07.07 0 00-.08.04" and bends the shape (Discord's logo had them).
enum NetworkLogos {
    private static let svgs: [String: String] = [
        "whatsapp": #"<svg role="img" viewBox="0 0 24 24" xmlns="http://www.w3.org/2000/svg"><title>WhatsApp</title><path d="M17.472 14.382c-.297 -.149 -1.758 -.867 -2.03 -.967 -.273 -.099 -.471 -.148 -.67 .15 -.197 .297 -.767 .966 -.94 1.164 -.173 .199 -.347 .223 -.644 .075 -.297 -.15 -1.255 -.463 -2.39 -1.475 -.883 -.788 -1.48 -1.761 -1.653 -2.059 -.173 -.297 -.018 -.458 .13 -.606 .134 -.133 .298 -.347 .446 -.52 .149 -.174 .198 -.298 .298 -.497 .099 -.198 .05 -.371 -.025 -.52 -.075 -.149 -.669 -1.612 -.916 -2.207 -.242 -.579 -.487 -.5 -.669 -.51 -.173 -.008 -.371 -.01 -.57 -.01 -.198 0 -.52 .074 -.792 .372 -.272 .297 -1.04 1.016 -1.04 2.479 0 1.462 1.065 2.875 1.213 3.074 .149 .198 2.096 3.2 5.077 4.487 .709 .306 1.262 .489 1.694 .625 .712 .227 1.36 .195 1.871 .118 .571 -.085 1.758 -.719 2.006 -1.413 .248 -.694 .248 -1.289 .173 -1.413 -.074 -.124 -.272 -.198 -.57 -.347m-5.421 7.403h-.004a9.87 9.87 0 0 1 -5.031 -1.378l-.361 -.214 -3.741 .982 .998 -3.648 -.235 -.374a9.86 9.86 0 0 1 -1.51 -5.26c.001 -5.45 4.436 -9.884 9.888 -9.884 2.64 0 5.122 1.03 6.988 2.898a9.825 9.825 0 0 1 2.893 6.994c-.003 5.45 -4.437 9.884 -9.885 9.884m8.413 -18.297A11.815 11.815 0 0 0 12.05 0C5.495 0 .16 5.335 .157 11.892c0 2.096 .547 4.142 1.588 5.945L.057 24l6.305 -1.654a11.882 11.882 0 0 0 5.683 1.448h.005c6.554 0 11.89 -5.335 11.893 -11.893a11.821 11.821 0 0 0 -3.48 -8.413Z"/></svg>"#,
        "telegram": #"<svg role="img" viewBox="0 0 24 24" xmlns="http://www.w3.org/2000/svg"><title>Telegram</title><path d="M11.944 0A12 12 0 0 0 0 12a12 12 0 0 0 12 12 12 12 0 0 0 12 -12A12 12 0 0 0 12 0a12 12 0 0 0 -.056 0zm4.962 7.224c.1 -.002 .321 .023 .465 .14a.506 .506 0 0 1 .171 .325c.016 .093 .036 .306 .02 .472 -.18 1.898 -.962 6.502 -1.36 8.627 -.168 .9 -.499 1.201 -.82 1.23 -.696 .065 -1.225 -.46 -1.9 -.902 -1.056 -.693 -1.653 -1.124 -2.678 -1.8 -1.185 -.78 -.417 -1.21 .258 -1.91 .177 -.184 3.247 -2.977 3.307 -3.23 .007 -.032 .014 -.15 -.056 -.212s-.174 -.041 -.249 -.024c-.106 .024 -1.793 1.14 -5.061 3.345 -.48 .33 -.913 .49 -1.302 .48 -.428 -.008 -1.252 -.241 -1.865 -.44 -.752 -.245 -1.349 -.374 -1.297 -.789 .027 -.216 .325 -.437 .893 -.663 3.498 -1.524 5.83 -2.529 6.998 -3.014 3.332 -1.386 4.025 -1.627 4.476 -1.635z"/></svg>"#,
        "signal": #"<svg role="img" viewBox="0 0 24 24" xmlns="http://www.w3.org/2000/svg"><title>Signal</title><path d="M12 0q-.934 0 -1.83 .139l.17 1.111a11 11 0 0 1 3.32 0l.172 -1.111A12 12 0 0 0 12 0M9.152 .34A12 12 0 0 0 5.77 1.742l.584 .961a10.8 10.8 0 0 1 3.066 -1.27zm5.696 0 -.268 1.094a10.8 10.8 0 0 1 3.066 1.27l.584 -.962A12 12 0 0 0 14.848 .34M12 2.25a9.75 9.75 0 0 0 -8.539 14.459c.074 .134 .1 .292 .064 .441l-1.013 4.338 4.338 -1.013a.62 .62 0 0 1 .441 .064A9.7 9.7 0 0 0 12 21.75c5.385 0 9.75 -4.365 9.75 -9.75S17.385 2.25 12 2.25m-7.092 .068a12 12 0 0 0 -2.59 2.59l.909 .664a11 11 0 0 1 2.345 -2.345zm14.184 0 -.664 .909a11 11 0 0 1 2.345 2.345l.909 -.664a12 12 0 0 0 -2.59 -2.59M1.742 5.77A12 12 0 0 0 .34 9.152l1.094 .268a10.8 10.8 0 0 1 1.269 -3.066zm20.516 0 -.961 .584a10.8 10.8 0 0 1 1.27 3.066l1.093 -.268a12 12 0 0 0 -1.402 -3.383M.138 10.168A12 12 0 0 0 0 12q0 .934 .139 1.83l1.111 -.17A11 11 0 0 1 1.125 12q0 -.848 .125 -1.66zm23.723 .002 -1.111 .17q.125 .812 .125 1.66c0 .848 -.042 1.12 -.125 1.66l1.111 .172a12.1 12.1 0 0 0 0 -3.662M1.434 14.58l-1.094 .268a12 12 0 0 0 .96 2.591l-.265 1.14 1.096 .255 .36 -1.539 -.188 -.365a10.8 10.8 0 0 1 -.87 -2.35m21.133 0a10.8 10.8 0 0 1 -1.27 3.067l.962 .584a12 12 0 0 0 1.402 -3.383zm-1.793 3.848a11 11 0 0 1 -2.345 2.345l.664 .909a12 12 0 0 0 2.59 -2.59zm-19.959 1.1L.357 21.48a1.8 1.8 0 0 0 2.162 2.161l1.954 -.455 -.256 -1.095 -1.953 .455a.675 .675 0 0 1 -.81 -.81l.454 -1.954zm16.832 1.769a10.8 10.8 0 0 1 -3.066 1.27l.268 1.093a12 12 0 0 0 3.382 -1.402zm-10.94 .213 -1.54 .36 .256 1.095 1.139 -.266c.814 .415 1.683 .74 2.591 .961l.268 -1.094a10.8 10.8 0 0 1 -2.35 -.869zm3.634 1.24 -.172 1.111a12.1 12.1 0 0 0 3.662 0l-.17 -1.111q-.812 .125 -1.66 .125a11 11 0 0 1 -1.66 -.125"/></svg>"#,
        "instagram": #"<svg role="img" viewBox="0 0 24 24" xmlns="http://www.w3.org/2000/svg"><title>Instagram</title><path d="M7.0301 .084c-1.2768 .0602 -2.1487 .264 -2.911 .5634 -.7888 .3075 -1.4575 .72 -2.1228 1.3877 -.6652 .6677 -1.075 1.3368 -1.3802 2.127 -.2954 .7638 -.4956 1.6365 -.552 2.914 -.0564 1.2775 -.0689 1.6882 -.0626 4.947 .0062 3.2586 .0206 3.6671 .0825 4.9473 .061 1.2765 .264 2.1482 .5635 2.9107 .308 .7889 .72 1.4573 1.388 2.1228 .6679 .6655 1.3365 1.0743 2.1285 1.38 .7632 .295 1.6361 .4961 2.9134 .552 1.2773 .056 1.6884 .069 4.9462 .0627 3.2578 -.0062 3.668 -.0207 4.9478 -.0814 1.28 -.0607 2.147 -.2652 2.9098 -.5633 .7889 -.3086 1.4578 -.72 2.1228 -1.3881 .665 -.6682 1.0745 -1.3378 1.3795 -2.1284 .2957 -.7632 .4966 -1.636 .552 -2.9124 .056 -1.2809 .0692 -1.6898 .063 -4.948 -.0063 -3.2583 -.021 -3.6668 -.0817 -4.9465 -.0607 -1.2797 -.264 -2.1487 -.5633 -2.9117 -.3084 -.7889 -.72 -1.4568 -1.3876 -2.1228C21.2982 1.33 20.628 .9208 19.8378 .6165 19.074 .321 18.2017 .1197 16.9244 .0645 15.6471 .0093 15.236 -.005 11.977 .0014 8.718 .0076 8.31 .0215 7.0301 .0839m.1402 21.6932c-1.17 -.0509 -1.8053 -.2453 -2.2287 -.408 -.5606 -.216 -.96 -.4771 -1.3819 -.895 -.422 -.4178 -.6811 -.8186 -.9 -1.378 -.1644 -.4234 -.3624 -1.058 -.4171 -2.228 -.0595 -1.2645 -.072 -1.6442 -.079 -4.848 -.007 -3.2037 .0053 -3.583 .0607 -4.848 .05 -1.169 .2456 -1.805 .408 -2.2282 .216 -.5613 .4762 -.96 .895 -1.3816 .4188 -.4217 .8184 -.6814 1.3783 -.9003 .423 -.1651 1.0575 -.3614 2.227 -.4171 1.2655 -.06 1.6447 -.072 4.848 -.079 3.2033 -.007 3.5835 .005 4.8495 .0608 1.169 .0508 1.8053 .2445 2.228 .408 .5608 .216 .96 .4754 1.3816 .895 .4217 .4194 .6816 .8176 .9005 1.3787 .1653 .4217 .3617 1.056 .4169 2.2263 .0602 1.2655 .0739 1.645 .0796 4.848 .0058 3.203 -.0055 3.5834 -.061 4.848 -.051 1.17 -.245 1.8055 -.408 2.2294 -.216 .5604 -.4763 .96 -.8954 1.3814 -.419 .4215 -.8181 .6811 -1.3783 .9 -.4224 .1649 -1.0577 .3617 -2.2262 .4174 -1.2656 .0595 -1.6448 .072 -4.8493 .079 -3.2045 .007 -3.5825 -.006 -4.848 -.0608M16.953 5.5864A1.44 1.44 0 1 0 18.39 4.144a1.44 1.44 0 0 0 -1.437 1.4424M5.8385 12.012c.0067 3.4032 2.7706 6.1557 6.173 6.1493 3.4026 -.0065 6.157 -2.7701 6.1506 -6.1733 -.0065 -3.4032 -2.771 -6.1565 -6.174 -6.1498 -3.403 .0067 -6.156 2.771 -6.1496 6.1738M8 12.0077a4 4 0 1 1 4.008 3.9921A3.9996 3.9996 0 0 1 8 12.0077"/></svg>"#,
        "discord": #"<svg role="img" viewBox="0 0 24 24" xmlns="http://www.w3.org/2000/svg"><title>Discord</title><path d="M20.317 4.3698a19.7913 19.7913 0 0 0 -4.8851 -1.5152 .0741 .0741 0 0 0 -.0785 .0371c-.211 .3753 -.4447 .8648 -.6083 1.2495 -1.8447 -.2762 -3.68 -.2762 -5.4868 0 -.1636 -.3933 -.4058 -.8742 -.6177 -1.2495a.077 .077 0 0 0 -.0785 -.037 19.7363 19.7363 0 0 0 -4.8852 1.515 .0699 .0699 0 0 0 -.0321 .0277C.5334 9.0458 -.319 13.5799 .0992 18.0578a.0824 .0824 0 0 0 .0312 .0561c2.0528 1.5076 4.0413 2.4228 5.9929 3.0294a.0777 .0777 0 0 0 .0842 -.0276c.4616 -.6304 .8731 -1.2952 1.226 -1.9942a.076 .076 0 0 0 -.0416 -.1057c-.6528 -.2476 -1.2743 -.5495 -1.8722 -.8923a.077 .077 0 0 1 -.0076 -.1277c.1258 -.0943 .2517 -.1923 .3718 -.2914a.0743 .0743 0 0 1 .0776 -.0105c3.9278 1.7933 8.18 1.7933 12.0614 0a.0739 .0739 0 0 1 .0785 .0095c.1202 .099 .246 .1981 .3728 .2924a.077 .077 0 0 1 -.0066 .1276 12.2986 12.2986 0 0 1 -1.873 .8914 .0766 .0766 0 0 0 -.0407 .1067c.3604 .698 .7719 1.3628 1.225 1.9932a.076 .076 0 0 0 .0842 .0286c1.961 -.6067 3.9495 -1.5219 6.0023 -3.0294a.077 .077 0 0 0 .0313 -.0552c.5004 -5.177 -.8382 -9.6739 -3.5485 -13.6604a.061 .061 0 0 0 -.0312 -.0286zM8.02 15.3312c-1.1825 0 -2.1569 -1.0857 -2.1569 -2.419 0 -1.3332 .9555 -2.4189 2.157 -2.4189 1.2108 0 2.1757 1.0952 2.1568 2.419 0 1.3332 -.9555 2.4189 -2.1569 2.4189zm7.9748 0c-1.1825 0 -2.1569 -1.0857 -2.1569 -2.419 0 -1.3332 .9554 -2.4189 2.1569 -2.4189 1.2108 0 2.1757 1.0952 2.1568 2.419 0 1.3332 -.946 2.4189 -2.1568 2.4189Z"/></svg>"#,
        "slack": #"<svg role="img" viewBox="0 0 24 24" xmlns="http://www.w3.org/2000/svg"><title>Slack</title><path d="M5.042 15.165a2.528 2.528 0 0 1 -2.52 2.523A2.528 2.528 0 0 1 0 15.165a2.527 2.527 0 0 1 2.522 -2.52h2.52v2.52zM6.313 15.165a2.527 2.527 0 0 1 2.521 -2.52 2.527 2.527 0 0 1 2.521 2.52v6.313A2.528 2.528 0 0 1 8.834 24a2.528 2.528 0 0 1 -2.521 -2.522v-6.313zM8.834 5.042a2.528 2.528 0 0 1 -2.521 -2.52A2.528 2.528 0 0 1 8.834 0a2.528 2.528 0 0 1 2.521 2.522v2.52H8.834zM8.834 6.313a2.528 2.528 0 0 1 2.521 2.521 2.528 2.528 0 0 1 -2.521 2.521H2.522A2.528 2.528 0 0 1 0 8.834a2.528 2.528 0 0 1 2.522 -2.521h6.312zM18.956 8.834a2.528 2.528 0 0 1 2.522 -2.521A2.528 2.528 0 0 1 24 8.834a2.528 2.528 0 0 1 -2.522 2.521h-2.522V8.834zM17.688 8.834a2.528 2.528 0 0 1 -2.523 2.521 2.527 2.527 0 0 1 -2.52 -2.521V2.522A2.527 2.527 0 0 1 15.165 0a2.528 2.528 0 0 1 2.523 2.522v6.312zM15.165 18.956a2.528 2.528 0 0 1 2.523 2.522A2.528 2.528 0 0 1 15.165 24a2.527 2.527 0 0 1 -2.52 -2.522v-2.522h2.52zM15.165 17.688a2.527 2.527 0 0 1 -2.52 -2.523 2.526 2.526 0 0 1 2.52 -2.52h6.313A2.527 2.527 0 0 1 24 15.165a2.528 2.528 0 0 1 -2.522 2.523h-6.313z"/></svg>"#,
    ]

    nonisolated(unsafe) private static var cache: [String: NSImage] = [:]

    static func image(for network: String) -> NSImage? {
        if let img = cache[network] { return img }
        guard let svg = svgs[network], let img = NSImage(data: Data(svg.utf8)) else { return nil }
        img.isTemplate = true
        cache[network] = img
        return img
    }
}
