import CoreFoundation
import Foundation

#if canImport(Musl)
    import Musl
#elseif os(Linux)
    import Glibc
#else
    import Darwin
#endif

/// Independent of the metadata tailer: older sessions and subagents can carry usage.
public struct RemoteUsageScanner {
    private struct FileKey: Equatable {
        let modified: Date
        let inode: UInt64
        let device: UInt64
        let size: Int
    }
    private struct Entry {
        let key: FileKey
        let records: [RemoteUsageObservation]
    }
    private let roots: [(URL, RemoteAgent)]
    private var cache: [URL: Entry] = [:]
    private static let maximumRecords = 100_000

    public init(claudeRoot: URL, codexRoot: URL) {
        roots = [(claudeRoot, .claude), (codexRoot, .codex)]
    }

    public mutating func scan(now: Date = Date()) -> [RemoteUsageObservation] {
        // Extra boundary day so the client's calendar can include all 90 completed days.
        let cutoff = now.addingTimeInterval(-Double(RemoteUsageObservation.historyDays + 2) * 86_400)
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey]
        var files: [(URL, RemoteAgent, Date)] = []
        for (root, agent) in roots {
            guard (try? root.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == false,
                let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: Array(keys))
            else { continue }
            for case let file as URL in walker {
                guard let values = try? file.resourceValues(forKeys: keys) else { continue }
                if values.isSymbolicLink == true { walker.skipDescendants(); continue }
                guard values.isRegularFile == true, file.pathExtension == "jsonl",
                    let modified = values.contentModificationDate, modified >= cutoff else { continue }
                files.append((file, agent, modified))
            }
        }
        var codexIndex: [String: URL]?
        var updated: [URL: Entry] = [:]
        var records: [String: RemoteUsageObservation] = [:]
        for (file, agent, modified) in files.sorted(by: {
            $0.2 == $1.2 ? $0.0.path < $1.0.path : $0.2 > $1.2
        }) {
            var info = stat()
            guard lstat(file.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                (1...256 * 1024 * 1024).contains(info.st_size)
            else { continue }
            let key = FileKey(modified: modified, inode: UInt64(info.st_ino), device: UInt64(info.st_dev), size: Int(info.st_size))
            let entry: Entry
            if let previous = cache[file], previous.key == key {
                entry = previous
                updated[file] = entry
            } else {
                var inherited: CodexUsageHistory.Baseline?
                var needsBaseline = false
                if agent == .codex, let metadata = CodexUsageHistory.metadata(inFile: file),
                    let reference = CodexUsageHistory.reference(metadata) {
                    if codexIndex == nil, let root = roots.first(where: { $0.1 == .codex })?.0 {
                        codexIndex = CodexUsageHistory.fileIndex(root: root)
                    }
                    inherited = CodexUsageHistory.resolve(reference, files: codexIndex ?? [:])
                    needsBaseline = inherited == nil
                }
                guard let parsed = try? Self.read(file, agent: agent, key: key, cutoff: cutoff, inherited: inherited)
                else { continue }
                entry = Entry(key: key, records: parsed)
                if !needsBaseline { updated[file] = entry }
            }
            var earlier: RemoteUsageObservation?
            for record in entry.records where record.date <= now.addingTimeInterval(300) {
                if record.date < cutoff {
                    if agent == .codex && (earlier.map { record.timestamp > $0.timestamp } ?? true) { earlier = record }
                } else {
                    Self.include(record, in: &records)
                }
            }
            if var earlier, entry.records.contains(where: { $0.date >= cutoff }) {
                earlier.baseline = true
                Self.include(earlier, in: &records)
            }
            if records.count >= Self.maximumRecords { break }
        }
        cache = updated
        let ordered = records.values.sorted {
            $0.timestamp == $1.timestamp ? $0.id < $1.id : $0.timestamp > $1.timestamp
        }
        guard ordered.count > Self.maximumRecords else { return ordered }
        let omitted = Set(ordered.dropFirst(Self.maximumRecords).filter { $0.agent == .codex }.map(\.session))
        var retained = Array(ordered.prefix(Self.maximumRecords))
        var requiresBaseline = omitted
        for index in retained.indices.reversed() where retained[index].agent == .codex {
            if requiresBaseline.remove(retained[index].session) != nil { retained[index].baseline = true }
        }
        return retained
    }

