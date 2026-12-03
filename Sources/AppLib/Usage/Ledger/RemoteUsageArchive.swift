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
                cacheRead: sample.cacheRead, cacheWrite: sample.cacheWrite, baseline: sample.baseline)
        }
        let today = calendar.startOfDay(for: now)
        let first = calendar.date(byAdding: .day, value: -RemoteUsageObservation.historyDays, to: today) ?? today
        // Explicit Codex baselines are anchors, even years before the reporting window.
        // Dropping one can turn an old cumulative total into billable tokens on resume.
        let changed = try apply(records: records.filter {
            $0.date <= now.addingTimeInterval(300)
                && ($0.date >= first || ($0.kind == .counter && $0.baseline == true))
        })
        let dirty = try dirtyDays(calendar: calendar)
        for day in Set(dirty + changed.map { calendar.startOfDay(for: $0) }).sorted() where day >= first && day < today {
            try archive(day: day, calendar: calendar)
        }
        return !changed.isEmpty || dirty.contains { $0 >= first && $0 < today }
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
