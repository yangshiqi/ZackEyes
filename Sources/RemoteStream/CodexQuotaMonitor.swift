import Foundation
import RemoteCore

#if canImport(Musl)
    import Musl
#elseif os(Linux)
    import Glibc
#else
    import Darwin
#endif

/// The account request runs off the stream loop so CLI startup and network latency
/// cannot delay SSH heartbeats. Each request owns one bounded stdio connection.
final class CodexQuotaMonitor: @unchecked Sendable {
    private let lock = NSLock()
    private let request = DispatchGroup()
    private var latest: RemoteAccountQuota?
    private var child: Process?
    private var stopped = false
    private let launcher: URL
    private let executable: String?
    private let environment: [String: String]

    init(configuration: RemoteAgentConfiguration, launcher: URL) {
        self.launcher = launcher
        var environment = ProcessInfo.processInfo.environment
        if let path = configuration.codexPath { environment["PATH"] = path }
        self.environment = environment
        let path = environment["PATH"] ?? ""
        let candidates = configuration.codexExecutable.map { [$0] }
            ?? path.split(separator: ":").map { String($0) + "/codex" } + [NSHomeDirectory() + "/.local/bin/codex"]
        executable = candidates.first {
            $0.hasPrefix("/") && !$0.contains("\0") && FileManager.default.isExecutableFile(atPath: $0)
        }
        DispatchQueue(label: "zackeyes.remote.codex-quota").async { [self] in
            while beginRequest() {
                let quota = fetch()
                lock.withLock { latest = quota }
                request.leave()
                Thread.sleep(forTimeInterval: 60)
            }
        }
    }

    func reading(at now: Date) -> RemoteAccountQuota? {
        lock.withLock { latest?.active(at: now) }
    }

    func stop() {
        lock.withLock {
            stopped = true
            if let child { Self.terminate(child) }
        }
        request.wait()
    }

    private func beginRequest() -> Bool {
        lock.withLock {
            guard !stopped else { return false }
            request.enter()
            return true
        }
    }

    private func fetch() -> RemoteAccountQuota? {
        guard let executable else { return nil }

        let input = Pipe()
        let output = Pipe()
        let process = Process()
        process.executableURL = launcher
        process.environment = environment
        process.currentDirectoryURL = URL(fileURLWithPath: NSHomeDirectory())
        process.arguments = ["--run-codex-app-server", executable]
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        let started = lock.withLock {
            guard !stopped, (try? process.run()) != nil else { return false }
            child = process
            return true
        }
        guard started else { return nil }
        let writer = input.fileHandleForWriting
        let reader = output.fileHandleForReading
        defer {
            try? writer.close()
            try? reader.close()
            Self.terminate(process)
            process.waitUntilExit()
            lock.withLock { child = nil }
        }
        let deadline = DispatchTime.now().uptimeNanoseconds + 10_000_000_000
        var replies = ReplyReader(descriptor: reader.fileDescriptor, deadline: deadline)
        do {
            let initializeRequest = #"{"id":1,"method":"initialize","params":{"clientInfo":{"name":"zackeyes","version":"1.0"}}}"#
            try writer.write(contentsOf: Data((initializeRequest + "\n").utf8))
            guard let initialize = replies.reply(id: 1),
                let envelope = try JSONSerialization.jsonObject(with: initialize) as? [String: Any],
                envelope["result"] != nil
            else { return nil }
            let initialized = #"{"method":"initialized"}"#
            let quotaRequest = #"{"id":2,"method":"account/rateLimits/read"}"#
            try writer.write(contentsOf: Data((initialized + "\n" + quotaRequest + "\n").utf8))
            guard let response = replies.reply(id: 2) else { return nil }
            return RemoteQuotaSource.codex(from: response, now: Date())
        } catch {
            return nil
        }
    }

    private static func terminate(_ process: Process) {
        let pid = process.processIdentifier
        // If startup has not set its group yet, it has not launched any descendants.
        if kill(-pid, SIGKILL) != 0 && process.isRunning { kill(pid, SIGKILL) }
    }

    private struct ReplyReader {
        let descriptor: Int32
        let deadline: UInt64
        private var buffer = Data()
        private var received = 0
        private let maxReplyBytes = 256 * 1024

        init(descriptor: Int32, deadline: UInt64) {
            self.descriptor = descriptor
            self.deadline = deadline
        }

        mutating func reply(id: Int) -> Data? {
            var chunk = [UInt8](repeating: 0, count: 4096)
            while DispatchTime.now().uptimeNanoseconds < deadline {
                if let newline = buffer.firstIndex(of: 10) {
                    let line = Data(buffer.prefix(upTo: newline))
                    buffer.removeFirst(buffer.distance(from: buffer.startIndex, to: newline) + 1)
                    if let reply = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
                        reply["id"] as? Int == id
                    {
                        return line
                    }
                    continue
                }
                var fd = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
                let ready = poll(&fd, 1, 250)
                if ready == 0 || (ready < 0 && errno == EINTR) { continue }
                guard ready > 0 else { return nil }
                let count = chunk.withUnsafeMutableBytes {
                    read(descriptor, $0.baseAddress, $0.count)
                }
                if count < 0 && errno == EINTR { continue }
                guard count > 0, received + count <= maxReplyBytes else { return nil }
                received += count
                buffer.append(contentsOf: chunk.prefix(count))
            }
            return nil
        }
    }
}