    private static func include(_ record: RemoteUsageObservation, in result: inout [String: RemoteUsageObservation]) {
        let key = "\(record.agent.rawValue):\(record.id)"
        if let old = result[key] {
            if old.timestamp > record.timestamp { return }
            if old.timestamp == record.timestamp {
                if old.baseline != record.baseline {
                    if record.baseline == false { result[key] = record; return }
                    if old.baseline == false { return }
                }
                let oldTotal = old.input + old.output + old.cacheRead + old.cacheWrite
                let total = record.input + record.output + record.cacheRead + record.cacheWrite
                if oldTotal >= total { return }
            }
        }
        result[key] = record
    }

    private static func read(
        _ file: URL, agent: RemoteAgent, key: FileKey, cutoff: Date, inherited: CodexUsageHistory.Baseline?
    ) throws -> [RemoteUsageObservation] {
        let descriptor = open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else { return [] }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
            key.device == UInt64(info.st_dev), key.inode == UInt64(info.st_ino)
        else { return [] }

        var parser = Parser(agent: agent, file: Self.identity(file.path),
                            filename: file.deletingPathExtension().lastPathComponent, predecessor: inherited)
        var result: [RemoteUsageObservation] = []
        var prior: RemoteUsageObservation?
        var buffered = Data()
        var skipping = false
        var remaining = key.size
        let maxLine = 1_048_576
        while remaining > 0, let chunk = try handle.read(upToCount: min(remaining, 65_536)), !chunk.isEmpty {
            remaining -= chunk.count
            var start = chunk.startIndex
            while start < chunk.endIndex {
                let newline = chunk[start...].firstIndex(of: 10)
                let end = newline ?? chunk.endIndex
                if !skipping && buffered.count + end - start <= maxLine {
                    buffered.append(chunk[start..<end])
                } else {
                    skipping = true
                }
                if newline == nil { break }
                defer {
                    buffered.removeAll(keepingCapacity: true)
                    skipping = false
                    start = end + 1
                }
                guard !skipping, let record = parser.consume(buffered), record.isValid else { continue }
                if let seed = parser.takePredecessor(before: record), seed.isValid {
                    if seed.date >= cutoff { result.append(seed) }
                    else { prior = seed }
                }
                if record.date >= cutoff {
                    if result.count >= 32_768 {
                        if agent == .codex {
                            prior = result[4095]
                            prior?.baseline = true
                        }
                        result.removeFirst(4096)
                    }
                    result.append(record)
                } else if agent == .codex, prior.map({ $0.timestamp < record.timestamp }) ?? true {
                    prior = record
                }
            }
        }
        if let prior, !result.isEmpty { result.append(prior) }
        return result
    }

    // Stable opaque identifier for files/messages without sending their paths or raw IDs.
    private static func identity(_ text: String) -> String {
        let hash = text.utf8.reduce(UInt64(14_695_981_039_346_656_037)) { ($0 ^ UInt64($1)) &* 1_099_511_628_211 }
        return String(hash, radix: 16)
    }

    private struct Parser {
        let agent: RemoteAgent
        let file: String
        let filename: String
        var row = 0
        var session: String?
        var model = "Unknown"
        var project = "Unknown"
        var inherited = false
        var predecessor: CodexUsageHistory.Baseline?
        var previous: [Int] = []
        let fractional = ISO8601DateFormatter()
        let plain = ISO8601DateFormatter()

        init(agent: RemoteAgent, file: String, filename: String, predecessor: CodexUsageHistory.Baseline?) {
            self.agent = agent
            self.file = file
            self.filename = filename
            self.predecessor = predecessor
            if let totals = predecessor?.usage {
                previous = [totals.input, totals.output, totals.cached, totals.writes]
            }
            fractional.formatOptions.insert(.withFractionalSeconds)
        }

        mutating func takePredecessor(before record: RemoteUsageObservation) -> RemoteUsageObservation? {
            guard let predecessor else { return nil }
            self.predecessor = nil
            guard predecessor.date < record.date, predecessor.date != .distantPast else { return nil }
            let totals = predecessor.usage
            let stamp = predecessor.date.timeIntervalSince1970
            return RemoteUsageObservation(id: RemoteUsageScanner.identity("baseline:\(record.session):\(stamp)"),
                session: record.session, agent: .codex, timestamp: stamp, project: record.project,
                model: record.model, input: totals.input, output: totals.output, cacheRead: totals.cached,
                cacheWrite: totals.writes, baseline: true)
        }

