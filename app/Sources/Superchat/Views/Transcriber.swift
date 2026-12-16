import AVFoundation
import CryptoKit
import CWhisper
import Foundation
import SwiftUI

/// Transcribes audio messages on this computer with Whisper (whisper.cpp), which also works
/// out the language by itself. Nothing is uploaded; the only download is the speech model,
/// once, after asking.
@MainActor @Observable
final class Transcription {
    static let shared = Transcription()

    struct Result: Codable, Hashable {
        var text: String
        /// Language Whisper heard, in English ("spanish"), or "" if unknown.
        var language: String
    }

    enum ModelState: Equatable {
        case missing
        case downloading(Double)  // 0...1
        case ready
        case failed(String)
    }

    /// Whisper large-v3-turbo, 5-bit: good accuracy in Spanish and English, fast on the GPU.
    static let modelName = "ggml-large-v3-turbo-q5_0.bin"
    static let modelURL = URL(string: "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-large-v3-turbo-q5_0.bin")!
    static let modelSHA256 = "394221709cd5ad1f40c46e6031ca61bce88931e6e088c188294c6d5a55ffa7e2"
    static let modelSizeText = "550 MB"

    private(set) var model: ModelState
    /// Finished transcripts by media path, kept between launches.
    private(set) var results: [String: Result] = [:]
    /// Media being transcribed right now.
    private(set) var working: Set<String> = []
    /// Media that couldn't be transcribed, with the reason.
    private(set) var errors: [String: String] = [:]
    /// Transcriptions asked for while the model downloads; started once it's ready.
    private var waiting: [Media] = []

    func isWaiting(_ path: String) -> Bool { waiting.contains { $0.path == path } }
    private var download: URLSessionDownloadTask?
    private var progressObservation: NSKeyValueObservation?

    private static let dataDir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Superchat", isDirectory: true)
    static var modelPath: URL { dataDir.appendingPathComponent("Models/" + modelName) }
    private static var resultsPath: URL { dataDir.appendingPathComponent("transcripts.json") }

    private init() {
        model = FileManager.default.fileExists(atPath: Self.modelPath.path) ? .ready : .missing
        if let data = try? Data(contentsOf: Self.resultsPath),
           let saved = try? JSONDecoder().decode([String: Result].self, from: data) {
            results = saved
        }
    }

    /// Transcribe `media`; downloads the model first if needed (the caller asks the user).
    func transcribe(_ media: Media) {
        guard let path = media.path, !working.contains(path) else { return }
        errors[path] = nil
        switch model {
        case .ready:
            start(media)
        case .downloading:
            if !waiting.contains(where: { $0.path == path }) { waiting.append(media) }
        case .missing, .failed:
            waiting.append(media)
            downloadModel()
        }
    }

    private func start(_ media: Media) {
        guard let path = media.path else { return }
        working.insert(path)
        Task {
            defer { working.remove(path) }
            do {
                let samples = try await AudioSamples.load(media)
                let result = try await WhisperEngine.shared.transcribe(samples, modelPath: Self.modelPath)
                results[path] = result
                save()
            } catch {
                errors[path] = (error as? LocalizedError)?.errorDescription ?? "Couldn't transcribe this audio."
            }
        }
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(results) else { return }
        try? data.write(to: Self.resultsPath, options: .atomic)
    }

    // MARK: - Model download

    private func downloadModel() {
        guard download == nil else { return }
        model = .downloading(0)
        let task = URLSession.shared.downloadTask(with: Self.modelURL) { tmp, response, error in
            // Runs on a background queue: check the file before the temporary copy is deleted.
            let outcome = Swift.Result<Void, Error> {
                if let error { throw error }
                guard let tmp, (response as? HTTPURLResponse)?.statusCode == 200 else {
                    throw TranscriptionError.download
                }
                guard try Self.sha256(of: tmp) == Self.modelSHA256 else { throw TranscriptionError.badModel }
                let dest = Self.modelPath
                try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? FileManager.default.removeItem(at: dest)
                try FileManager.default.moveItem(at: tmp, to: dest)
            }
            Task { @MainActor in Transcription.shared.downloadFinished(outcome) }
        }
        progressObservation = task.progress.observe(\.fractionCompleted) { progress, _ in
            let value = progress.fractionCompleted
            Task { @MainActor in
                let t = Transcription.shared
                if case .downloading = t.model { t.model = .downloading(value) }
            }
        }
        download = task
        task.resume()
    }

