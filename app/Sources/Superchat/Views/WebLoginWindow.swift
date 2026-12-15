import AppKit
import WebKit

/// A window with a web view where the user signs in to a network's website. It collects the
/// values a bridge's "cookies" login step asks for (cookies, local storage, values from the
/// page's own requests, and whatever the bridge's extraction script returns), then hands them
/// back so they can be submitted to the bridge.
///
/// Each sign-in uses a fresh, private browsing session: nothing is shared with Safari or with
/// earlier sign-ins, and nothing is kept once the window closes.
@MainActor
final class WebLoginWindow: NSObject, NSWindowDelegate, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
    /// The window that is open right now, if any. Only one sign-in runs at a time.
    private static var current: WebLoginWindow?

    /// Opens a sign-in window for a login step. `finish` gets the collected values, or nil if
    /// the window was closed before every required value was found.
    static func open(networkName: String, params: CookiesParams, finish: @escaping ([String: String]?) -> Void) {
        current?.close(submitting: false)
        let login = WebLoginWindow(networkName: networkName, params: params, finish: finish)
        current = login
        login.start()
    }

    /// Closes the open sign-in window without submitting anything.
    static func closeCurrent() {
        current?.close(submitting: false)
    }

    private let params: CookiesParams
    private let fields: [CookieField]
    private var finish: (([String: String]?) -> Void)?
    private let window: NSWindow
    private let webView: WKWebView
    private var values: [String: String] = [:]
    private var pollTimer: Timer?
    private var hiddenTimeout: Timer?
    private var closing = false

    private static let messageName = "superchatLogin"

    private init(networkName: String, params: CookiesParams, finish: @escaping ([String: String]?) -> Void) {
        self.params = params
        self.fields = params.fields ?? []
        self.finish = finish

        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let native = params.userAgentHints?.contains("native") ?? false
        if !native {
            // WebKit's own user agent leaves out the browser name, and some sites then call it
            // unsupported. Identify as Safari, which is what this web view is.
            config.applicationNameForUserAgent = "Version/18.0 Safari/605.1.15"
        }
        let controller = config.userContentController
        controller.addUserScript(WKUserScript(source: Self.requestCaptureJS(fields: params.fields ?? []),
                                              injectionTime: .atDocumentStart, forMainFrameOnly: false))
        if let initJS = params.initJs, !initJS.isEmpty {
            controller.addUserScript(WKUserScript(source: initJS, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        }
        if let extractJS = params.extractJs, !extractJS.isEmpty {
            // Runs once per main-frame document after DOMContentLoaded; the snippet evaluates to a
            // promise of the fields it found.
            let wrapped = """
            Promise.resolve((\(extractJS))).then(result => {
                window.webkit.messageHandlers.\(Self.messageName).postMessage({kind: "extract", values: result || {}})
            }).catch(err => {
                window.webkit.messageHandlers.\(Self.messageName).postMessage({kind: "extract_error", error: String(err)})
            })
            """
            controller.addUserScript(WKUserScript(source: wrapped, injectionTime: .atDocumentEnd, forMainFrameOnly: true))
        }

        webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 1000, height: 760), configuration: config)
        if !native, let agent = params.userAgent, !agent.isEmpty {
            webView.customUserAgent = agent
        }
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1000, height: 760),
                          styleMask: [.titled, .closable, .resizable, .miniaturizable],
                          backing: .buffered, defer: false)
        window.title = "Sign in to \(networkName)"
        window.isReleasedWhenClosed = false
        window.contentView = webView
        window.setFrameAutosaveName("WebLoginWindow")
        super.init()

        controller.add(WeakMessageHandler(self), name: Self.messageName)
        webView.navigationDelegate = self
        webView.uiDelegate = self
        window.delegate = self
    }

    private func start() {
        let store = webView.configuration.websiteDataStore.httpCookieStore
        let initial = (params.initialCookies ?? []).compactMap(\.httpCookie)
        Task { @MainActor in
            for cookie in initial { await store.setCookie(cookie) }
            guard let url = URL(string: params.url) else { return close(submitting: false) }
            webView.load(URLRequest(url: url))
        }
        if params.hidden == true {
            // Hidden logins finish on their own; give up if they don't.
            hiddenTimeout = Timer.scheduledTimer(withTimeInterval: 90, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated { self?.close(submitting: false) }
            }
        } else {
            if window.frame.origin == .zero { window.center() }
            NSApp.activate()
            window.makeKeyAndOrderFront(nil)
        }
        // Cookies and local storage have no change events we can rely on everywhere: check often.
        pollTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.collect() }
        }
    }

    // MARK: Collecting values

    private func collect() {
        guard !closing else { return }
        let store = webView.configuration.websiteDataStore.httpCookieStore
        Task { @MainActor in
            let cookies = await store.allCookies()
            for field in fields where values[field.id] == nil {
                for source in field.sources where source.type == "cookie" {
                    if let cookie = cookies.first(where: { $0.name == source.name && Self.domain($0.domain, matches: source.cookieDomain) }),
                       !cookie.value.isEmpty {
                        set(field, cookie.value)
                        break
                    }
                }
            }
            await collectLocalStorage()
            checkDone()
        }
    }

    private func collectLocalStorage() async {
        let keys = fields.filter { values[$0.id] == nil }
            .flatMap { $0.sources.filter { $0.type == "local_storage" }.map(\.name) }
        guard !keys.isEmpty else { return }
        let js = "const out = {}; for (const k of keys) { try { const v = localStorage.getItem(k); if (v !== null) out[k] = v } catch {} } return out"
        guard let found = try? await webView.callAsyncJavaScript(js, arguments: ["keys": keys], in: nil, contentWorld: .page)
                as? [String: Any] else { return }
        for field in fields where values[field.id] == nil {
            for source in field.sources where source.type == "local_storage" {
                if let value = found[source.name] as? String, !value.isEmpty { set(field, value); break }
            }
        }
    }

    private func set(_ field: CookieField, _ value: String) {
        if let pattern = field.pattern, !pattern.isEmpty,
           let regex = try? NSRegularExpression(pattern: pattern),
           regex.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)) == nil {
            return // Not a valid value for this field; keep looking.
        }
        values[field.id] = value
    }

    /// Whether every required value is in, and the page is where the bridge wants it to be.
    private var allRequiredFound: Bool {
        fields.allSatisfy { !$0.required || values[$0.id] != nil }
    }

    private func checkDone() {
        guard !closing, allRequiredFound else { return }
        if let pattern = params.waitForUrlPattern, !pattern.isEmpty {
            let url = webView.url?.absoluteString ?? ""
            guard let regex = try? NSRegularExpression(pattern: pattern),
                  regex.firstMatch(in: url, range: NSRange(url.startIndex..., in: url)) != nil else { return }
        }
        close(submitting: true)
    }

    nonisolated func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        let body = message.body as? [String: Any]
        MainActor.assumeIsolated {
            guard let body else { return }
            switch body["kind"] as? String {
            case "extract":
                // The extraction script returns field IDs directly.
                for (key, raw) in body["values"] as? [String: Any] ?? [:] {
                    guard let field = fields.first(where: { $0.id == key }), let value = Self.string(raw), !value.isEmpty else { continue }
                    set(field, value)
                }
            case "request":
                // From the request-capture script: a header or body value seen in a matching request.
                if let id = body["field"] as? String, let field = fields.first(where: { $0.id == id }),
                   values[id] == nil, let value = Self.string(body["value"] as Any), !value.isEmpty {
                    set(field, value)
                }
            default:
                break
            }
            checkDone()
        }
    }

    // MARK: Navigation

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        // "redirect_url" sources: the value is the URL of a matching navigation, which isn't loaded.
        let url = action.request.url?.absoluteString ?? ""
        for field in fields where values[field.id] == nil {
            for source in field.sources where source.type == "redirect_url" {
                if let pattern = source.requestUrlRegex, let regex = try? NSRegularExpression(pattern: pattern),
                   regex.firstMatch(in: url, range: NSRange(url.startIndex..., in: url)) != nil {
                    set(field, url)
                    checkDone()
                    return .cancel
                }
            }
        }
        return .allow
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        window.subtitle = webView.url?.host() ?? ""
        collect()
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        window.subtitle = webView.url?.host() ?? ""
    }

    /// Pop-ups (such as "Sign in with Google") open in the same view instead of a new window.
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if action.targetFrame == nil { webView.load(action.request) }
        return nil
    }

    // MARK: Closing

    func windowWillClose(_ notification: Notification) {
        // Closed by the user: submit if everything required was already found.
        close(submitting: allRequiredFound, fromWindow: true)
    }

    private func close(submitting: Bool, fromWindow: Bool = false) {
        guard !closing else { return }
        closing = true
        pollTimer?.invalidate()
        hiddenTimeout?.invalidate()
        webView.stopLoading()
        webView.configuration.userContentController.removeScriptMessageHandler(forName: Self.messageName)
        if !fromWindow { window.close() }
        if Self.current === self { Self.current = nil }
        let result = submitting ? values : nil
        let finish = self.finish
        self.finish = nil
        finish?(result)
    }

    // MARK: Helpers

    private static func domain(_ cookieDomain: String, matches wanted: String?) -> Bool {
        guard let wanted, !wanted.isEmpty else { return true }
        let have = cookieDomain.hasPrefix(".") ? String(cookieDomain.dropFirst()) : cookieDomain
        let want = wanted.hasPrefix(".") ? String(wanted.dropFirst()) : wanted
        return have == want || have.hasSuffix("." + want)
    }

    private static func string(_ raw: Any) -> String? {
        switch raw {
        case let s as String: return s
        case let n as NSNumber: return n.stringValue
        case is NSNull: return nil
        default:
            guard JSONSerialization.isValidJSONObject(raw),
                  let data = try? JSONSerialization.data(withJSONObject: raw) else { return nil }
            return String(data: data, encoding: .utf8)
        }
    }

    /// A script that watches the page's own fetch and XMLHttpRequest calls for the header and
    /// body values that "request_header" and "request_body" sources ask for.
    private static func requestCaptureJS(fields: [CookieField]) -> String {
        var wanted: [[String: String]] = []
        for field in fields {
            for source in field.sources where source.type == "request_header" || source.type == "request_body" {
                wanted.append(["field": field.id, "kind": source.type, "name": source.name,
                               "regex": source.requestUrlRegex ?? ""])
            }
        }
        guard !wanted.isEmpty, let data = try? JSONSerialization.data(withJSONObject: wanted),
              let json = String(data: data, encoding: .utf8) else { return "" }
        return """
        (() => {
            const wanted = \(json).map(w => ({...w, re: w.regex ? new RegExp(w.regex) : null}))
            const post = (field, value) => {
                try { window.webkit.messageHandlers.\(messageName).postMessage({kind: "request", field, value}) } catch {}
            }
            const bodyValue = (body, name) => {
                try {
                    if (body == null) return null
                    if (typeof body === "string") {
                        try { const v = JSON.parse(body)[name]; if (v != null) return v } catch {}
                        return new URLSearchParams(body).get(name)
                    }
                    if (body instanceof FormData || body instanceof URLSearchParams) {
                        const v = body.get(name); return typeof v === "string" ? v : null
                    }
                } catch {}
                return null
            }
            const inspect = (url, headers, body) => {
                url = String(url || "")
                try { url = new URL(url, location.href).href } catch {}
                for (const w of wanted) {
                    if (w.re && !w.re.test(url)) continue
                    let v = null
                    if (w.kind === "request_header") {
                        const key = Object.keys(headers).find(k => k.toLowerCase() === w.name.toLowerCase())
                        v = key ? headers[key] : null
                    } else {
                        v = bodyValue(body, w.name)
                    }
                    if (v) post(w.field, v)
                }
            }
            const plainHeaders = h => {
                const out = {}
                try {
                    if (!h) return out
                    if (h instanceof Headers) h.forEach((v, k) => { out[k] = v })
                    else if (Array.isArray(h)) h.forEach(([k, v]) => { out[k] = v })
                    else Object.assign(out, h)
                } catch {}
                return out
            }
            const origFetch = window.fetch
            window.fetch = function(input, init) {
                try {
                    const url = input instanceof Request ? input.url : input
                    const headers = {...plainHeaders(input instanceof Request ? input.headers : null), ...plainHeaders(init && init.headers)}
                    inspect(url, headers, init && init.body)
                } catch {}
                return origFetch.apply(this, arguments)
            }
            const open = XMLHttpRequest.prototype.open
            const setHeader = XMLHttpRequest.prototype.setRequestHeader
            const send = XMLHttpRequest.prototype.send
            XMLHttpRequest.prototype.open = function(method, url) {
                this.__superchat = {url, headers: {}}
                return open.apply(this, arguments)
            }
            XMLHttpRequest.prototype.setRequestHeader = function(k, v) {
                if (this.__superchat) this.__superchat.headers[k] = v
                return setHeader.apply(this, arguments)
            }
            XMLHttpRequest.prototype.send = function(body) {
                try { if (this.__superchat) inspect(this.__superchat.url, this.__superchat.headers, body) } catch {}
                return send.apply(this, arguments)
            }
        })()
        """
    }
}

/// Script message handlers are retained by the web view's configuration; this breaks the cycle.
private final class WeakMessageHandler: NSObject, WKScriptMessageHandler {
    weak var target: WKScriptMessageHandler?
    init(_ target: WKScriptMessageHandler) { self.target = target }
    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        target?.userContentController(controller, didReceive: message)
    }
}

private extension LoginCookie {
    var httpCookie: HTTPCookie? {
        var props: [HTTPCookiePropertyKey: Any] = [
            .name: name, .value: value, .domain: domain, .path: (path?.isEmpty == false ? path! : "/"),
        ]
        if secure == true { props[.secure] = "TRUE" }
        if httpOnly == true { props[HTTPCookiePropertyKey("HttpOnly")] = "TRUE" }
        return HTTPCookie(properties: props)
    }
}
