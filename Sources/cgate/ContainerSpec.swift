import Foundation
import Shared

/// `docker run/create` arguments for one job (docs/design.md §12.6). Pure; every value is quoted
/// later by `RemoteShell.quote`.
struct ContainerSpec {
    static let home = "/home/cgate"

    var project: Project
    var config: ProjectConfig
    var worker: Worker
    var job: UUID
    /// Where the command starts; same path as on the Mac.
    var cwd: String
    var command: [String]
    /// Reported by the worker.
    var remoteHome: String
    var uid: String
    var gid: String
    var workerCPUs: Double
    var image: String

    var name: String { "cgate-" + RemoteScripts.id(job) }
    /// Below the worker's home directory.
    var root: String { "offload/" + project.workspace }

    /// CPUs and MB left for the command after the services; nil if they need everything.
    static func share(_ c: ProjectConfig, _ w: Worker, workerCPUs: Double) -> (cpus: Double, memoryMB: Int)? {
        let cpus = min(w.cpus, workerCPUs) - c.services.values.reduce(0) { $0 + $1.cpus }
        let mb = Int(w.memoryGB * 1024) - c.services.values.reduce(0) { $0 + $1.memoryMB }
        return cpus >= 0.1 && mb >= 128 ? (cpus, mb) : nil
    }

    private func base(name: String, aux: Bool, cpus: Double, memoryMB: Int) -> [String] {
        ["--name", name, "--label", "cgate=1", "--label", "cgate.job=" + RemoteScripts.id(job),
         "--label", "cgate.workspace=" + project.workspace]
            + (aux ? ["--label", "cgate.role=aux"] : [])
            + ["--network", self.name, "--cpus", String(format: "%.2f", cpus),
               "--memory", "\(memoryMB)m", "--memory-swap", "\(memoryMB)m", "--pids-limit", "2048",
               "--cap-drop", "ALL", "--security-opt", "no-new-privileges",
               "--log-driver", "json-file", "--log-opt", "max-size=50m", "--log-opt", "max-file=4"]
    }

    private func env(_ e: [String: String]) -> [String] {
        e.sorted { $0.key < $1.key }.flatMap { ["-e", "\($0.key)=\($0.value)"] }
    }

    /// `--mount` values are CSV.
    static func mount(_ source: String, _ target: String) -> [String] {
        let fields = ["type=bind", "source=" + source, "target=" + target].map {
            ByteText.contains($0, anyOf: ",\"\r\n") ? "\"" + ByteText.replacing("\"", in: $0, with: "\"\"") + "\"" : $0
        }
        return ["--mount", fields.joined(separator: ",")]
    }

    private var caches: [(source: String, target: String)] {
        config.caches.sorted { $0.key < $1.key }.map { name, path in
            ("offload/.cache/\(project.id)/\(name)", ByteText.isAbsolute(path) ? path : project.worktree + "/" + path)
        }
    }

    /// All bind mounts; sources relative to the worker's home.
    private var mounts: [(source: String, target: String)] {
        [(root + "/src", project.worktree), (root + "/home", Self.home)] + caches
    }

    /// Where a container path lies on the worker: in the innermost mount around it. `within`:
    /// ignore a mount at the path itself. nil = in the container's own file system.
    private func hostPath(_ path: String, within: Bool) -> String? {
        mounts.compactMap { m -> (depth: Int, host: String)? in
            if !within, Data(path.utf8) == Data(m.target.utf8) { return (m.target.utf8.count, m.source) }
            return ByteText.after(m.target + "/", in: path).map { (m.target.utf8.count, m.source + "/" + $0) }
        }.max { $0.depth < $1.depth }?.host
    }

    /// Directories to create first, as the SSH user (relative to its home): cache sources, mount
    /// points inside other mounts, and the working directory, which may be empty or ignored and so
    /// not copied. Docker would create them as root: not writable for the job, not removable for us.
    var directories: [String] {
        caches.map(\.source)
            + mounts.sorted { $0.target.utf8.count < $1.target.utf8.count }.compactMap { hostPath($0.target, within: true) }
            + [hostPath(cwd, within: false)].compactMap { $0 }
    }

