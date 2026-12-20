import Foundation

/// String operations on UTF-8 bytes, for text that shells, Docker or the file system interpret.
/// Swift and Foundation work on characters: in `'` + U+0301 they see one accented character, not a
/// quote, and they treat composed and decomposed `ü` as equal. The other side sees bytes.
public enum ByteText {
    public static func contains(_ s: String, anyOf bytes: String) -> Bool {
        let set = Array(bytes.utf8)
        return s.utf8.contains { set.contains($0) }
    }

    /// Replace one ASCII byte.
    public static func replacing(_ byte: Unicode.Scalar, in s: String, with r: String) -> String {
        let b = UInt8(ascii: byte)
        var out: [UInt8] = []
        out.reserveCapacity(s.utf8.count)
        for c in s.utf8 { if c == b { out += Array(r.utf8) } else { out.append(c) } }
        return String(decoding: out, as: UTF8.self)
    }

    /// The rest of `s` after `prefix`; nil if it doesn't start with it.
    public static func after(_ prefix: String, in s: String) -> String? {
        s.utf8.starts(with: prefix.utf8) ? String(decoding: s.utf8.dropFirst(prefix.utf8.count), as: UTF8.self) : nil
    }

    public static func isAbsolute(_ path: String) -> Bool { path.utf8.first == UInt8(ascii: "/") }

    /// Path components split at `/`, including empty ones.
    public static func components(_ path: String) -> [String] {
        path.utf8.split(separator: UInt8(ascii: "/"), omittingEmptySubsequences: false).map { String(decoding: $0, as: UTF8.self) }
    }

    /// One shell word in single quotes. NUL can't be part of a shell word and is dropped.
    public static func singleQuoted(_ s: String) -> String {
        "'" + replacing("'", in: replacing("\0", in: s, with: ""), with: #"'\''"#) + "'"
    }
}
