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
            for _ in 0..<8 { group.addTask { RemoteUsageSourceID.load(directory: directory) } }
            var result: [UUID?] = []
            for await id in group { result.append(id) }
            return result
        }
        let first = try #require(ids.compactMap { $0 }.first)
        #expect(ids.allSatisfy { $0 == first })
    }

    @Test func paginatedCounterCanRecoverItsPinnedPredecessor() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let parent = UUID().uuidString.lowercased()
        let first = """
            {"type":"session_meta","payload":{"id":"\(parent)"}}
            {"type":"event_msg","timestamp":"2023-11-14T22:13:20.001Z","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":25,"output_tokens":5}}}}
            """ + "\n"
        let next = """
            {"type":"session_meta","payload":{"id":"page","history_base":{"thread_id":"\(parent)","end_byte_offset":\(first.utf8.count)}}}
            {"type":"event_msg","timestamp":"2023-11-14T22:13:20.002Z","payload":{"type":"token_count","info":{"total_token_usage":{"input_tokens":30,"output_tokens":7}}}}
            """ + "\n"
        let inputs = [(first, root.appendingPathComponent("rollout-\(parent).jsonl")), (next, root.appendingPathComponent("page.jsonl"))]
        for (text, file) in inputs {
            try Data(text.utf8).write(to: file)
            try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: file.path)
        }
        var scanner = RemoteUsageScanner(claudeRoot: root.appendingPathComponent("none"), codexRoot: root)
        let records = scanner.scan(now: now)
        let child = try #require(records.first { $0.input == 30 })
        #expect(child.baseline == false)
        #expect(records.contains { $0.session == child.session && $0.baseline == true && $0.input == 25 })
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
