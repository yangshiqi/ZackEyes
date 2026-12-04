import Foundation

public enum RemoteQuotaSource {
    private struct ClaudeStatus: Decodable {
        struct Limits: Decodable {
            struct Window: Decodable {
                let usedPercentage: Double?
                let resetsAt: Double?
            }
            let fiveHour: Window?
            let sevenDay: Window?
        }
        let rateLimits: Limits?
    }

    private struct CodexReply: Decodable {
        struct Result: Decodable {
            struct Limits: Decodable {
                struct Window: Decodable {
                    let usedPercent: Double?
                    let resetsAt: Double?
                    let windowDurationMins: Int?
                }
                let limitId: String?
                let limitName: String?
                let primary: Window?
                let secondary: Window?
            }
            let rateLimits: Limits?
            let rateLimitsByLimitId: [String: Limits]?
        }
        let result: Result?
    }

    static func claude(from data: Data, now: Date) -> RemoteAccountQuota? {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard let limits = (try? decoder.decode(ClaudeStatus.self, from: data))?.rateLimits else { return nil }
        return RemoteAccountQuota(
            observedAt: now,
            fiveHour: window(limits.fiveHour?.usedPercentage, limits.fiveHour?.resetsAt, now: now),
            sevenDay: window(limits.sevenDay?.usedPercentage, limits.sevenDay?.resetsAt, now: now)
        ).active(at: now)
    }

    public static func codex(from data: Data, now: Date) -> RemoteAccountQuota? {
        codexResult(from: data, now: now) ?? nil
    }

    /// Outer nil represents a failed request. Inner nil is a successful reply
    /// with no account windows, which clears readings from a previous account.
    package static func codexResult(from data: Data, now: Date) -> RemoteAccountQuota?? {
        guard let result = (try? JSONDecoder().decode(CodexReply.self, from: data))?.result else { return nil }
        guard let limits = result.rateLimitsByLimitId?["codex"] ?? result.rateLimits,
            limits.limitId == nil || limits.limitId == "codex", limits.limitName == nil
        else { return .some(nil) }
        let windows = [limits.primary, limits.secondary].compactMap { $0 }
        let fiveHour = windows.first { $0.windowDurationMins == 300 }
        let sevenDay = windows.first { $0.windowDurationMins == 10_080 }
        return .some(RemoteAccountQuota(
            observedAt: now,
            fiveHour: window(fiveHour?.usedPercent, fiveHour?.resetsAt, now: now),
            sevenDay: window(sevenDay?.usedPercent, sevenDay?.resetsAt, now: now)
        ).active(at: now))
    }

    private static func window(_ percent: Double?, _ reset: Double?, now: Date) -> RemoteQuotaWindow? {
        guard let percent, (0...100).contains(percent),
            let reset, (946_684_800...4_102_444_800).contains(reset),
            reset > now.timeIntervalSince1970
        else { return nil }
        return RemoteQuotaWindow(usedPercent: percent, resetsAt: Date(timeIntervalSince1970: reset))
    }
}
