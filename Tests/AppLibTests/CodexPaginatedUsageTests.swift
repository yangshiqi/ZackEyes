import Foundation
import Testing
@testable import AppLib

@MainActor
struct CodexPaginatedUsageTests {
    let iso = ISO8601DateFormatter()
    var calendar: Calendar {
        var value = Calendar(identifier: .gregorian)
        value.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return value
    }
    func date(_ raw: String) -> Date { iso.date(from: raw)! }
    func event(at: String, input: Int, cached: Int, output: Int) -> String {
        """
        {"timestamp":"\(at)","type":"event_msg","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":\(input),"cached_input_tokens":\(cached),"output_tokens":\(output)}}}}

        """
    }
    func meta(id: String, base: String? = nil, offset: Int = 0) -> String {
        let history = base.map { ",\"history_mode\":\"paginated\",\"history_base\":{\"thread_id\":\"\($0)\",\"end_byte_offset\":\(offset),\"end_ordinal_exclusive\":3}" } ?? ""
        return "{\"type\":\"session_meta\",\"payload\":{\"id\":\"\(id)\"\(history)}}\n"
    }

    @Test func liveDifferencesCumulativeCountersAboveOneBillion() throws {
        let text = """
        {"type":"turn_context","payload":{"model":"gpt-6.1-sol"}}

        """ + event(at: "2026-10-26T15:59:00Z", input: 1_313_546_957, cached: 1_297_960_576, output: 3_229_492)
            + event(at: "2026-10-27T01:57:55Z", input: 1_313_695_658, cached: 1_298_109_056, output: 3_229_718)
        let tallies = UsageTracker.parseCodexDailyTallies(text: text, calendar: calendar, cutoff: date("2026-10-26T16:00:00Z"))
        let tally = try #require(tallies[date("2026-10-26T16:00:00Z")]?["gpt-6.1-sol"])
        #expect(tally.input == 148_701)
        #expect(tally.cacheRead == 148_480)
        #expect(tally.output == 226)
    }

    @Test func liveContinuationUsesPinnedHistoryBaseline() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let day = root.appendingPathComponent("2026/10/27")
        try FileManager.default.createDirectory(at: day, withIntermediateDirectories: true)
        let baseID = UUID().uuidString.lowercased()
        let pageID = UUID().uuidString.lowercased()
        let base = meta(id: baseID)
            + event(at: "2026-10-26T15:59:00Z", input: 1_313_546_957, cached: 1_297_960_576, output: 3_229_492)
        // A later parent append is outside the referenced snapshot and must not
        // affect the page's initial baseline.
        let append = event(at: "2026-10-27T02:30:00Z", input: 1_313_546_957, cached: 1_297_960_576, output: 3_229_492)
        try (base + append).write(to: day.appendingPathComponent("rollout-\(baseID).jsonl"), atomically: true, encoding: .utf8)
        let page = meta(id: baseID, base: baseID, offset: base.utf8.count)
            + "{\"type\":\"turn_context\",\"payload\":{\"model\":\"gpt-6.1-sol\"}}\n"
            + event(at: "2026-10-27T01:57:55Z", input: 1_313_695_658, cached: 1_298_109_056, output: 3_229_718)
        try page.write(to: day.appendingPathComponent("rollout-\(baseID)_\(pageID).jsonl"), atomically: true, encoding: .utf8)
        let scan = UsageTracker.scanCodexDailyTokens(rootDir: root, cache: [:], calendar: calendar,
                                                   now: date("2026-10-28T08:00:00Z"))
        let tally = try #require(scan.merged[date("2026-10-26T16:00:00Z")]?["gpt-6.1-sol"])
        #expect(tally.input == 148_701)
        #expect(tally.cacheRead == 148_480)
        #expect(tally.output == 226)
    }

    @Test func archiveAcceptsWideCountersAndDifferencesBeforeSumming() throws {
        let text = meta(id: UUID().uuidString)
            + event(at: "2026-10-26T15:59:00Z", input: 1_313_546_957, cached: 1_297_960_576, output: 3_229_492)
            + event(at: "2026-10-27T01:57:55Z", input: 1_313_695_658, cached: 1_298_109_056, output: 3_229_718)
        let records = UsageLedgerParser.parse(text: text, agent: .codex, sourceID: "test")
        #expect(records.filter { $0.kind == .counter }.count == 2)
        let report = UsageLedgerSummary.make(records: records, days: 1,
                                             now: date("2026-10-27T15:59:59Z"), calendar: calendar)
        #expect(report.totalTokens == 447)
        #expect(report.cacheReused == 148_480)
    }
}

