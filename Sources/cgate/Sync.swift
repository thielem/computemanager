import Darwin
import Foundation
import Shared

/// Which files of a worktree go to a worker (docs/design.md §12.5).
struct FileList: Equatable {
    /// Tracked + untracked, not ignored; regular files and symlinks (copied as links).
    var files: [String] = []
    /// Subset of `files` that are env files: mode 0600 on the worker.
    var env: [String] = []
    /// Env files that are symlinks to a file (common in linked worktrees): the content is copied.
    var linkedEnv: [String] = []

    /// Everything that exists on the worker afterwards.
    var manifest: [String] { files + linkedEnv }

    static let skippedDirectories: Set<String> = ["node_modules", ".venv", ".git"]

    static func build(worktree: String, envPatterns: [String]) -> FileList? {
        let ls = ["/usr/bin/git", "-C", worktree, "ls-files", "-z", "--others", "--exclude-standard"]
        let skip = skippedDirectories.sorted().map { ":(exclude,glob)**/\($0)/**" }
        guard let normal = Exec.capture(ls + ["--cached"]),
              let ignored = Exec.capture(ls + ["--ignored", "--", "."] + skip) else { return nil }
        return select(normal: split(normal), ignored: split(ignored), envPatterns: envPatterns) { kind(worktree + "/" + $0) }
    }

    enum Kind { case file, link, linkToFile, other }

    static func select(normal: [String], ignored: [String], envPatterns: [String], kind: (String) -> Kind) -> FileList {
        var list = FileList()
        var seen = Set<String>()
        func isEnv(_ p: String) -> Bool {
            let name = (p as NSString).lastPathComponent
            return envPatterns.contains { fnmatch($0, name, 0) == 0 }
        }
        func add(_ p: String, env: Bool) {
            guard seen.insert(p).inserted else { return }
            switch kind(p) {
            case .file:
                list.files.append(p)
                if env { list.env.append(p) }
            case .linkToFile where env: list.linkedEnv.append(p)
            case .link, .linkToFile: list.files.append(p)
            case .other: break  // deleted in the worktree, submodule, nested repository
            }
        }
        for p in normal { add(p, env: isEnv(p)) }
        for p in ignored where isEnv(p) && skippedDirectories.isDisjoint(with: p.split(separator: "/").map(String.init)) {
            add(p, env: true)
        }
        return list
    }

    static func split(_ d: Data) -> [String] {
        d.split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
    }

    private static func kind(_ path: String) -> Kind {
        var st = stat()
        guard lstat(path, &st) == 0 else { return .other }
        switch st.st_mode & S_IFMT {
        case S_IFREG: return .file
        case S_IFLNK: return stat(path, &st) == 0 && st.st_mode & S_IFMT == S_IFREG ? .linkToFile : .link
        default: return .other
        }
    }

    /// In the last manifest, not in this one.
    func removed(from old: [String]) -> [String] {
        let now = Set(manifest)
        return old.filter { !now.contains($0) }
    }
}
