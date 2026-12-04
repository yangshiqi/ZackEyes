import CoreFoundation
import Foundation

#if canImport(Musl)
    import Musl
#elseif os(Linux)
    import Glibc
#else
    import Darwin
#endif

/// Resolves count-only predecessors of paginated rollouts. No source text,
/// filesystem path or raw thread identity is persisted by callers.
package enum CodexUsageHistory {
    package struct Reference: Hashable, Sendable {
        package let fileID: String
        package let offset: UInt64

        package init(fileID: String, offset: UInt64) {
            self.fileID = fileID
            self.offset = offset
        }
    }
    package struct Baseline: Sendable {
        package let usage: CodexUsageTotals
        package let date: Date

        package init(usage: CodexUsageTotals, date: Date) {
            self.usage = usage
            self.date = date
        }
    }

    /// Byte boundaries are located by libc rather than Swift Collection.split:
    /// debug builds must not walk multi-GB windows one grapheme/byte at a time.
    /// The callback returns false when the requested header has been found.
    package static func forEachLine(in text: String, maxBytes: Int = .max, maxLines: Int = .max,
                            _ body: (Data) -> Bool) {
        var contiguous = text
        contiguous.withUTF8 { bytes in
            guard let base = bytes.baseAddress else { return }
            let count = min(bytes.count, maxBytes)
            var offset = 0, lines = 0
            while offset < count, lines < maxLines {
                let start = offset
                let end = memchr(base.advanced(by: start), 10, count - start)
                    .map { UnsafeRawPointer(base).distance(to: UnsafeRawPointer($0)) } ?? count
                offset = end + 1
                if end == start { continue }
                lines += 1
                #if os(macOS)
                    let keepGoing = autoreleasepool {
                        body(Data(bytes: base.advanced(by: start), count: end - start))
                    }
                #else
                    let keepGoing = body(Data(bytes: base.advanced(by: start), count: end - start))
                #endif
                if !keepGoing { break }
            }
        }
    }

    package static func metadata(in text: String) -> [String: Any]? {
        var metadata: [String: Any]?
        forEachLine(in: text, maxBytes: 1_048_576, maxLines: 32) { line in
            guard let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  object["type"] as? String == "session_meta" else { return true }
            metadata = object["payload"] as? [String: Any]
            return false
        }
        return metadata
    }
    package static func hasInheritedHistory(_ metadata: [String: Any]?) -> Bool {
        guard let value = metadata?["history_base"] else { return false }
        return !(value is NSNull)
    }
    package static func reference(_ metadata: [String: Any]?) -> Reference? {
        guard let base = metadata?["history_base"] as? [String: Any],
              let rawID = base["thread_id"] as? String, let id = UUID(uuidString: rawID),
              let number = base["end_byte_offset"] as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue.isFinite, number.doubleValue >= 0,
              number.doubleValue <= Double(Int64.max / 2),
              number.doubleValue.rounded(.towardZero) == number.doubleValue else { return nil }
        return Reference(fileID: id.uuidString.lowercased(), offset: number.uint64Value)
    }

    package static func fileIndex(root: URL) -> [String: URL] {
        let keys: [URLResourceKey] = [.isSymbolicLinkKey, .isRegularFileKey]
        guard (try? root.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == false,
              let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: keys) else { return [:] }
        var files: [String: URL] = [:]
        var ambiguous: Set<String> = []
        for case let url as URL in walker {
            guard !Task.isCancelled else { break }
            guard let values = try? url.resourceValues(forKeys: Set(keys)) else { continue }
            if values.isSymbolicLink == true { walker.skipDescendants(); continue }
            guard values.isRegularFile == true, url.pathExtension == "jsonl",
                  let id = UUID(uuidString: String(url.deletingPathExtension().lastPathComponent.suffix(36)))
            else { continue }
            let key = id.uuidString.lowercased()
            if files[key] != nil { ambiguous.insert(key) }
            files[key] = url
        }
        for key in ambiguous { files.removeValue(forKey: key) }
        return files
    }

    package static func metadata(inFile url: URL) -> [String: Any]? {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        var data = Data()
        while data.count < 1_048_576 {
            guard let part = try? handle.read(upToCount: min(4096, 1_048_576 - data.count)), !part.isEmpty else { break }
            data.append(part)
            // Canonical SessionMeta is the first rollout row. Never expose or
            // retain its instructions; only its count-history reference is used.
            if data.contains(10) { break }
        }
        return metadata(in: String(decoding: data, as: UTF8.self))
    }

    package static func resolve(_ reference: Reference, files: [String: URL]) -> Baseline? {
        var budget = 8 * 1_048_576
        var visited: Set<Reference> = []
        return resolve(reference, files: files, budget: &budget, visited: &visited)
    }
    private static func resolve(_ reference: Reference, files: [String: URL], budget: inout Int,
                                visited: inout Set<Reference>) -> Baseline? {
        guard !Task.isCancelled, visited.count < 32, visited.insert(reference).inserted,
              let url = files[reference.fileID] else { return nil }
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_size >= 0, reference.offset <= UInt64(info.st_size) else { return nil }
        if reference.offset == 0 { return Baseline(usage: .init(input: 0, output: 0), date: .distantPast) }
        // Read backwards in bounded windows. The pinned offset is a complete
        // JSONL boundary, not the parent's mutable EOF.
        guard (try? handle.seek(toOffset: reference.offset - 1)) != nil,
              (try? handle.read(upToCount: 1)) == Data([10]) else { return nil }
        var window = min(Int(reference.offset), 1_048_576)
        while budget >= window, window > 0 {
            let start = reference.offset - UInt64(window)
            guard (try? handle.seek(toOffset: start)) != nil,
                  let data = try? handle.read(upToCount: window), data.count == window else { return nil }
            budget -= window
            let lines = data.split(separator: 10, omittingEmptySubsequences: false)
            var newer: [Counter] = []
            for line in lines.dropFirst(start == 0 ? 0 : 1).reversed() {
                guard let counter = parseCounter(line) else { continue }
                if CodexUsageTotals.counterKeys.allSatisfy({ counter.fields[$0] != nil }) {
                    return replay(newer: newer, from: counter)
                }
                newer.append(counter)
            }
            if start == 0 {
                let meta = metadata(in: String(decoding: data, as: UTF8.self))
                let base: Baseline
                if let parent = self.reference(meta) {
                    guard let inherited = resolve(parent, files: files, budget: &budget, visited: &visited)
                    else { return nil }
                    base = inherited
                } else {
                    guard meta != nil, !hasInheritedHistory(meta) else { return nil }
                    base = Baseline(usage: .init(input: 0, output: 0), date: .distantPast)
                }
                return replay(newer: newer, from: base)
            }
            window = min(Int(reference.offset), window * 2)
        }
        return nil
    }
    private struct Counter {
        let fields: [String: Any]
        let date: Date
    }

    private static func parseCounter(_ line: Data.SubSequence) -> Counter? {
        guard line.count <= 1_048_576, line.range(of: Data("\"token_count\"".utf8)) != nil,
            let object = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
            object["type"] as? String == "event_msg",
            let payload = object["payload"] as? [String: Any], payload["type"] as? String == "token_count",
            let fields = (payload["info"] as? [String: Any])?["total_token_usage"] as? [String: Any],
            CodexUsageTotals.update(fields, previous: []) != nil,
            let timestamp = object["timestamp"] as? String, let date = parseDate(timestamp)
        else { return nil }
        return Counter(fields: fields, date: date)
    }

    private static func replay(newer: [Counter], from oldest: Counter) -> Baseline? {
        guard let values = CodexUsageTotals.update(oldest.fields, previous: []) else { return nil }
        let base = Baseline(usage: .init(input: values[0], cached: values[2], writes: values[3], output: values[1]),
                            date: oldest.date)
        return replay(newer: newer, from: base)
    }

    private static func replay(newer: [Counter], from baseline: Baseline) -> Baseline {
        var values = [baseline.usage.input, baseline.usage.output, baseline.usage.cached, baseline.usage.writes]
        var date = baseline.date
        for counter in newer.reversed() {
            guard let updated = CodexUsageTotals.update(counter.fields, previous: values) else { continue }
            values = updated
            date = counter.date
        }
        return Baseline(usage: .init(input: values[0], cached: values[2], writes: values[3], output: values[1]), date: date)
    }

    private static func parseDate(_ raw: String) -> Date? {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return iso.date(from: raw) ?? ISO8601DateFormatter().date(from: raw)
    }
}