extension CodexPaginatedUsageTests {
    @Test(arguments: [false, true])
    func newlyTrackedPageConfirmsPreviouslyUpgradedParent(inSameRun: Bool) async throws {
        let root = try UsageLedgerStorageTests().folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let thread = UUID().uuidString.lowercased()
        let parent = root.appendingPathComponent("rollout-\(thread).jsonl")
        let page = root.appendingPathComponent("rollout-\(UUID()).jsonl")
        let stamp = "2026-10-27T01:00:00Z"
        let end = "2026-10-27T01:00:01Z"
        let inherited = event(at: stamp, input: 10, cached: 0, output: 0)
        let base = meta(id: thread) + inherited
        try base.write(to: parent, atomically: true, encoding: .utf8)
        let reset = inSameRun ? event(at: stamp, input: 1, cached: 0, output: 0) : ""
        let resumed = meta(id: thread, base: thread, offset: base.utf8.count) + reset + inherited
            + event(at: end, input: 11, cached: 0, output: 0)
        try resumed.write(to: page, atomically: true, encoding: .utf8)
        let original = UsageArchiveDatabase(url: root.appendingPathComponent("original.sqlite"))
        let originalImporter = UsageArchiveImporter(database: original, throttle: false, codexRoot: root)
        _ = try await originalImporter.importFile(parent, agent: .codex, cutoff: nil)
        let source = UsageLedgerRecord.identity(parent.standardizedFileURL.path)
        let saved = try #require(try await original.checkpoint(source: source))
        var checkpoint = try #require(JSONSerialization.jsonObject(with: saved) as? [String: Any])
        checkpoint.removeValue(forKey: "counterProvenance")
        checkpoint["counterVersion"] = inSameRun ? 3 : 4
        let limit = date(end).addingTimeInterval(1)
        var old = try #require(try await original.records(start: date(stamp), end: limit).first)
        old.counterIdentity = nil

        let db = UsageArchiveDatabase(url: root.appendingPathComponent("archive.sqlite"))
        try await db.apply(records: [old], source: source, checkpoint: JSONSerialization.data(withJSONObject: checkpoint))
        let firstRun = UsageArchiveImporter(database: db, throttle: false, codexRoot: root)
        await firstRun.beginRun()
        #expect(try await firstRun.importFile(parent, agent: .codex, cutoff: nil, upgradeOnly: true).bytesRead == 0)
        #expect(try await db.records(start: date(stamp), end: limit).first?.counterIdentity == nil)
        let pageRun = inSameRun ? firstRun : UsageArchiveImporter(database: db, throttle: false, codexRoot: root)
        _ = try await pageRun.importFile(page, agent: .codex, cutoff: nil)
        let records = try await db.records(start: date(stamp), end: limit)
        #expect(records.contains { $0.id == old.id && $0.counterIdentity == old.id })
        #expect(UsageLedgerSummary.normalizedTokens(records).reduce(0) { $0 + $1.tokens } == (inSameRun ? 21 : 11))
        #expect(try await pageRun.importFile(page, agent: .codex, cutoff: nil).bytesRead == 0)
    }

