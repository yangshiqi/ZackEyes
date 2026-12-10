import Foundation

public enum RemoteAgent: String, Codable, Sendable { case claude, codex }
public enum RemoteSessionState: String, Codable, Sendable { case unknown, working, waiting, idle, error }

public enum RemoteFailureCategory: String, Codable, Hashable, Sendable {
    case rateLimit = "rate_limit"
    case authentication
    case failed

    public var label: String {
        switch self {
        case .rateLimit: return "Rate or usage limit reached"
        case .authentication: return "Authentication failed"
        case .failed: return "Turn failed"
        }
    }
}

public struct RemoteSessionFailure: Codable, Equatable, Sendable {
    public let occurredAt: Date
    public let category: RemoteFailureCategory
}

public struct RemoteSessionSnapshot: Codable, Equatable, Sendable {
    static let titleByteLimit = 240
    public var id: String
    public var agent: RemoteAgent
    public var state: RemoteSessionState
    public var title: String?
    public var cwd: String?
    public var model: String?
    public var tool: String?
    public var approvalPolicy: String?
    public var sandboxType: String?
    public var permissionMode: String?
    public var reasoningEffort: String?
    public var lastActivity: Date
    public var lastCompletedAt: Date?
    public var waitingSince: Date?
    public var lastFailure: RemoteSessionFailure?
    public init(
        id: String, agent: RemoteAgent, state: RemoteSessionState, cwd: String? = nil,
        model: String? = nil, tool: String? = nil, lastActivity: Date,
        approvalPolicy: String? = nil, sandboxType: String? = nil, permissionMode: String? = nil,
        reasoningEffort: String? = nil, lastCompletedAt: Date? = nil, title: String? = nil
    ) {
        self.id = id
        self.agent = agent
        self.state = state
        self.title = title
        self.cwd = cwd
        self.model = model
        self.tool = tool
        self.approvalPolicy = approvalPolicy
        self.sandboxType = sandboxType
        self.permissionMode = permissionMode
        self.reasoningEffort = reasoningEffort
        self.lastActivity = lastActivity
        self.lastCompletedAt = lastCompletedAt
    }
    public var projectName: String {
        guard let cwd, !cwd.isEmpty else { return "Unknown" }
        let owner = cwd.range(of: "/.claude/worktrees/").map { String(cwd[..<$0.lowerBound]) } ?? cwd
        let name = (owner as NSString).lastPathComponent
        return name.isEmpty || name == "/" ? "Unknown" : name
    }
}
public struct RemoteQuotaWindow: Codable, Equatable, Sendable {
    public let usedPercent: Double
    public let resetsAt: Date

    public init(usedPercent: Double, resetsAt: Date) {
        self.usedPercent = usedPercent
        self.resetsAt = resetsAt
    }
}

public struct RemoteAccountQuota: Codable, Equatable, Sendable {
    public let observedAt: Date
    public let fiveHour: RemoteQuotaWindow?
    public let sevenDay: RemoteQuotaWindow?

    public init(observedAt: Date, fiveHour: RemoteQuotaWindow? = nil, sevenDay: RemoteQuotaWindow? = nil) {
        self.observedAt = observedAt
        self.fiveHour = fiveHour
        self.sevenDay = sevenDay
    }

    public func active(at now: Date) -> Self? {
        let fiveHour = fiveHour.flatMap { $0.resetsAt > now && $0.resetsAt.timeIntervalSince1970.rounded(.down)
                > observedAt.timeIntervalSince1970.rounded(.down) ? $0 : nil }
        let sevenDay = sevenDay.flatMap { $0.resetsAt > now && $0.resetsAt.timeIntervalSince1970.rounded(.down)
                > observedAt.timeIntervalSince1970.rounded(.down) ? $0 : nil }
        guard fiveHour != nil || sevenDay != nil else { return nil }
        return Self(observedAt: observedAt, fiveHour: fiveHour, sevenDay: sevenDay)
    }
}

public struct RemoteSnapshot: Codable, Equatable, Sendable {
    public var version: Int
    public var observedAt: Date
    public var sessions: [RemoteSessionSnapshot]
    public var truncated: Bool
    public var claudeQuota: RemoteAccountQuota?
    public var codexQuota: RemoteAccountQuota?
    public var usage: [RemoteUsageObservation]?
    public var usageSource: UUID?
    public var usageIssue: RemoteUsageSourceID.Issue?
    public init(
        version: Int = 1, observedAt: Date, sessions: [RemoteSessionSnapshot], truncated: Bool = false,
        claudeQuota: RemoteAccountQuota? = nil, codexQuota: RemoteAccountQuota? = nil
    ) {
        self.init(version: version, observedAt: observedAt, sessions: sessions, truncated: truncated,
                  claudeQuota: claudeQuota, codexQuota: codexQuota, usage: nil)
    }

