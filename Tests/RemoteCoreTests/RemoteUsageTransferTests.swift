import Foundation
import Testing

@testable import RemoteCore

struct RemoteUsageTransferTests {
    let now = Date(timeIntervalSince1970: 1_700_000_000)

    @Test func liveStartsBeforeHistoryAndIncludesThePreviousCounter() throws {
        let recent = sample("recent", at: now.addingTimeInterval(-10))
        let predecessor = sample("preceding", at: now.addingTimeInterval(-30 * 86_400))
        let history = sample("history", at: now.addingTimeInterval(-60 * 86_400))
        var transfer = RemoteUsageTransfer()
        transfer.offer(.init(observations: [history, predecessor, recent], now: now))
        let liveBatch = transfer.next()
        let live = try #require(liveBatch)
        #expect(live.items.map(\.record.id) == ["recent"])
        let records = live.observations(prefix: 1)
        #expect(records.first { $0.id == "preceding" }?.baseline == true)
        let repeated = transfer.next()
        #expect(repeated?.items.map(\.record.id) == ["recent"])
        transfer.didWrite(1)
        let historical = transfer.next()
        #expect(historical?.items.map(\.record.id) == ["history", "preceding"])
    }

    @Test func fittedFrameRetainsUnsentObservationsAndCarriesTheirBaselines() throws {
        let id = UUID()
        let recent = (0..<12).map { sample("item-\($0)", at: now.addingTimeInterval(Double($0 - 100))) }
        var transfer = RemoteUsageTransfer()
        transfer.offer(.init(observations: recent, now: now))
        let batchBatch = transfer.next()
        let batch = try #require(batchBatch)
        let fixture = """
            {"version":1,"observed_at":"2023-11-14T22:13:20Z","sessions":[],"truncated":false}
            """
        let snapshot = try RemoteFrameCodec.decode(Data(fixture.utf8))
        let fitted = try batch.frame(snapshot: snapshot, source: id, limit: 940)
        #expect(fitted.count > 0 && fitted.count < batch.items.count)
        let decoded = try RemoteFrameCodec.decode(fitted.data)
        #expect(decoded.usageSource == id)
        transfer.didWrite(fitted.count)
        let remainderBatch = transfer.next()
        let remainder = try #require(remainderBatch)
        #expect(remainder.items.first?.record.id == batch.items[fitted.count].record.id)
        #expect(remainder.observations(prefix: 1).contains { $0.baseline == true })
    }

    @Test func frameCanReserveSpaceByDroppingSessionTail() throws {
        var transfer = RemoteUsageTransfer()
        transfer.offer(.init(observations: [sample("item", at: now)], now: now))
        let batchBatch = transfer.next()
        let batch = try #require(batchBatch)
        let sessions = (0..<3).map { index in
            RemoteSessionSnapshot(id: String(index), agent: .claude, state: .idle,
                                  cwd: String(repeating: "x", count: 400), lastActivity: now)
        }
        let snapshot = RemoteSnapshot(observedAt: now, sessions: sessions)
        let bare = try RemoteFrameCodec.encode(snapshot)
        let fitted = try batch.frame(snapshot: snapshot, source: UUID(), limit: bare.count)
        let decoded = try RemoteFrameCodec.decode(fitted.data)
        #expect(decoded.truncated)
        #expect(decoded.sessions.count < sessions.count)
        #expect(decoded.usage?.count == 1)
    }

    private func sample(_ id: String, at date: Date) -> RemoteUsageObservation {
        RemoteUsageObservation(id: id, session: "thread", agent: .codex,
            timestamp: date.timeIntervalSince1970, project: "fixture", model: "model",
            input: 10, output: 3, baseline: false)
    }
}
