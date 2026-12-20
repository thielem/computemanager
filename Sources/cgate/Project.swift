import Foundation
import Shared

/// The git worktree a command belongs to, and its offload config.
struct Project: Equatable {
    /// Absolute, resolved path of the worktree.
    var worktree: String
    /// Same for all worktrees of a repository.
    var id: String
    /// Directory name on the worker.
    var workspace: String

    init(worktree: String, commonDir: String) {
        self.worktree = worktree
        var name = (commonDir as NSString).lastPathComponent
        if name == ".git" {
            name = ((commonDir as NSString).deletingLastPathComponent as NSString).lastPathComponent
        } else if name.hasSuffix(".git") {
            name.removeLast(4)
        }
        id = OffloadNames.id(name: name, path: commonDir)
        workspace = OffloadNames.id(name: name, path: worktree)
    }

    static func locate(_ dir: String) -> Project? {
        guard let d = Exec.capture(["/usr/bin/git", "-C", dir, "rev-parse", "--path-format=absolute",
                                    "--show-toplevel", "--git-common-dir"]) else { return nil }
        let lines = String(decoding: d, as: UTF8.self).split(separator: "\n").map(String.init)
        guard lines.count == 2, lines.allSatisfy(ByteText.isAbsolute) else { return nil }
        return Project(worktree: lines[0], commonDir: lines[1])
    }

    /// Directory whose worktree counts: `<dir>` if the line starts with `cd <dir> &&`, else `cwd`.
    static func directory(command: [String], cwd: String, home: String = NSHomeDirectory()) -> String {
        guard command.count == 1, let dir = leadingCd(command[0]) else { return cwd }
        if dir == "~" { return home }
        if let rest = ByteText.after("~/", in: dir) { return home + "/" + rest }
        return ByteText.isAbsolute(dir) ? dir : cwd + "/" + dir
    }

    static func leadingCd(_ line: String) -> String? {
        let pattern = #"\A\s*cd\s+(?:--\s+)?(?:'([^']+)'|"([^"$`\\]+)"|([^\s'"$`\\;&|<>(){}*?\[\]!#]+))\s*&&"#
        guard let re = try? NSRegularExpression(pattern: pattern),
              let m = re.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) else { return nil }
        return (1...3).lazy.compactMap { Range(m.range(at: $0), in: line).map { String(line[$0]) } }.first
    }

    // MARK: Config

    static let fileName = ".cgate.json"
    var repoConfigPath: String { worktree + "/" + Self.fileName }
    func userConfigPath(_ dir: String) -> String { "\(dir)/\(id).json" }
    func answerPath(_ dir: String) -> String { "\(dir)/\(id).answer.json" }

    /// First match wins: the file in the worktree, then the user's.
    func configPath(projects dir: String) -> String? {
        [repoConfigPath, userConfigPath(dir)].first { FileManager.default.fileExists(atPath: $0) }
    }

    func answer(projects dir: String) -> ProjectAnswer? {
        FileManager.default.contents(atPath: answerPath(dir)).flatMap { try? JSONDecoder().decode(ProjectAnswer.self, from: $0) }
    }
}
