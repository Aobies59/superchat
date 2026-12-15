import SwiftUI

/// Lists connected accounts per network, with Add and Log out.
struct AccountsView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var confirmLogout: (NetworkInfo, AccountInfo)?

    var body: some View {
        @Bindable var model = model
        VStack(spacing: 0) {
            HStack {
                Text("Accounts").font(.headline)
                Spacer()
                Button { model.showingAddAccount = true } label: { Label("Add account", systemImage: "plus") }
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            .padding(16)
            Divider()
            List {
                if model.connectedNetworks.isEmpty {
                    ContentUnavailableView {
                        Label("No accounts yet", systemImage: "person.crop.circle.badge.plus")
                    } description: {
                        Text("Connect WhatsApp, Signal, Telegram, Instagram, Discord or Slack.")
                    } actions: {
                        Button("Add account") { model.showingAddAccount = true }
                    }
                }
                ForEach(model.connectedNetworks) { net in
                    Section {
                        ForEach(net.accounts) { acct in
                            HStack(spacing: 12) {
                                NetworkIcon(network: net.id, size: 30)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(acct.name.isEmpty ? acct.id : acct.name)
                                    HStack(spacing: 4) {
                                        Circle().fill(acct.isConnected ? .green : .orange).frame(width: 7, height: 7)
                                        Text(stateText(acct)).font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                                Spacer()
                                Button("Log out", role: .destructive) { confirmLogout = (net, acct) }
                                    .buttonStyle(.borderless)
                            }
                            .padding(.vertical, 4)
                        }
                    } header: {
                        Text(net.name)
                    }
                }
            }
        }
        .frame(width: 480, height: 420)
        .sheet(isPresented: $model.showingAddAccount) { AddAccountView() }
        .confirmationDialog("Log out of this account?", isPresented: Binding(
            get: { confirmLogout != nil }, set: { if !$0 { confirmLogout = nil } }
        )) {
            Button("Log out", role: .destructive) {
                if let (net, acct) = confirmLogout {
                    Task { await model.logout(network: net.id, account: acct.id) }
                }
            }
        } message: {
            Text("Its chats will be removed from Superchat. Nothing is deleted on the network itself.")
        }
    }

    private func stateText(_ acct: AccountInfo) -> String {
        let state = switch acct.state {
        case "CONNECTED": "Connected"
        case "BACKFILLING": "Syncing history"
        case "CONNECTING", "STARTING", "": "Connecting"
        case "TRANSIENT_DISCONNECT": "Reconnecting"
        case "BAD_CREDENTIALS": "Signed out, log in again"
        case "LOGGED_OUT": "Logged out"
        default: acct.state.capitalized
        }
        if let message = acct.message, !message.isEmpty, !acct.isConnected { return "\(state): \(message)" }
        return state
    }
}
