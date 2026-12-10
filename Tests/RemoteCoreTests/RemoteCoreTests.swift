import Foundation
import Testing

@testable import RemoteCore

struct RemoteCoreTests {
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    func fixture(_ state: RemoteSessionState = .working) -> RemoteSnapshot {
        RemoteSnapshot(
            observedAt: now,
            sessions: [
                RemoteSessionSnapshot(
                    id: "session", agent: .claude, state: state, cwd: "/work/Project", model: "model", tool: "Bash",
                    lastActivity: now)
            ])
    }
    @Test func accountQuotaSurvivesProtocolRoundTrip() throws {
        let input = Data("""
            {"version":1,"observed_at":"2023-11-14T22:13:20Z","sessions":[],"truncated":false,
             "claude_quota":{"observed_at":"2023-11-14T22:13:20Z",
                             "five_hour":{"used_percent":27,"resets_at":"2023-11-15T00:00:00Z"}}}
            """.utf8)
        let snapshot = try RemoteFrameCodec.decode(input)
        let encoded = try RemoteFrameCodec.encode(snapshot)
        let fields = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        #expect(fields["claude_quota"] != nil)
    }

    @Test func accountQuotaRejectsInvalidPercentAndFutureObservation() throws {
        func frame(percent: Int, observation: String) -> Data {
            Data("""
                {"version":1,"observed_at":"2023-11-14T22:13:20Z","sessions":[],"truncated":false,
                 "codex_quota":{"observed_at":"\(observation)",
                                "seven_day":{"used_percent":\(percent),"resets_at":"2023-11-16T00:00:00Z"}}}
                """.utf8)
        }
        #expect(throws: RemoteProtocolError.self) {
            try RemoteFrameCodec.decode(frame(percent: 101, observation: "2023-11-14T22:13:20Z"))
        }
        #expect(throws: RemoteProtocolError.self) {
            try RemoteFrameCodec.decode(frame(percent: 1, observation: "2023-11-15T22:13:20Z"))
        }
    }

    @Test func codexObservationCarriesPolicyAndEffortMetadata() throws {
        let r = try root()
        defer { try? FileManager.default.removeItem(at: r) }
        try write([
            ["type": "turn_context", "timestamp": stamp(-2), "payload": [
                "model": "gpt-test", "cwd": "/work/Project", "effort": "high",
                "approval_policy": "never", "sandbox_policy": ["type": "danger-full-access"]]],
            ["type": "event_msg", "timestamp": stamp(-1), "payload": ["type": "task_started"]]
        ], to: r.appendingPathComponent("codex/session.jsonl"))
        var scanner = RemoteTranscriptScanner(
            claudeRoot: r.appendingPathComponent("claude"), codexRoot: r.appendingPathComponent("codex"))
        let data = try RemoteFrameCodec.encode(scanner.snapshot(now: now))
        let json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let sessions = try #require(json["sessions"] as? [[String: Any]])
        let session = try #require(sessions.first)
        #expect(session["approval_policy"] as? String == "never")
        #expect(session["sandbox_type"] as? String == "danger-full-access")
        #expect(session["reasoning_effort"] as? String == "high")
    }

    @Test func optionalPolicyMetadataIsCompatibleAndBounded() throws {
        let old = try RemoteFrameCodec.decode(RemoteFrameCodec.encode(fixture()))
        #expect(old.sessions[0].approvalPolicy == nil)
        #expect(old.sessions[0].reasoningEffort == nil)
        var bad = fixture()
        bad.sessions[0].approvalPolicy = String(repeating: "a", count: 129)
        #expect(throws: (any Error).self) { try RemoteFrameCodec.encode(bad) }
        bad = fixture()
        bad.sessions[0].reasoningEffort = String(repeating: "a", count: 33)
        #expect(throws: (any Error).self) { try RemoteFrameCodec.encode(bad) }
    }

    @Test func latestCodexMetadataClearsStaleEffortAndReplacesPolicy() throws {
        let r = try root()
        defer { try? FileManager.default.removeItem(at: r) }
        let initial: [String: Any] = ["type": "turn_context", "timestamp": stamp(-2), "payload": [
            "model": "first", "effort": "high", "approval_policy": "never",
            "sandbox_policy": ["type": "danger-full-access"]]]
        let cases: [([String: Any], String?, String)] = [
            (["model": "first"], "high", "first"),
            (["model": "first", "effort": NSNull()], nil, "first"),
            (["model": "second"], nil, "second"),
            (["model": "second", "effort": " Medium "], "medium", "second")
        ]
        for (payload, effort, model) in cases {
            var payload = payload
            payload["approval_policy"] = "on-request"
            payload["sandbox_policy"] = ["type": "workspace-write"]
            try write([initial, ["type": "turn_context", "timestamp": stamp(-1), "payload": payload]],
                      to: r.appendingPathComponent("codex/session.jsonl"))
            var scanner = RemoteTranscriptScanner(
                claudeRoot: r.appendingPathComponent("claude"), codexRoot: r.appendingPathComponent("codex"))
            let session = try #require(scanner.snapshot(now: now).sessions.first)
            #expect(session.model == model)
            #expect(session.reasoningEffort == effort)
            #expect(session.approvalPolicy == "on-request")
            #expect(session.sandboxType == "workspace-write")
        }
    }

    @Test func omittedMiddleDoesNotClaimAnOldYoloPolicy() throws {
        let r = try root()
        defer { try? FileManager.default.removeItem(at: r) }
        let objects: [[String: Any]] = [
            ["type": "turn_context", "timestamp": stamp(-10), "payload": [
                "model": "gpt-test", "effort": "high", "approval_policy": "never",
                "sandbox_policy": ["type": "danger-full-access"]]],
            ["type": "ignored", "padding": String(repeating: "x", count: 150_000)],
            ["type": "event_msg", "timestamp": stamp(-1), "payload": ["type": "task_started"]]
        ]
        try write(objects, to: r.appendingPathComponent("codex/session.jsonl"))
        var scanner = RemoteTranscriptScanner(
            claudeRoot: r.appendingPathComponent("claude"), codexRoot: r.appendingPathComponent("codex"))
        let session = try #require(scanner.snapshot(now: now).sessions.first)
        #expect(session.model == "gpt-test")
        #expect(session.approvalPolicy == nil)
        #expect(session.sandboxType == nil)
        #expect(session.reasoningEffort == nil)
    }

    @Test func claudePermissionAndCodexSettingsRemainObservedMetadata() throws {
        let r = try root()
        defer { try? FileManager.default.removeItem(at: r) }
        try write([
            ["type": "user", "timestamp": stamp(-1), "permissionMode": "bypassPermissions",
             "message": ["content": "PRIVATE-PROMPT"]]
        ], to: r.appendingPathComponent("claude/session.jsonl"))
        try write([
            ["type": "turn_context", "timestamp": stamp(-2), "payload": ["model": "first", "effort": "high"]],
            ["type": "event_msg", "timestamp": stamp(-1), "payload": [
                "type": "thread_settings_applied", "thread_settings": ["model": "second", "reasoning_effort": "medium"]]]
        ], to: r.appendingPathComponent("codex/session.jsonl"))
        var scanner = RemoteTranscriptScanner(
            claudeRoot: r.appendingPathComponent("claude"), codexRoot: r.appendingPathComponent("codex"))
        let snapshot = try scanner.snapshot(now: now)
        #expect(snapshot.sessions.first { $0.agent == .claude }?.permissionMode == "bypassPermissions")
        #expect(snapshot.sessions.first { $0.agent == .codex }?.model == "second")
        #expect(snapshot.sessions.first { $0.agent == .codex }?.reasoningEffort == "medium")
        #expect(!String(decoding: try RemoteFrameCodec.encode(snapshot), as: UTF8.self).contains("PRIVATE-PROMPT"))
    }

    @Test func framingHandlesPartialAndMultipleSnapshots() throws {
        let first = fixture()
        let second = fixture(.idle)
        let a = try RemoteFrameCodec.encode(first)
        let b = try RemoteFrameCodec.encode(second)
        var framer = RemoteLineFramer()
        #expect(try framer.push(Data(a.prefix(10))).isEmpty)
        #expect(try framer.push(Data(a.dropFirst(10)) + b) == [first, second])
        #expect(
            try RemoteFrameCodec.decode(RemoteFrameCodec.encode(RemoteSnapshot(observedAt: now, sessions: []))).sessions
                .isEmpty)
    }

    @Test func exportsOnlyTheRecordedSessionTitles() throws {
        let r = try root()
        defer { try? FileManager.default.removeItem(at: r) }
        let claude = r.appendingPathComponent("claude")
        let codex = r.appendingPathComponent("codex/sessions")
        let index = r.appendingPathComponent("codex/session_index.jsonl")
        try write([
            ["type": "user", "timestamp": stamp(-5), "message": ["content": "PRIVATE-PROMPT"]],
            ["type": "custom-title", "sessionId": "claude-id", "customTitle": "部署验证"],
            ["type": "ai-title", "sessionId": "claude-id", "aiTitle": "Do not override the custom title"],
        ], to: claude.appendingPathComponent("claude-id.jsonl"))
        try write([
            ["type": "session_meta", "payload": ["id": "codex-id"]],
            ["type": "event_msg", "timestamp": stamp(-1), "payload": ["type": "task_started"]],
        ], to: codex.appendingPathComponent("rollout.jsonl"))
        try write([["id": "codex-id", "thread_name": "Old name"],
                   ["id": "codex-id", "thread_name": " New\u{202E} name\n "]], to: index)
        var scanner = RemoteTranscriptScanner(claudeRoot: claude, codexRoot: codex)
        let snapshot = try scanner.snapshot(now: now)
        let frame = try RemoteFrameCodec.encode(snapshot)
        let object = try #require(JSONSerialization.jsonObject(with: frame) as? [String: Any])
        let sessions = try #require(object["sessions"] as? [[String: Any]])
        #expect(sessions.first { $0["agent"] as? String == "claude" }?["title"] as? String == "部署验证")
        #expect(sessions.first { $0["agent"] as? String == "codex" }?["title"] as? String == "New name")
        #expect(!String(decoding: frame, as: UTF8.self).contains("PRIVATE-PROMPT"))
    }

    @Test(arguments: [RemoteAgent.claude, .codex])
    func observesPendingQuestionAndFailureWithoutSendingTheirContents(agent: RemoteAgent) throws {
        let root = try root()
        defer { try? FileManager.default.removeItem(at: root) }
        let claude = root.appendingPathComponent("claude")
        let codex = root.appendingPathComponent("codex")
        let file = (agent == .claude ? claude : codex).appendingPathComponent("s.jsonl")
        let question: [String: Any] = agent == .claude
            ? ["type": "assistant", "timestamp": stamp(-5), "message": ["content": [
                ["type": "tool_use", "id": "q", "name": "AskUserQuestion", "input": "PRIVATE-QUESTION"]]]]
            : ["type": "response_item", "timestamp": stamp(-5), "payload": [
                "type": "function_call", "call_id": "q", "name": "request_user_input", "arguments": "PRIVATE-QUESTION"]]
        let failed: [String: Any] = agent == .claude
            ? ["type": "assistant", "timestamp": stamp(-3), "isApiErrorMessage": true,
               "error": "rate_limit", "message": ["content": "PRIVATE-ERROR"]]
            : ["type": "event_msg", "timestamp": stamp(-3), "payload": [
                "type": "error", "codex_error_info": "usage_limit_exceeded", "message": "PRIVATE-ERROR"]]
        var scanner = RemoteTranscriptScanner(claudeRoot: claude, codexRoot: codex)
        func wireSession() throws -> [String: Any] {
            let frame = try RemoteFrameCodec.encode(scanner.snapshot(now: now))
            #expect(!String(decoding: frame, as: UTF8.self).contains("PRIVATE"))
            let json = try #require(JSONSerialization.jsonObject(with: frame) as? [String: Any])
            return try #require((json["sessions"] as? [[String: Any]])?.first)
        }
        try write([question], to: file)
        #expect(try wireSession()["waiting_since"] as? String == stamp(-5))
        try write([question, failed], to: file)
        let failure = try wireSession()
        #expect(failure["waiting_since"] == nil)
        #expect((failure["last_failure"] as? [String: Any])?["category"] as? String == "rate_limit")
        #expect((failure["last_failure"] as? [String: Any])?["occurred_at"] as? String == stamp(-3))
    }
    @Test func rejectsOversizeVersionDuplicateAndContentInjection() throws {
        var bad = fixture()
        bad.version = 2
        #expect(throws: (any Error).self) { try RemoteFrameCodec.encode(bad) }
        bad = fixture()
        bad.sessions += bad.sessions
        #expect(throws: (any Error).self) { try RemoteFrameCodec.encode(bad) }
        bad = fixture()
        bad.sessions[0].cwd = "/bad\npath"
        #expect(throws: (any Error).self) { try RemoteFrameCodec.encode(bad) }
        var framer = RemoteLineFramer()
        #expect(throws: (any Error).self) {
            try framer.push(Data(repeating: 65, count: RemoteFrameCodec.maxFrameBytes + 1))
        }
        #expect(throws: (any Error).self) { try RemoteFrameCodec.decode(Data("not-json".utf8)) }
    }
    func root() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
    func write(_ objects: [[String: Any]], to url: URL, modified: Date? = nil) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let lines = try objects.map { try JSONSerialization.data(withJSONObject: $0) }
        try lines.reduce(into: Data()) {
            $0.append($1)
            $0.append(10)
        }.write(to: url)
        try FileManager.default.setAttributes([.modificationDate: modified ?? now], ofItemAtPath: url.path)
    }
    func stamp(_ second: Double) -> String { ISO8601DateFormatter().string(from: now.addingTimeInterval(second)) }

    @Test func observesClaudeQuestionCompletionWithoutContent() throws {
        let r = try root()
        defer { try? FileManager.default.removeItem(at: r) }
        let file = r.appendingPathComponent("claude/project/session.jsonl")
        let question: [[String: Any]] = [
            [
                "type": "user", "timestamp": stamp(-20), "cwd": "/work/Project",
                "message": ["content": "PRIVATE-PROMPT"],
            ],
            [
                "type": "assistant", "timestamp": stamp(-10),
                "message": [
                    "model": "claude-test",
                    "content": [
                        [
                            "type": "tool_use", "id": "q", "name": "AskUserQuestion",
                            "input": ["questions": "PRIVATE-QUESTION"],
                        ]
                    ],
                ],
            ],
        ]
        try write(question, to: file)
        var scanner = RemoteTranscriptScanner(
            claudeRoot: r.appendingPathComponent("claude"), codexRoot: r.appendingPathComponent("codex"))
        let initial = try scanner.snapshot(now: now)
        #expect(initial.sessions.count == 1)
        #expect(initial.sessions[0].state == .waiting)
        #expect(initial.sessions[0].projectName == "Project")
        #expect(initial.sessions[0].model == "claude-test")
        let wire = String(data: try RemoteFrameCodec.encode(initial), encoding: .utf8)!
        #expect(!wire.contains("PRIVATE"))
        try write(
            question + [
                [
                    "type": "user", "timestamp": stamp(-5),
                    "message": ["content": [["type": "tool_result", "tool_use_id": "q", "content": "PRIVATE-ANSWER"]]],
                ],
                [
                    "type": "assistant", "timestamp": stamp(0),
                    "message": ["stop_reason": "end_turn", "content": "PRIVATE-REPLY"],
                ],
            ], to: file)
        let completed = try scanner.snapshot(now: now)
        #expect(completed.sessions.first?.state == .idle)
        try expectCompletion(in: completed, at: stamp(0))
    }
    @Test func codexMetadataAndRecordedTaskStates() throws {
        let r = try root()
        defer { try? FileManager.default.removeItem(at: r) }
        let file = r.appendingPathComponent("codex/2023/11/14/rollout.jsonl")
        let objects: [[String: Any]] = [
            ["type": "session_meta", "payload": ["id": "codex-id", "cwd": "/work/API"]],
            ["type": "turn_context", "payload": ["model": "gpt-test"]],
            ["type": "event_msg", "timestamp": stamp(-5), "payload": ["type": "task_started"]],
        ]
        try write(objects, to: file)
        var scanner = RemoteTranscriptScanner(
            claudeRoot: r.appendingPathComponent("claude"), codexRoot: r.appendingPathComponent("codex"))
        let initial = try scanner.snapshot(now: now)
        #expect(initial.sessions.first?.agent == .codex)
        #expect(initial.sessions.first?.id == "codex-id")
        #expect(initial.sessions.first?.state == .working)
        try write(
            objects + [
                [
                    "type": "event_msg", "timestamp": stamp(0),
                    "payload": ["type": "task_complete", "last_agent_message": "PRIVATE"],
                ]
            ], to: file)
        let completed = try scanner.snapshot(now: now)
        #expect(completed.sessions.first?.state == .idle)
        try expectCompletion(in: completed, at: stamp(0))

        for type in ["task_aborted", "task_failed", "task_complete"] {
            try write(objects + [
                ["type": "event_msg", "timestamp": stamp(0), "payload": ["type": type]]
            ], to: file)
            try expectCompletion(in: scanner.snapshot(now: now), at: nil)
        }
    }

    @Test(arguments: [true, false])
    func largeCodexMetadataIdentifiesSpawnedChildren(isChild: Bool) throws {
        let root = try root()
        defer { try? FileManager.default.removeItem(at: root) }
        let claude = root.appendingPathComponent("claude")
        let codex = root.appendingPathComponent("codex")
        var metadata: [String: Any] = ["id": "rollout-id", "instructions": String(repeating: "x", count: 80_000)]
        if isChild {
            metadata["source"] = ["subagent": ["thread_spawn": ["parent_thread_id": "parent"]]]
        }
        try write([
            ["type": "session_meta", "payload": metadata],
            ["ignored": String(repeating: "x", count: 90_000)],
            ["type": "event_msg", "timestamp": stamp(-1), "payload": [
                "type": "task_complete", "last_agent_message": "Done"]],
        ], to: codex.appendingPathComponent("file-name.jsonl"))
        var scanner = RemoteTranscriptScanner(claudeRoot: claude, codexRoot: codex)
        let session = try #require(scanner.snapshot(now: now).sessions.first)
        #expect(session.id == "rollout-id")
        #expect((session.lastCompletedAt != nil) == !isChild)
    }

    @Test(arguments: ["task_complete", "task_aborted", "turn_aborted"])
    func codexOutcomeClearsOnlyTheFailureFromThatTurn(outcome: String) throws {
        let root = try root()
        defer { try? FileManager.default.removeItem(at: root) }
        let claude = root.appendingPathComponent("claude")
        let codex = root.appendingPathComponent("codex")
        let file = codex.appendingPathComponent("session.jsonl")
        func event(_ type: String, _ second: Double, fields: [String: String] = [:]) -> [String: Any] {
            var payload = fields
            payload["type"] = type
            return ["type": "event_msg", "timestamp": stamp(second), "payload": payload]
        }
        let earlierTurn = [
            event("task_started", -9),
            event("task_failed", -8, fields: ["codex_error_info": "usage_limit_exceeded"]),
        ]
        let latestTurn = [
            event("task_started", -5),
            event("error", -4),
            event(outcome, -3, fields: outcome == "task_complete" ? ["last_agent_message": "Finished"] : [:]),
        ]
        var scanner = RemoteTranscriptScanner(claudeRoot: claude, codexRoot: codex)
        try write(latestTurn, to: file)
        let latest = try #require(scanner.snapshot(now: now).sessions.first)
        #expect(latest.lastFailure == nil)
        #expect((latest.lastCompletedAt != nil) == (outcome == "task_complete"))

        try write(earlierTurn + latestTurn, to: file)
        let combined = try #require(scanner.snapshot(now: now).sessions.first)
        #expect(combined.lastFailure?.category == .rateLimit)
        #expect(combined.lastFailure?.occurredAt == now.addingTimeInterval(-8))
    }

    @Test func claudeFinalReplySupersedesTheSameTurnsError() throws {
        let root = try root()
        defer { try? FileManager.default.removeItem(at: root) }
        let claude = root.appendingPathComponent("claude")
        let codex = root.appendingPathComponent("codex")
        try write([
            ["type": "user", "timestamp": stamp(-5), "message": ["content": "Request"]],
            ["type": "assistant", "timestamp": stamp(-4), "isApiErrorMessage": true],
            ["type": "assistant", "timestamp": stamp(-3), "message": ["stop_reason": "end_turn", "content": "Finished"]],
        ], to: claude.appendingPathComponent("session.jsonl"))
        var scanner = RemoteTranscriptScanner(claudeRoot: claude, codexRoot: codex)
        let session = try #require(scanner.snapshot(now: now).sessions.first)
        #expect(session.lastFailure == nil)
        #expect(session.lastCompletedAt == now.addingTimeInterval(-3))
    }

    private func expectCompletion(in snapshot: RemoteSnapshot, at timestamp: String?) throws {
        let frame = try RemoteFrameCodec.encode(snapshot)
        let decoded = try RemoteFrameCodec.decode(frame)
        let json = try #require(JSONSerialization.jsonObject(with: RemoteFrameCodec.encode(decoded)) as? [String: Any])
        let sessions = try #require(json["sessions"] as? [[String: Any]])
        #expect(sessions.first?["last_completed_at"] as? String == timestamp)
        #expect(!String(decoding: frame, as: UTF8.self).contains("PRIVATE"))
    }
    @Test func recencySymlinksEmptyAndUnknownAreHonest() throws {
        let r = try root()
        defer { try? FileManager.default.removeItem(at: r) }
        let claude = r.appendingPathComponent("claude")
        let codex = r.appendingPathComponent("codex")
        let old = claude.appendingPathComponent("old.jsonl")
        try write(
            [["type": "user", "timestamp": stamp(-9 * 3600), "message": ["content": "old"]]], to: old,
            modified: now.addingTimeInterval(-9 * 3600))
        let meta = codex.appendingPathComponent("meta.jsonl")
        try write([["type": "session_meta", "payload": ["id": "meta", "cwd": "/work/Unknown"]]], to: meta)
        try FileManager.default.createSymbolicLink(
            at: claude.appendingPathComponent("linked.jsonl"), withDestinationURL: meta)
        var scanner = RemoteTranscriptScanner(claudeRoot: claude, codexRoot: codex)
        let result = try scanner.snapshot(now: now)
        #expect(result.sessions.count == 1)
        #expect(result.sessions[0].state == .unknown)
        try FileManager.default.removeItem(at: meta)
        #expect(try scanner.snapshot(now: now).sessions.isEmpty)
    }
    @Test func newClaudeTurnClearsCancelledQuestionAndIgnoresSynthetic() throws {
        let r = try root()
        defer { try? FileManager.default.removeItem(at: r) }
        let file = r.appendingPathComponent("claude/session.jsonl")
        try write(
            [
                [
                    "type": "assistant", "timestamp": stamp(-10),
                    "message": ["content": [["type": "tool_use", "id": "q", "name": "AskUserQuestion"]]],
                ],
                ["type": "user", "timestamp": stamp(-5), "message": ["content": "<article>Real new task</article>"]],
                [
                    "type": "assistant", "timestamp": stamp(-1),
                    "message": ["model": "<synthetic>", "content": "Informational"],
                ],
            ], to: file)
        var scanner = RemoteTranscriptScanner(
            claudeRoot: r.appendingPathComponent("claude"), codexRoot: r.appendingPathComponent("codex"))
        let session = try #require(scanner.snapshot(now: now).sessions.first)
        #expect(session.state == .working)
        #expect(session.lastActivity == now.addingTimeInterval(-5))
        #expect(session.model == nil)
    }
    @Test func omittedMiddleCannotLeakQuestionStateIntoTail() throws {
        let r = try root()
        defer { try? FileManager.default.removeItem(at: r) }
        let file = r.appendingPathComponent("claude/session.jsonl")
        var objects: [[String: Any]] = [
            [
                "type": "assistant", "timestamp": stamp(-20), "cwd": "/work/Project",
                "message": [
                    "model": "claude-test", "content": [["type": "tool_use", "id": "old", "name": "AskUserQuestion"]],
                ],
            ]
        ]
        for _ in 0..<1500 { objects.append(["type": "progress", "padding": String(repeating: "x", count: 200)]) }
        objects.append([
            "type": "assistant", "timestamp": stamp(-1),
            "message": ["content": [["type": "tool_use", "id": "new", "name": "Bash"]]],
        ])
        try write(objects, to: file)
        var scanner = RemoteTranscriptScanner(
            claudeRoot: r.appendingPathComponent("claude"), codexRoot: r.appendingPathComponent("codex"))
        let session = try #require(scanner.snapshot(now: now).sessions.first)
        #expect(session.state == .working)
        #expect(session.model == "claude-test")
        #expect(session.projectName == "Project")
    }
    @Test func replacementWithSameSizeAndMtimeInvalidatesCache() throws {
        let r = try root()
        defer { try? FileManager.default.removeItem(at: r) }
        let file = r.appendingPathComponent("claude/session.jsonl")
        let object: [[String: Any]] = [
            ["type": "user", "timestamp": stamp(0), "cwd": "/work/First", "message": ["content": "task"]]
        ]
        try write(object, to: file)
        var scanner = RemoteTranscriptScanner(
            claudeRoot: r.appendingPathComponent("claude"), codexRoot: r.appendingPathComponent("codex"))
        #expect(try scanner.snapshot(now: now).sessions.first?.projectName == "First")
        let replacement = r.appendingPathComponent("replacement.jsonl")
        var changed = object
        changed[0]["cwd"] = "/work/Other"
        try write(changed, to: replacement)
        try FileManager.default.removeItem(at: file)
        try FileManager.default.moveItem(at: replacement, to: file)
        #expect(try scanner.snapshot(now: now).sessions.first?.projectName == "Other")
    }

}
