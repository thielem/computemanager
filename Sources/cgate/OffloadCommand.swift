import Foundation
import Shared

enum OffloadAction: Equatable {
    case status
    /// `repo`: `.cgate.json` in the worktree instead of the user's file.
    case initialize(repo: Bool)
    case never(reason: String?)
    case reset
    case cleanup(all: Bool)
    /// nil = the job(s) of the current worktree.
    case stop(job: UUID?)
}

/// `cgate offload …` (docs/design.md §12.4, §12.5).
struct OffloadCommand {
    var link: GateLink
    var cwd: String
    var projectsDir = Paths.offloadProjectsDirectory
    var settingsFile = Paths.offloadFile
    var shell = RemoteShell()
    /// `stop`: how long a live `cgate run` gets to end its job itself.
    var stopPatience: TimeInterval = 20
    var out: (String) -> Void = { print($0) }
    var err: (String) -> Void = { FileHandle.standardError.write(Data(($0 + "\n").utf8)) }

    func run(_ a: OffloadAction) -> Int32 {
        switch a {
        case .status: return status()
        case .cleanup(let all): return cleanup(all: all)
        case .stop(let job): return stop(job)
        case .initialize, .never, .reset:
            guard let p = Project.locate(cwd) else {
                err("cgate: \(cwd) is not in a git repository")
                return 1
            }
            do {
                switch a {
                case .initialize(let repo): return try initialize(p, repo: repo)
                case .never(let reason):
                    let d = try JSONEncoder().encode(ProjectAnswer(never: true, reason: reason))
                    try write(d, to: p.answerPath(projectsDir))
                    out("\(p.id): offloading will not be offered (undo: cgate offload reset)")
                default:
                    try? FileManager.default.removeItem(atPath: p.answerPath(projectsDir))
                    out("\(p.id): answer cleared")
                }
                return 0
            } catch {
                err("cgate: \(error.localizedDescription)")
                return 1
            }
        }
    }

    private func write(_ d: Data, to path: String) throws {
        try FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent,
                                                withIntermediateDirectories: true)
        try d.write(to: URL(fileURLWithPath: path), options: .atomic)
    }

    static let template = """
        {
          "image": "debian:stable-slim",
          "setup": [],
          "before": [],
          "env": {},
          "caches": {},
          "services": {},
          "artifacts": []
        }

        """

    private func initialize(_ p: Project, repo: Bool) throws -> Int32 {
        if let existing = p.configPath(projects: projectsDir) {
            err("cgate: \(existing) already exists")
            return 1
        }
        let path = repo ? p.repoConfigPath : p.userConfigPath(projectsDir)
        try write(Data(Self.template.utf8), to: path)
        out("""
            created \(path)\(repo ? "" : " (used by all worktrees of this repository)")
              image | dockerfile  one of them; the Dockerfile is relative to this file and built without project files
              setup      [{"run": "uv sync", "inputs": ["uv.lock"]}]  runs again when an input changes
              before     ["python migrate.py"]  before every run
              caches     {"uv": "\(ContainerSpec.home)/.cache/uv"}  kept between runs, shared by all worktrees
              services   {"db": {"image": "postgres:16", "env": {}, "memory": "512m", "readyCommand": "pg_isready"}}
                         "command": ["server", "/data"] in a service: arguments for its image's entrypoint
              artifacts  ["dist"]  copied back after the run, never into the worktree
              "envFiles": false   don't copy env files that git ignores (.env*, *.env); copies of earlier runs are deleted
              "offload": false  marks the project as local-only
            """)
        return 0
    }

    private func workers() -> OffloadStatus? {
        do {
            if case .offloadStatus(let s) = try link.call(.offloadStatus) { return s }
        } catch {
            err("cgate: " + (error is WireError ? CgateMessage.appTooOld : CgateMessage.appNotRunning))
        }
        return nil
    }

    private func status() -> Int32 {
        guard let s = workers() else { return 1 }
        if let p = s.problem { err("cgate: \(p)"); return 1 }
        if !s.settings.enabled { out("offloading is switched off") }
        if s.settings.workers.isEmpty { out("no workers in \(settingsFile)") }
        for w in s.settings.workers {
            let used = s.leases.filter { $0.worker == w.name }.count
            out("\(w.name) [\(w.sshHost)] slots \(used)/\(w.slots): \(state(w))")
            for l in s.leases where l.worker == w.name {
                out("  job \(RemoteScripts.id(l.jobId)) \(l.displayName), "
                    + "\(l.phase == .preparing ? "preparing" : "running") since \(CgateMessage.clock(l.startedAt))")
            }
        }
        if let p = Project.locate(cwd) {
            let config: String
            if let path = p.configPath(projects: projectsDir) {
                do {
                    let c = try ProjectConfig.parse(Data(contentsOf: URL(fileURLWithPath: path)))
                    config = (c.offload ? "set up" : "local only") + " (\(path))"
                } catch { config = "\(path): \(error)" }
            } else { config = "not set up (cgate offload init)" }
            let never = p.answer(projects: projectsDir)?.never == true ? "; not offered" : ""
            out("project \(p.id): \(config)\(never)")
        }
        return 0
    }

    private func state(_ w: Worker) -> String {
        if let p = w.problem { return p }
        guard w.enabled else { return "switched off" }
        guard let r = shell.run(RemoteScripts.status(), on: w, timeout: 20) else { return "not reachable" }
        let o = RemoteOutput.parse(r.output)
        guard r.code == 0 else { return r.code == 255 ? "not reachable" : o["error"] ?? "check failed" }
        if let p = Capacity.problem(o, w.availability) { return "unavailable: \(p)" }
        let gb = { (k: String) in String(format: "%.1f GB", (o[k].flatMap(Double.init) ?? 0) / 1_048_576) }
        return "available · \(gb("ram_kb")) RAM · \(gb("disk_kb")) disk · \(o["workspaces"] ?? "0") workspaces"
    }

    private func cleanup(all: Bool) -> Int32 {
        guard let s = workers() else { return 1 }
        var code: Int32 = 0
        for w in s.settings.workers where w.problem == nil {
            guard let r = shell.run(RemoteScripts.cleanup(all: all, minDisk: w.availability.diskGB), on: w, timeout: 300), r.code == 0 else {
                err("\(w.name): cleanup failed")
                code = 1
                continue
            }
            let removed = r.output.split(separator: "\n").filter { $0.hasPrefix("removed=") }.map { $0.dropFirst(8) }
            out("\(w.name): " + (removed.isEmpty ? "nothing to remove" : "removed " + removed.joined(separator: ", ")))
        }
        return code
    }
}
