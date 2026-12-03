import Foundation

/// Per-(day, agent, model) token tally. Raw counts as emitted by each agent.
public struct ModelTokenTally: Sendable, Equatable {
    public var input: Int
    public var output: Int
    public var cacheRead: Int
    public var cacheCreate: Int
    public var claudeBilling: ClaudeBillingUnits? = nil
    public var codexBilling: CodexBillingUnits? = nil
    var isPartial = false
    public init(input: Int = 0, output: Int = 0, cacheRead: Int = 0, cacheCreate: Int = 0) {
        self.input = input; self.output = output
        self.cacheRead = cacheRead; self.cacheCreate = cacheCreate
    }
}

/// One calendar day's consumption across both agents.
public struct DayUsage: Sendable, Codable, Equatable {
    public var dayStart: Date            // local startOfDay
    public var claudeTokens: Int
    public var codexTokens: Int
    public var claudeCostUSD: Double?    // nil = no priced Claude tokens that day
    public var codexCostUSD: Double?     // nil = no priced Codex tokens that day
    public var anyUnpriced: Bool         // some tokens lacked a price → combined cost is a floor (≥)
    // Token composition across both agents (display-only breakdown; does NOT change the
    // count or cost basis). Invariant: totalTokens == inputTokens + outputTokens + cacheWriteTokens.
    // cacheReadTokens (cache reuse) is deliberately excluded from the headline count but
    // surfaced here for transparency — see #167. Codex cache writes are counted only when explicitly reported.
    public var inputTokens: Int          // uncached input (Codex: input − cached)
    public var outputTokens: Int
    public var cacheWriteTokens: Int     // Explicit cache creation/write tokens
    public var cacheReadTokens: Int      // Claude cache_read + Codex cached_input
    public var totalTokens: Int { claudeTokens + codexTokens }

    public init(dayStart: Date, claudeTokens: Int = 0, codexTokens: Int = 0,
                claudeCostUSD: Double? = nil, codexCostUSD: Double? = nil, anyUnpriced: Bool = false,
                inputTokens: Int = 0, outputTokens: Int = 0,
                cacheWriteTokens: Int = 0, cacheReadTokens: Int = 0) {
        self.dayStart = dayStart; self.claudeTokens = claudeTokens; self.codexTokens = codexTokens
        self.claudeCostUSD = claudeCostUSD; self.codexCostUSD = codexCostUSD; self.anyUnpriced = anyUnpriced
        self.inputTokens = inputTokens; self.outputTokens = outputTokens
        self.cacheWriteTokens = cacheWriteTokens; self.cacheReadTokens = cacheReadTokens
    }
}

extension DayUsage {
    static func combined(local: [Self], remote: [Self]) -> [Self] {
        func sum(_ left: Double?, _ right: Double?) -> Double? {
            guard left != nil || right != nil else { return nil }
            return (left ?? 0) + (right ?? 0)
        }
        var days = Dictionary(uniqueKeysWithValues: local.map { ($0.dayStart, $0) })
        for addition in remote {
            var day = days[addition.dayStart] ?? Self(dayStart: addition.dayStart)
            day.claudeTokens += addition.claudeTokens
            day.codexTokens += addition.codexTokens
            day.claudeCostUSD = sum(day.claudeCostUSD, addition.claudeCostUSD)
            day.codexCostUSD = sum(day.codexCostUSD, addition.codexCostUSD)
            day.anyUnpriced = day.anyUnpriced || addition.anyUnpriced
            day.inputTokens += addition.inputTokens
            day.outputTokens += addition.outputTokens
            day.cacheWriteTokens += addition.cacheWriteTokens
            day.cacheReadTokens += addition.cacheReadTokens
            days[day.dayStart] = day
        }
        return Array(days.values.sorted { $0.dayStart < $1.dayStart }.suffix(7))
    }
}

extension UsageTracker {
    /// Sum `src` tallies into `dst` (per day, per model).
    nonisolated static func mergeTallies(
        _ dst: inout [Date: [String: ModelTokenTally]],
        _ src: [Date: [String: ModelTokenTally]]
    ) {
        for (day, models) in src {
            for (model, t) in models {
                var cur = dst[day]?[model] ?? ModelTokenTally()
                if cur.codexBilling != nil || t.codexBilling != nil {
                    func units(_ value: ModelTokenTally) -> CodexBillingUnits {
                        value.codexBilling ?? .estimate(CodexUsageTotals(input: value.input, cached: value.cacheRead, writes: value.cacheCreate, output: value.output), model: model, tier: nil, request: nil)
                    }
                    cur.codexBilling = units(cur) + units(t)
                }
                if cur.claudeBilling != nil || t.claudeBilling != nil {
                    cur.claudeBilling = (cur.claudeBilling ?? .legacy(cur, model: model))
                        + (t.claudeBilling ?? .legacy(t, model: model))
                }
                cur.isPartial = cur.isPartial || t.isPartial
                cur.input += t.input; cur.output += t.output
                cur.cacheRead += t.cacheRead; cur.cacheCreate += t.cacheCreate
                dst[day, default: [:]][model] = cur
            }
        }
    }

