import Foundation

public struct RemoteClaudeQuotaCache: Sendable {
    public static let maxStatusBytes = 256 * 1024
    public let url: URL

    public init(directory: URL = URL(fileURLWithPath: NSHomeDirectory() + "/.zackeyes")) {
        self.url = directory.appendingPathComponent("remote-claude-quota.json")
    }

    public func record(_ data: Data, now: Date = Date()) throws {
        guard data.count <= Self.maxStatusBytes, let quota = RemoteQuotaSource.claude(from: data, now: now) else { return }
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let encoded = try JSONEncoder().encode(quota)
        try encoded.write(to: url, options: .atomic)
    }

    public func read(now: Date = Date()) -> RemoteAccountQuota? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
            attributes[.type] as? FileAttributeType == .typeRegular,
            (attributes[.size] as? Int ?? Int.max) <= 4096,
            let handle = try? FileHandle(forReadingFrom: url)
        else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 4097), data.count <= 4096,
            let quota = try? JSONDecoder().decode(RemoteAccountQuota.self, from: data),
            let active = quota.active(at: now),
            (try? RemoteFrameCodec.validate(RemoteSnapshot(observedAt: now, sessions: [], claudeQuota: active))) != nil
        else { return nil }
        return active
    }
}

public enum RemoteClaudeQuotaSetup {
    public static let command = #""$HOME/.local/bin/zackeyes" --record-claude-quota"#

    /// Only changes an absent statusLine. The caller controls when setup runs.
    @discardableResult public static func configure(settings: URL) throws -> URL? {
        let fm = FileManager.default
        let attributes: [FileAttributeKey: Any]?
        do {
            attributes = try fm.attributesOfItem(atPath: settings.path)
        } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
            attributes = nil
        }
        let original: Data?
        if let attributes {
            if attributes[.type] as? FileAttributeType == .typeSymbolicLink { throw LinkedSettings() }
            guard attributes[.type] as? FileAttributeType == .typeRegular else {
                throw CocoaError(.fileWriteNoPermission)
            }
            original = try Data(contentsOf: settings)
        } else {
            original = nil
        }
        let root: [String: Any]
        if let original {
            guard let decoded = try JSONSerialization.jsonObject(with: original) as? [String: Any] else {
                throw CocoaError(.fileReadCorruptFile)
            }
            root = decoded
        } else {
            root = [:]
        }
        if let current = root["statusLine"] {
            if (current as? [String: Any])?["command"] as? String == command { return nil }
            throw ExistingStatusLine()
        }
        var updated = root
        updated["statusLine"] = ["type": "command", "command": command]
        let replacement = try JSONSerialization.data(withJSONObject: updated, options: [.prettyPrinted, .sortedKeys])
        try fm.createDirectory(at: settings.deletingLastPathComponent(), withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        let backup: URL?
        if let original {
            let path = settings.appendingPathExtension("backup.\(UUID().uuidString)")
            try original.write(to: path, options: .withoutOverwriting)
            guard try Data(contentsOf: settings) == original else { throw CocoaError(.fileWriteUnknown) }
            backup = path
        } else {
            try replacement.write(to: settings, options: .withoutOverwriting)
            return nil
        }
        try replacement.write(to: settings, options: .atomic)
        return backup
    }

    public struct LinkedSettings: LocalizedError {
        public var errorDescription: String? { "Claude settings.json is a symlink. Configure the statusLine in the linked file." }
    }

    public struct ExistingStatusLine: LocalizedError {
        public var errorDescription: String? { "Claude already has a statusLine. Keep it and pass its JSON input to zackeyes --record-claude-quota." }
    }
}
