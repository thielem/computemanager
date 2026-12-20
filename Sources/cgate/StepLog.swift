import Foundation
import Shared

/// Output of the preparation steps (docs/design.md §12.6): one short line per step with its
/// duration. What a step printed is kept only for the case that it fails, and then only the end.
/// Used by one thread.
final class StepLog {
    static let maxLines = 40
    static let maxBytes = 8192

    private(set) var name = ""
    private var started = Date()
    private var kept = Data()
    private var newlines = 0

    func begin(_ name: String) {
        self.name = name
        started = Date()
        reset()
    }

    /// A new part of the step begins: forget what the last one printed.
    func reset() {
        kept = Data()
        newlines = 0
    }

    func add(_ d: Data) {
        newlines += d.reduce(0) { $0 + ($1 == 10 ? 1 : 0) }
        kept.append(d)
        if kept.count > 8 * Self.maxBytes { kept = Data(kept.suffix(2 * Self.maxBytes)) }
    }

    /// `sync 1.2s`. Only fixed names and numbers, never commands, values or file names.
    var line: String { "\(name) \(Self.duration(Date().timeIntervalSince(started)))" }

    /// The end of the output, at most `maxLines` lines and `maxBytes` bytes; nil if there was none.
    var tail: (text: Data, lines: Int, total: Int)? {
        var t = kept
        while t.last == 10 { t.removeLast() }
        guard !t.isEmpty else { return nil }
        let total = newlines + (kept.last == 10 ? 0 : 1)
        if t.count > Self.maxBytes {
            t = Data(t.suffix(Self.maxBytes))
            // Not in the middle of a line, or of a character if the line is that long.
            if let nl = t.firstIndex(of: 10) { t = Data(t[(nl + 1)...]) } else { t = Data(t.drop { $0 & 0xC0 == 0x80 }) }
        }
        let lines = t.split(separator: 10, omittingEmptySubsequences: false).suffix(Self.maxLines)
        return (Data(lines.joined(separator: [10])) + Data([10]), lines.count, total)
    }

    static func duration(_ s: TimeInterval) -> String {
        s < 60 ? String(format: "%.1fs", s) : DurationFormat.format(s)
    }
}