    /// Pure cost fold (nonisolated; called from `@MainActor refresh()`). Builds
    /// exactly 7 zero-filled local-day buckets ending at `now`'s local day,
    /// folds tokens and `PricingTable` cost. `*CostUSD` is nil only when EVERY model
    /// for that agent lacked a price entry; if ≥1 model was priced it holds the
    /// partial sum, and `anyUnpriced` then signals the total is a floor (≥ actual).
    nonisolated static func buildDailyUsage(
        claude: [Date: [String: ModelTokenTally]],
        codex: [Date: [String: ModelTokenTally]],
        pricing: PricingTable,
        calendar: Calendar,
        now: Date
    ) -> [DayUsage] {
        let today = calendar.startOfDay(for: now)
        let days: [Date] = (0..<7).reversed().compactMap {
            calendar.date(byAdding: .day, value: -$0, to: today)
        }
        return days.map { day in
            var u = DayUsage(dayStart: day)
            if let models = claude[day] {
                var cost = 0.0, priced = false
                for (model, t) in models {
                    u.anyUnpriced = u.anyUnpriced || t.isPartial
                    // Distinct tokens processed: uncached input + newly-cached input + output.
                    // cache_read (the same context re-read every turn) is excluded so the count
                    // isn't inflated by reuse; cost below still bills all four at their rates.
                    u.claudeTokens += t.input + t.output + t.cacheCreate
                    u.inputTokens += t.input
                    u.outputTokens += t.output
                    u.cacheWriteTokens += t.cacheCreate
                    u.cacheReadTokens += t.cacheRead
                    if let p = pricing.price(for: model) {
                        cost += (t.claudeBilling ?? .legacy(t, model: model)).cost(using: p)
                        priced = true
                    } else { u.anyUnpriced = true }
                }
                if priced { u.claudeCostUSD = cost }
            }
            if let models = codex[day] {
                var cost = 0.0, priced = false
                for (model, t) in models {
                    u.anyUnpriced = u.anyUnpriced || t.isPartial
                    // Codex's input_tokens INCLUDES cached_input (stored in cacheRead),
                    // which is cache reuse — the analogue of Claude's cache_read. Exclude
                    // it so the count is distinct tokens, same convention as Claude above.
                    let uncached = max(0, t.input - t.cacheRead - t.cacheCreate)
                    u.codexTokens += uncached + t.cacheCreate + t.output
                    u.inputTokens += uncached
                    u.outputTokens += t.output
                    u.cacheReadTokens += t.cacheRead
                    u.cacheWriteTokens += t.cacheCreate
                    if let p = pricing.price(for: model) {
                        let units = t.codexBilling ?? .estimate(CodexUsageTotals(input: t.input, cached: t.cacheRead, writes: t.cacheCreate, output: t.output), model: model, tier: nil, request: nil)
                        cost += units.cost(using: p)
                        priced = true
                    } else { u.anyUnpriced = true }
                }
                if priced { u.codexCostUSD = cost }
            }
            return u
        }
    }

