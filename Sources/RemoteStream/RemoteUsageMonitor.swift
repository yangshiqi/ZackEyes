import Foundation
import RemoteCore

/// The transcript scan can take longer than a session heartbeat. Publish bounded, repeatable
/// batches in oldest-first order so the receiver gets predecessors before cumulative counters.
final class RemoteUsageMonitor: @unchecked Sendable {
    private let lock = NSLock()
    private var updates: [RemoteUsageObservation]?
    private var records: [RemoteUsageObservation] = []
    private var offset = 0

    init(claudeRoot: URL, codexRoot: URL) {
        DispatchQueue(label: "zackeyes.remote.usage", qos: .utility).async { [self] in
            var scanner = RemoteUsageScanner(claudeRoot: claudeRoot, codexRoot: codexRoot)
            while true {
                let observations = Array(scanner.scan().reversed())
                lock.withLock { updates = observations }
                Thread.sleep(forTimeInterval: 45)
            }
        }
    }

    func nextBatch() -> [RemoteUsageObservation]? {
        lock.withLock {
            if offset >= records.count {
                guard let updates else { return nil }
                records = updates
                self.updates = nil
                offset = 0
            }
            guard offset < records.count else { return nil }
            let end = min(records.count, offset + 256)
            let batch = Array(records[offset..<end])
            offset = end
            return batch
        }
    }
}
