import Foundation

/// Splits a byte stream into newline-delimited JSON lines, however the bytes arrive.
public struct NDJSONLineBuffer: Sendable {
    private var pending = Data()

    public init() {}

    /// Returns every complete, non-empty line now available (without the newline).
    public mutating func append(_ d: Data) -> [Data] {
        pending.append(d)
        var lines: [Data] = []
        while let nl = pending.firstIndex(of: 0x0A) {
            let line = pending[pending.startIndex..<nl]
            if !line.allSatisfy({ $0 == 0x20 || $0 == 0x0D }) { lines.append(Data(line)) }
            pending = Data(pending[pending.index(after: nl)...])
        }
        return lines
    }

    /// The last line, if the stream ended without a newline.
    public mutating func flush() -> Data? {
        defer { pending = Data() }
        return pending.allSatisfy({ $0 == 0x20 || $0 == 0x0D || $0 == 0x0A }) ? nil : pending
    }
}