    public init(
        version: Int = 1, observedAt: Date, sessions: [RemoteSessionSnapshot], truncated: Bool = false,
        claudeQuota: RemoteAccountQuota? = nil, codexQuota: RemoteAccountQuota? = nil,
        usage: [RemoteUsageObservation]?, usageSource: UUID? = nil
    ) {
        self.version = version
        self.observedAt = observedAt
        self.sessions = sessions
        self.truncated = truncated
        self.claudeQuota = claudeQuota
        self.codexQuota = codexQuota
        self.usage = usage
        self.usageSource = usageSource
    }
}
public enum RemoteProtocolError: Error, LocalizedError, Sendable {
    case invalidFrame, oversizedFrame, unsupportedVersion
    public var errorDescription: String? {
        switch self {
        case .invalidFrame: return "The remote returned invalid session data."
        case .oversizedFrame: return "The remote session frame exceeds the size limit."
        case .unsupportedVersion: return "The remote stream version is unsupported."
        }
    }
}
public enum RemoteFrameCodec {
    public static let maxFrameBytes = 1_048_576
    public static let maxSessions = 256
    public static func encode(_ snapshot: RemoteSnapshot) throws -> Data {
        try validate(snapshot)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.keyEncodingStrategy = .convertToSnakeCase
        var data = try encoder.encode(snapshot)
        data.append(10)
        guard data.count <= maxFrameBytes else { throw RemoteProtocolError.oversizedFrame }
        return data
    }
    public static func decode(_ data: Data) throws -> RemoteSnapshot {
        guard data.count <= maxFrameBytes else { throw RemoteProtocolError.oversizedFrame }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let snapshot: RemoteSnapshot
        do { snapshot = try decoder.decode(RemoteSnapshot.self, from: data) } catch {
            throw RemoteProtocolError.invalidFrame
        }
        try validate(snapshot)
        return snapshot
    }
    public static func validate(_ snapshot: RemoteSnapshot) throws {
        guard snapshot.version == 1 else { throw RemoteProtocolError.unsupportedVersion }
        guard snapshot.sessions.count <= maxSessions, validDate(snapshot.observedAt) else {
            throw RemoteProtocolError.invalidFrame
        }
        if let usage = snapshot.usage {
            guard usage.count <= RemoteUsageObservation.batchLimit,
                usage.allSatisfy({ $0.isValid && isUsageTimestampEligible($0, observedAt: snapshot.observedAt) })
            else { throw RemoteProtocolError.invalidFrame }
        }
        for quota in [snapshot.claudeQuota, snapshot.codexQuota].compactMap({ $0 }) {
            guard validDate(quota.observedAt), quota.observedAt <= snapshot.observedAt.addingTimeInterval(300),
                quota.fiveHour != nil || quota.sevenDay != nil
            else { throw RemoteProtocolError.invalidFrame }
            for window in [quota.fiveHour, quota.sevenDay].compactMap({ $0 }) {
                guard (0...100).contains(window.usedPercent), validDate(window.resetsAt),
                    window.resetsAt.timeIntervalSince1970.rounded(.down) > quota.observedAt.timeIntervalSince1970.rounded(.down)
                else { throw RemoteProtocolError.invalidFrame }
            }
        }
        var identities = Set<String>()
        for session in snapshot.sessions {
            guard !session.id.isEmpty, validString(session.id, bytes: 128), validString(session.cwd, bytes: 2048),
                validString(session.title, bytes: RemoteSessionSnapshot.titleByteLimit),
                session.title?.unicodeScalars.contains(where: { $0.properties.generalCategory == .format }) != true,
                validString(session.model, bytes: 128), validString(session.tool, bytes: 128),
                validString(session.approvalPolicy, bytes: 128), validString(session.sandboxType, bytes: 128),
                validString(session.permissionMode, bytes: 128), validString(session.reasoningEffort, bytes: 32),
                validDate(session.lastActivity),
                session.lastActivity <= snapshot.observedAt.addingTimeInterval(300),
                identities.insert("\(session.agent.rawValue):\(session.id)").inserted
            else { throw RemoteProtocolError.invalidFrame }
            if session.waitingSince != nil, session.state != .waiting {
                throw RemoteProtocolError.invalidFrame
            }
            for event in [session.lastCompletedAt, session.waitingSince, session.lastFailure?.occurredAt].compactMap({ $0 }) {
                guard validDate(event), event <= session.lastActivity
                else { throw RemoteProtocolError.invalidFrame }
            }
        }
    }
    static func isUsageTimestampEligible(_ observation: RemoteUsageObservation, observedAt: Date) -> Bool {
        observation.timestamp.rounded(.down) <= observedAt.timeIntervalSince1970.rounded(.down) + 300
    }

    private static func validDate(_ value: Date) -> Bool {
        value.timeIntervalSince1970.isFinite && (946_684_800...4_102_444_800).contains(value.timeIntervalSince1970)
    }
    private static func validString(_ value: String?, bytes: Int) -> Bool {
        guard let value else { return true }
        return value.utf8.count <= bytes
            && !value.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }
}
/// Feed bounded pipe chunks. Incomplete lines never grow without a limit.
public struct RemoteLineFramer: Sendable {
    private var buffer = Data()
    public init() {}
    public mutating func push(_ data: Data) throws -> [RemoteSnapshot] {
        guard data.count <= RemoteFrameCodec.maxFrameBytes else { throw RemoteProtocolError.oversizedFrame }
        buffer.append(data)
        var snapshots: [RemoteSnapshot] = []
        while let newline = buffer.firstIndex(of: 10) {
            let count = buffer.distance(from: buffer.startIndex, to: newline)
            guard count + 1 <= RemoteFrameCodec.maxFrameBytes else { throw RemoteProtocolError.oversizedFrame }
            let frame = Data(buffer.prefix(count))
            buffer.removeFirst(count + 1)
            snapshots.append(try RemoteFrameCodec.decode(frame))
        }
        guard buffer.count < RemoteFrameCodec.maxFrameBytes else { throw RemoteProtocolError.oversizedFrame }
        return snapshots
    }
    public func finish() throws {
        if !buffer.isEmpty { throw RemoteProtocolError.invalidFrame }
    }
}
