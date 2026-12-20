import Foundation

/// Output of `docker logs --timestamps`, one instance per stream. Strips the timestamps and
/// drops entries already seen when the log is read again after a lost connection.
///
/// An entry is `<30-byte RFC 3339 timestamp> <content>\n`. Docker splits lines over 16 KiB into
/// entries of exactly 16384 bytes without a newline, each with its own timestamp.
struct LogStream {
    static let chunk = 16384
    private var buffer = Data()
    /// Timestamp of the last entry passed on, and how many entries had it.
    private(set) var last: String?
    private var lastCount = 0
    private var skip: (last: String, count: Int)?

    /// Complete entries in `d` (plus what was buffered), without timestamps.
    mutating func feed(_ d: Data) -> Data {
        buffer.append(d)
        return take(final: false)
    }

    /// The connection ended. `complete`: the container's log was read to the end, so an entry
    /// without newline is whole. Otherwise it is dropped and read again.
    mutating func end(complete: Bool) -> Data {
        let rest = complete ? take(final: true) : Data()
        buffer = Data()
        skip = last.map { ($0, lastCount) }
        return rest
    }

    private mutating func take(final: Bool) -> Data {
        var out = Data()
        var pos = buffer.startIndex
        while pos < buffer.endIndex {
            guard let stamp = Self.timestamp(buffer[pos...]) else {
                // Not a log entry (e.g. an error of the docker client), or not enough bytes yet.
                guard let nl = buffer[pos...].firstIndex(of: 10) else {
                    if final { out.append(buffer[pos...]); pos = buffer.endIndex }
                    break
                }
                out.append(buffer[pos...nl])
                pos = nl + 1
                continue
            }
            let start = pos + 31
            let limit = min(start + Self.chunk + 1, buffer.endIndex)
            let end: Data.Index
            if let nl = buffer[start..<limit].firstIndex(of: 10) {
                end = nl + 1
            } else if buffer.endIndex - start > Self.chunk || (buffer.endIndex - start == Self.chunk && final) {
                end = start + Self.chunk
            } else if final {
                end = buffer.endIndex
            } else {
                break
            }
            if accept(stamp) { out.append(buffer[start..<end]) }
            pos = end
        }
        buffer = Data(buffer[pos...])
        return out
    }

    private mutating func accept(_ stamp: String) -> Bool {
        if let s = skip {
            if stamp < s.last { return false }
            if stamp == s.last, s.count > 0 { skip = (s.last, s.count - 1); return false }
            skip = nil
        }
        lastCount = stamp == last ? lastCount + 1 : 1
        last = stamp
        return true
    }

    /// `2026-12-20T13:14:15.123456789Z ` at the start of `d`.
    private static func timestamp(_ d: Data) -> String? {
        guard d.count >= 31 else { return nil }
        let b = [UInt8](d.prefix(31))
        let pattern = [UInt8]("dddd-dd-ddTdd:dd:dd.dddddddddZ ".utf8)
        for (x, p) in zip(b, pattern) where p == UInt8(ascii: "d") ? !(48...57).contains(x) : x != p { return nil }
        return String(decoding: b[0..<30], as: UTF8.self)
    }

    /// `--since` for reading again: a little before the older of the two streams' last entries.
    static func since(_ a: LogStream, _ b: LogStream) -> String? {
        guard let t = [a.last, b.last].compactMap({ $0 }).min() else { return nil }
        let f = ISO8601DateFormatter()
        guard let d = f.date(from: String(t.prefix(19)) + "Z") else { return nil }
        return f.string(from: d.addingTimeInterval(-2))
    }
}