    /// Parse ONE codex rollout's text into per-local-day, per-model tallies.
    /// Per-turn token deltas are derived from the **cumulative** `total_token_usage`
    /// component diffs (robust by construction — does not trust `last_token_usage`).
    /// Model is the most recent `turn_context.payload.model` seen in the file.
    nonisolated static func parseCodexDailyTallies(
        text: String, calendar: Calendar, cutoff: Date, initialBaseline: CodexUsageTotals? = nil
    ) -> [Date: [String: ModelTokenTally]] {
        let iso = ISO8601DateFormatter(); iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let isoNoFrac = ISO8601DateFormatter()
        var out: [Date: [String: ModelTokenTally]] = [:]
        var currentModel = "unknown"
        var prevInput = initialBaseline?.input ?? 0, prevCached = initialBaseline?.cached ?? 0
        var prevOutput = initialBaseline?.output ?? 0, prevWrites = initialBaseline?.writes ?? 0
        let inheritedWithoutBaseline = initialBaseline == nil
            && CodexUsageHistory.hasInheritedHistory(CodexUsageHistory.metadata(in: text))
        var serviceTier: String?
        var sawTotals = initialBaseline != nil
        var pendingJump: CodexUsageTotals?

        // Only these schema rows can alter billing state. Unicode-escaped JSON
        // keys/values fall back to decoding, preserving the permissive parser.
        let relevant = ["\"total_token_usage\"", "\"turn_context\"", "\"thread_settings_applied\"", "\"session_configured\"", #"\u"#]
            .map { Data($0.utf8) }
        CodexUsageHistory.forEachLine(in: text) { d in
            guard relevant.contains(where: { d.range(of: $0) != nil }) else { return true }
            guard let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return true }
            let type = obj["type"] as? String
            let payload = obj["payload"] as? [String: Any]

            if type == "turn_context", let m = payload?["model"] as? String {
                currentModel = m
                if payload?.keys.contains("service_tier") == true { serviceTier = payload?["service_tier"] as? String }
                return true
            }
            if type == "event_msg", let kind = payload?["type"] as? String,
               kind == "thread_settings_applied" || kind == "session_configured" {
                let settings = (payload?["thread_settings"] as? [String: Any]) ?? payload ?? [:]
                if let model = settings["model"] as? String { currentModel = model }
                serviceTier = settings["service_tier"] as? String
                return true
            }
            guard type == "event_msg",
                  (payload?["type"] as? String) == "token_count",
                  let info = payload?["info"] as? [String: Any],
                  let totals = info["total_token_usage"] as? [String: Any] else { return true }

            // Absent component → treat as unchanged (delta 0 for that component).
            // Codex may write token counts as Int OR Double in the rollout JSONL,
            // so `as? Int` alone silently misses float-encoded values (Gemini #138).
            // Parse robustly, then clamp so deltas/tally sums can't overflow (T-8).
            func tok(_ raw: Any?, _ prev: Int) -> Int {
                CodexUsageTotals.decodeCounter(raw) ?? prev
            }
            var curInput = tok(totals["input_tokens"], prevInput)
            var curCached = tok(totals["cached_input_tokens"], prevCached)
            var curOutput = tok(totals["output_tokens"], prevOutput)
            var curWrites = tok(totals["cache_write_input_tokens"], prevWrites)
            func markPartial() {
                if let raw = obj["timestamp"] as? String, let at = iso.date(from: raw) ?? isoNoFrac.date(from: raw), at >= cutoff {
                    out[calendar.startOfDay(for: at), default: [:]][currentModel, default: ModelTokenTally()].isPartial = true
                }
            }
            if let pending = pendingJump {
                let changes = [curInput - pending.input, curCached - pending.cached,
                               curOutput - pending.output, curWrites - pending.writes]
                if changes.allSatisfy({ (0...1_000_000_000).contains($0) }) {
                    // The unknown gap is not billable, but subsequent confirmed
                    // increments can resume from this absolute baseline.
                    prevInput = pending.input; prevCached = pending.cached
                    prevOutput = pending.output; prevWrites = pending.writes
                }
                pendingJump = nil
            }
            let firstInherited = !sawTotals && inheritedWithoutBaseline
            if sawTotals, curInput < prevInput || curOutput < prevOutput {
                if totals["input_tokens"] == nil { curInput = 0 }
                if totals["cached_input_tokens"] == nil { curCached = 0 }
                if totals["output_tokens"] == nil { curOutput = 0 }
                if totals["cache_write_input_tokens"] == nil { curWrites = 0 }
                prevInput = 0; prevCached = 0; prevOutput = 0; prevWrites = 0
            }
            let dInput = max(0, curInput - prevInput), dCached = max(0, curCached - prevCached)
            let dOutput = max(0, curOutput - prevOutput), dWrites = max(0, curWrites - prevWrites)
            let oversized = [dInput, dCached, dOutput, dWrites].contains { $0 > 1_000_000_000 }
            if firstInherited || (!sawTotals && oversized) {
                prevInput = curInput; prevCached = curCached; prevOutput = curOutput; prevWrites = curWrites; sawTotals = true
                markPartial()
                return true
            }
            guard !oversized else {
                pendingJump = .init(input: curInput, cached: curCached, writes: curWrites, output: curOutput)
                markPartial()
                return true
            }
            prevInput = curInput; prevCached = curCached; prevOutput = curOutput; prevWrites = curWrites; sawTotals = true

            // Drop no-op rows. cached_input_tokens is a subset of input_tokens, so
            // dCached > 0 implies dInput > 0 — the (dInput + dOutput) > 0 check never
            // discards a turn whose only growth is cached tokens.
            guard let tsString = obj["timestamp"] as? String,
                  let ts = iso.date(from: tsString) ?? isoNoFrac.date(from: tsString),
                  ts >= cutoff, (dInput + dOutput) > 0 else { return true }

            let day = calendar.startOfDay(for: ts)
            var tally = out[day]?[currentModel] ?? ModelTokenTally()
            tally.input += dInput
            tally.cacheRead += dCached
            tally.output += dOutput
            tally.cacheCreate += dWrites
            let usage = CodexUsageTotals(input: dInput, cached: dCached, writes: dWrites, output: dOutput)
            var request: CodexUsageTotals?
            if let last = info["last_token_usage"] as? [String: Any], last["input_tokens"] != nil, last["output_tokens"] != nil {
                request = CodexUsageTotals(input: tok(last["input_tokens"], 0), cached: tok(last["cached_input_tokens"], 0), writes: tok(last["cache_write_input_tokens"], 0), output: tok(last["output_tokens"], 0))
            }
            tally.codexBilling = (tally.codexBilling ?? CodexBillingUnits()) + .estimate(usage, model: currentModel, tier: serviceTier, request: request)
            out[day, default: [:]][currentModel] = tally
            return true
        }
        return out
    }
}