    @Test func sharedCounterAnchorsBothPagesAndIsBilledOnce() async throws {
        let root = try UsageLedgerStorageTests().folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let parentID = UUID().uuidString.lowercased()
        let parent = root.appendingPathComponent("rollout-\(parentID).jsonl")
        let page = root.appendingPathComponent("rollout-\(UUID()).jsonl")
        let start = "2026-10-26T01:00:00Z"
        let shared = "2026-10-27T01:00:00Z"
        let end = "2026-10-28T01:00:00Z"
        let prefix = meta(id: parentID) + event(at: start, input: 10, cached: 0, output: 0)
        let copied = event(at: shared, input: 20, cached: 0, output: 0)
        try (prefix + copied + event(at: end, input: 30, cached: 0, output: 0)).write(to: parent, atomically: true, encoding: .utf8)
        try (meta(id: parentID, base: parentID, offset: prefix.utf8.count) + copied)
            .write(to: page, atomically: true, encoding: .utf8)
        let db = UsageArchiveDatabase(url: root.appendingPathComponent("archive.sqlite"))
        let importer = UsageArchiveImporter(database: db, throttle: false, codexRoot: root)
        _ = try await importer.importFile(parent, agent: .codex, cutoff: nil)
        _ = try await importer.importFile(page, agent: .codex, cutoff: nil)
        let records = try await db.records(start: date(start), end: date(end).addingTimeInterval(1))
        #expect(records.filter { $0.date == date(shared) }.count == 2)
        #expect(UsageLedgerSummary.normalizedTokens(records).reduce(0) { $0 + $1.tokens } == 30)
        let lastDay = try await db.records(start: calendar.startOfDay(for: date(end)), end: date(end).addingTimeInterval(1))
        #expect(UsageLedgerSummary.normalizedTokens(lastDay).filter { $0.date == date(end) }.map(\.tokens) == [10])
    }

    @Test(arguments: [2, 3], [true, false])
    func reimportUpgradesStoredInheritedBaselineAndKeepsSameTimeParentUsage(version: Int, importParent: Bool) async throws {
        let root = try UsageLedgerStorageTests().folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let parentID = UUID().uuidString.lowercased()
        let pageID = UUID().uuidString.lowercased()
        let parent = root.appendingPathComponent("rollout-\(parentID).jsonl")
        let page = root.appendingPathComponent("rollout-\(parentID)_\(pageID).jsonl")
        let stamp = "2026-10-27T01:00:00Z"
        let base = meta(id: parentID) + event(at: stamp, input: 10, cached: 0, output: 0)
        let resumed = meta(id: parentID, base: parentID, offset: base.utf8.count)
            + event(at: stamp, input: 1, cached: 0, output: 0)
            + event(at: stamp, input: 10, cached: 0, output: 0)
            + event(at: "2026-10-27T01:00:01Z", input: 11, cached: 0, output: 0)
        try base.write(to: parent, atomically: true, encoding: .utf8)
        try resumed.write(to: page, atomically: true, encoding: .utf8)
        let db = UsageArchiveDatabase(url: root.appendingPathComponent("archive.sqlite"))
        let importer = UsageArchiveImporter(database: db, throttle: false, codexRoot: root)
        _ = try await importer.importFile(parent, agent: .codex, cutoff: nil)
        let start = date(stamp)
        var state = UsageLedgerParser.seed(objects: [["type": "session_meta", "payload": [
            "id": parentID, "history_base": ["thread_id": parentID, "end_byte_offset": base.utf8.count],
        ]]], agent: .codex, sourceID: "fixture", inherited: .init(usage: .init(input: 10, output: 0), date: start))
        let firstRow = try #require(resumed.split(separator: "\n").dropFirst().first)
        let firstObject = try #require(JSONSerialization.jsonObject(with: Data(firstRow.utf8)) as? [String: Any])
        var saved = try #require(UsageLedgerParser.consume(objects: [firstObject], state: &state).first { $0.baseline == true })
        let upgradedSeedID = saved.id
        saved.id = try #require(saved.legacyCounterIdentity)
        saved.legacyCounterIdentity = nil
        if version == 2 {
            saved.pinnedPredecessor = nil
            saved.counterSegment = nil
        }
        let source = UsageLedgerRecord.identity(page.standardizedFileURL.path)
        let parentSource = UsageLedgerRecord.identity(parent.standardizedFileURL.path)
        let checkpoint = try #require(try await db.checkpoint(source: parentSource))
        var oldCheckpoint = try #require(JSONSerialization.jsonObject(with: checkpoint) as? [String: Any])
        oldCheckpoint["counterVersion"] = version
        oldCheckpoint.removeValue(forKey: "counterProvenance")
        let archive = UsageArchiveDatabase(url: root.appendingPathComponent("old.sqlite"))
        var oldCounter = try #require(try await db.records(start: start, end: start.addingTimeInterval(10)).first)
        oldCounter.counterIdentity = nil
        if importParent {
            try await archive.apply(records: [oldCounter], source: parentSource, checkpoint: JSONSerialization.data(withJSONObject: oldCheckpoint))
        }
        oldCheckpoint["state"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(state))
        try await archive.apply(records: [saved, oldCounter], source: source, checkpoint: JSONSerialization.data(withJSONObject: oldCheckpoint))
        let upgrade = UsageArchiveImporter(database: archive, throttle: false, codexRoot: root)
        #expect(try await upgrade.importFile(page, agent: .codex, cutoff: nil, upgradeOnly: true).bytesRead > 0)
        if importParent {
            #expect(try await upgrade.importFile(parent, agent: .codex, cutoff: nil, upgradeOnly: true).bytesRead == 0)
        }
        #expect(try await upgrade.importFile(page, agent: .codex, cutoff: nil, upgradeOnly: true).bytesRead == 0)
        #expect(try await archive.apply(records: [saved, oldCounter]).isEmpty)
        let records = try await archive.records(start: start, end: start.addingTimeInterval(10))
        #expect(!records.contains { $0.id == saved.id })
        #expect(records.first { $0.id == upgradedSeedID }?.pinnedPredecessor == true)
        #expect(UsageLedgerSummary.normalizedTokens(records).reduce(0) { $0 + $1.tokens } == (importParent ? 21 : 11))
    }

