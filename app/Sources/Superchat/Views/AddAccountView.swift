import CoreImage.CIFilterBuiltins
import SwiftUI

/// The "Add account" sheet: pick a network, fill in its setup if it needs one (Telegram's app ID),
/// pick a login method, then walk through the bridge's login steps.
struct AddAccountView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    enum Stage {
        case pickNetwork
        case setup(NetworkInfo)
        case pickFlow(NetworkInfo)
        case login(NetworkInfo, LoginResult)
        case done(NetworkInfo)
    }

    @State private var stage: Stage = .pickNetwork
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            ScrollView {
                content
                    .padding(24)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if let error {
                Text(error)
                    .font(.callout)
                    .foregroundStyle(.red)
                    .padding(.horizontal, 24)
                    .padding(.bottom, 12)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(width: 520, height: 560)
        .onDisappear { cancelLogin() }
    }

    private var header: some View {
        HStack {
            if canGoBack {
                Button { goBack() } label: { Image(systemName: "chevron.left") }
                    .buttonStyle(.borderless)
            }
            Text(title).font(.headline)
            Spacer()
            Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
        }
        .padding(16)
    }

    private var title: String {
        switch stage {
        case .pickNetwork: "Add an account"
        case .setup(let n), .pickFlow(let n), .login(let n, _), .done(let n): "Connect \(n.name)"
        }
    }

    private var canGoBack: Bool {
        if case .pickNetwork = stage { return false }
        if case .done = stage { return false }
        return !busy
    }

    @ViewBuilder private var content: some View {
        switch stage {
        case .pickNetwork:
            NetworkPicker(networks: model.networks) { choose($0) }
        case .setup(let net):
            SetupForm(network: net, busy: busy) { values in Task { await saveSetup(net, values) } }
        case .pickFlow(let net):
            FlowPicker(network: net, busy: busy) { flow in Task { await startLogin(net, flow: flow.id) } }
        case .login(let net, let result):
            LoginStepView(network: net, result: result, busy: busy,
                          submit: { fields in Task { await submit(net, result.processId, fields) } },
                          wait: { await wait(net, result.processId) })
                .id(result.step.stepId + (result.step.displayAndWait?.data ?? ""))
        case .done(let net):
            VStack(spacing: 16) {
                Image(systemName: "checkmark.circle.fill").font(.system(size: 56)).foregroundStyle(.green)
                Text("\(net.name) is connected").font(.title2.bold())
                Text("Your chats will appear in the inbox as they sync.").foregroundStyle(.secondary)
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction).controlSize(.large)
            }
            .frame(maxWidth: .infinity)
            .padding(.top, 60)
        }
    }

    // MARK: Navigation

    private func choose(_ net: NetworkInfo) {
        error = nil
        if net.needsSetup {
            stage = .setup(net)
        } else if !net.available {
            error = net.error ?? "\(net.name) isn't available."
        } else {
            nextAfterSetup(net)
        }
    }

    private func nextAfterSetup(_ net: NetworkInfo) {
        let flows = net.flows ?? []
        if flows.count == 1 {
            Task { await startLogin(net, flow: flows[0].id) }
        } else {
            stage = .pickFlow(net)
        }
    }

    private func goBack() {
        error = nil
        switch stage {
        case .setup, .pickFlow:
            stage = .pickNetwork
        case .login(let net, _):
            cancelLogin()
            stage = (net.flows?.count ?? 0) > 1 ? .pickFlow(net) : .pickNetwork
        default:
            break
        }
    }

    private func cancelLogin() {
        if case .login(_, let result) = stage {
            let processID = result.processId
            Task { _ = try? await model.core.callRaw("login.cancel", ["process_id": processID]) }
        }
    }

    // MARK: Actions

    private func saveSetup(_ net: NetworkInfo, _ values: [String: String]) async {
        busy = true
        error = nil
        defer { busy = false }
        do {
            let nets: [NetworkInfo] = try await model.core.call("network.configure", ["network": net.id, "values": values])
            model.networks = nets
            guard let updated = nets.first(where: { $0.id == net.id }), updated.available else {
                error = nets.first(where: { $0.id == net.id })?.error ?? "\(net.name) didn't start."
                return
            }
            nextAfterSetup(updated)
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func startLogin(_ net: NetworkInfo, flow: String) async {
        busy = true
        error = nil
        defer { busy = false }
        do {
            let result: LoginResult = try await model.core.call("login.start", ["network": net.id, "flow_id": flow])
            show(net, result)
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func submit(_ net: NetworkInfo, _ processID: String, _ fields: [String: String]) async {
        busy = true
        error = nil
        defer { busy = false }
        do {
            let result: LoginResult = try await model.core.call("login.submit", ["process_id": processID, "fields": fields])
            show(net, result)
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func wait(_ net: NetworkInfo, _ processID: String) async {
        do {
            let result: LoginResult = try await model.core.call("login.wait", ["process_id": processID])
            show(net, result)
        } catch {
            // Closing the sheet cancels the login, which also ends the wait: no need to report that.
            if case .login(_, let current) = stage, current.processId == processID {
                self.error = error.localizedDescription
                stage = .pickNetwork
            }
        }
    }

    private func show(_ net: NetworkInfo, _ result: LoginResult) {
        if result.step.type == "complete" {
            stage = .done(net)
            Task { await model.refreshNetworks() }
        } else {
            stage = .login(net, result)
        }
    }
}

// MARK: - Network picker

private struct NetworkPicker: View {
    let networks: [NetworkInfo]
    let choose: (NetworkInfo) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Choose a chat network to connect. Everything runs on this Mac.")
                .foregroundStyle(.secondary)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 140), spacing: 12)], spacing: 12) {
                ForEach(networks) { net in
                    Button { choose(net) } label: {
                        VStack(spacing: 10) {
                            NetworkIcon(network: net.id, size: 44)
                            Text(net.name).font(.headline)
                            Group {
                                if !net.accounts.isEmpty {
                                    Text(net.accounts.count == 1 ? "1 account" : "\(net.accounts.count) accounts")
                                } else if net.needsSetup {
                                    Text("Needs setup")
                                } else if !net.available {
                                    Text("Unavailable")
                                } else {
                                    Text(" ")
                                }
                            }
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 16)
                        .background(RoundedRectangle(cornerRadius: 12).fill(.quaternary.opacity(0.5)))
                        .contentShape(RoundedRectangle(cornerRadius: 12))
                    }
                    .buttonStyle(.plain)
                    .help(net.error ?? "")
                }
            }
        }
    }
}

