import Foundation

/// Host-local settings for non-interactive SSH. Never forwarded to the Mac.
public struct RemoteAgentConfiguration: Decodable, Sendable {
    public let codexExecutable: String?
    public let codexPath: String?
    public let claudeConfigDirectory: String?

    public static func load(home: String = NSHomeDirectory()) -> Self {
        let url = URL(fileURLWithPath: home).appendingPathComponent(".zackeyes/remote.json")
        if let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
            attributes[.type] as? FileAttributeType == .typeRegular,
            (attributes[.size] as? Int ?? Int.max) <= 8192,
            let data = try? Data(contentsOf: url), data.count <= 8192,
            let parsed = try? JSONDecoder().decode(Self.self, from: data) {
            return parsed
        }
        return Self(codexExecutable: nil, codexPath: nil, claudeConfigDirectory: nil)
    }

    public func claudeDirectory(
        environment: [String: String] = ProcessInfo.processInfo.environment, home: String = NSHomeDirectory(),
        recorder: Bool = false
    ) -> URL {
        let configured = recorder ? nil : claudeConfigDirectory
        let directory = [environment["CLAUDE_CONFIG_DIR"], configured].compactMap { $0 }.first { !$0.isEmpty }
        return URL(fileURLWithPath: directory ?? home + "/.claude", isDirectory: true).standardizedFileURL
    }
}
