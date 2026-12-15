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

    /// Called on an arbitrary thread with the raw JSON of each pushed event's params.
    var onEvent: ((Data) -> Void)?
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
            buffer.append(data)
            while let nl = buffer.firstIndex(of: 0x0A) {
                lines.append(buffer.subdata(in: buffer.startIndex..<nl))
                buffer.removeSubrange(buffer.startIndex...nl)
            }
        }
        for line in lines { handleLine(line) }
    }

    private func handleLine(_ line: Data) {
        guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { return }
        if obj["method"] as? String == "event" {
            if let params = obj["params"], let data = try? JSONSerialization.data(withJSONObject: params) {
                onEvent?(data)
            }
            return
        }
        guard let reqID = obj["id"] as? Int else { return }
        let cont = lock.withLock { pending.removeValue(forKey: reqID) }
        guard let cont else { return }
        if let err = obj["error"] as? [String: Any] {
            cont.resume(throwing: CoreError.server(err["message"] as? String ?? "Unknown error"))
            return
        }
        let result = obj["result"] ?? NSNull()
        if let data = try? JSONSerialization.data(withJSONObject: result, options: .fragmentsAllowed) {
            cont.resume(returning: data)
        } else {
            cont.resume(throwing: CoreError.badResponse)
        }
    }

    /// Calls a method and returns the raw JSON result.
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
        let data = try await callRaw(method, params)
        return try CoreClient.decoder.decode(T.self, from: data)
    }

    static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.keyDecodingStrategy = .convertFromSnakeCase
        return d
    }()
}
