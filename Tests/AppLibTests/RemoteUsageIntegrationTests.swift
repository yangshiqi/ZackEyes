import Foundation
import RemoteCore
import SQLite3
import Testing

@testable import AppLib

@MainActor struct RemoteUsageIntegrationTests {
    @Test func countsRemoteEvidenceOncePerHostAcrossReconnectsAndLocalDays() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let db = UsageArchiveDatabase(url: directory.appendingPathComponent("archive.sqlite"))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "Asia/Shanghai"))
        let now = Date(timeIntervalSince1970: 1_700_044_000)
        let day = calendar.startOfDay(for: now)
        let late = day.timeIntervalSince1970 - 0.25
        let today = day.timeIntervalSince1970 + 20
        let first = RemoteHost(name: "First", destination: "one")
        let second = RemoteHost(name: "Second", destination: "two")
        let old = RemoteUsageObservation(id: "old", session: "thread", agent: .codex, timestamp: late,
            project: "App", model: "gpt", input: 10, output: 2, cacheRead: 2)
        let current = RemoteUsageObservation(id: "current", session: "thread", agent: .codex, timestamp: today,
            project: "App", model: "gpt", input: 17, output: 4, cacheRead: 3)
        let claude = RemoteUsageObservation(id: "message", session: "thread", agent: .claude, timestamp: late,
            project: "App", model: "sonnet", input: 3, output: 4, cacheRead: 2, cacheWrite: 1)
        _ = try await db.applyRemote([old, current, claude], host: first.id, now: now, calendar: calendar)
        _ = try await db.applyRemote([old, current, claude], host: first.id, now: now, calendar: calendar)
        _ = try await db.applyRemote([claude], host: second.id, now: now, calendar: calendar)
        let report = try await db.summary(days: 7, now: now, calendar: calendar, includeCacheReads: true)
        #expect(report.totalTokens == 32)
        let live = try await db.remoteDaily(now: now, calendar: calendar, pricing: .empty)
        #expect(live.last?.codexTokens == 8)
        #expect(live.last?.cacheReadTokens == 1)
    }

    @Test func aPredecessorBeforeTheHistoryWindowRepairsAResumedThread() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let db = UsageArchiveDatabase(url: directory.appendingPathComponent("archive.sqlite"))
        let now = Date(timeIntervalSince1970: 1_700_044_000)
        let calendar = Calendar(identifier: .gregorian)
        let yesterday = calendar.startOfDay(for: now).addingTimeInterval(-3600)
        let host = UUID()
        let old = RemoteUsageObservation(id: "old", session: "thread", agent: .codex,
            timestamp: now.timeIntervalSince1970 - 180 * 86_400, project: "App", model: "gpt",
            input: 10_000, output: 2_000, cacheRead: 500, baseline: true)
        let resumed = RemoteUsageObservation(id: "resumed", session: "thread", agent: .codex,
            timestamp: yesterday.timeIntervalSince1970, project: "App", model: "gpt",
            input: 10_010, output: 2_003, cacheRead: 502)
        _ = try await db.applyRemote([resumed], host: host, now: now, calendar: calendar)
        _ = try await db.applyRemote([old, resumed], host: host, now: now, calendar: calendar)
        _ = try await db.applyRemote([old, resumed], host: host, now: now, calendar: calendar)
        let report = try await db.summary(days: 7, now: now, calendar: calendar)
        #expect(report.totalTokens == 11)
        let today = calendar.date(byAdding: .day, value: 1, to: yesterday)!
        let live = try await db.remoteDaily(now: today, calendar: calendar, pricing: .empty)
        #expect(live.reduce(0) { $0 + $1.totalTokens } == 11)
    }

    @Test func failedFirstArchiveWriteCanBeRetriedWithTheSameBatch() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("archive.sqlite")
        let db = UsageArchiveDatabase(url: url)
        _ = try await db.metadata("setup")
        var connection: OpaquePointer?
        #expect(sqlite3_open(url.path, &connection) == SQLITE_OK)
        let writer = try #require(connection)
        defer { sqlite3_close(writer) }
        #expect(sqlite3_exec(writer, "CREATE TRIGGER reject_archive BEFORE INSERT ON archives BEGIN SELECT RAISE(FAIL, 'test'); END", nil, nil, nil) == SQLITE_OK)
        let now = Date(timeIntervalSince1970: 1_700_044_000)
        let calendar = Calendar(identifier: .gregorian)
        let yesterday = calendar.startOfDay(for: now).addingTimeInterval(-100)
        let observed = RemoteUsageObservation(id: "message", session: "thread", agent: .claude,
            timestamp: yesterday.timeIntervalSince1970, project: "App", model: "Claude", input: 2, output: 3)
        let host = UUID()
        await #expect(throws: UsageArchiveDatabase.Failure.self) {
            try await db.applyRemote([observed], host: host, now: now, calendar: calendar)
        }
        #expect(try await db.records(start: yesterday, end: now).isEmpty)
        #expect(sqlite3_exec(writer, "DROP TRIGGER reject_archive", nil, nil, nil) == SQLITE_OK)
        #expect(try await db.applyRemote([observed], host: host, now: now, calendar: calendar))
        #expect(try await db.summary(days: 7, now: now, calendar: calendar).totalTokens == 5)
        #expect(try await !db.applyRemote([observed], host: host, now: now, calendar: calendar))
    }

    @Test func firstSyncUsesCountersBeforeTheArchiveCutoff() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let db = UsageArchiveDatabase(url: directory.appendingPathComponent("archive.sqlite"))
        let now = Date(timeIntervalSince1970: 1_700_044_000)
        let calendar = Calendar(identifier: .gregorian)
        let firstDay = try #require(calendar.date(byAdding: .day, value: -90, to: calendar.startOfDay(for: now)))
        let old = RemoteUsageObservation(id: "old", session: "thread", agent: .codex,
            timestamp: firstDay.timeIntervalSince1970 - 3600, project: "App", model: "Codex", input: 20, output: 0)
        var current = old
        current.id = "current"
        current.timestamp = firstDay.timeIntervalSince1970 + 3600
        current.input = 27
        try await db.applyRemote([old, current], host: UUID(), now: now, calendar: calendar)
        #expect(try await db.summary(days: 90, now: now, calendar: calendar).totalTokens == 7)
        #expect(try await db.summary(days: 1, now: firstDay, calendar: calendar).totalTokens == 0)
    }

    @Test func remoteReplayRetiresLegacySeedAndKeepsBothCounterSegments() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let db = UsageArchiveDatabase(url: directory.appendingPathComponent("archive.sqlite"))
        let now = Date(timeIntervalSince1970: 1_700_044_000)
        let calendar = Calendar(identifier: .gregorian)
        let yesterday = calendar.startOfDay(for: now).addingTimeInterval(-60)
        let host = UUID()
        func counter(_ id: String, input: Int, offset: Double = 0) -> RemoteUsageObservation {
            RemoteUsageObservation(id: id, session: "thread", agent: .codex,
                timestamp: yesterday.timeIntervalSince1970 + offset, project: "App", model: "Codex", input: input, output: 0, baseline: false)
        }
        var legacySeed = counter("ab", input: 10)
        legacySeed.baseline = true
        legacySeed.pinnedPredecessor = true
        legacySeed.counterSegment = "1"
        var firstSeed = legacySeed
        firstSeed.id = "ab1"
        firstSeed.legacyCounterIdentity = legacySeed.id
        var secondSeed = firstSeed
        secondSeed.id = "ab2"
        secondSeed.counterSegment = "2"
        var root = counter("ac", input: 10)
        root.counterIdentity = root.id
        var first = counter("ad1", input: 15, offset: 1)
        first.counterSegment = "1"
        first.counterIdentity = "ad"
        first.legacyCounterIdentity = "ad"
        var second = counter("ae2", input: 17, offset: 1)
        second.counterSegment = "2"
        second.counterIdentity = "ae"
        second.legacyCounterIdentity = "ae"
        let old = counter("ae", input: 17, offset: 1)
        _ = try await db.applyRemote([root, legacySeed, old], host: host, now: now, calendar: calendar)
        let snapshot = RemoteSnapshot(observedAt: now, sessions: [],
            usage: [root, firstSeed, secondSeed, first, second], usageSource: host)
        let decoded = try #require(try RemoteFrameCodec.decode(RemoteFrameCodec.encode(snapshot)).usage)
        #expect(try await db.applyRemote(decoded, host: host, now: now, calendar: calendar))
        #expect(try await db.summary(days: 7, now: now, calendar: calendar).totalTokens == 22)
        #expect(try await !db.applyRemote([legacySeed, old] + decoded, host: host, now: now, calendar: calendar))
    }

    @Test func pinnedBaselineSortsBeforeASameTimeCounterReset() {
        let now = Date(timeIntervalSince1970: 1_700_044_000)
        var baseline = UsageLedgerRecord(id: "z", session: "thread", agent: .codex,
            project: "App", model: "Codex", date: now, kind: .counter, input: 1000, output: 80,
            baseline: true, pinnedPredecessor: true)
        var reset = baseline
        reset.id = "a"
        reset.input = 1
        reset.output = 2
        reset.baseline = false
        reset.pinnedPredecessor = nil
        var next = reset
        next.id = "next"
        next.date = now.addingTimeInterval(1)
        next.input = 3
        next.output = 4
        #expect(UsageLedgerSummary.normalizedTokens([next, reset, baseline]).map(\.tokens) == [3, 4])
        var recovered = reset
        recovered.id = "recovered"
        recovered.input = baseline.input
        recovered.output = baseline.output
        next.input = recovered.input + 1
        next.output = recovered.output
        #expect(UsageLedgerSummary.normalizedTokens([next, reset, baseline, recovered]).map(\.tokens) == [3, 1077, 1])
        next.input = 3
        next.output = 4
        baseline.input = 0
        baseline.output = 0
        #expect(UsageLedgerSummary.normalizedTokens([next, reset, baseline]).map(\.tokens) == [3, 4])
    }

    @Test func displayedConsumptionCombinesMachinesWithoutReplacingLocalData() {
        let day = Date()
        let local = [DayUsage(dayStart: day, claudeTokens: 10, claudeCostUSD: 1, inputTokens: 10)]
        let remote = [DayUsage(dayStart: day, codexTokens: 30, codexCostUSD: 2, outputTokens: 30, cacheReadTokens: 8)]
        let days = DayUsage.combined(local: local, remote: remote)
        #expect(days.first?.totalTokens == 40)
        #expect(days.first?.claudeCostUSD == 1)
        #expect(days.first?.codexCostUSD == 2)
        #expect(days.first?.cacheReadTokens == 8)
    }
}