        mutating func consume(_ line: Data) -> RemoteUsageObservation? {
            row += 1
            guard let object = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else { return nil }
            let payload = object["payload"] as? [String: Any]
            let type = object["type"] as? String
            let event = payload?["type"] as? String
            let cwd = object["cwd"] as? String ?? payload?["cwd"] as? String
            if let cwd {
                let owner = cwd.range(of: "/.claude/worktrees/").map { String(cwd[..<$0.lowerBound]) } ?? cwd
                project = Self.label((owner as NSString).lastPathComponent)
            }
            if type == "session_meta" {
                session = payload?["id"] as? String
                inherited = payload?["history_base"].map { !($0 is NSNull) } ?? false
                if let value = payload?["model"] as? String { model = Self.label(value) }
            }
            if type == "turn_context" || event == "session_configured" || event == "thread_settings_applied",
                let value = ((payload?["thread_settings"] as? [String: Any]) ?? payload)?["model"] as? String {
                model = Self.label(value)
            }
            guard let rawDate = object["timestamp"] as? String,
                let time = fractional.date(from: rawDate) ?? plain.date(from: rawDate)
            else { return nil }
            let timestamp = time.timeIntervalSince1970
            var id: String
            var baseline: Bool?
            var counts: [Int]
            if agent == .claude {
                guard type == "assistant", object["isApiErrorMessage"] as? Bool != true,
                    let message = object["message"] as? [String: Any], message["model"] as? String != "<synthetic>",
                    let usage = message["usage"] as? [String: Any], usage["input_tokens"] != nil, usage["output_tokens"] != nil,
                    let values = Self.counts(usage, keys: ["input_tokens", "output_tokens", "cache_read_input_tokens", "cache_creation_input_tokens"],
                                             limit: 1_000_000_000)
                else { return nil }
                if let value = message["model"] as? String { model = Self.label(value) }
                session = object["sessionId"] as? String ?? session
                id = (message["id"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "\(file):\(row)"
                counts = values
            } else {
                let keys = ["input_tokens", "output_tokens", "cached_input_tokens", "cache_write_input_tokens"]
                guard event == "token_count", let info = payload?["info"] as? [String: Any],
                    let usage = info["total_token_usage"] as? [String: Any], !usage.isEmpty,
                    let values = Self.counts(usage, keys: keys, limit: 1_000_000_000_000, previous: previous)
                else { return nil }
                counts = values
                if !previous.isEmpty && (counts[0] < previous[0] || counts[1] < previous[1]) {
                    for index in keys.indices where usage[keys[index]] == nil { counts[index] = 0 }
                }
                let rawSession = session ?? String(filename.suffix(36))
                id = "\(rawSession):\(timestamp):\(counts)"
                baseline = previous.isEmpty && (inherited || counts.contains { $0 > 1_000_000_000 })
                previous = counts
            }
            let fallback = agent == .codex ? String(filename.suffix(36)) : file
            return RemoteUsageObservation(id: RemoteUsageScanner.identity(id),
                session: RemoteUsageScanner.identity(session ?? fallback), agent: agent, timestamp: timestamp,
                project: project, model: model, input: counts[0], output: counts[1],
                cacheRead: counts[2], cacheWrite: counts[3], baseline: baseline)
        }

        static func label(_ value: String) -> String {
            let clean = value.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }
            let label = String(String.UnicodeScalarView(clean.prefix(32)))
            return label.isEmpty ? "Unknown" : label
        }

        static func counts(_ fields: [String: Any], keys: [String], limit: Double, previous: [Int] = []) -> [Int]? {
            var result: [Int] = []
            for (offset, key) in keys.enumerated() {
                guard let raw = fields[key] else {
                    result.append(previous.isEmpty ? 0 : previous[offset])
                    continue
                }
                guard let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                    (0...limit).contains(number.doubleValue),
                    number.doubleValue == number.doubleValue.rounded(.towardZero)
                else { return nil }
                result.append(Int(number.doubleValue))
            }
            return result
        }
    }
}