    @Test func legacyCounterCanBeCorrectedToBaselineThenConfirmed() {
        var legacy = UsageLedgerRecord(id: "counter", session: "session", agent: .codex,
                                      project: "p", model: "m", date: Date(), kind: .counter, input: 500)
        var incomplete = legacy
        incomplete.baseline = true
        #expect(incomplete.supersedes(legacy))
        legacy.baseline = false
        #expect(legacy.supersedes(incomplete))
        #expect(!incomplete.supersedes(legacy))
    }

    @Test func archiveCheckpointUpgradeRunsOnceThenReadsZero() async throws {
        let root = try UsageLedgerStorageTests().folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("source.jsonl")
        let text = meta(id: UUID().uuidString)
            + event(at: "2026-10-26T15:59:00Z", input: 1_313_546_957, cached: 1_297_960_576, output: 3_229_492)
            + event(at: "2026-10-27T01:57:55Z", input: 1_313_695_658, cached: 1_298_109_056, output: 3_229_718)
        try text.write(to: file, atomically: true, encoding: .utf8)
        let db = UsageArchiveDatabase(url: root.appendingPathComponent("archive.sqlite"))
        let importer = UsageArchiveImporter(database: db, throttle: false)
        _ = try await importer.importFile(file, agent: .codex, cutoff: nil)
        let source = UsageLedgerRecord.identity(file.standardizedFileURL.path)
        let checkpoint = try #require(try await db.checkpoint(source: source))
        var old = try #require(JSONSerialization.jsonObject(with: checkpoint) as? [String: Any])
        old.removeValue(forKey: "counterVersion")
        old["rejected"] = 1
        try await db.apply(records: [], source: source, checkpoint: JSONSerialization.data(withJSONObject: old))
        #expect(try await importer.importFile(file, agent: .codex, cutoff: nil).bytesRead > 0)
        #expect(try await importer.importFile(file, agent: .codex, cutoff: nil).bytesRead == 0)
        let records = try await db.records(start: date("2026-10-26T16:00:00Z"), end: date("2026-10-27T16:00:00Z"))
        let report = UsageLedgerSummary.make(records: records, days: 1, now: date("2026-10-27T15:59:59Z"), calendar: calendar)
        #expect(report.totalTokens == 447)
    }
}
