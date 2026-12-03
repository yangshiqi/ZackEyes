import Foundation
import RemoteCore

/// Keep transcript parsing off the heartbeat loop. The sender commits each
/// bounded batch only after its frame has been written.
final class RemoteUsageMonitor: @unchecked Sendable {
    private let lock = NSLock()
    private var transfer = RemoteUsageTransfer()

    init(claudeRoot: URL, codexRoot: URL) {
        DispatchQueue(label: "zackeyes.remote.usage", qos: .utility).async { [self] in
            var scanner = RemoteUsageScanner(claudeRoot: claudeRoot, codexRoot: codexRoot)
            while true {
                let now = Date()
                let observations = scanner.scan(now: now) { recent in
                    let prepared = RemoteUsageTransfer.Prepared(observations: recent, now: now, includeHistory: false)
                    self.lock.withLock { self.transfer.offer(prepared) }
                }
                let prepared = RemoteUsageTransfer.Prepared(observations: observations, now: now)
                lock.withLock { transfer.offer(prepared) }
                Thread.sleep(forTimeInterval: 45)
            }
        }
    }

    func nextBatch() -> RemoteUsageTransfer.Batch? {
        lock.withLock { transfer.next() }
    }

    func didWrite(_ count: Int) {
        lock.withLock { transfer.didWrite(count) }
    }
}
