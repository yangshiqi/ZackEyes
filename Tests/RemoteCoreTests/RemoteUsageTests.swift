import Foundation
import Testing

@testable import RemoteCore

struct RemoteUsageTests {
    let now = Date(timeIntervalSince1970: 1_700_000_010)

    @Test func wireKeepsFractionalUsageTimesAndOmitsShortQuota() throws {
        let observation = RemoteUsageObservation(id: "one", session: "session", agent: .claude,
            timestamp: now.timeIntervalSince1970 + 0.15, project: "App", model: "model",
            input: 3, output: 8, cacheRead: 20, cacheWrite: 2)
        let quota = RemoteAccountQuota(observedAt: now.addingTimeInterval(0.1),
            fiveHour: RemoteQuotaWindow(usedPercent: 90, resetsAt: now.addingTimeInterval(0.9)))
        #expect(quota.active(at: now) == nil)
        let frame = RemoteSnapshot(observedAt: now, sessions: [], usage: [observation])
        #expect(try RemoteFrameCodec.decode(RemoteFrameCodec.encode(frame)).usage == [observation])
        #expect(try RemoteFrameCodec.decode(RemoteFrameCodec.encode(
            RemoteSnapshot(observedAt: now, sessions: []))).usage == nil)
    }

    @Test func remoteProfilesSelectIndependentCachesAndReadOnlyHonorsTheSelectedProfile() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let setup = home.appendingPathComponent(".zackeyes")
        try FileManager.default.createDirectory(at: setup, withIntermediateDirectories: true)
        try Data(#"{"claudeConfigDirectory":"/profiles/custom","codexExecutable":"/custom/bin/codex","codexPath":"/custom/bin:/usr/bin"}"#.utf8)
            .write(to: setup.appendingPathComponent("remote.json"))
        let config = RemoteAgentConfiguration.load(home: home.path)
        #expect(config.codexExecutable == "/custom/bin/codex")
        #expect(config.codexPath == "/custom/bin:/usr/bin")
        #expect(config.claudeDirectory(environment: [:], home: home.path).path == "/profiles/custom")
        #expect(config.claudeDirectory(environment: [:], home: home.path, recorder: true).path == home.path + "/.claude")
        let first = RemoteClaudeQuotaCache(directory: home.appendingPathComponent("profile-a/.zackeyes"))
        let second = RemoteClaudeQuotaCache(directory: home.appendingPathComponent("profile-b/.zackeyes"))
        let input = Data(#"{"rate_limits":{"five_hour":{"used_percentage":4,"resets_at":1700000100}}}"#.utf8)
        try first.record(input, now: now)
        #expect(first.read(now: now)?.fiveHour?.usedPercent == 4)
        #expect(second.read(now: now) == nil)
    }

    @Test func concurrentStreamStartUsesOneUsageSourceIdentity() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let ids = await withTaskGroup(of: UUID?.self) { group in
            for _ in 0..<8 { group.addTask { try? RemoteUsageSourceID.load(directory: directory).get() } }
            var result: [UUID?] = []
            for await id in group { result.append(id) }
            return result
        }
        let first = try #require(ids.compactMap { $0 }.first)
        #expect(ids.allSatisfy { $0 == first })
    }

    @Test(arguments: ["2023-11-14T22:13:20.001Z", "2023-11-14T22:13:19.001Z"])
    func paginatedCounterCanRecoverItsPinnedPredecessor(childTimestamp: String) throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let parent = UUID().uuidString.lowercased()
        let first = """
            {"type":"session_meta","payload":{"id":"\(parent)"}}
            {"type":"event_msg","timestamp":"2023-11-14T22:13:20.001Z","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":25,"output_tokens":5}}}}
            """ + "\n"
        let next = """
            {"type":"session_meta","payload":{"id":"\(parent)","history_base":{"thread_id":"\(parent)","end_byte_offset":\(first.utf8.count)}}}
            {"type":"event_msg","timestamp":"\(childTimestamp)","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":30,"output_tokens":7}}}}
            """ + "\n"
        let inputs = [(first, root.appendingPathComponent("rollout-\(parent).jsonl")), (next, root.appendingPathComponent("page.jsonl"))]
        for (text, file) in inputs {
            try Data((file.lastPathComponent == "page.jsonl" ? String(text.prefix(35)) : text).utf8).write(to: file)
            try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: file.path)
        }
        var scanner = RemoteUsageScanner(claudeRoot: root.appendingPathComponent("none"), codexRoot: root)
        #expect(scanner.scan(now: now).count == 1)
        let handle = try FileHandle(forWritingTo: root.appendingPathComponent("page.jsonl"))
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(next.dropFirst(35).utf8))
        try handle.close()
        let records = scanner.scan(now: now)
        let child = try #require(records.first { $0.input == 30 })
        #expect(child.baseline == false)
        let seed = try #require(records.first { $0.session == child.session && $0.pinnedPredecessor == true })
        let original = try #require(records.first { $0.input == 25 && $0.baseline == false })
        #expect(seed.input == 25 && seed.timestamp <= child.timestamp)
        #expect(seed.counterSegment != nil && seed.counterSegment == child.counterSegment)
        #expect(original.counterSegment == nil)
        var transfer = RemoteUsageTransfer()
        transfer.offer(.init(observations: records, now: now))
        let nextBatch = transfer.next()
        let batch = try #require(nextBatch)
        let frame = try batch.frame(snapshot: .init(observedAt: now, sessions: []), source: UUID())
        let decoded = try RemoteFrameCodec.decode(frame.data)
        #expect(decoded.usage?.contains(seed) == true)
    }

    @Test func publishesRecentFilesBeforeReadingTheHistoryFiles() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        for daysAgo in [0, 10] {
            let file = root.appendingPathComponent("fixture-\(daysAgo).jsonl")
            let date = now.addingTimeInterval(-Double(daysAgo) * 86_400)
            let stamp = ISO8601DateFormatter().string(from: date)
            let row = """
                {"type":"assistant","timestamp":"\(stamp)","message":{"id":"message-\(daysAgo)","usage":{"input_tokens":3,"output_tokens":2}}}
                """ + "\n"
            try Data(row.utf8).write(to: file)
            try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
        }
        var recent: [RemoteUsageObservation] = []
        var scanner = RemoteUsageScanner(claudeRoot: root, codexRoot: root.appendingPathComponent("none"))
        let all = scanner.scan(now: now) { recent = $0 }
        #expect(recent.map(\.date) == [now])
        #expect(all.count == 2)
    }

    @Test func retainsBothSeedsWhenDistinctOffsetsResolveToOneCounter() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let parent = UUID().uuidString.lowercased()
        let stamp = "2023-11-14T22:13:20.001Z"
        func counter(_ input: Int) -> String {
            """
            {"type":"event_msg","timestamp":"\(stamp)","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":\(input),"output_tokens":0}}}}

            """
        }
        let prefix = "{\"type\":\"session_meta\",\"payload\":{\"id\":\"\(parent)\"}}\n" + counter(10)
        let base = prefix + "{\"type\":\"metadata\"}\n"
        let inputs = [(parent, base)] + [prefix.utf8.count, base.utf8.count].enumerated().map { index, offset in
            let header = "{\"type\":\"session_meta\",\"payload\":{\"id\":\"\(parent)\",\"history_base\":{\"thread_id\":\"\(parent)\",\"end_byte_offset\":\(offset)}}}\n"
            return (UUID().uuidString, header + counter(15 + index * 2))
        }
        for (id, contents) in inputs {
            let file = root.appendingPathComponent("rollout-\(id).jsonl")
            try contents.write(to: file, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: file.path)
        }
        var scanner = RemoteUsageScanner(claudeRoot: root.appendingPathComponent("none"), codexRoot: root)
        let records = scanner.scan(now: now)
        let seeds = records.filter { $0.pinnedPredecessor == true }
        #expect(seeds.count == 2)
        #expect(Set(seeds.map(\.id)).count == 2)
        #expect(Set(seeds.compactMap(\.counterSegment)) == Set(records.filter { $0.input > 10 }.compactMap(\.counterSegment)))
    }

    @Test func growingFileResumesAtCompleteLineAndReplacementResetsTheParser() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appendingPathComponent("session.jsonl")
        let timestamp = ISO8601DateFormatter().string(from: now)
        func row(_ id: String, tokens: Int) -> String {
            """
            {"type":"assistant","timestamp":"\(timestamp)","message":{"id":"\(id)","model":"test","usage":{"input_tokens":\(tokens),"output_tokens":2}}}
            """
        }
        let usage = row("new", tokens: 8)
        let prefix = String(repeating: "{\"type\":\"unrelated\",\"content\":\"ignored\"}\n", count: 8_000)
        let original = prefix + row("saved", tokens: 4) + "\n" + String(usage.prefix(50))
        try Data(original.utf8).write(to: file)
        try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: file.path)
        var scanner = RemoteUsageScanner(claudeRoot: root, codexRoot: root.appendingPathComponent("none"))
        #expect(scanner.scan(now: now).map(\.input) == [4])
        #expect(scanner.bytesRead > 256_000)
        let handle = try FileHandle(forWritingTo: file)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data((String(usage.dropFirst(50)) + "\n").utf8))
        try handle.close()
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(1)], ofItemAtPath: file.path)
        #expect(scanner.scan(now: now).map(\.input).sorted() == [4, 8])
        #expect(scanner.bytesRead < 4_096)

        let replacement = row("replacement", tokens: 6) + "\n"
        try Data(replacement.utf8).write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(2)], ofItemAtPath: file.path)
        #expect(scanner.scan(now: now).map(\.input) == [6])
    }

    @Test func collectsMetadataFromBothAgentsAndKeepsUnfinishedLinesPrivate() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let claude = root.appendingPathComponent("claude")
        let codex = root.appendingPathComponent("codex")
        for directory in [claude, codex] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        let claudeFile = claude.appendingPathComponent("session.jsonl")
        let fixture = """
            {"type":"assistant","cwd":"/tmp/App","sessionId":"claude-session","timestamp":"2023-11-14T22:13:20.500Z","message":{"id":"message-1","model":"model","content":"private","usage":{"input_tokens":3,"output_tokens":5,"cache_read_input_tokens":40}}}
            """
        try Data((fixture + "\n" + fixture).utf8).write(to: claudeFile)
        let codexFile = codex.appendingPathComponent("run.jsonl")
        try Data(("""
            {"type":"session_meta","payload":{"id":"codex-session","cwd":"/tmp/App","history_base":{}}}
            {"type":"turn_context","payload":{"model":"codex-model"}}
            {"type":"event_msg","timestamp":"2023-11-14T22:13:20.501Z","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":22,"output_tokens":5}}}}
            {"type":"event_msg","timestamp":"2023-11-14T22:13:20.502Z","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":24,"output_tokens":7}}}}
            """ + "\n").utf8).write(to: codexFile)
        for file in [claudeFile, codexFile] {
            try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: file.path)
        }
        var scanner = RemoteUsageScanner(claudeRoot: claude, codexRoot: codex)
        let records = scanner.scan(now: now)
        #expect(records.count == 3)
        #expect(records.filter { $0.agent == .claude }.first?.cacheRead == 40)
        #expect(records.filter { $0.baseline == true }.count == 1)
        #expect(records.first?.model == "codex-model")
        let encoded = try JSONEncoder().encode(records)
        #expect(!String(decoding: encoded, as: UTF8.self).contains("private"))
        #expect(!String(decoding: encoded, as: UTF8.self).contains("/tmp/"))
        #expect(scanner.scan(now: now) == records)
    }
}
