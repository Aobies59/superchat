import AVFoundation
import Foundation

/// Turns Ogg/Opus audio (WhatsApp, Telegram and Discord voice messages) into a file the
/// system player can open. The system can decode Opus but not read the Ogg container, so the
/// Opus packets are taken out of the Ogg pages here, decoded with the system's Opus decoder,
/// and written as AAC (.m4a) to the cache folder. Converted once per file, then reused.
enum OggOpus {
    enum Failure: Error { case notOggOpus, decoder, write }

    /// Whether the file starts like an Ogg stream.
    static func isOgg(_ url: URL) -> Bool {
        guard let h = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? h.close() }
        return (try? h.read(upToCount: 4)) == Data("OggS".utf8)
    }

    private static let cacheDir: URL = {
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Superchat/Audio", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    /// A playable copy of the Ogg/Opus file at `url`, converting it the first time.
    static func playableCopy(of url: URL) async throws -> URL {
        let out = cacheDir.appendingPathComponent(url.lastPathComponent + ".m4a")
        if FileManager.default.fileExists(atPath: out.path) { return out }
        try await Task.detached(priority: .userInitiated) {
            let tmp = out.deletingLastPathComponent().appendingPathComponent(UUID().uuidString + ".m4a")
            do {
                try convert(url, to: tmp)
                try? FileManager.default.removeItem(at: out)
                try FileManager.default.moveItem(at: tmp, to: out)
            } catch {
                try? FileManager.default.removeItem(at: tmp)
                throw error
            }
        }.value
        return out
    }

    // MARK: - Ogg

    /// The packets of the first logical stream in an Ogg file, in order.
    static func packets(_ data: Data) -> [Data] {
        var packets: [Data] = []
        var current = Data()
        var serial: UInt32?
        let bytes = [UInt8](data)
        var p = 0
        while p + 27 <= bytes.count {
            guard bytes[p] == 0x4F, bytes[p + 1] == 0x67, bytes[p + 2] == 0x67, bytes[p + 3] == 0x53 else { break }
            let pageSerial = UInt32(bytes[p + 14]) | UInt32(bytes[p + 15]) << 8 | UInt32(bytes[p + 16]) << 16 | UInt32(bytes[p + 17]) << 24
            let segments = Int(bytes[p + 26])
            let tableStart = p + 27
            guard tableStart + segments <= bytes.count else { break }
            var body = tableStart + segments
            if serial == nil { serial = pageSerial }
            let ours = pageSerial == serial
            for s in 0..<segments {
                let len = Int(bytes[tableStart + s])
                guard body + len <= bytes.count else { return packets }
                if ours {
                    current.append(contentsOf: bytes[body..<(body + len)])
                    if len < 255 {
                        packets.append(current)
                        current = Data()
                    }
                }
                body += len
            }
            p = body
        }
        return packets
    }

    // MARK: - Decoding

    private static func convert(_ input: URL, to output: URL) throws {
        let data = try Data(contentsOf: input)
        let all = packets(data)
        guard all.count >= 2, all[0].starts(with: Data("OpusHead".utf8)), all[0].count >= 19 else {
            throw Failure.notOggOpus
        }
        let head = [UInt8](all[0])
        let channels = max(1, min(2, Int(head[9])))
        var preSkip = Int(head[10]) | Int(head[11]) << 8
        // After OpusHead and OpusTags. The system decoder takes one frame per packet, so
        // packets holding several frames (e.g. 3 x 20 ms) are split into one-frame packets.
        let audio = all.dropFirst(2).flatMap(singleFrames)

        // Frames can be 2.5 to 60 ms long, so each one's length is read from its header.
        let lengths = audio.map(frames(in:))
        var desc = AudioStreamBasicDescription(
            mSampleRate: 48000, mFormatID: kAudioFormatOpus, mFormatFlags: 0, mBytesPerPacket: 0,
            mFramesPerPacket: UInt32(lengths.first ?? 960), mBytesPerFrame: 0, mChannelsPerFrame: UInt32(channels),
            mBitsPerChannel: 0, mReserved: 0)
        guard let opus = AVAudioFormat(streamDescription: &desc),
              let pcm = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48000,
                                      channels: AVAudioChannelCount(channels), interleaved: false),
              let converter = AVAudioConverter(from: opus, to: pcm)
        else { throw Failure.decoder }

        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 48000,
            AVNumberOfChannelsKey: channels,
            AVEncoderBitRateKey: 64000 * channels,
        ]
        let file: AVAudioFile
        do {
            file = try AVAudioFile(forWriting: output, settings: settings,
                                   commonFormat: .pcmFormatFloat32, interleaved: false)
        } catch { throw Failure.write }

        let maxPacket = audio.map(\.count).max() ?? 0
        var next = audio.startIndex
        // One Opus packet holds at most 120 ms.
        guard let out = AVAudioPCMBuffer(pcmFormat: pcm, frameCapacity: 5760) else { throw Failure.decoder }
        while true {
            out.frameLength = 0
            var error: NSError?
            let status = converter.convert(to: out, error: &error) { _, inputStatus in
                guard next < audio.endIndex else {
                    inputStatus.pointee = .endOfStream
                    return nil
                }
                let packet = audio[next]
                let length = lengths[next - audio.startIndex]
                next += 1
                let buf = AVAudioCompressedBuffer(format: opus, packetCapacity: 1, maximumPacketSize: maxPacket)
                packet.withUnsafeBytes { buf.data.copyMemory(from: $0.baseAddress!, byteCount: packet.count) }
                buf.byteLength = UInt32(packet.count)
                buf.packetCount = 1
                buf.packetDescriptions?.pointee = AudioStreamPacketDescription(
                    mStartOffset: 0, mVariableFramesInPacket: UInt32(length), mDataByteSize: UInt32(packet.count))
                inputStatus.pointee = .haveData
                return buf
            }
            if status == .error { throw Failure.decoder }
            if out.frameLength > 0 {
                // The first frames are encoder warm-up ("pre-skip") and aren't meant to be heard.
                if preSkip > 0 {
                    let drop = min(preSkip, Int(out.frameLength))
                    preSkip -= drop
                    if drop == Int(out.frameLength) { continue }
                    for c in 0..<channels {
                        let ch = out.floatChannelData![c]
                        ch.update(from: ch + drop, count: Int(out.frameLength) - drop)
                    }
                    out.frameLength -= AVAudioFrameCount(drop)
                }
                do { try file.write(from: out) } catch { throw Failure.write }
            }
            if status == .endOfStream || (status == .inputRanDry && next >= audio.endIndex) { break }
        }
    }

    /// One Opus packet as packets of one frame each (RFC 6716, 3.2): same TOC byte with the
    /// frame-count code set to "one frame", followed by that frame's bytes. Lossless.
    static func singleFrames(_ packet: Data) -> [Data] {
        let b = [UInt8](packet)
        guard let toc = b.first else { return [] }
        let single = toc & 0xFC
        func pack(_ range: Range<Int>) -> Data {
            var d = Data([single]); d.append(contentsOf: b[range]); return d
        }
        /// A frame length: one byte below 252, otherwise two bytes.
        func length(at i: inout Int) -> Int? {
            guard i < b.count else { return nil }
            let first = Int(b[i])
            if first < 252 { i += 1; return first }
            guard i + 1 < b.count else { return nil }
            defer { i += 2 }
            return first + 4 * Int(b[i + 1])
        }
        switch toc & 3 {
        case 0:
            return [packet]
        case 1:  // two frames of equal size
            let half = (b.count - 1) / 2
            return [pack(1..<(1 + half)), pack((1 + half)..<(1 + 2 * half))]
        case 2:  // two frames, the first one's size given
            var i = 1
            guard let first = length(at: &i), i + first <= b.count else { return [] }
            return [pack(i..<(i + first)), pack((i + first)..<b.count)]
        default:  // any number of frames, maybe padded, maybe of different sizes
            guard b.count >= 2 else { return [] }
            let count = Int(b[1] & 0x3F), vbr = b[1] & 0x80 != 0, padded = b[1] & 0x40 != 0
            guard count > 0 else { return [] }
            var i = 2, padding = 0
            if padded {
                while i < b.count {
                    let v = Int(b[i]); i += 1
                    padding += v == 255 ? 254 : v
                    if v != 255 { break }
                }
            }
            let end = b.count - padding
            var sizes: [Int] = []
            if vbr {
                for _ in 0..<(count - 1) {
                    guard let s = length(at: &i) else { return [] }
                    sizes.append(s)
                }
                sizes.append(end - i - sizes.reduce(0, +))
            } else {
                sizes = Array(repeating: (end - i) / count, count: count)
            }
            var out: [Data] = []
            for size in sizes {
                guard size >= 0, i + size <= end else { return out }
                out.append(pack(i..<(i + size)))
                i += size
            }
            return out
        }
    }

    /// How many 48 kHz samples one Opus packet holds, from its first bytes (RFC 6716, 3.1).
    static func frames(in packet: Data) -> Int {
        let b = [UInt8](packet.prefix(2))
        guard let toc = b.first else { return 0 }
        let config = Int(toc >> 3)
        let frameSize: Int  // samples per frame at 48 kHz
        switch config {
        case 0..<12: frameSize = [480, 960, 1920, 2880][config % 4]  // SILK: 10, 20, 40, 60 ms
        case 12..<16: frameSize = [480, 960][config % 2]            // hybrid: 10, 20 ms
        default: frameSize = [120, 240, 480, 960][config % 4]        // CELT: 2.5, 5, 10, 20 ms
        }
        let count: Int
        switch toc & 3 {
        case 0: count = 1
        case 1, 2: count = 2
        default: count = b.count > 1 ? Int(b[1] & 0x3F) : 1
        }
        return frameSize * count
    }
}
