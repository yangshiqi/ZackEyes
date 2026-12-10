import Foundation
import RemoteCore
import Testing

@testable import AppLib

@MainActor struct RemoteSessionTests {
    @Test func quotaSelectionKeepsHostsSeparateAndExpiresEachWindow() throws {
        let now = Date()
        let first = RemoteHost(name: "Ubuntu", destination: "ubuntu")
        let second = RemoteHost(name: "Other", destination: "other")
        let model = NotchViewModel(sessionStore: SessionStore())
        var local = UsageTracker.Snapshot.empty
        local.codexFiveHourUsedPct = 80
        let claude = RemoteAccountQuota(observedAt: now.addingTimeInterval(-60),
            fiveHour: RemoteQuotaWindow(usedPercent: 20, resetsAt: now.addingTimeInterval(-1)),
            sevenDay: RemoteQuotaWindow(usedPercent: 30, resetsAt: now.addingTimeInterval(600)))
        let codex = RemoteAccountQuota(observedAt: now.addingTimeInterval(-30),
            sevenDay: RemoteQuotaWindow(usedPercent: 40, resetsAt: now.addingTimeInterval(600)))
        model.remoteHosts = [
            RemoteHostStatus(host: first, phase: .connected, claudeQuota: claude, codexQuota: codex),
        ]
        #expect(model.quotaSource(for: local, now: now) == .host(first.id))
        let remote = model.displayedQuota(local, now: now)
        #expect(remote.fiveHourUsedPct == nil)
        #expect(remote.sevenDayUsedPct == 30)
        #expect(remote.codexSevenDayUsedPct == 40)
        #expect(remote.codexFiveHourUsedPct == nil)
        #expect(remote.lastUpdated == claude.observedAt)
        #expect(remote.codexLastUpdated == codex.observedAt)
        model.remoteHosts.append(RemoteHostStatus(host: second, phase: .connected, codexQuota: codex))
        #expect(model.quotaSource(for: local, now: now) == .local)
        model.selectedQuotaSource = .host(first.id)
        model.remoteHosts[0] = RemoteHostStatus(host: first, phase: .failed)
        #expect(!model.displayedQuota(local, now: now).hasRealData)
        model.selectedQuotaSource = .local
        #expect(model.displayedQuota(local, now: now).codexFiveHourUsedPct == 80)
    }

    @Test func remotePolicyUsesTheSameRiskClassificationAsLocalCodex() throws {
        let frame = Data("""
        {"version":1,"observed_at":"2026-10-15T08:00:00Z","truncated":false,"sessions":[
          {"id":"yolo","agent":"codex","state":"working","last_activity":"2026-10-15T08:00:00Z",
           "approval_policy":"never","sandbox_type":"danger-full-access","reasoning_effort":"high",
           "title":"Review deployment"}]}
        """.utf8)
        let store = SessionStore()
        let host = RemoteHost(name: "Remote", destination: "remote")
        try store.replaceRemoteSessions(host: host, snapshot: RemoteFrameCodec.decode(frame))
        let session = try #require(store.sessions.values.first)
        #expect(session.permissionRisk == .yolo)
        #expect(session.reasoningEffort == "high")
        #expect(session.remoteTitle == "Review deployment")
        #expect(session.lastUserPrompt == nil)
        #expect(session.pendingPermission == nil)
        #expect(session.claudePid == nil)
    }

    @Test func oldAndPartialPoliciesNeverInventARiskBadge() throws {
        let store = SessionStore()
        let host = RemoteHost(name: "Remote", destination: "remote")
        for policy in [
            RemoteSessionSnapshot(id: "s", agent: .codex, state: .working, lastActivity: Date()),
            RemoteSessionSnapshot(id: "s", agent: .codex, state: .working, lastActivity: Date(), approvalPolicy: "never"),
            RemoteSessionSnapshot(id: "s", agent: .codex, state: .working, lastActivity: Date(),
                                  approvalPolicy: "on-request", sandboxType: "workspace-write")
        ] {
            try store.replaceRemoteSessions(host: host, snapshot: RemoteSnapshot(observedAt: Date(), sessions: [policy]))
            #expect(store.sessions.values.first?.permissionRisk == nil)
        }
    }

