import Foundation
import RemoteCore
import Testing

@testable import AppLib

@MainActor
struct UsageLedgerServiceTests {
    @Test func refreshAndRangeChangesOnlyReadArchives() async throws {
        let root = try UsageLedgerStorageTests().folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let db = UsageArchiveDatabase(url: root.appendingPathComponent("archive.sqlite"))
        let calendar = UsageLedgerTests.utc
        let day = calendar.startOfDay(for: UsageLedgerTests.start)
        var record = UsageLedgerStorageTests().record()
        record.date = day.addingTimeInterval(100)
        try await db.apply(records: [record])
        try await db.archive(day: day, calendar: calendar)
        let engine = UsageArchiveEngine(
            database: db, claudeRoot: root, codexRoot: root, legacyURL: root.appendingPathComponent("missing"),
            throttle: false)
        let service = UsageLedgerService(
            database: db, engine: engine, now: { day.addingTimeInterval(86400) }, calendar: { calendar })
        let reads = await db.observationReads
        await service.refresh()
        await service.setDays(7)
        await service.setDays(90)
        #expect(service.summary.totalTokens == 100)
        #expect(service.summary.days.count == 180)
        #expect(await db.observationReads == reads)
        #expect(try await engine.pendingMode() == nil)
        #expect(!service.isLoading)
    }
    @Test func pausedArchiveStillPublishesTodayWhenAStoredTimestampArrives() async throws {
        let root = try UsageLedgerStorageTests().folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let db = UsageArchiveDatabase(url: root.appendingPathComponent("archive.sqlite"))
        let engine = UsageArchiveEngine(database: db, claudeRoot: root, codexRoot: root,
            legacyURL: root.appendingPathComponent("missing"), throttle: false)
        let calendar = UsageLedgerTests.utc
        let day = calendar.startOfDay(for: UsageLedgerTests.start)
        let clock = ReviewClock(day.addingTimeInterval(60))
        let service = UsageLedgerService(database: db, engine: engine, now: { clock.now }, calendar: { calendar })
        var tokens = 0
        service.onRemoteDailyUsage = { tokens = $0.last?.totalTokens ?? 0 }
        let record = RemoteUsageObservation(id: "event", session: "thread", agent: .claude,
            timestamp: day.addingTimeInterval(90).timeIntervalSince1970, project: "App", model: "Claude", input: 2, output: 3)
        _ = try await db.applyRemote([record], host: UUID(), now: clock.now, calendar: calendar)
        await service.pause()
        await service.tick()
        #expect(tokens == 0)
        clock.advance(by: 31)
        await service.tick()
        #expect(tokens == 5)
        #expect(service.isPaused)
    }

    private final class ReviewClock: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Date
        init(_ value: Date) { self.value = value }
        var now: Date { lock.withLock { value } }
        func advance(by seconds: TimeInterval) { lock.withLock { value = value.addingTimeInterval(seconds) } }
    }

    @Test func pausePersistsAcrossRestart() async throws {
        let root = try UsageLedgerStorageTests().folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let db = UsageArchiveDatabase(url: root.appendingPathComponent("archive.sqlite"))
        let engine = UsageArchiveEngine(
            database: db, claudeRoot: root, codexRoot: root, legacyURL: root.appendingPathComponent("missing"),
            throttle: false)
        let service = UsageLedgerService(database: db, engine: engine)
        await service.pause()
        let restarted = UsageLedgerService(database: db, engine: engine)
        await restarted.tick(startup: true)
        #expect(restarted.isPaused)
        #expect(!restarted.isLoading)
    }
}

extension UsageLedgerServiceTests {
    @Test func overlappingRangeRefreshesPublishLatestSelection() async throws {
        let root = try UsageLedgerStorageTests().folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let db = UsageArchiveDatabase(url: root.appendingPathComponent("archive.sqlite"))
        let engine = UsageArchiveEngine(
            database: db, claudeRoot: root, codexRoot: root, legacyURL: root.appendingPathComponent("missing"),
            throttle: false)
        let service = UsageLedgerService(database: db, engine: engine)
        for _ in 0..<20 {
            let old = Task { await service.setDays(90) }
            await Task.yield()
            await service.setDays(7)
            await old.value
            #expect(service.days == 7)
            #expect(service.summary.days.count == 14)
        }
    }
}

extension UsageLedgerServiceTests {
    @Test func missingOptionalLegacyImportDoesNotBlockNormalSettlement() async throws {
        let root = try UsageLedgerStorageTests().folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let db = UsageArchiveDatabase(url: root.appendingPathComponent("archive.sqlite"))
        let engine = UsageArchiveEngine(
            database: db, claudeRoot: root.appendingPathComponent("claude"),
            codexRoot: root.appendingPathComponent("codex"), legacyURL: root.appendingPathComponent("missing"),
            throttle: false)
        let service = UsageLedgerService(database: db, engine: engine)
        service.importLegacy()
        await service.waitForJob()
        #expect(service.errorMessage != nil)
        #expect(!service.isPaused)
        #expect(try await engine.pendingMode() == nil)
        service.updateNow()
        await service.waitForJob()
        #expect(service.errorMessage == nil && service.settledThrough != nil)
    }
}

extension UsageLedgerServiceTests {
    @Test func cachedReadPreferenceDefaultsOnAndPersistsAcrossRestart() async throws {
        let root = try UsageLedgerStorageTests().folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "ZackEyes-cache-test-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let db = UsageArchiveDatabase(url: root.appendingPathComponent("archive.sqlite"))
        let calendar = UsageLedgerTests.utc
        let day = calendar.startOfDay(for: UsageLedgerTests.start)
        var record = UsageLedgerStorageTests().record(100, at: day.addingTimeInterval(100))
        record.cacheRead = 900
        try await db.apply(records: [record])
        try await db.archive(day: day, calendar: calendar)
        let engine = UsageArchiveEngine(
            database: db, claudeRoot: root, codexRoot: root,
            legacyURL: root.appendingPathComponent("missing"), throttle: false)
        func service() -> UsageLedgerService {
            UsageLedgerService(
                database: db, engine: engine,
                now: { day.addingTimeInterval(86400) }, calendar: { calendar }, defaults: defaults)
        }
        let first = service()
        #expect(first.includeCacheReads)
        await first.refresh()
        #expect(first.summary.totalTokens == 1000)
        await first.setIncludeCacheReads(false)
        #expect(first.summary.totalTokens == 100)
        let restarted = service()
        #expect(!restarted.includeCacheReads)
        await restarted.refresh()
        #expect(restarted.summary.totalTokens == 100)
        await restarted.setIncludeCacheReads(true)
        #expect(restarted.summary.totalTokens == 1000)
        #expect(service().includeCacheReads)
    }
}
