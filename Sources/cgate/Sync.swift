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

    /// `ignoredEnv` false: only what git doesn't ignore (`envFiles` in the project config).
    static func build(worktree: String, envPatterns: [String], ignoredEnv: Bool = true) -> FileList? {
        let ls = ["/usr/bin/git", "-C", worktree, "ls-files", "-z", "--others", "--exclude-standard"]
        let skip = skippedDirectories.sorted().map { ":(exclude,glob)**/\($0)/**" }
        guard let normal = Exec.capture(ls + ["--cached"]),
              let ignored = ignoredEnv ? Exec.capture(ls + ["--ignored", "--", "."] + skip) : Data() else { return nil }
        return select(normal: split(normal), ignored: split(ignored), envPatterns: envPatterns,
                      linkedContent: ignoredEnv) { kind(worktree + "/" + $0) }
    }

    enum Kind { case file, link, linkToFile, other }

    /// `linkedContent` false: an env file that is a link stays a link. Its target may be a file
    /// that has to stay here.
    static func select(normal: [String], ignored: [String], envPatterns: [String], linkedContent: Bool = true,
                       kind: (String) -> Kind) -> FileList {
        var list = FileList()
        var seen = Set<Data>()  // bytes: composed and decomposed names are equal as Strings
        func isEnv(_ p: String) -> Bool {
            let name = (p as NSString).lastPathComponent
            return envPatterns.contains { fnmatch($0, name, 0) == 0 }
        }
        func add(_ p: String, env: Bool) {
            guard seen.insert(Data(p.utf8)).inserted else { return }
            switch kind(p) {
            case .file:
                list.files.append(p)
                if env { list.env.append(p) }
            case .linkToFile where env && linkedContent: list.linkedEnv.append(p)
            case .link, .linkToFile: list.files.append(p)
            case .other: break  // deleted in the worktree, dangling link, submodule, nested repository
            }
        }
        for p in normal { add(p, env: isEnv(p)) }
        for p in ignored where isEnv(p) && skippedDirectories.isDisjoint(with: ByteText.components(p)) {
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
        case S_IFLNK:
            // A link to nothing is left out: macOS rsync follows it while sending and fails.
            guard stat(path, &st) == 0 else { return .other }
            return st.st_mode & S_IFMT == S_IFREG ? .linkToFile : .link
        default: return .other
        }
    }

    /// In the last manifest, not in this one.
    func removed(from old: [String]) -> [String] {
        let now = Set(manifest.map { Data($0.utf8) })
        return old.filter { !now.contains(Data($0.utf8)) }
    }
}