// MARK: - Setup form (e.g. Telegram app ID)

private struct SetupForm: View {
    let network: NetworkInfo
    let busy: Bool
    let save: ([String: String]) -> Void
    @State private var values: [String: String] = [:]

    var body: some View {
        let setup = network.setup!
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                NetworkIcon(network: network.id, size: 40)
                Text(setup.title).font(.title3.bold())
            }
            Text(setup.description).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if let url = setup.url.flatMap(URL.init(string:)) {
                Link(destination: url) { Label("Open \(url.host() ?? url.absoluteString)", systemImage: "arrow.up.right.square") }
            }
            Form {
                ForEach(setup.fields) { field in
                    VStack(alignment: .leading, spacing: 4) {
                        if field.secret == true {
                            SecureField(field.name, text: binding(field.id))
                        } else {
                            TextField(field.name, text: binding(field.id))
                        }
                        if let d = field.description {
                            Text(d).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .formStyle(.grouped)
            .scrollDisabled(true)
            HStack {
                Spacer()
                if busy { ProgressView().controlSize(.small) }
                Button("Save and continue") { save(values) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(busy || setup.fields.contains { (values[$0.id] ?? "").trimmingCharacters(in: .whitespaces).isEmpty })
            }
        }
    }

    private func binding(_ id: String) -> Binding<String> {
        Binding(get: { values[id] ?? "" }, set: { values[id] = $0 })
    }
}

// MARK: - Login method picker

private struct FlowPicker: View {
    let network: NetworkInfo
    let busy: Bool
    let choose: (LoginFlow) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("How do you want to sign in?").font(.title3.bold())
            ForEach(network.flows ?? []) { flow in
                Button { choose(flow) } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(flow.name.text).font(.headline)
                            if let d = flow.description?.text, !d.isEmpty {
                                Text(d).font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.leading)
                            }
                        }
                        Spacer()
                        Image(systemName: "chevron.right").foregroundStyle(.tertiary)
                    }
                    .padding(12)
                    .background(RoundedRectangle(cornerRadius: 10).fill(.quaternary.opacity(0.5)))
                    .contentShape(RoundedRectangle(cornerRadius: 10))
                }
                .buttonStyle(.plain)
                .disabled(busy)
            }
            if busy { ProgressView().frame(maxWidth: .infinity) }
        }
    }
}

// MARK: - Login steps

private struct LoginStepView: View {
    let network: NetworkInfo
    let result: LoginResult
    let busy: Bool
    let submit: ([String: String]) -> Void
    let wait: () async -> Void

    @State private var values: [String: String] = [:]

