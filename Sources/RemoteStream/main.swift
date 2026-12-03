import Foundation
import RemoteCore

#if canImport(Musl)
    import Musl
#elseif os(Linux)
    import Glibc
#else
    import Darwin
#endif

let arguments = Array(CommandLine.arguments.dropFirst())
if arguments.count == 2, arguments[0] == "--run-codex-app-server" {
    // Isolate launchers which spawn the native binary instead of exec'ing it.
    guard getpgrp() == getpid() || setpgid(0, 0) == 0 else { _exit(1) }
    signal(SIGPIPE, SIG_DFL)
    let command = arguments[1]
    var args = [command, "app-server", "--listen", "stdio://"].map { value in value.withCString { strdup($0) } }
    args.append(nil)
    _ = command.withCString { execv($0, &args) }
    _exit(1)
}
let configuration = RemoteAgentConfiguration.load()
let usage = """
    Usage: zackeyes --stream | --configure-claude-quota | --record-claude-quota
    Emit Claude/Codex session and account quota snapshots as JSON lines over SSH.
    """
if arguments == ["--record-claude-quota"] {
    _ = umask(0o077)
    do {
        let input = FileHandle.standardInput
        var data = Data()
        while let chunk = try input.read(upToCount: 8192), !chunk.isEmpty {
            guard data.count + chunk.count <= RemoteClaudeQuotaCache.maxStatusBytes else { exit(0) }
            data.append(chunk)
        }
        let directory = configuration.claudeDirectory(recorder: true).appendingPathComponent(".zackeyes")
        try RemoteClaudeQuotaCache(directory: directory).record(data)
    } catch {
        // A status line should not interrupt Claude Code.
    }
    exit(0)
}
if arguments == ["--configure-claude-quota"] {
    _ = umask(0o077)
    let settings = configuration.claudeDirectory().appendingPathComponent("settings.json")
    do {
        let backup = try RemoteClaudeQuotaSetup.configure(settings: settings)
        print("Claude quota collection is configured at \(settings.path).")
        if let backup { print("Settings backup: \(backup.path)") }
        exit(0)
    } catch {
        FileHandle.standardError.write(Data("Claude quota setup: \(error.localizedDescription)\n".utf8))
        exit(1)
    }
}
if arguments == ["--help"] || arguments == ["-h"] {
    print(usage)
    exit(0)
}
guard arguments == ["--stream"] else {
    FileHandle.standardError.write(Data("Usage: zackeyes --stream\n".utf8))
    exit(1)
}
signal(SIGPIPE, SIG_IGN)
signal(SIGTERM, SIG_IGN)
signal(SIGHUP, SIG_IGN)
#if os(Linux)
    // Prime the static Foundation UTC cache before either transcript scanner
    // creates its first ISO8601 formatter on a separate thread.
    _ = ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: 0))
#endif
func writeFrame(_ data: Data) throws {
    try data.withUnsafeBytes { bytes in
        var offset = 0
        while offset < bytes.count {
            let count = write(STDOUT_FILENO, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
            if count < 0 {
                if errno == EINTR { continue }
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
            guard count > 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(EIO)) }
            offset += count
        }
    }
}
let claudeDirectory = configuration.claudeDirectory()
let claudeRoot = claudeDirectory.appendingPathComponent("projects")
let codexDirectory = ProcessInfo.processInfo.environment["CODEX_HOME"].flatMap { $0.isEmpty ? nil : $0 }
    ?? (NSHomeDirectory() + "/.codex")
let codexRoot = URL(fileURLWithPath: codexDirectory).appendingPathComponent("sessions")
var scanner = RemoteTranscriptScanner(claudeRoot: claudeRoot, codexRoot: codexRoot)
let usageIdentity = RemoteUsageSourceID.load()
let tokenUsage = (try? usageIdentity.get()).map { _ in RemoteUsageMonitor(claudeRoot: claudeRoot, codexRoot: codexRoot) }
let ownExecutable = Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])
let codexQuota = CodexQuotaMonitor(configuration: configuration, launcher: ownExecutable)
let claudeQuota = RemoteClaudeQuotaCache(directory: claudeDirectory.appendingPathComponent(".zackeyes"))
let terminationQueue = DispatchQueue(label: "zackeyes.remote.termination")
let terminationSources = [SIGTERM, SIGHUP].map { signal in
    let source = DispatchSource.makeSignalSource(signal: signal, queue: terminationQueue)
    source.setEventHandler { @Sendable [codexQuota] in
        codexQuota.stop()
        _exit(0)
    }
    source.resume()
    return source
}
while true {
    do {
        var snapshot = try scanner.snapshot()
        snapshot.claudeQuota = claudeQuota.read(now: snapshot.observedAt)
        snapshot.codexQuota = codexQuota.reading(at: snapshot.observedAt)
        if case .failure(let issue) = usageIdentity { snapshot.usageIssue = issue }
        if let usageSource = try? usageIdentity.get(), let tokenUsage, let batch = tokenUsage.nextBatch() {
            let frame = try batch.frame(snapshot: snapshot, source: usageSource)
            try writeFrame(frame.data)
            tokenUsage.didWrite(frame.count)
            Thread.sleep(forTimeInterval: frame.count == 0 ? 5 : 1)
            continue
        }
        try writeFrame(RemoteFrameCodec.encode(snapshot))
    } catch {
        codexQuota.stop()
        // Broken stdout means the SSH consumer has gone away. Other failures
        // are reported only on stderr, never mixed into the JSONL protocol.
        if (error as NSError).domain == NSPOSIXErrorDomain && (error as NSError).code == Int(EPIPE) { exit(0) }
        FileHandle.standardError.write(Data("Remote session observation failed.\n".utf8))
        exit(1)
    }
    Thread.sleep(forTimeInterval: 5)
}
