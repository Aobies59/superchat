# Superchat

A personal macOS app that combines WhatsApp, Signal, Instagram, Discord, Telegram and Slack into one Beeper-style inbox. Everything runs on your Mac, with no server: Beeper's open-source bridge connectors (mautrix) run locally inside a Go helper (`superchat-core`), and a SwiftUI app sits on top.

Superchat is an independent hobby project. It isn't affiliated with Beeper or with any of the networks it connects to.

> **Use at your own risk.** Instagram and Discord may ban accounts that use unofficial clients. WhatsApp and Signal are a smaller risk.

See [PLAN.md](PLAN.md) for the architecture and milestones.

## Layout

- `app/`: the SwiftUI app (Swift package)
- `core/`: the Go core that loads the six mautrix bridgev2 connectors
- `scripts/build.sh`: builds and signs `build/Superchat.app`
- `scripts/build-libsignal.sh`: builds Signal's Rust crypto library at the commit the Signal bridge pins
- `scripts/build-whisper.sh`: builds [whisper.cpp](https://github.com/ggml-org/whisper.cpp) (pinned release), used to transcribe audio messages on your Mac

## Build

Needs Xcode, Go, Rust (via rustup), cmake and protobuf:

```bash
brew install go cmake rustup protobuf && /opt/homebrew/opt/rustup/bin/rustup default stable
```

```bash
scripts/build.sh
```

The first build compiles libsignal and whisper.cpp from source and takes a few minutes. Later builds reuse them.

Transcribing audio messages uses Whisper's large-v3-turbo model (about 550 MB). The app downloads it from Hugging Face the first time you press Transcribe, after asking, and checks its SHA-256. Audio is transcribed on your Mac and never uploaded.

The build signs the app with the first Apple Development certificate in your keychain, so macOS keeps its permissions across rebuilds. To pick a different one, set `SIGN_IDENTITY`. With no certificate it falls back to ad-hoc signing.

Your accounts, chats and settings are stored only in `~/Library/Application Support/Superchat`, never in this repository.

## License

Copyright (C) 2026 Aobies59 (https://github.com/Aobies59/superchat)

This program is free software: you can redistribute it and/or modify it under the terms of the GNU Affero General Public License, version 3, as published by the Free Software Foundation. It is distributed WITHOUT ANY WARRANTY. See [LICENSE](LICENSE) for the full text.

AGPL-3.0 is required because Superchat links code under that licence: the six mautrix bridges (mautrix-whatsapp, -signal, -meta, -telegram, -slack, -discord) and Signal's libsignal. Other libraries it uses are under licences compatible with the AGPL, such as MPL-2.0 (mautrix-go, whatsmeow), GPL-3.0 (the Go libsignal port), MIT (whisper.cpp and the Whisper model weights) and BSD.

The network logos are from [Simple Icons](https://simpleicons.org) (CC0). The logos themselves are trademarks of their owners.
