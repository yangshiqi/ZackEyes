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

        func grew(from old: Self) -> Bool {
            device == old.device && inode == old.inode && size > old.size && modified >= old.modified
        }
    }
    private struct Entry {
        let key: FileKey
        var parser: Parser
        var records: [RemoteUsageObservation] = []
        var prior: RemoteUsageObservation?
        var offset = 0
        var skippingOversized = false
        var prefix = Data()
        var boundary = Data()
        let needsBaseline: Bool
    }
    private typealias Inheritance = (baseline: CodexUsageHistory.Baseline?, missing: Bool)
    private let roots: [(URL, RemoteAgent)]
    private var cache: [URL: Entry] = [:]
    package private(set) var bytesRead = 0
    private static let maximumRecords = 100_000

    public init(claudeRoot: URL, codexRoot: URL) {
        roots = [(claudeRoot, .claude), (codexRoot, .codex)]
    }

    public mutating func scan(
        now: Date = Date(), onRecent: (([RemoteUsageObservation]) -> Void)? = nil
    ) -> [RemoteUsageObservation] {
        bytesRead = 0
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
        let recentCutoff = now.addingTimeInterval(-RemoteUsageObservation.livePriorityInterval)
        var recentPublished = false
        for (file, agent, modified) in files.sorted(by: {
            $0.2 == $1.2 ? $0.0.path < $1.0.path : $0.2 > $1.2
        }) {
            if !recentPublished, modified < recentCutoff {
                recentPublished = true
                if !records.isEmpty { onRecent?(Array(records.values)) }
            }
            var info = stat()
            guard lstat(file.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                (1...256 * 1024 * 1024).contains(info.st_size)
            else { continue }
            let key = FileKey(modified: modified, inode: UInt64(info.st_ino), device: UInt64(info.st_dev), size: Int(info.st_size))
            func inheritance() -> Inheritance {
                guard agent == .codex, let metadata = CodexUsageHistory.metadata(inFile: file),
                    let reference = CodexUsageHistory.reference(metadata)
                else { return (nil, false) }
                if codexIndex == nil, let root = roots.first(where: { $0.1 == .codex })?.0 {
                    codexIndex = CodexUsageHistory.fileIndex(root: root)
                }
                let baseline = CodexUsageHistory.resolve(reference, files: codexIndex ?? [:])
                return (baseline, baseline == nil)
            }
            var previous = cache[file]
            let retried = previous?.needsBaseline == true ? inheritance() : nil
            if retried?.baseline != nil { previous = nil }
            let entry: Entry
            if let previous, previous.key == key {
                entry = previous
            } else {
                guard let parsed = try? Self.read(
                    file, agent: agent, key: key, cutoff: cutoff, previous: previous,
                    inheritance: { retried ?? inheritance() }, bytesRead: &bytesRead)
                else { continue }
                entry = parsed
            }
            updated[file] = entry
            var earlier = entry.prior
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
        let omitted = Set(ordered.dropFirst(Self.maximumRecords).filter { $0.agent == .codex }.map(\.counterSession))
        var retained = Array(ordered.prefix(Self.maximumRecords))
        var requiresBaseline = omitted
        for index in retained.indices.reversed() where retained[index].agent == .codex {
            if requiresBaseline.remove(retained[index].counterSession) != nil { retained[index].baseline = true }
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
        _ file: URL, agent: RemoteAgent, key: FileKey, cutoff: Date, previous: Entry?,
        inheritance: () -> Inheritance, bytesRead: inout Int
    ) throws -> Entry? {
        let descriptor = open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
            key.device == UInt64(info.st_dev), key.inode == UInt64(info.st_ino), info.st_size >= key.size
        else { return nil }

        func anchor(at offset: Int, count: Int) throws -> Data {
            guard count > 0 else { return Data() }
            try handle.seek(toOffset: UInt64(offset))
            let data = try handle.read(upToCount: count) ?? Data()
            bytesRead += data.count
            return data
        }

        var entry: Entry
        if let old = previous, agent != .codex || old.parser.hasSessionMetadata, key.grew(from: old.key),
            try anchor(at: 0, count: old.prefix.count) == old.prefix,
            try anchor(at: old.offset - old.boundary.count, count: old.boundary.count) == old.boundary {
            entry = Entry(
                key: key, parser: old.parser, records: old.records, prior: old.prior, offset: old.offset,
                skippingOversized: old.skippingOversized, prefix: old.prefix, needsBaseline: old.needsBaseline)
        } else {
            let inherited = inheritance()
            entry = Entry(key: key, parser: Parser(agent: agent, file: Self.identity(file.path),
                filename: file.deletingPathExtension().lastPathComponent, predecessor: inherited.baseline),
                prefix: try anchor(at: 0, count: min(key.size, 1024)), needsBaseline: inherited.missing)
        }

        try handle.seek(toOffset: UInt64(entry.offset))
        var buffered = Data()
        var skipping = entry.skippingOversized
        var readOffset = entry.offset
        let maxLine = 1_048_576
        while readOffset < key.size, let chunk = try handle.read(upToCount: min(key.size - readOffset, 65_536)),
            !chunk.isEmpty {
            bytesRead += chunk.count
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
                    entry.offset = readOffset + start - chunk.startIndex
                }
                guard !skipping, let record = entry.parser.consume(buffered), record.isValid else { continue }
                if let seed = entry.parser.takePredecessor(before: record), seed.isValid {
                    if seed.date >= cutoff { entry.records.append(seed) }
                    else { entry.prior = seed }
                }
                if record.date >= cutoff {
                    if entry.records.count >= 32_768 {
                        if agent == .codex {
                            entry.prior = entry.records[4095]
                            entry.prior?.baseline = true
                        }
                        entry.records.removeFirst(4096)
                    }
                    entry.records.append(record)
                } else if agent == .codex, entry.prior.map({ $0.timestamp < record.timestamp }) ?? true {
                    entry.prior = record
                }
            }
            readOffset += chunk.count
        }
        // A partial normal line is re-read once its terminator arrives. An oversized
        // line can never be parsed, so continue skipping it from the last byte seen.
        if skipping { entry.offset = readOffset }
        entry.skippingOversized = skipping
        let boundaryLength = min(entry.offset, 128)
        entry.boundary = try anchor(at: entry.offset - boundaryLength, count: boundaryLength)
        return entry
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
        var hasSessionMetadata = false
        var predecessor: CodexUsageHistory.Baseline?
        let inheritedCounter: CodexUsageHistory.Baseline?
        var counterSegment: String?
        var previous: [Int] = []
        let fractional = ISO8601DateFormatter()
        let plain = ISO8601DateFormatter()

        init(agent: RemoteAgent, file: String, filename: String, predecessor: CodexUsageHistory.Baseline?) {
            self.agent = agent
            self.file = file
            self.filename = filename
            self.predecessor = predecessor
            self.inheritedCounter = predecessor
            if let totals = predecessor?.usage {
                previous = [totals.input, totals.output, totals.cached, totals.writes]
            }
            fractional.formatOptions.insert(.withFractionalSeconds)
        }

        mutating func takePredecessor(before record: RemoteUsageObservation) -> RemoteUsageObservation? {
            guard let predecessor else { return nil }
            self.predecessor = nil
            guard predecessor.date != .distantPast else { return nil }
            let totals = predecessor.usage
            let stamp = predecessor.date.timeIntervalSince1970
            let oldKey = "baseline:\(record.session):\(stamp)"
            var seed = RemoteUsageObservation(id: RemoteUsageScanner.identity("baseline:\(record.counterSession):\(stamp)"),
                session: record.session, agent: .codex, timestamp: min(stamp, record.timestamp), project: record.project,
                model: record.model, input: totals.input, output: totals.output, cacheRead: totals.cached,
                cacheWrite: totals.writes, baseline: true, pinnedPredecessor: true, counterSegment: counterSegment)
            if counterSegment != nil { seed.legacyCounterIdentity = RemoteUsageScanner.identity(oldKey) }
            return seed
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
                hasSessionMetadata = true
                session = payload?["id"] as? String
                inherited = payload?["history_base"].map { !($0 is NSNull) } ?? false
                if inheritedCounter != nil, let reference = CodexUsageHistory.reference(payload) {
                    counterSegment = RemoteUsageScanner.identity("\(reference.fileID):\(reference.offset)")
                }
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
                guard event == "token_count", let info = payload?["info"] as? [String: Any],
                    let usage = info["total_token_usage"] as? [String: Any], !usage.isEmpty,
                    let values = CodexUsageTotals.update(usage, previous: previous)
                else { return nil }
                counts = values
                let rawSession = session ?? String(filename.suffix(36))
                id = "\(rawSession):\(timestamp):\(counts)"
                baseline = previous.isEmpty && (inherited || counts.contains { $0 > 1_000_000_000 })
                previous = counts
            }
            let fallback = agent == .codex ? String(filename.suffix(36)) : file
            let unscoped = RemoteUsageScanner.identity(id)
            let scoped = counterSegment.map { RemoteUsageScanner.identity("\(id):\($0)") }
            var record = RemoteUsageObservation(id: scoped ?? unscoped,
                session: RemoteUsageScanner.identity(session ?? fallback), agent: agent, timestamp: timestamp,
                project: project, model: model, input: counts[0], output: counts[1],
                cacheRead: counts[2], cacheWrite: counts[3], baseline: baseline, counterSegment: counterSegment)
            if agent == .codex, !inherited || scoped != nil {
                // A child can reach the inherited count again after a same-time reset.
                let repeatedSeed = inheritedCounter.map {
                    time == $0.date && counts == [$0.usage.input, $0.usage.output, $0.usage.cached, $0.usage.writes]
                } ?? false
                record.counterIdentity = repeatedSeed ? record.id : unscoped
                if scoped != nil { record.legacyCounterIdentity = unscoped }
            }
            return record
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
