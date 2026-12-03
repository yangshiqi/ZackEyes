import Foundation

/// Recent and historical batches alternate while both have work. A token counter
/// travels with its predecessor when that observation is outside the same frame.
package struct RemoteUsageTransfer {
    package struct Item: Sendable {
        package let record: RemoteUsageObservation
        let predecessor: RemoteUsageObservation?
    }

    package struct Prepared: Sendable {
        let recent: [Item]
        let history: [Item]?

        package init(observations: [RemoteUsageObservation], now: Date, includeHistory: Bool = true) {
            let pinned = Dictionary(grouping: observations.filter { $0.pinnedPredecessor == true }, by: \.session)
            func phase(_ record: RemoteUsageObservation) -> Int {
                if record.pinnedPredecessor == true { return 1 }
                if record.baseline != true, pinned[record.session]?.contains(where: {
                    $0.timestamp == record.timestamp && $0.input == record.input && $0.output == record.output
                        && $0.cacheRead == record.cacheRead && $0.cacheWrite == record.cacheWrite
                }) == true { return 0 }
                return 2
            }
            let chronological = observations.sorted { left, right in
                if left.timestamp != right.timestamp { return left.timestamp < right.timestamp }
                if left.agent != right.agent { return left.agent.rawValue < right.agent.rawValue }
                if left.session != right.session { return left.session < right.session }
                if left.agent == .codex {
                    if pinned[left.session] != nil {
                        let lhs = phase(left), rhs = phase(right)
                        if lhs != rhs { return lhs < rhs }
                    }
                    if left.input + left.output != right.input + right.output {
                        return left.input + left.output < right.input + right.output
                    }
                    if (left.baseline == true) != (right.baseline == true) { return left.baseline == true }
                }
                return left.id < right.id
            }
            var predecessors: [String: RemoteUsageObservation] = [:]
            let cutoff = now.timeIntervalSince1970 - RemoteUsageObservation.livePriorityInterval
            let items = chronological.map { record in
                let previous: RemoteUsageObservation?
                if record.agent == .codex {
                    previous = predecessors.updateValue(record, forKey: record.session)
                } else {
                    previous = nil
                }
                return Item(record: record, predecessor: previous)
            }
            // Send recent turns immediately on connect and when another scan is ready.
            // The rest of a busy day's records remain in the historical lane.
            recent = Array(items.reversed().prefix(768).prefix(while: { $0.record.timestamp >= cutoff }))
            history = includeHistory ? Array(items.dropLast(recent.count)) : nil
        }
    }

    package struct Batch: Sendable {
        package let items: [Item]

        package func observations(prefix count: Int) -> [RemoteUsageObservation] {
            let subset = items.prefix(count)
            var covered = Set(subset.map { "\($0.record.agent.rawValue):\($0.record.id)" })
            var context: [RemoteUsageObservation] = []
            for item in subset {
                if var predecessor = item.predecessor, covered.insert("codex:\(predecessor.id)").inserted {
                    predecessor.baseline = true
                    context.append(predecessor)
                }
            }
            return context + subset.map(\.record)
        }

        /// Fit as much evidence as possible without committing the sender's cursor.
        package func frame(
            snapshot: RemoteSnapshot, source: UUID, limit: Int = RemoteFrameCodec.maxFrameBytes
        ) throws -> (data: Data, count: Int) {
            precondition(!items.isEmpty)
            var frame = snapshot
            frame.usageSource = source
            let countEligible = items.prefix {
                RemoteFrameCodec.isUsageTimestampEligible($0.record, observedAt: snapshot.observedAt)
                    && ($0.predecessor.map { RemoteFrameCodec.isUsageTimestampEligible($0, observedAt: snapshot.observedAt) } ?? true)
            }.count
            guard countEligible > 0 else { return (try RemoteFrameCodec.encode(snapshot), 0) }
            var count = countEligible
            while true {
                frame.usage = observations(prefix: count)
                do {
                    let data = try RemoteFrameCodec.encode(frame)
                    guard data.count <= limit else { throw RemoteProtocolError.oversizedFrame }
                    return (data, count)
                } catch RemoteProtocolError.oversizedFrame {
                    if count > 1 {
                        count /= 2
                    } else if !frame.sessions.isEmpty {
                        // Leave enough room for one observation and its baseline even
                        // when the session payload already fills nearly the entire line.
                        frame.sessions.removeLast(max(1, frame.sessions.count / 8))
                        frame.truncated = true
                    } else {
                        throw RemoteProtocolError.oversizedFrame
                    }
                }
            }
        }
    }

    private enum Lane { case recent, history }
    private var offered: Prepared?
    private var pendingHistory: [Item]?
    private var recent: ArraySlice<Item> = []
    private var history: ArraySlice<Item> = []
    private var nextLane = Lane.recent
    private var inFlight: Lane?

    package init() {}

    package mutating func offer(_ value: Prepared) {
        offered = value
    }

    package mutating func next() -> Batch? {
        if let offered, inFlight == nil {
            recent = offered.recent[...]
            if let freshHistory = offered.history { pendingHistory = freshHistory }
            self.offered = nil
        }
        if history.isEmpty, let pendingHistory {
            history = pendingHistory[...]
            self.pendingHistory = nil
        }
        guard !recent.isEmpty || !history.isEmpty else { return nil }
        let lane = inFlight ?? (history.isEmpty || (!recent.isEmpty && nextLane == .recent) ? .recent : .history)
        inFlight = lane
        let items = lane == .recent ? recent : history
        return Batch(items: Array(items.prefix(RemoteUsageObservation.batchLimit / 2)))
    }

    package mutating func didWrite(_ count: Int) {
        guard let inFlight, count > 0 else { return }
        switch inFlight {
        case .recent:
            recent = recent.dropFirst(count)
            nextLane = .history
        case .history:
            history = history.dropFirst(count)
            nextLane = .recent
        }
        self.inFlight = nil
    }
}
