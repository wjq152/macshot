import Foundation
import Darwin

/// All process and pipe access lives on io. Admission is separate so a
/// stalled child cannot block stop(), cancellation or a second capture.
nonisolated final class EmbeddedOCRWorker: @unchecked Sendable {
    static let shared = EmbeddedOCRWorker()
    static let maxPNGBytes = 32 * 1024 * 1024
    static let maxResponseBytes = 1024 * 1024
    static var executableURL: URL? {
        Bundle.main.resourceURL?.appendingPathComponent("LocalOCR/LocalOCR")
    }
    static var isBundled: Bool {
        guard let url = executableURL else { return false }
        return FileManager.default.isExecutableFile(atPath: url.path)
    }

    enum Error: Swift.Error, Equatable {
        case notBundled, busy, coolingDown, invalidResponse, timedOut, disconnected
        case recognitionFailed(String)
    }

    nonisolated private final class Token: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false
        var isCancelled: Bool { lock.withLock { cancelled } }
        func cancel() { lock.withLock { cancelled = true } }
    }

    private let io = DispatchQueue(label: "MacShot.EmbeddedOCR", qos: .userInitiated)
    private let lock = NSLock()
    private var stopped = false
    private var active: Token?
    private var warming: Token?
    private let executable: URL?
    private let startupTimeout: TimeInterval
    private let recognitionTimeout: TimeInterval
    private let failureCooldown: TimeInterval

    // Only accessed on io.
    private var child: Process?
    private var blockedUntil = DispatchTime.now()

    init(executableURL: URL? = EmbeddedOCRWorker.executableURL,
         startupTimeout: TimeInterval = 6, recognitionTimeout: TimeInterval = 8,
         failureCooldown: TimeInterval = 5) {
        executable = executableURL
        self.startupTimeout = startupTimeout
        self.recognitionTimeout = recognitionTimeout
        self.failureCooldown = failureCooldown
    }

    func warmUp() {
        lock.withLock {
            stopped = false
            guard warming == nil, active == nil else { return }
            let token = Token()
            warming = token
            io.async {
                defer { self.lock.withLock { self.warming = nil } }
                do { try self.start(token) } catch { self.failed(error) }
            }
        }
    }

    @discardableResult
    func stop(waitForExit: Bool = false) -> Bool {
        let finished = DispatchSemaphore(value: 0)
        lock.withLock {
            stopped = true
            warming?.cancel()
            active?.cancel()
            io.async {
                self.close()
                self.blockedUntil = .now()
                finished.signal()
            }
        }
        return !waitForExit || finished.wait(timeout: .now() + 1) == .success
    }

    func recognize(png: Data) async throws -> Data {
        guard !png.isEmpty, png.count <= Self.maxPNGBytes else {
            throw Error.recognitionFailed("PNG is empty or larger than \(Self.maxPNGBytes) bytes")
        }
        let token = Token()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                lock.withLock {
                    guard !stopped else {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    guard active == nil else {
                        continuation.resume(throwing: Error.busy)
                        return
                    }
                    active = token
                    io.async {
                        let result = Result { try self.exchange(png, token) }
                        if case .failure(let error) = result { self.failed(error) }
                        self.lock.withLock { self.active = nil }
                        continuation.resume(with: result)
                    }
                }
            }
        } onCancel: { token.cancel() }
    }

    private func failed(_ error: Swift.Error) {
        if case Error.coolingDown = error { return }
        close()
        if !(error is CancellationError) { blockedUntil = .now() + failureCooldown }
    }

    private func close() {
        guard let process = child else { return }
        child = nil
        if process.isRunning {
            process.terminate()
            // Bounded teardown on io. Never make the UI wait for a stuck inference.
            for _ in 0..<25 where process.isRunning { usleep(10_000) }
            if process.isRunning {
                kill(process.processIdentifier, SIGKILL)
                for _ in 0..<25 where process.isRunning { usleep(10_000) }
            }
        }
    }

    private func start(_ token: Token) throws {
        if token.isCancelled { throw CancellationError() }
        if child?.isRunning == true { return }
        guard DispatchTime.now() >= blockedUntil else { throw Error.coolingDown }
        guard let executable, FileManager.default.isExecutableFile(atPath: executable.path)
        else { throw Error.notBundled }
        let process = Process()
        process.executableURL = executable
        process.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
        let input = Pipe(), output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        let fd = input.fileHandleForWriting.fileDescriptor
        guard fcntl(fd, F_SETNOSIGPIPE, 1) == 0,
              fcntl(fd, F_SETFL, O_NONBLOCK) == 0,
              fcntl(output.fileHandleForReading.fileDescriptor, F_SETFL, O_NONBLOCK) == 0
        else { throw Error.disconnected }
        try process.run()
        child = process
        guard try line(output, .now() + startupTimeout, token) == Data("READY".utf8)
        else { throw Error.invalidResponse }
    }

    private func exchange(_ png: Data, _ token: Token) throws -> Data {
        try start(token)
        guard let input = child?.standardInput as? Pipe, let output = child?.standardOutput as? Pipe
        else { throw Error.disconnected }
        let deadline = DispatchTime.now() + recognitionTimeout
        var size = UInt32(png.count).bigEndian
        let header = withUnsafeBytes(of: &size) { Data($0) }
        let fd = input.fileHandleForWriting.fileDescriptor
        for data in [header, png] {
            try data.withUnsafeBytes { bytes in
                var offset = 0
                while offset < bytes.count {
                    try waitFor(fd, POLLOUT, deadline, token)
                    let count = Darwin.write(fd, bytes.baseAddress! + offset, bytes.count - offset)
                    if count < 0 && (errno == EAGAIN || errno == EINTR) { continue }
                    guard count > 0 else { throw Error.disconnected }
                    offset += count
                }
            }
        }
        let response = try line(output, deadline, token)
        guard response.first == 123 else { throw Error.invalidResponse }
        return response
    }

    private func waitFor(_ fd: Int32, _ event: Int32, _ deadline: DispatchTime,
                         _ token: Token) throws {
        var item = pollfd(fd: fd, events: Int16(event), revents: 0)
        while DispatchTime.now() < deadline {
            if token.isCancelled { throw CancellationError() }
            let n = poll(&item, 1, 25)
            if n == 0 || (n < 0 && errno == EINTR) { continue }
            guard n > 0, item.revents & Int16(event) != 0 else { throw Error.disconnected }
            return
        }
        throw Error.timedOut
    }

    private func line(_ output: Pipe, _ deadline: DispatchTime, _ token: Token) throws -> Data {
        let fd = output.fileHandleForReading.fileDescriptor
        var bytes = [UInt8](repeating: 0, count: 8192)
        var result = Data()
        while true {
            try waitFor(fd, POLLIN, deadline, token)
            let n = Darwin.read(fd, &bytes, 8192)
            if n < 0 && (errno == EAGAIN || errno == EINTR) { continue }
            guard n > 0 else { throw Error.disconnected }
            result.append(contentsOf: bytes.prefix(n))
            guard result.count <= Self.maxResponseBytes else { throw Error.invalidResponse }
            if result.last == 10 { result.removeLast(); return result }
        }
    }
}
