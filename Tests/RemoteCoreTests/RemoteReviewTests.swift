import Foundation
import Testing
@testable import RemoteCore

struct RemoteReviewTests {
    @Test func frameDefersFutureUsageAndRoundTripsFractionalBoundary() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_010.75)
        let record = RemoteUsageObservation(id: "turn", session: "thread", agent: .claude,
            timestamp: 1_700_000_310.5, project: "App", model: "Claude", input: 1, output: 2)
        let baked = RemoteSnapshot(observedAt: now, sessions: [], usage: [record])
        #expect(try RemoteFrameCodec.decode(RemoteFrameCodec.encode(baked)).usage == [record])

        var future = record
        future.timestamp += 2
        var transfer = RemoteUsageTransfer()
        transfer.offer(.init(observations: [future], now: now))
        let pending = transfer.next()
        let batch = try #require(pending)
        let heartbeat = try batch.frame(snapshot: RemoteSnapshot(observedAt: now, sessions: []), source: UUID())
        #expect(heartbeat.count == 0)
        #expect(try RemoteFrameCodec.decode(heartbeat.data).usage == nil)
        transfer.didWrite(heartbeat.count)
        let retried = transfer.next()
        let sent = try #require(retried).frame(
            snapshot: RemoteSnapshot(observedAt: now.addingTimeInterval(2), sessions: []), source: UUID())
        #expect(sent.count == 1)
    }

    @Test func invalidIdentityIsReportedAndPreserved() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent("remote-usage-id")
        try Data().write(to: file)
        #expect(RemoteUsageSourceID.load(directory: directory) == .failure(.invalidIdentity))
        #expect(try Data(contentsOf: file).isEmpty)
    }

    @Test func codexDistinguishesTransientErrorsFromSuccessfulEmptyReadings() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_010)
        let failure = Data(#"{"id":2,"error":{"code":-32603}}"#.utf8)
        let empty = Data(#"{"id":2,"result":{"rateLimits":null}}"#.utf8)
        #expect(RemoteQuotaSource.codexResult(from: failure, now: now) == nil)
        let read = RemoteQuotaSource.codexResult(from: empty, now: now)
        #expect(read != nil)
        #expect(read ?? nil == nil)
    }

    @Test func resolvesSparseParentAndResetAtPinnedOffset() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent("parent.jsonl")
        let before = """
            {"type":"session_meta","payload":{"id":"parent"}}
            {"type":"event_msg","timestamp":"2023-11-14T22:13:20Z","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":100,"output_tokens":5,"cached_input_tokens":20,"cache_write_input_tokens":0}}}}
            {"type":"event_msg","timestamp":"2023-11-14T22:13:21Z","payload":{"type":"token_count","info":{"total_token_usage":{"output_tokens":7}}}}
            """ + "\n"
        let after = """
            {"type":"event_msg","timestamp":"2023-11-14T22:13:22Z","payload":{"type":"token_count","info":{"total_token_usage":{"output_tokens":2}}}}
            """ + "\n"
        try Data((before + after).utf8).write(to: file)
        let pinned = CodexUsageHistory.resolve(.init(fileID: "parent", offset: UInt64(before.utf8.count)), files: ["parent": file])
        #expect(pinned?.usage == .init(input: 100, cached: 20, output: 7))
        let reset = CodexUsageHistory.resolve(.init(fileID: "parent", offset: UInt64((before + after).utf8.count)), files: ["parent": file])
        #expect(reset?.usage == .init(input: 0, output: 2))
    }
}
