import CoreFoundation
import Foundation

/// Codex reports inclusive input: cached reads and writes are subsets.
public struct CodexUsageTotals: Sendable, Equatable {
    package static let maximumCumulativeTokens = 1_000_000_000_000

    package static func decodeCounter(_ raw: Any?) -> Int? {
        guard let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let value = number.doubleValue
        guard value.isFinite, value >= 0, value <= Double(maximumCumulativeTokens),
              value.rounded(.towardZero) == value else { return nil }
        return Int(value)
    }
    static let counterKeys = ["input_tokens", "output_tokens", "cached_input_tokens", "cache_write_input_tokens"]

    static func update(_ fields: [String: Any], previous: [Int]) -> [Int]? {
        guard counterKeys.contains(where: { fields[$0] != nil }) else { return nil }
        let baseline = previous.isEmpty ? [0, 0, 0, 0] : previous
        var values = baseline
        for (index, key) in counterKeys.enumerated() {
            if let raw = fields[key] {
                guard let count = decodeCounter(raw) else { return nil }
                values[index] = count
            }
        }
        if values[0] < baseline[0] || values[1] < baseline[1] {
            for index in counterKeys.indices where fields[counterKeys[index]] == nil { values[index] = 0 }
        }
        return values
    }

    public var input: Int
    public var cached: Int
    public var writes: Int
    public var output: Int

    public init(input: Int, cached: Int = 0, writes: Int = 0, output: Int) {
        self.input = max(0, min(input, Self.maximumCumulativeTokens))
        self.cached = max(0, min(cached, self.input))
        self.writes = max(0, min(writes, self.input - self.cached))
        self.output = max(0, min(output, Self.maximumCumulativeTokens))
    }

    package func delta(from previous: Self?) -> Self {
        Self(input: max(0, input - (previous?.input ?? 0)),
             cached: max(0, cached - (previous?.cached ?? 0)),
             writes: max(0, writes - (previous?.writes ?? 0)),
             output: max(0, output - (previous?.output ?? 0)))
    }
}
