import Foundation
import RemoteCore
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
