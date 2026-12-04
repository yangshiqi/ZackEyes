import Foundation
import Testing

@testable import RemoteCore

struct RemoteQuotaTests {
    private let now = Date(timeIntervalSince1970: 1_700_000_000)

    @Test func codexUsesWindowDurationAndAccountScope() throws {
        let data = Data("""
            {"id":2,"result":{
              "rateLimits":{"limitId":"codex","limitName":null,
                "primary":{"usedPercent":23,"windowDurationMins":10080,"resetsAt":1700000300},
                "secondary":{"usedPercent":1,"windowDurationMins":15,"resetsAt":1700000300}},
              "rateLimitsByLimitId":{"model":{"primary":{"usedPercent":88,
                "windowDurationMins":300,"resetsAt":1700000300}}}
            }}
            """.utf8)
        let quota = try #require(RemoteQuotaSource.codex(from: data, now: now))
        #expect(quota.fiveHour == nil)
        #expect(quota.sevenDay?.usedPercent == 23)
        #expect(quota.active(at: now.addingTimeInterval(300)) == nil)
        let modelOnly = Data(String(decoding: data, as: UTF8.self)
            .replacingOccurrences(of: #""limitId":"codex""#, with: #""limitId":"spark""#).utf8)
        #expect(RemoteQuotaSource.codex(from: modelOnly, now: now) == nil)
    }

    @Test func claudeCachesOnlyQuotaFields() throws {
        let home = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: home) }
        let extensionDirectory = home.appendingPathComponent(".zackeyes")
        let cache = RemoteClaudeQuotaCache(directory: extensionDirectory)
        let input = Data("""
            {"session_id":"private","rate_limits":{"five_hour":{"used_percentage":0,"resets_at":1700000001},
            "seven_day":{"used_percentage":38,"resets_at":1700000300}}}
            """.utf8)
        try cache.record(input, now: now)
        let quota = try #require(cache.read(now: now.addingTimeInterval(1)))
        #expect(quota.fiveHour == nil)
        #expect(quota.sevenDay?.usedPercent == 38)
        #expect(quota.observedAt == now)
        let saved = try Data(contentsOf: cache.url)
        #expect(!String(decoding: saved, as: UTF8.self).contains("private"))
        try cache.record(Data("{}".utf8), now: now.addingTimeInterval(2))
        #expect(cache.read(now: now)?.fiveHour?.usedPercent == 0)
    }

    @Test func claudeSetupBacksUpExistingSettingsAndPreservesStatusLine() throws {
        let directory = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("settings.json")
        let original = Data(#"{"theme":"dark","hooks":{"Stop":[]}}"#.utf8)
        try original.write(to: url)
        let backup = try #require(try RemoteClaudeQuotaSetup.configure(settings: url))
        #expect(try Data(contentsOf: backup) == original)
        let installed = try Data(contentsOf: url)
        let parsed = try #require(JSONSerialization.jsonObject(with: installed) as? [String: Any])
        #expect(parsed["theme"] as? String == "dark")
        #expect(parsed["hooks"] != nil)
        #expect(try RemoteClaudeQuotaSetup.configure(settings: url) == nil)
        #expect(try Data(contentsOf: url) == installed)

        let custom = Data(#"{"statusLine":{"type":"command","command":"my-statusline"}}"#.utf8)
        try custom.write(to: url)
        #expect(throws: (any Error).self) { try RemoteClaudeQuotaSetup.configure(settings: url) }
        #expect(try Data(contentsOf: url) == custom)
    }

    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}
