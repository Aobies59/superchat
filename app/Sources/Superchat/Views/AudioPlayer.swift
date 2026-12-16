import AVFoundation
import SwiftUI

/// Plays audio messages, one at a time across the app. Lives outside the message rows so a
/// voice note keeps playing (and keeps its place) while its row scrolls out of view.
@MainActor @Observable
final class AudioPlayback {
    static let shared = AudioPlayback()

    /// Speeds the speed button cycles through.
    static let rates: [Float] = [1, 1.5, 2]

    /// The media path of the audio loaded in the player, if any.
    private(set) var current: String?
    private(set) var isPlaying = false
    /// Seconds into the current audio.
    private(set) var position: Double = 0
    /// Length of the current audio in seconds, once known.
    private(set) var duration: Double = 0
    /// Audio being prepared (an Ogg voice note being converted).
    private(set) var loading: String?
    /// Audio that couldn't be played.
    private(set) var failed: Set<String> = []
    /// Playback speed, kept between launches.
    private(set) var rate: Float = {
        let saved = UserDefaults.standard.float(forKey: "audioRate")
        return AudioPlayback.rates.contains(saved) ? saved : 1
    }()

    private let player = AVPlayer()
    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?

    private init() {
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 20), queue: .main) { [weak self] time in
            MainActor.assumeIsolated {
                guard let self, self.current != nil else { return }
                self.position = time.seconds.isFinite ? time.seconds : 0
                if let d = self.player.currentItem?.duration.seconds, d.isFinite, d > 0, d != self.duration {
                    self.duration = d
                }
            }
        }
    }

    /// Play or pause `media`; starting one stops any other.
    func toggle(_ media: Media) {
        guard let path = media.path else { return }
        if current == path {
            if isPlaying { pause() } else { resume() }
        } else {
            Task { await start(media, at: 0) }
        }
    }

    /// Jump to a point (0...1) of `media`, starting it if it isn't the one loaded.
    func seek(_ media: Media, to fraction: Double) {
        guard let path = media.path else { return }
        if current == path, duration > 0 {
            let t = max(0, min(1, fraction)) * duration
            position = t
            player.seek(to: CMTime(seconds: t, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        } else {
            Task { await start(media, at: fraction) }
        }
    }

    /// Next speed: 1x, 1.5x, 2x, then back to 1x.
    func cycleRate() {
        let i = Self.rates.firstIndex(of: rate) ?? 0
        rate = Self.rates[(i + 1) % Self.rates.count]
        UserDefaults.standard.set(rate, forKey: "audioRate")
        player.defaultRate = rate
        if isPlaying { player.rate = rate }
    }

    func stop() {
        player.pause()
        player.replaceCurrentItem(with: nil)
        current = nil
        isPlaying = false
        position = 0
        duration = 0
    }

    private func pause() {
        player.pause()
        isPlaying = false
    }

    private func resume() {
        player.defaultRate = rate
        player.play()
        isPlaying = true
    }

    private func start(_ media: Media, at fraction: Double) async {
        guard let path = media.path else { return }
        stop()
        loading = path
        defer { if loading == path { loading = nil } }
        let file = URL(fileURLWithPath: path)
        let asset: AVURLAsset
        if OggOpus.isOgg(file) {
            guard let copy = try? await OggOpus.playableCopy(of: file) else {
                failed.insert(path)
                return
            }
            asset = AVURLAsset(url: copy)
        } else {
            // Stored media files have no extension, so the player is told the file type.
            var options: [String: Any] = [:]
            if let mime = media.mime?.split(separator: ";").first {
                options[AVURLAssetOverrideMIMETypeKey] = mime.trimmingCharacters(in: .whitespaces)
            }
            asset = AVURLAsset(url: file, options: options)
        }
        guard loading == path else { return }  // another one was started meanwhile
        guard (try? await asset.load(.isPlayable)) == true else {
            failed.insert(path)
            return
        }
        let total = (try? await asset.load(.duration))?.seconds ?? 0
        guard loading == path else { return }

        let item = AVPlayerItem(asset: asset)
        // Faster speeds keep voices at their normal pitch.
        item.audioTimePitchAlgorithm = .timeDomain
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        endObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification, object: item, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                // Finished: back to the start, ready to play again.
                guard let self else { return }
                self.isPlaying = false
                self.position = 0
                self.player.seek(to: .zero)
            }
        }
        player.replaceCurrentItem(with: item)
        current = path
        duration = total.isFinite ? total : 0
        failed.remove(path)
        if fraction > 0, duration > 0 {
            position = fraction * duration
            await player.seek(to: CMTime(seconds: position, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        }
        resume()
    }
}

/// An audio message: play/pause, a progress bar you can click or drag, the time, and a speed
/// button that cycles 1x, 1.5x, 2x.
struct AudioPlayerView: View {
    let media: Media
    let isMine: Bool
    private var playback: AudioPlayback { .shared }
    /// Where the knob is while being dragged (0...1), before the jump happens on release.
    @State private var dragFraction: Double?

    private var isCurrent: Bool { media.path != nil && playback.current == media.path }
    private var isLoading: Bool { media.path != nil && playback.loading == media.path }
    private var hasFailed: Bool { media.path.map(playback.failed.contains) ?? false }

    private var total: Double {
        if isCurrent, playback.duration > 0 { return playback.duration }
        return Double(media.duration ?? 0) / 1000
    }

    private var fraction: Double {
        if let dragFraction { return dragFraction }
        guard isCurrent, total > 0 else { return 0 }
        return min(1, playback.position / total)
    }

    private var tint: Color { isMine ? .white : .accentColor }
    private var track: Color { isMine ? .white.opacity(0.35) : .secondary.opacity(0.3) }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            player
            TranscriptView(media: media, isMine: isMine)
        }
        .frame(width: 220, alignment: .leading)
    }

    private var player: some View {
        HStack(spacing: 10) {
            Button { playback.toggle(media) } label: {
                ZStack {
                    Circle().fill(tint)
                    if isLoading {
                        ProgressView().controlSize(.small).tint(isMine ? .accentColor : .white)
                    } else {
                        Image(systemName: hasFailed ? "exclamationmark" : (isCurrent && playback.isPlaying ? "pause.fill" : "play.fill"))
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(isMine ? Color.accentColor : .white)
                            .offset(x: isCurrent && playback.isPlaying || hasFailed ? 0 : 1)
                    }
                }
                .frame(width: 32, height: 32)
            }
            .buttonStyle(.plain)
            .disabled(media.path == nil)

            VStack(alignment: .leading, spacing: 4) {
                progressBar
                HStack {
                    Text(timeLabel).monospacedDigit()
                    Spacer()
                    Button { playback.cycleRate() } label: {
                        Text(rateLabel)
                            .font(.caption2.weight(.semibold)).monospacedDigit()
                            .padding(.horizontal, 6).padding(.vertical, 1)
                            .background(Capsule().fill(isMine ? Color.white.opacity(0.25) : Color.secondary.opacity(0.18)))
                    }
                    .buttonStyle(.plain)
                }
                .font(.caption2)
                .foregroundStyle(isMine ? .white.opacity(0.85) : .secondary)
            }
        }
        .padding(.vertical, 2)
    }

    private var progressBar: some View {
        GeometryReader { geo in
            let w = geo.size.width
            ZStack(alignment: .leading) {
                Capsule().fill(track).frame(height: 4)
                Capsule().fill(tint).frame(width: max(4, w * fraction), height: 4)
                Circle().fill(tint)
                    .frame(width: 10, height: 10)
                    .offset(x: max(0, min(w - 10, w * fraction - 5)))
            }
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { dragFraction = max(0, min(1, $0.location.x / max(1, w))) }
                    .onEnded { value in
                        playback.seek(media, to: max(0, min(1, value.location.x / max(1, w))))
                        dragFraction = nil
                    }
            )
        }
        .frame(height: 12)
    }

    /// Elapsed time while this one is loaded, otherwise its length.
    private var timeLabel: String {
        let seconds = isCurrent || dragFraction != nil ? fraction * total : total
        guard seconds.isFinite, seconds >= 0 else { return "0:00" }
        let s = Int(seconds.rounded(.down))
        return String(format: "%d:%02d", s / 60, s % 60)
    }

    private var rateLabel: String {
        let r = playback.rate
        return r == r.rounded() ? "\(Int(r))×" : "\(r)×"
    }
}

