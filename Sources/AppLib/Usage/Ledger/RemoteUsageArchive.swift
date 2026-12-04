import Foundation
import RemoteCore
import Shared

extension UsageArchiveDatabase {
    func applyRemote(_ observations: [RemoteUsageObservation], host: UUID, now: Date, calendar: Calendar) throws -> Bool {
        let records = observations.map { sample in
            UsageLedgerRecord(
                id: UsageLedgerRecord.identity("remote:\(host):\(sample.agent.rawValue):\(sample.id)"),
                session: "remote:" + UsageLedgerRecord.identity("\(host):\(sample.agent.rawValue):\(sample.session)"),
                agent: sample.agent == .claude ? .claude : .codex,
                project: sample.project, model: sample.model, date: sample.date,
                kind: sample.agent == .claude ? .tokens : .counter, input: sample.input, output: sample.output,
                cacheRead: sample.cacheRead, cacheWrite: sample.cacheWrite, baseline: sample.baseline,
                pinnedPredecessor: sample.pinnedPredecessor, counterSegment: sample.counterSegment,
                counterIdentity: sample.counterIdentity.map { UsageLedgerRecord.identity("remote:\(host):codex:\($0)") },
                legacyCounterIdentity: sample.legacyCounterIdentity.map { UsageLedgerRecord.identity("remote:\(host):codex:\($0)") })
        }
        let today = calendar.startOfDay(for: now)
        let first = calendar.date(byAdding: .day, value: -RemoteUsageObservation.historyDays, to: today) ?? today
        // Codex counters before the reporting window still anchor subsequent deltas.
        let eligible = records.filter {
            $0.date <= now.addingTimeInterval(300)
                && ($0.date >= first || $0.kind == .counter)
        }
        // A failed daily rebuild rolls back the evidence as well, so a replay
        // retries the write even when the day did not previously have an archive.
        return try !apply(records: eligible, remoteArchive: (calendar, first..<today)).isEmpty
    }

    func remoteDaily(now: Date, calendar: Calendar, pricing: PricingTable) throws -> [DayUsage] {
        let today = calendar.startOfDay(for: now)
        let start = calendar.date(byAdding: .day, value: -6, to: today) ?? today
        let evidence = try records(start: start, end: now.addingTimeInterval(0.001), remoteOnly: true)
        guard !evidence.isEmpty else { return [] }
        var claude: [Date: [String: ModelTokenTally]] = [:]
        var codex: [Date: [String: ModelTokenTally]] = [:]
        for record in UsageLedgerSummary.normalizedTokens(evidence) where record.kind == .tokens && record.date >= start {
            let day = calendar.startOfDay(for: record.date)
            if record.agent == .claude {
                var tally = claude[day, default: [:]][record.model, default: ModelTokenTally()]
                tally.input += record.input
                tally.output += record.output
                tally.cacheRead += record.cacheRead
                tally.cacheCreate += record.cacheWrite
                claude[day, default: [:]][record.model] = tally
            } else {
                var tally = codex[day, default: [:]][record.model, default: ModelTokenTally()]
                tally.input += record.input + record.cacheRead + record.cacheWrite
                tally.output += record.output
                tally.cacheRead += record.cacheRead
                tally.cacheCreate += record.cacheWrite
                codex[day, default: [:]][record.model] = tally
            }
        }
        return UsageTracker.buildDailyUsage(claude: claude, codex: codex, pricing: pricing, calendar: calendar, now: now)
    }
}