    var body: some View {
        let step = result.step
        VStack(alignment: .leading, spacing: 16) {
            // Web sign-in instructions are written for pasting cookies by hand, which the window replaces.
            if step.type != "cookies", let text = step.instructions?.text, !text.isEmpty {
                Text(text).fixedSize(horizontal: false, vertical: true)
            }
            switch step.type {
            case "user_input":
                inputForm(step.userInput?.fields ?? [])
            case "display_and_wait":
                displayAndWait(step.displayAndWait)
            case "cookies":
                webSignIn(step.cookies)
            default:
                Text("Unsupported login step: \(step.type)").foregroundStyle(.red)
            }
        }
    }

    // MARK: Web sign-in

    @State private var webSignInOpen = false
    @State private var webSignInIncomplete = false

    @ViewBuilder private func webSignIn(_ params: CookiesParams?) -> some View {
        if let params {
            VStack(alignment: .leading, spacing: 12) {
                if webSignInOpen {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Sign in to \(network.name) in the window that opened. It closes by itself when you're signed in.")
                            .fixedSize(horizontal: false, vertical: true)
                    }
                } else if busy {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Connecting…")
                    }
                } else {
                    if webSignInIncomplete {
                        Label("The window was closed before signing in finished.", systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.orange)
                    }
                    Text("You'll sign in on \(network.name)'s own website, in a private window. Superchat only keeps the session it needs to connect, never your password.")
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Button(webSignInIncomplete ? "Open Sign-in Window Again" : "Open Sign-in Window") { openWebSignIn(params) }
                        .buttonStyle(.borderedProminent)
                }
            }
            .onAppear { if !webSignInOpen && !busy { openWebSignIn(params) } }
            .onDisappear { WebLoginWindow.closeCurrent() }
        } else {
            Text("The sign-in details are missing.").foregroundStyle(.red)
        }
    }

    private func openWebSignIn(_ params: CookiesParams) {
        webSignInOpen = true
        webSignInIncomplete = false
        WebLoginWindow.open(networkName: network.name, params: params) { values in
            webSignInOpen = false
            if let values {
                submit(values)
            } else {
                webSignInIncomplete = true
            }
        }
    }

    @ViewBuilder private func inputForm(_ fields: [InputField]) -> some View {
        Form {
            ForEach(fields) { field in
                VStack(alignment: .leading, spacing: 4) {
                    let label = field.name.text
                    switch field.type {
                    case "password":
                        SecureField(label, text: binding(field))
                    case "select":
                        Picker(label, selection: binding(field)) {
                            ForEach(field.options ?? [], id: \.value) { opt in Text(opt.label.text).tag(opt.value) }
                        }
                    default:
                        TextField(label, text: binding(field), prompt: field.placeholder.map { Text($0.text) })
                            .textContentType(contentType(field.type))
                    }
                    if let d = field.description?.text, !d.isEmpty {
                        Text(d).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .scrollDisabled(true)
        .onAppear {
            for f in fields where values[f.id] == nil {
                values[f.id] = f.defaultValue ?? f.options?.first?.value ?? ""
            }
        }
        HStack {
            Spacer()
            if busy { ProgressView().controlSize(.small) }
            Button("Continue") { submit(values) }
                .keyboardShortcut(.defaultAction)
                .disabled(busy || fields.contains { $0.optional != true && (values[$0.id] ?? "").isEmpty })
        }
    }

    @ViewBuilder private func displayAndWait(_ params: DisplayAndWaitParams?) -> some View {
        VStack(spacing: 16) {
            switch params?.type {
            case "qr":
                if let data = params?.data, let img = qrImage(data) {
                    Image(nsImage: img)
                        .interpolation(.none)
                        .resizable()
                        .frame(width: 240, height: 240)
                        .padding(12)
                        .background(RoundedRectangle(cornerRadius: 12).fill(.white))
                }
            case "code", "emoji":
                Text(params?.data ?? "")
                    .font(.system(size: 34, weight: .bold, design: .monospaced))
                    .textSelection(.enabled)
            default:
                EmptyView()
            }
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Waiting…").foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity)
        .task { await wait() }
    }

    private func binding(_ field: InputField) -> Binding<String> {
        Binding(get: { values[field.id] ?? "" }, set: { values[field.id] = $0 })
    }

    private func contentType(_ type: String) -> NSTextContentType? {
        switch type {
        case "username", "email", "phone_number": .username
        case "2fa_code": .oneTimeCode
        default: nil
        }
    }

    private func qrImage(_ data: String) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(data.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)) else { return nil }
        let rep = NSCIImageRep(ciImage: output)
        let img = NSImage(size: rep.size)
        img.addRepresentation(rep)
        return img
    }
}