    @Test func replacementIsHostScopedAndCannotAcquireLocalCapabilities() throws {
        let store = SessionStore()
        store.sessions["same"] = SessionInfo(id: "same", cwd: "/local")
        let first = RemoteHost(name: "First", destination: "first")
        let second = RemoteHost(name: "Second", destination: "second")
        let snapshot = RemoteSnapshot(
            observedAt: Date(),
            sessions: [
                RemoteSessionSnapshot(id: "same", agent: .claude, state: .waiting, cwd: "/local", lastActivity: Date()),
                RemoteSessionSnapshot(id: "same", agent: .codex, state: .unknown, cwd: "/local", lastActivity: Date()),
            ])
        try store.replaceRemoteSessions(host: first, snapshot: snapshot)
        try store.replaceRemoteSessions(host: second, snapshot: snapshot)
        #expect(store.sessions.count == 5)
        let remote = store.sessions.values.filter { $0.source == .remote }
        #expect(remote.count == 4)
        #expect(
            remote.allSatisfy {
                $0.pendingPermission == nil && $0.claudePid == nil && $0.transcriptPath == nil
                    && $0.lastUserPrompt == nil
            })
        #expect(SessionStore.portScanRoots(Array(remote)).isEmpty)
        #expect(GitStatusReader.scanCwds(Array(remote)).isEmpty)
        #expect(store.aggregateState == .waiting)
        try store.replaceRemoteSessions(host: first, snapshot: RemoteSnapshot(observedAt: Date(), sessions: []))
        #expect(store.sessions.count == 3)
        store.removeRemoteSessions(hostID: second.id)
        #expect(store.sessions.count == 1)
        #expect(store.sessions["same"]?.source == .live)
    }
    @Test func managerReplacesConnectionAndClearsCardsOnRemoval() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let channel = TestRemoteChannel()
        let store = SessionStore()
        let manager = RemoteHostManager(
            sessionStore: store,
            store: RemoteHostStore(url: root.appendingPathComponent("hosts.json")), connect: { _ in channel.open() })
        let host = RemoteHost(name: "Server", destination: "server")
        try manager.saveHost(host)
        manager.start()
        try await until { channel.opened == 1 }
        let now = Date()
        let quota = RemoteAccountQuota(observedAt: now,
            sevenDay: RemoteQuotaWindow(usedPercent: 12, resetsAt: now.addingTimeInterval(600)))
        channel.send(RemoteSnapshot(
            observedAt: now,
            sessions: [RemoteSessionSnapshot(id: "s", agent: .codex, state: .working, lastActivity: now)],
            codexQuota: quota))
        try await until { store.sessions.count == 1 }
        #expect(manager.statuses.first?.phase == .connected)
        #expect(manager.statuses.first?.codexQuota == quota)
        var edited = host
        edited.name = "Renamed"
        try manager.saveHost(edited)
        try await until { channel.opened == 2 }
        #expect(channel.maximumActive == 1)
        #expect(manager.statuses.first?.codexQuota == nil)
        try manager.removeHost(host.id)
        try await until { channel.active == 0 }
        #expect(store.sessions.isEmpty)
        #expect(manager.statuses.isEmpty)
        manager.stop()
    }

    @Test func managerNotifiesOnlyFreshSessionEventsOnTheCurrentSSHConnection() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let channel = TestRemoteChannel()
        let store = SessionStore()
        let manager = RemoteHostManager(
            sessionStore: store, store: RemoteHostStore(url: root.appendingPathComponent("hosts.json")),
            connect: { _ in channel.open() }, sleep: { _ in })
        defer { manager.stop() }
        var updates = 0
        var finished: [SessionInfo] = []
        var alerts: [RemoteSessionAlert] = []
        manager.onChange = { updates += 1 }
        manager.onSessionFinished = { finished.append($0) }
        manager.onSessionAlert = { _, alert in alerts.append(alert) }
        let host = RemoteHost(name: "Build server", destination: "server")
        try manager.saveHost(host)
        manager.start()
        try await until { channel.opened == 1 }

        let start = Date(timeIntervalSince1970: 1_700_000_000)
        func send(_ second: Double, sessions: [RemoteSessionSnapshot]) async throws {
            let expected = updates + 1
            channel.send(try RemoteFrameCodec.decode(RemoteFrameCodec.encode(
                RemoteSnapshot(observedAt: start.addingTimeInterval(second), sessions: sessions))))
            try await until { updates == expected }
        }
        func session(_ id: String, _ state: RemoteSessionState, completed: Double? = nil) -> RemoteSessionSnapshot {
            let completedAt = completed.map { start.addingTimeInterval($0) }
            return RemoteSessionSnapshot(id: id, agent: .codex, state: state, cwd: "/work/Project",
                                         lastActivity: completedAt ?? start, lastCompletedAt: completedAt)
        }
        func failedSession(at seconds: Double) throws -> RemoteSessionSnapshot {
            let at = ISO8601DateFormatter().string(from: start.addingTimeInterval(seconds))
            let frame = Data("""
                {"version":1,"observed_at":"\(at)","truncated":false,"sessions":[{
                  "id":"failed","agent":"codex","state":"error","last_activity":"\(at)",
                  "last_failure":{"occurred_at":"\(at)","category":"authentication"}}]}
                """.utf8)
            return try #require(RemoteFrameCodec.decode(frame).sessions.first)
        }

        let historical = session("historical", .idle, completed: 0)
        let active = session("active", .working)
        try await send(0, sessions: [historical, active, failedSession(at: 0)])
        #expect(finished.isEmpty)
        #expect(alerts.isEmpty)

        // A completion just after the preceding sample can share its encoded second.
        let completed = session("active", .idle, completed: 0)
        var waiting = session("question", .waiting)
        waiting.waitingSince = start
        try await send(5, sessions: [historical, completed, waiting, failedSession(at: 0)])
        #expect(finished.map(\.id) == ["remote:\(host.id.uuidString):codex:active"])
        #expect(finished.first?.remoteHostName == host.name)
        #expect(finished.first?.displayName == "Project")
        #expect(alerts == [.waitingForInput])

        try await send(10, sessions: [completed, waiting, failedSession(at: 8)])
        #expect(alerts == [.waitingForInput, .failure(.authentication)])
        try await send(15, sessions: [])
        try await send(20, sessions: [completed, session("cancelled-or-old-helper", .working)])
        try await send(25, sessions: [session("cancelled-or-old-helper", .idle)])
        #expect(finished.count == 1)
        #expect(alerts.count == 2)

        // A record can finish writing after a poll even if its timestamp is older.
        let delayed = session("fast", .working, completed: 23)
        try await send(30, sessions: [delayed, session("pre-connection", .idle, completed: -1)])
        #expect(finished.map(\.id).last == "remote:\(host.id.uuidString):codex:fast")
        #expect(finished.count == 2)
        try await send(35, sessions: [delayed])
        #expect(finished.count == 2)

        channel.disconnect()
        try await until { channel.opened == 2 }
        waiting.lastActivity = start.addingTimeInterval(39)
        waiting.waitingSince = waiting.lastActivity
        try await send(40, sessions: [session("offline", .idle, completed: 39), waiting, failedSession(at: 39)])
        try await send(45, sessions: [session("offline", .idle, completed: 39), waiting, failedSession(at: 39)])
        #expect(finished.count == 2)
        #expect(alerts.count == 2)
        try await send(50, sessions: [failedSession(at: 48)])
        #expect(alerts == [.waitingForInput, .failure(.authentication), .failure(.authentication)])
    }

    @Test func connectionOnlyVisibilityAndRemoteWaitingText() {
        let model = NotchViewModel(sessionStore: SessionStore())
        let host = RemoteHost(name: "Server", destination: "server")
        model.remoteHosts = [RemoteHostStatus(host: host, phase: .connecting)]
        #expect(model.hasActivityForVisibility)
        model.remoteHosts = [RemoteHostStatus(host: host, phase: .connected)]
        #expect(!model.hasActivityForVisibility)
        model.remoteHosts = [RemoteHostStatus(host: host, phase: .failed, message: "Offline")]
        #expect(model.hasActivityForVisibility)
        #expect(model.canStartDemo)
        let snapshot = RemoteSnapshot(
            observedAt: Date(),
            sessions: [RemoteSessionSnapshot(id: "s", agent: .claude, state: .waiting, lastActivity: Date())])
        try? model.sessionStore.replaceRemoteSessions(host: host, snapshot: snapshot)
        #expect(!model.canStartDemo)
        #expect(model.statusText == "needs remote attention")
    }
    func until(_ predicate: () -> Bool) async throws {
        for _ in 0..<200 {
            if predicate() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(predicate())
    }
}

private final class TestRemoteChannel: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: AsyncThrowingStream<RemoteSnapshot, Error>.Continuation?
    private var opens = 0
    private var count = 0
    private var maximum = 0
    var opened: Int { lock.withLock { opens } }
    var active: Int { lock.withLock { count } }
    var maximumActive: Int { lock.withLock { maximum } }
    func open() -> RemoteConnection {
        let stream = AsyncThrowingStream<RemoteSnapshot, Error> { c in
            lock.withLock {
                continuation = c
                opens += 1
                count += 1
                maximum = max(maximum, count)
            }
        }
        let token = CancellationToken()
        return RemoteConnection(
            snapshots: stream,
            cancel: { [self] in
                if token.take() {
                    lock.withLock {
                        count -= 1
                        continuation?.finish()
                    }
                }
            }, waitForExit: {})
    }
    func send(_ snapshot: RemoteSnapshot) { lock.withLock { continuation?.yield(snapshot) } }
    func disconnect() { lock.withLock { continuation?.finish() } }
    private final class CancellationToken: @unchecked Sendable {
        let lock = NSLock()
        var used = false
        func take() -> Bool {
            lock.withLock {
                if used { return false }
                used = true
                return true
            }
        }
    }
}