/// Under an audio message: a "Transcribe" button, then the text Whisper heard and its language.
private struct TranscriptView: View {
    let media: Media
    let isMine: Bool
    private var transcription: Transcription { .shared }
    @State private var askToDownload = false

    var body: some View {
        Group {
            if let path = media.path {
                if let result = transcription.results[path] {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(result.text.isEmpty ? "No speech found." : result.text)
                            .italic(result.text.isEmpty)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                        if !result.language.isEmpty {
                            Text(result.language.capitalized)
                                .font(.caption2)
                                .foregroundStyle(secondary)
                        }
                    }
                } else if transcription.working.contains(path) {
                    status("Transcribing…", spinner: true)
                } else if case .downloading(let progress) = transcription.model, transcription.isWaiting(path) {
                    VStack(alignment: .leading, spacing: 3) {
                        status("Downloading speech model… \(Int(progress * 100))%", spinner: false)
                        ProgressView(value: progress).controlSize(.small).tint(isMine ? .white : .accentColor)
                    }
                } else {
                    VStack(alignment: .leading, spacing: 2) {
                        Button(action: start) {
                            Label("Transcribe", systemImage: "text.bubble")
                                .font(.caption.weight(.medium))
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(isMine ? .white : .accentColor)
                        if let error = transcription.errors[path] {
                            Text(error).font(.caption2).foregroundStyle(secondary)
                        }
                    }
                }
            }
        }
        .alert("Download the speech model?", isPresented: $askToDownload) {
            Button("Download") { transcription.transcribe(media) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Transcribing runs on this Mac with Whisper, which also detects the language. "
                 + "It needs a one-time \(Transcription.modelSizeText) download. Audio never leaves your Mac.")
        }
    }

    private var secondary: Color { isMine ? .white.opacity(0.75) : .secondary }

    private func start() {
        if transcription.model == .ready { transcription.transcribe(media) } else { askToDownload = true }
    }

    private func status(_ text: String, spinner: Bool) -> some View {
        HStack(spacing: 6) {
            if spinner { ProgressView().controlSize(.mini).tint(isMine ? .white : nil) }
            Text(text)
        }
        .font(.caption)
        .foregroundStyle(secondary)
    }
}