    private func downloadFinished(_ outcome: Swift.Result<Void, Error>) {
        download = nil
        progressObservation = nil
        let queued = waiting
        waiting = []
        switch outcome {
        case .success:
            model = .ready
            queued.forEach(start)
        case .failure(let error):
            let reason = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            model = .failed(reason)
            for m in queued { if let p = m.path { errors[p] = reason } }
        }
    }

    nonisolated private static func sha256(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 8 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

enum TranscriptionError: LocalizedError {
    case download, badModel, model, audio, failed

    var errorDescription: String? {
        switch self {
        case .download: "Couldn't download the speech model."
        case .badModel: "The downloaded speech model was damaged. Try again."
        case .model: "Couldn't load the speech model."
        case .audio: "Couldn't read this audio."
        case .failed: "Couldn't transcribe this audio."
        }
    }
}

/// Audio as Whisper wants it: 16 kHz mono floats.
enum AudioSamples {
    static func load(_ media: Media) async throws -> [Float] {
        guard let path = media.path else { throw TranscriptionError.audio }
        var file = URL(fileURLWithPath: path)
        var options: [String: Any] = [:]
        if OggOpus.isOgg(file) {
            file = try await OggOpus.playableCopy(of: file)
        } else if let mime = media.mime?.split(separator: ";").first {
            options[AVURLAssetOverrideMIMETypeKey] = mime.trimmingCharacters(in: .whitespaces)
        }
        let asset = AVURLAsset(url: file, options: options)
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else { throw TranscriptionError.audio }
        return try await Task.detached(priority: .userInitiated) {
            let reader = try AVAssetReader(asset: asset)
            let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: 16000,
                AVNumberOfChannelsKey: 1,
                AVLinearPCMBitDepthKey: 32,
                AVLinearPCMIsFloatKey: true,
                AVLinearPCMIsNonInterleaved: false,
                AVLinearPCMIsBigEndianKey: false,
            ])
            reader.add(output)
            guard reader.startReading() else { throw TranscriptionError.audio }
            var samples: [Float] = []
            while let buffer = output.copyNextSampleBuffer(), let block = CMSampleBufferGetDataBuffer(buffer) {
                let length = CMBlockBufferGetDataLength(block)
                var chunk = [Float](repeating: 0, count: length / MemoryLayout<Float>.size)
                chunk.withUnsafeMutableBytes { _ = CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: $0.baseAddress!) }
                samples.append(contentsOf: chunk)
            }
            guard reader.status == .completed, !samples.isEmpty else { throw TranscriptionError.audio }
            return samples
        }.value
    }
}

/// The loaded Whisper model. Loading takes a second or two and about 1 GB of memory, so it
/// stays loaded while it's being used and is freed after two idle minutes.
actor WhisperEngine {
    static let shared = WhisperEngine()

    private var context: OpaquePointer?
    private var idleRelease: Task<Void, Never>?

    func transcribe(_ samples: [Float], modelPath: URL) throws -> Transcription.Result {
        idleRelease?.cancel()
        defer { scheduleRelease() }
        if context == nil {
            whisper_log_set({ _, _, _ in }, nil)  // whisper.cpp logs a lot to stderr otherwise
            var cparams = whisper_context_default_params()
            cparams.use_gpu = true
            cparams.flash_attn = true
            context = whisper_init_from_file_with_params(modelPath.path, cparams)
        }
        guard let context else { throw TranscriptionError.model }

        var params = whisper_full_default_params(WHISPER_SAMPLING_GREEDY)
        params.n_threads = Int32(max(1, min(8, ProcessInfo.processInfo.activeProcessorCount - 2)))
        params.translate = false
        params.no_timestamps = true
        params.print_progress = false
        params.print_realtime = false
        params.print_timestamps = false
        params.print_special = false
        params.suppress_nst = true
        let status = "auto".withCString { lang in
            params.language = lang  // "auto": Whisper detects the language
            return samples.withUnsafeBufferPointer {
                whisper_full(context, params, $0.baseAddress, Int32($0.count))
            }
        }
        guard status == 0 else { throw TranscriptionError.failed }

        var text = ""
        for i in 0..<whisper_full_n_segments(context) {
            if let s = whisper_full_get_segment_text(context, i) { text += String(cString: s) }
        }
        let id = whisper_full_lang_id(context)
        let language = id >= 0 ? whisper_lang_str_full(id).map { String(cString: $0) } ?? "" : ""
        return .init(text: text.trimmingCharacters(in: .whitespacesAndNewlines), language: language)
    }

    private func scheduleRelease() {
        idleRelease = Task {
            try? await Task.sleep(for: .seconds(120))
            guard !Task.isCancelled else { return }
            self.release()
        }
    }

    private func release() {
        if let context { whisper_free(context) }
        context = nil
    }
}