    /// Container for project code: our uid, the worktree at its Mac path, a persistent home.
    private func user(name: String, aux: Bool, cwd: String, command: [String]) -> [String] {
        let s = Self.share(config, worker, workerCPUs: workerCPUs) ?? (0.1, 128)
        let argv = Self.argv(command)
        return base(name: name, aux: aux, cpus: s.cpus, memoryMB: s.memoryMB)
            + ["--init", "--user", "\(uid):\(gid)", "-w", cwd]
            + Self.mount("\(remoteHome)/\(root)/src", project.worktree)
            + Self.mount("\(remoteHome)/\(root)/home", Self.home)
            + caches.flatMap { Self.mount("\(remoteHome)/\($0.source)", $0.target) }
            + ["-e", "HOME=" + Self.home] + env(config.env)
            + ["--entrypoint", argv[0], image] + argv.dropFirst()
    }

    /// One argument = shell line (bash if the image has it, else sh), several = argv. The
    /// image's entrypoint is never used.
    static func argv(_ command: [String]) -> [String] {
        command.count == 1
            ? ["/bin/sh", "-c", #"command -v bash >/dev/null 2>&1 && exec bash -c "$1"; exec sh -c "$1""#, "sh", command[0]]
            : command
    }

    var jobArguments: [String] { user(name: name, aux: false, cwd: cwd, command: command) }

    func stepArguments(_ kind: String, _ line: String) -> [String] {
        user(name: "\(name)-\(kind)", aux: true, cwd: project.worktree, command: [line])
    }

    /// Services keep their image's user; official images start as root and drop to their own
    /// user, which needs these capabilities. Docker reads no options after the image, so `command`
    /// can't add any.
    var services: [(name: String, arguments: [String], ready: String?)] {
        config.services.sorted { $0.key < $1.key }.map { n, s in
            (n, base(name: "\(name)-svc-\(n)", aux: true, cpus: s.cpus, memoryMB: s.memoryMB)
                + ["CHOWN", "DAC_OVERRIDE", "FOWNER", "SETGID", "SETUID"].flatMap { ["--cap-add", $0] }
                + ["--network-alias", n] + env(s.env) + [s.image] + s.command, s.readyCommand)
        }
    }

    /// Changes when the step has to run again.
    static func stamp(image: String, step: ProjectConfig.Step, env: [String: String], contents: (String) -> Data?) -> String {
        var d = Data()
        func add(_ x: Data) { withUnsafeBytes(of: UInt64(x.count).littleEndian) { d.append(contentsOf: $0) }; d.append(x) }
        add(Data(image.utf8))
        add(Data(step.run.utf8))
        for (k, v) in env.sorted(by: { $0.key < $1.key }) { add(Data("\(k)=\(v)".utf8)) }
        for i in step.inputs.sorted() { add(Data(i.utf8)); add(contents(i) ?? Data("missing".utf8)) }
        return OffloadNames.sha256(d)
    }
}

/// Capacity reported by `RemoteScripts.probe` against the worker's rules.
enum Capacity {
    static func problem(_ p: [String: String], _ a: WorkerAvailability) -> String? {
        func check(_ key: String, _ what: String, _ limit: OffloadLimit) -> String? {
            guard limit.on else { return nil }
            guard let kb = p[key].flatMap(Double.init) else { return "can't read the free \(what)" }
            let gb = kb / 1_048_576
            return gb >= limit.value ? nil : String(format: "%.1f GB %@ free, needs %g GB", gb, what, limit.value)
        }
        return check("ram_kb", "RAM", a.ramGB) ?? check("disk_kb", "disk", a.diskGB)
            ?? check("docker_disk_kb", "Docker disk", a.diskGB)
    }
}
