import Foundation
import RemoteCore

public struct RemoteHostStatus: Identifiable, Equatable, Sendable {
    public enum Phase: String, Sendable { case disabled, connecting, connected, failed }
    public var host: RemoteHost
    public var phase: Phase
    public var message: String?
    public var usageIssue: RemoteUsageSourceID.Issue? = nil
    public var sessionCount: Int
    public var claudeQuota: RemoteAccountQuota?
    public var codexQuota: RemoteAccountQuota?
    public var id: UUID { host.id }
    public var keepsVisible: Bool { host.enabled && (phase == .connecting || phase == .failed || sessionCount > 0) }
    public init(
        host: RemoteHost, phase: Phase, message: String? = nil, sessionCount: Int = 0,
        claudeQuota: RemoteAccountQuota? = nil, codexQuota: RemoteAccountQuota? = nil
    ) {
        self.host = host
        self.phase = phase
        self.message = message
        self.sessionCount = sessionCount
        self.claudeQuota = claudeQuota
        self.codexQuota = codexQuota
    }
    public var label: String {
        switch phase {
        case .disabled: return "Disabled"
        case .connecting: return "Connecting…"
        case .connected: return "\(sessionCount) observed"
        case .failed: return message ?? "Disconnected"
        }
    }
}

@MainActor public final class RemoteHostManager: ObservableObject {
    public typealias Connector = @Sendable (RemoteHost) throws -> RemoteConnection
    @Published public private(set) var statuses: [RemoteHostStatus] = []
    @Published public private(set) var configurationError: String?
    public var onChange: (() -> Void)?
    public var onUsage: ((UUID, [RemoteUsageObservation]) -> Void)?
    public var onSessionFinished: ((SessionInfo) -> Void)?
    private let sessionStore: SessionStore
    private let store: RemoteHostStore
    private let connect: Connector
    private let sleep: @Sendable (TimeInterval) async throws -> Void
    private var hosts: [RemoteHost] = []
    private var tasks: [UUID: Task<Void, Never>] = [:]
    private var generations: [UUID: UUID] = [:]
    private var running = false
    public init(
        sessionStore: SessionStore, store: RemoteHostStore = RemoteHostStore(),
        connect: @escaping Connector = { try RemoteSSHTransport().connect($0) },
        sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }
    ) {
        self.sessionStore = sessionStore
        self.store = store
        self.connect = connect
        self.sleep = sleep
        do { hosts = try store.load() } catch {
            configurationError = "Could not load remote hosts. Existing file was preserved."
        }
        statuses = hosts.map { RemoteHostStatus(host: $0, phase: .disabled) }
    }
    public func start() {
        guard !running else { return }
        running = true
        for host in hosts { restart(host) }
    }
    public func stop() {
        running = false
        for task in tasks.values { task.cancel() }
        generations.removeAll()
        for host in hosts { sessionStore.removeRemoteSessions(hostID: host.id) }
        statuses = hosts.map { RemoteHostStatus(host: $0, phase: .disabled) }
        onChange?()
    }
    /// Used by NSApplication's deferred termination path. Keep the app alive
    /// until cancellation has reaped every owned SSH process, including the
    /// bounded SIGKILL fallback for children that ignore TERM.
    public func shutdown() async {
        stop()
        let pending = Array(tasks.values)
        for task in pending { await task.value }
    }
    public func saveHost(_ host: RemoteHost) throws {
        // A failed load must never turn an unrelated edit into overwriting the
        // user's unreadable/unsupported document. Repair it externally first.
        guard configurationError == nil else { throw RemoteHostError.invalidConfiguration }
        var updated = hosts
        if let index = updated.firstIndex(where: { $0.id == host.id }) {
            updated[index] = host
        } else {
            updated.append(host)
        }
        try store.save(updated)
        hosts = updated
        restart(host)
    }
    public func removeHost(_ id: UUID) throws {
        guard configurationError == nil else { throw RemoteHostError.invalidConfiguration }
        let updated = hosts.filter { $0.id != id }
        try store.save(updated)
        hosts = updated
        generations[id] = nil
        tasks[id]?.cancel()
        sessionStore.removeRemoteSessions(hostID: id)
        statuses.removeAll { $0.id == id }
        onChange?()
    }
    private func restart(_ host: RemoteHost) {
        let old = tasks[host.id]
        old?.cancel()
        let generation = UUID()
        generations[host.id] = generation
        sessionStore.removeRemoteSessions(hostID: host.id)
        setStatus(host, phase: running && host.enabled ? .connecting : .disabled)
        // Retain the predecessor until its process has exited, even across
        // rapid edit/remove/re-add cycles. No second SSH process can overlap.
        tasks[host.id] = Task { [weak self] in
            await old?.value
            guard let self, self.running, host.enabled, !Task.isCancelled,
                self.generations[host.id] == generation
            else { return }
            await self.observe(host, generation: generation)
        }
    }
    private func observe(_ host: RemoteHost, generation: UUID) async {
        var failures = 0
        while !Task.isCancelled && running && generations[host.id] == generation {
            setStatus(host, phase: .connecting)
            var connection: RemoteConnection?
            do {
                let current = try connect(host)
                connection = current
                var completions = CompletionCursor()
                try await withTaskCancellationHandler {
                    for try await snapshot in current.snapshots {
                        guard !Task.isCancelled, generations[host.id] == generation else { break }
                        try sessionStore.replaceRemoteSessions(host: host, snapshot: snapshot)
                        failures = 0
                        setStatus(host, phase: .connected, snapshot: snapshot)
                        for id in completions.advance(snapshot, host: host) {
                            if let session = sessionStore.sessions[id] { onSessionFinished?(session) }
                        }
                        if let usage = snapshot.usage, !usage.isEmpty { onUsage?(snapshot.usageSource ?? host.id, usage) }
                    }
                    throw RemoteHostError.disconnected("SSH stream ended. Retrying…")
                } onCancel: {
                    current.cancel()
                }
            } catch {
                connection?.cancel()
                await connection?.waitForExit()
                guard !Task.isCancelled, running, generations[host.id] == generation else { return }
                sessionStore.removeRemoteSessions(hostID: host.id)
                setStatus(host, phase: .failed, message: error.localizedDescription)
            }
            let delay = min(60, pow(2, Double(min(failures + 1, 6))))
            failures += 1
            do { try await sleep(delay) } catch { return }
        }
    }

    private struct CompletionCursor {
        private var observedThrough: Date?
        private var completedAtBoundary: Set<String> = []

        mutating func advance(_ snapshot: RemoteSnapshot, host: RemoteHost) -> [String] {
            if let observedThrough, snapshot.observedAt <= observedThrough { return [] }
            var finished: [String] = []
            var nextBoundary: Set<String> = []
            for session in snapshot.sessions {
                guard let completed = session.lastCompletedAt, completed <= snapshot.observedAt else { continue }
                let id = host.sessionID(for: session)
                if completed == snapshot.observedAt { nextBoundary.insert(id) }
                // Wire dates have second precision. A completion just after the
                // preceding sample can share its second with that sample.
                if let observedThrough, completed >= observedThrough,
                    completed > observedThrough || !completedAtBoundary.contains(id)
                {
                    finished.append(id)
                }
            }
            observedThrough = snapshot.observedAt
            completedAtBoundary = nextBoundary
            return finished
        }
    }

    private func setStatus(
        _ host: RemoteHost, phase: RemoteHostStatus.Phase, message: String? = nil, snapshot: RemoteSnapshot? = nil
    ) {
        var status = RemoteHostStatus(
            host: host, phase: phase, message: message, sessionCount: snapshot?.sessions.count ?? 0,
            claudeQuota: snapshot?.claudeQuota, codexQuota: snapshot?.codexQuota)
        status.usageIssue = snapshot?.usageIssue
        if let index = statuses.firstIndex(where: { $0.id == host.id }) {
            statuses[index] = status
        } else {
            statuses.append(status)
        }
        onChange?()
    }
}
