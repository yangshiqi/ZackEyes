import Foundation

enum QuotaSource: Hashable {
    case automatic
    case local
    case host(UUID)
}

extension RemoteHostStatus {
    func quotaSnapshot(now: Date) -> UsageTracker.Snapshot {
        var snapshot = UsageTracker.Snapshot.empty
        guard phase == .connected else { return snapshot }
        if let claude = claudeQuota?.active(at: now) {
            snapshot.fiveHourUsedPct = claude.fiveHour?.usedPercent
            snapshot.fiveHourResetsAt = claude.fiveHour?.resetsAt
            snapshot.sevenDayUsedPct = claude.sevenDay?.usedPercent
            snapshot.sevenDayResetsAt = claude.sevenDay?.resetsAt
            snapshot.lastUpdated = claude.observedAt
        }
        if let codex = codexQuota?.active(at: now) {
            snapshot.codexFiveHourUsedPct = codex.fiveHour?.usedPercent
            snapshot.codexFiveHourResetsAt = codex.fiveHour?.resetsAt
            snapshot.codexSevenDayUsedPct = codex.sevenDay?.usedPercent
            snapshot.codexSevenDayResetsAt = codex.sevenDay?.resetsAt
            snapshot.codexLastUpdated = codex.observedAt
        }
        return snapshot
    }
}

extension NotchViewModel {
    func quotaSource(for local: UsageTracker.Snapshot, now: Date = Date()) -> QuotaSource {
        if isDemoActive { return .local }
        switch selectedQuotaSource {
        case .local:
            return .local
        case .host(let id) where remoteHosts.contains(where: { $0.id == id }):
            return .host(id)
        default:
            let reporting = remoteHosts.filter { $0.quotaSnapshot(now: now).hasRealData }
            if reporting.count == 1, let status = reporting.first, !local.hasClaudeData || !local.hasCodexData {
                return .host(status.id)
            }
            return .local
        }
    }

    func displayedQuota(_ local: UsageTracker.Snapshot, now: Date = Date()) -> UsageTracker.Snapshot {
        guard case .host(let id) = quotaSource(for: local, now: now) else { return local }
        return remoteHosts.first { $0.id == id }?.quotaSnapshot(now: now) ?? .empty
    }
}
