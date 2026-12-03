import Foundation

/// A machine-local random identity survives changes to the Mac's SSH aliases.
public enum RemoteUsageSourceID {
    public static func load(directory: URL = URL(fileURLWithPath: NSHomeDirectory() + "/.zackeyes")) -> UUID? {
        let fm = FileManager.default
        let location = directory.appendingPathComponent("remote-usage-id")
        func existing() -> UUID? {
            guard let attributes = try? fm.attributesOfItem(atPath: location.path),
                attributes[.type] as? FileAttributeType == .typeRegular,
                attributes[.size] as? Int == 36,
                let value = try? String(contentsOf: location, encoding: .utf8)
            else { return nil }
            return UUID(uuidString: value)
        }
        if let id = existing() { return id }
        let id = UUID()
        let staging = directory.appendingPathComponent(".remote-usage-id-\(id.uuidString)")
        do {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try Data(id.uuidString.utf8).write(to: staging, options: .withoutOverwriting)
            defer { try? fm.removeItem(at: staging) }
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: staging.path)
            // Link commits the complete file atomically and never replaces another writer's ID.
            try fm.linkItem(at: staging, to: location)
            return id
        } catch {
            return existing()
        }
    }
}
