import Foundation

/// Token-only evidence. Codex values are cumulative, Claude values are per message.
public struct RemoteUsageObservation: Codable, Equatable, Sendable {
    public var id: String
    public var session: String
    public var agent: RemoteAgent
    public var timestamp: Double
    public var project: String
    public var model: String
    public var input: Int
    public var output: Int
    public var cacheRead: Int
    public var cacheWrite: Int
    public var baseline: Bool?
    public var pinnedPredecessor: Bool?
    public var counterSegment: String?
    public var counterIdentity: String? = nil
    public var legacyCounterIdentity: String? = nil

    public init(id: String, session: String, agent: RemoteAgent, timestamp: Double,
                project: String, model: String, input: Int, output: Int, cacheRead: Int = 0,
                cacheWrite: Int = 0, baseline: Bool? = nil, pinnedPredecessor: Bool? = nil,
                counterSegment: String? = nil) {
        self.id = id
        self.session = session
        self.agent = agent
        self.timestamp = timestamp
        self.project = project
        self.model = model
        self.input = input
        self.output = output
        self.cacheRead = cacheRead
        self.cacheWrite = cacheWrite
        self.baseline = baseline
        self.pinnedPredecessor = pinnedPredecessor
        self.counterSegment = counterSegment
    }

    public var date: Date { Date(timeIntervalSince1970: timestamp) }
    package var counterSession: String { counterSegment.map { "\(session):\($0)" } ?? session }
    public static let batchLimit = 512
    public static let historyDays = 90
    package static let livePriorityInterval: TimeInterval = 2 * 86_400

    var isValid: Bool {
        let limit = agent == .claude ? 1_000_000_000 : 1_000_000_000_000
        return !id.isEmpty && !session.isEmpty
            && [id, session, project, model].allSatisfy {
                $0.utf8.count <= 128 && !$0.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
            }
            && (946_684_800...4_102_444_800).contains(timestamp)
            && [input, output, cacheRead, cacheWrite].allSatisfy { (0...limit).contains($0) }
            && (baseline != true || agent == .codex)
            && (pinnedPredecessor != true || baseline == true)
            && (counterSegment.map {
                agent == .codex && (1...64).contains($0.utf8.count)
                    && $0.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
            } ?? true)
            && [counterIdentity, legacyCounterIdentity].compactMap { $0 }.allSatisfy {
                agent == .codex && (1...64).contains($0.utf8.count)
                    && $0.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
            }
            && (legacyCounterIdentity.map { counterSegment != nil && $0 != id } ?? true)
    }
}
