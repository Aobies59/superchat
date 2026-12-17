import Foundation

enum CoreError: LocalizedError {
    case notConnected
    case coreFailedToStart(String)
    case server(String)
    case badResponse

    var errorDescription: String? {
        switch self {
        case .notConnected: "Not connected to the Superchat core."
        case .coreFailedToStart(let why): "The Superchat core didn't start: \(why)"
        case .server(let message): message
        case .badResponse: "Unexpected response from the Superchat core."
        }
    }
}

/// Talks to superchat-core over its Unix socket with newline-delimited JSON-RPC.
/// Launches the core from the app bundle if it isn't already running.
final class CoreClient: @unchecked Sendable {
    static let dataDir: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Superchat", isDirectory: true)
    static var socketPath: String { dataDir.appendingPathComponent("core.sock").path }

    /// Called on an arbitrary thread with each pushed event, already decoded.
    var onEvent: ((CoreEvent) -> Void)?
    var onDisconnect: (() -> Void)?

    private let lock = NSLock()
    private var nextID = 0
    private var pending: [Int: CheckedContinuation<Data, Error>] = [:]
    private var handle: FileHandle?
    private var buffer = Data()
    private var process: Process?

    // MARK: Connecting

    func start() async throws {
        if connect() { return }
        try launchCore()
        for _ in 0..<150 { // up to 30 s: the first start migrates every bridge database
            try await Task.sleep(for: .milliseconds(200))
            if connect() { return }
            if let p = process, !p.isRunning {
                throw CoreError.coreFailedToStart("it exited with status \(p.terminationStatus). See \(Self.dataDir.path)/logs/core.log")
            }
        }
        throw CoreError.coreFailedToStart("timed out waiting for its socket")
    }

    private func launchCore() throws {
        let exe = Bundle.main.executableURL!.deletingLastPathComponent().appendingPathComponent("superchat-core")
        guard FileManager.default.isExecutableFile(atPath: exe.path) else {
            throw CoreError.coreFailedToStart("superchat-core is missing from the app bundle")
        }
        let p = Process()
        p.executableURL = exe
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        process = p
    }

    /// Stops the core if this app launched it.
    func stopCore() {
        if let p = process, p.isRunning {
            p.terminate()
            p.waitUntilExit()
        }
    }

    private func connect() -> Bool {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let path = Self.socketPath
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        guard path.utf8.count < maxLen else { close(fd); return false }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            raw.copyBytes(from: path.utf8)
            raw[path.utf8.count] = 0
        }
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) == 0
            }
        }
        guard ok else { close(fd); return false }
        let h = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        h.readabilityHandler = { [weak self] fh in
            let data = fh.availableData
            if data.isEmpty {
                fh.readabilityHandler = nil
                self?.disconnected()
            } else {
                self?.ingest(data)
            }
        }
        lock.withLock { handle = h }
        return true
    }

    private func disconnected() {
        let waiting = lock.withLock { () -> [CheckedContinuation<Data, Error>] in
            handle = nil
            let w = Array(pending.values)
            pending.removeAll()
            return w
        }
        waiting.forEach { $0.resume(throwing: CoreError.notConnected) }
        onDisconnect?()
    }

    // MARK: Messages

    private func ingest(_ data: Data) {
        var lines: [Data] = []
        lock.withLock {
            // Only the newly arrived bytes are searched for line ends: a large reply (the chat
            // list, a page of messages) comes in many pieces, and searching the whole buffer
            // again for each piece made reading it slow.
            var searchFrom = buffer.endIndex
            buffer.append(data)
            searchFrom = max(buffer.startIndex, searchFrom)
            var lineStart = buffer.startIndex
            while let nl = buffer[searchFrom...].firstIndex(of: 0x0A) {
                lines.append(buffer.subdata(in: lineStart..<nl))
                lineStart = nl + 1
                searchFrom = lineStart
            }
            if lineStart > buffer.startIndex {
                buffer = buffer.subdata(in: lineStart..<buffer.endIndex)
            }
        }
        for line in lines { handleLine(line) }
    }

    /// The parts of a line that say what it is. Decoding just these skips building objects
    /// for the (possibly large) result, which is decoded once, straight into its type, by `call`.
    private struct Header: Decodable {
        struct RPCError: Decodable { var message: String? }
        var id: Int?
        var method: String?
        var error: RPCError?
    }

    private struct EventLine: Decodable { var params: CoreEvent }
    private struct ResultLine<T: Decodable>: Decodable { var result: T }

    private func handleLine(_ line: Data) {
        guard let header = try? Self.decoder.decode(Header.self, from: line) else { return }
        if header.method == "event" {
            if let event = try? Self.decoder.decode(EventLine.self, from: line).params {
                onEvent?(event)
            }
            return
        }
        guard let reqID = header.id else { return }
        let cont = lock.withLock { pending.removeValue(forKey: reqID) }
        guard let cont else { return }
        if let err = header.error {
            cont.resume(throwing: CoreError.server(err.message ?? "Unknown error"))
            return
        }
        cont.resume(returning: line)
    }

    /// Calls a method and returns its whole reply line (the JSON object with the result).
    func callRaw(_ method: String, _ params: [String: Any] = [:]) async throws -> Data {
        try await withCheckedThrowingContinuation { cont in
            let (h, reqID): (FileHandle?, Int) = lock.withLock {
                nextID += 1
                pending[nextID] = cont
                return (handle, nextID)
            }
            guard let h else {
                _ = lock.withLock { pending.removeValue(forKey: reqID) }
                cont.resume(throwing: CoreError.notConnected)
                return
            }
            do {
                var data = try JSONSerialization.data(withJSONObject: ["id": reqID, "method": method, "params": params])
                data.append(0x0A)
                try h.write(contentsOf: data)
            } catch {
                _ = lock.withLock { pending.removeValue(forKey: reqID) }
                cont.resume(throwing: error)
            }
        }
    }

    func call<T: Decodable>(_ method: String, _ params: [String: Any] = [:], as type: T.Type = T.self) async throws -> T {
        let line = try await callRaw(method, params)
        return try CoreClient.decoder.decode(ResultLine<T>.self, from: line).result
    }

    static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.keyDecodingStrategy = .convertFromSnakeCase
        return d
    }()
}
