# Superchat: build plan

A personal macOS app that brings WhatsApp, Signal, Instagram, Discord, Telegram and Slack into one inbox. It copies Beeper's look and behaviour and uses Beeper's own open-source bridges. Everything runs on this Mac: no servers.

Built for personal use. The app uses its own name and icon, not Beeper's branding.

## Architecture (decided: embedded bridge core)

```
┌──────────────────────────────┐        ┌───────────────────────────────────────────┐
│  Superchat.app (SwiftUI)     │  local │  superchat-core (Go helper in the bundle) │
│  inbox · chat · composer     │◄──────►│  bridgev2 engine (mautrix-go)             │
│  login sheets · settings     │ socket │   ├─ LocalMatrixConnector (ours)          │
└──────────────────────────────┘ JSON-  │   │   rooms/events → SQLite + push to UI  │
                                  RPC   │   └─ network connectors (Beeper's):       │
                                        │       whatsapp · signal · meta(instagram) │
                                        │       telegram · slack · discord          │
                                        └───────────────────────────────────────────┘
```

- **Bridges, unchanged.** Each mautrix bridge has its network code in `pkg/connector`, separate from Matrix. As of 2026-12-15:
  - WhatsApp, Signal, Meta (Instagram), Slack and Telegram: bridgev2 on `main`. Telegram's Go rewrite shipped in v26.04.
  - Discord: bridgev2 is on the `megadiscord` branch, which is active (last commit 2026-12-09) but not yet released. `main` is still the legacy bridge.
- **The part we write: `LocalMatrixConnector`.** The bridgev2 framework talks to Matrix only through two interfaces, `MatrixConnector` (~20 methods) and `MatrixAPI` (~20 methods). Our version replaces the homeserver with a local SQLite store of rooms, events, members, media and tags. It pushes new events to the app and turns the app's actions (send, react, mark read and so on) into the calls the bridges expect. As far as I can tell, Beeper's on-device mode does the same thing: it swaps the connector and keeps the network code.
- **Logins are generic.** bridgev2 describes every login as a series of steps: user input (phone, code, password), cookies (a sign-in web view), or "display and wait" (a QR code). The app needs only a handful of login screens to cover all six networks.
- **Core runs as a helper process.** It runs as a separate helper rather than being linked into the app, so a crash in one network doesn't take down the UI and logs stay separate. The app launches it and talks to it over a Unix socket in Application Support.
- **One Go module.** It imports all six connectors and pins their versions. Updating the bridges means `go get -u` and a rebuild.

## Copying Beeper's design

Layout and behaviour to reproduce (screens will be checked against Beeper Desktop's current version):

- Three columns: sidebar (Inbox, filters by network and by account, Low priority, Archive), chat list, chat view.
- One unified inbox sorted by recent activity. A small network badge on each avatar. Unread counts.
- Per-chat actions: pin, archive, mark unread, low priority, mute, set a reminder ("remind me later").
- Command bar (⌘K) to jump to any chat. Keyboard-first navigation (⌘1…9, ↑/↓, ⌘⇧A archive).
- Message view: bubbles, replies, reactions, edits, deletes, media and files, link previews, read receipts, typing.
- Search across all networks (local SQLite full-text search).
- Native notifications with inline reply. Menu bar item. Starts at login.
- Settings: accounts per network (add, re-login, remove), plus notification settings per network and per chat.

## Milestones

0. **Toolchain and repo.** Install Go, Rust (Signal's `libsignal` is Rust) and cmake. Set up the git repo, Xcode project and build script, with stable signing (fixed bundle ID, Apple Development certificate) so macOS permissions survive rebuilds.
1. **Core skeleton plus Telegram.** `LocalMatrixConnector`, SQLite store, JSON-RPC API, and a command-line test client. Telegram goes first because its API is official, so an account ban is no risk while debugging.
2. **SwiftUI shell.** Three-column layout, chat list, timeline, composer and login sheets, all running against the core.
3. **WhatsApp and Signal**, both via QR login as a linked device.
4. **Slack.**
5. **Instagram and Discord.** These carry the highest risk of an account ban. Discord uses the `megadiscord` branch until it is released.
6. **Beeper features.** Archive, low priority, reminders, ⌘K, search, notifications, menu bar, start at login.
7. **Polish.** Media gallery, link previews, drafts, keyboard shortcuts, catching up history when the app starts.

## Risks

- **Discord's bridgev2 code is pre-release.** If it is too rough, the fallback is the legacy `main` bridge with a small adapter.
- **Account bans.** Instagram and Discord can ban accounts that use unofficial clients. WhatsApp and Signal are a smaller risk. Telegram and Slack carry none.
- **Building `libsignal`.** It is Rust and has to be built as a static library for Go to link (the `libsignalgo` package). This is the trickiest build step.
- **Breakage.** Networks change their protocols. The fix is usually updating the bridge version, since Beeper keeps them patched.
- **Licence.** The bridges are AGPL-3.0, so Superchat is published under AGPL-3.0 too.
- **The Mac must be on.** Messages arrive only while the app is running. WhatsApp needs the phone opened about every 14 days, and Signal unlinks a device after about 30 days of inactivity.
