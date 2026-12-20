import Darwin
import Foundation
import Shared

struct RemoteContext: Sendable {
    var shell = RemoteShell()
    var projectsDir = Paths.offloadProjectsDirectory
    var artifactsDir = Paths.artifactsDirectory
    var prepareLimit = Defaults.offloadPrepareLimit
    var retryInterval = Defaults.offloadRetryInterval
    /// Added to max + grace before contact counts as lost.
    var lostMargin: TimeInterval = 60
    /// How long a requested stop is retried while the worker can't be reached.
    var stopLimit: TimeInterval = 120
    /// Last tries to read the result when the deadline has passed (the Mac slept) or the stop
    /// could not be confirmed.
    var finalLimit: TimeInterval = 60
    var reconnectMax: TimeInterval = 15
    var meminfo = "/proc/meminfo"
    var stdout: @Sendable (Data) -> Void = { Exec.write($0, to: 1) }
    var rawStderr: @Sendable (Data) -> Void = { Exec.write($0, to: 2) }
}

/// Why a job has to end before its command does.
enum StopCause: Equatable {
    case gate(StopReason)
    case signal(Int32)
}

/// Heartbeats for a worker lease on their own thread; collects stop requests from the app and
/// from signals. Re-registers the lease if the app restarted.
final class LeaseMonitor: @unchecked Sendable {  // guarded by lock
    private let lock = NSLock()
    private let ctx: RunContext
    private let acquire: AcquireRequest
    private let grace: TimeInterval
    private let max: TimeInterval
    private var job: UUID
    private var startedAt = Date()
    private var phase = LeasePhase.preparing
    private var stop: StopCause?
    private var signals = 0
    private var ended = false
    private var softNoticed = false

    init(_ ctx: RunContext, acquire: AcquireRequest, job: UUID, max: TimeInterval, grace: TimeInterval) {
        self.ctx = ctx
        self.acquire = acquire
        self.job = job
        self.max = max
        self.grace = grace
        Thread.detachNewThread { [self] in
            while !lock.withLock({ ended }) {
                beat()
                Thread.sleep(forTimeInterval: ctx.heartbeatInterval)
            }
        }
    }

    var cause: StopCause? { lock.withLock { stop } }
    /// A second Ctrl-C: leave at once.
    var impatient: Bool { lock.withLock { signals > 1 } }

    func signal(_ s: Int32) {
        lock.withLock {
            signals += 1
            if stop == nil { stop = .signal(s) }
        }
    }

    func running() {
        lock.withLock { phase = .running; startedAt = Date() }
        beat()
    }

    func release(exitCode: Int32?, reason: ReleaseReason) {
        let id = lock.withLock { ended = true; return job }
        _ = try? ctx.link.call(.release(ReleaseRequest(jobId: id, exitCode: exitCode, reason: reason)))
    }

    private func beat() {
        let (id, phase, startedAt, over) = lock.withLock { (job, self.phase, self.startedAt, ended) }
        guard !over, let reply = try? ctx.link.call(.heartbeat(JobHeartbeatRequest(jobId: id, phase: phase))) else { return }
        switch reply {
        case .heartbeat(.softStop(let r)):
            guard lock.withLock({ defer { softNoticed = true }; return !softNoticed }) else { return }
            ctx.stderr(r == .walltime ? CgateMessage.walltimeNotice(command: acquire.command, max: max, grace: grace)
                       : r == .userKill ? CgateMessage.jobStopNotice(command: acquire.command)
                       : CgateMessage.softStopNotice)
        case .heartbeat(.hardStop(let r)):
            lock.withLock { if stop == nil { stop = .gate(r) } }
        case .heartbeat(.unknownJob):
            var re = acquire
            re.maxRuntimeSeconds = max
            re.reattach = Reattach(jobId: id, startedAt: startedAt)
            re.phase = phase
            guard !lock.withLock({ ended }) else { return }  // released meanwhile
            _ = try? ctx.link.call(.acquire(re))
        default: break
        }
    }
}

/// `cgate run --on <worker>` (docs/design.md §12.6).
struct RemoteRunner {
    enum Failure: Error, Equatable {
        /// The worker can't take the job now; `--wait` tries again.
        case unavailable(String)
        case failed(String)
        case stopped
        /// Torn down by `cgate offload stop` or the app.
        case removed
    }

    let options: RunOptions
    let workerName: String
    let ctx: RunContext
    let remote: RemoteContext

    static func run(_ o: RunOptions, on worker: String, _ ctx: RunContext, _ remote: RemoteContext = .init()) -> Int32 {
        RemoteRunner(options: o, workerName: worker, ctx: ctx, remote: remote).run()
    }

    private func refuse(_ reason: String) -> Int32 {
        ctx.stderr(CgateMessage.workerUnavailable(workerName, reason))
        return CgateExit.workerUnavailable
    }

    private func run() -> Int32 {
        let dir = Project.directory(command: options.command, cwd: ctx.cwd)
        guard let project = Project.locate(dir) else { return refuse("\(dir) is not in a git repository") }
        guard let path = project.configPath(projects: remote.projectsDir) else {
            return refuse("no offload config for this project; create one with `cgate offload init`")
        }
        let config: ProjectConfig, dockerfile: String?
        do {
            config = try ProjectConfig.parse(Data(contentsOf: URL(fileURLWithPath: path)))
            guard config.offload else { return refuse("this project is marked local-only in \(path)") }
            dockerfile = try config.dockerfile.map { try Self.readDockerfile($0, config: path) }
        } catch {
            return refuse("\(path): \(error)")
        }

        let text = options.command.count == 1 ? options.command[0] : options.command.map(shellQuote).joined(separator: " ")
        let acq = AcquireRequest(sessionId: options.session ?? SessionLookup.resolve(env: ctx.env), cwd: ctx.cwd,
                                 command: text, pid: getpid(), maxRuntimeSeconds: options.maxRuntime,
                                 messagingSocket: ctx.env[ClaudeMessaging.socketEnv],
                                 label: GitLabel.compute(cwd: project.worktree), worker: workerName,
                                 workspace: project.workspace)

        let signals = SignalBox()
        let sources = ctx.forwardSignals ? signals.install() : []
        defer { sources.forEach { $0.cancel() } }
        var told: String?
        while true {
            let unavailable: String
            switch attempt(acq, project, config, dockerfile, signals) {
            case .done(let code): return code
            case .again(let why): unavailable = why
            }
            guard options.wait else { return refuse(unavailable) }
            if told != unavailable {
                ctx.stderr("worker \(workerName) unavailable: \(unavailable); waiting, the command starts by itself")
                told = unavailable
            }
            let end = Date().addingTimeInterval(remote.retryInterval)
            while Date() < end {
                if let s = signals.first { return 128 + s }
                Thread.sleep(forTimeInterval: min(0.1, remote.retryInterval))
            }
        }
    }

    /// Links are resolved first: a config file may only use files of its own folder.
    private static func readDockerfile(_ name: String, config: String) throws -> String {
        func real(_ p: String) -> String? {
            guard let r = realpath(p, nil) else { return nil }
            defer { free(r) }
            return String(cString: r)
        }
        let folder = (config as NSString).deletingLastPathComponent
        guard let root = real(folder), let file = real(folder + "/" + name),
              let data = FileManager.default.contents(atPath: file) else {
            throw ProjectConfigError("can't read \(folder)/\(name)")
        }
        guard ByteText.after(root + "/", in: file) != nil else {
            throw ProjectConfigError("dockerfile '\(name)' must be inside the folder of the config file")
        }
        return String(decoding: data, as: UTF8.self)
    }

    private enum Attempt { case done(Int32), again(String) }

    private func attempt(_ acq: AcquireRequest, _ project: Project, _ config: ProjectConfig, _ dockerfile: String?,
                         _ signals: SignalBox) -> Attempt {
        // First a question that changes nothing: an app that doesn't know workers would treat
        // `acquire` as a local run and use up the session's slot or ticket.
        let reply: GateReply, settings: OffloadSettings
        do {
            guard case .offloadStatus(let s) = try ctx.link.call(.offloadStatus) else {
                return .done(refuse(CgateMessage.appTooOld))
            }
            settings = s.settings
            reply = try ctx.link.call(.acquire(acq))
        } catch {
            return .done(refuse(error is WireError ? CgateMessage.appTooOld : CgateMessage.appNotRunning))
        }
        switch reply {
        case .acquire(.workerGranted(let id, let max, let grace, let worker)):
            let m = LeaseMonitor(ctx, acquire: acq, job: id, max: max, grace: grace)
            signals.monitor = m
            defer { signals.monitor = nil }
            return Job(runner: self, project: project, config: config, dockerfile: dockerfile, worker: worker, id: id,
                       max: max, grace: grace, envPatterns: settings.envPatterns, monitor: m).run()
        case .acquire(.workerUnavailable(let reason, let retry)):
            return retry ? .again(reason) : .done(refuse(reason))
        case .acquire(.off(let m)):
            ctx.stderr(m)
            return .done(CgateExit.gateOff)
        default:
            return .done(refuse(CgateMessage.appTooOld))
        }
    }

    // MARK: One job

    private struct Job {
        let runner: RemoteRunner
        let project: Project
        let config: ProjectConfig
        let dockerfile: String?
        let worker: Worker
        let id: UUID
        let max: TimeInterval
        let grace: TimeInterval
        let envPatterns: [String]
        let monitor: LeaseMonitor
        private let progress = Progress()
        private let log = StepLog()

        /// There may be something of this run on the worker.
        private final class Progress {
            var claimed = false
            var preparing = true
        }

        init(runner: RemoteRunner, project: Project, config: ProjectConfig, dockerfile: String?, worker: Worker,
             id: UUID, max: TimeInterval, grace: TimeInterval, envPatterns: [String], monitor: LeaseMonitor) {
            self.runner = runner
            self.project = project
            self.config = config
            self.dockerfile = dockerfile
            self.worker = worker
            self.id = id
            self.max = max
            self.grace = grace
            self.envPatterns = envPatterns
            self.monitor = monitor
        }

        var ctx: RunContext { runner.ctx }
        var remote: RemoteContext { runner.remote }

        func run() -> Attempt {
            let began = Date()
            let limit = began.addingTimeInterval(remote.prepareLimit)
            let started: Bool
            do {
                let spec = try prepare(limit: limit)
                log.begin("start")
                started = try start(spec)
            } catch {
                return giveUp(error as? Failure ?? .failed("\(error)"))
            }
            progress.preparing = false
            if started {
                monitor.running()
                ctx.stderr("cgate: " + log.line)
                ctx.stderr("cgate: running on \(worker.name) (prepared in \(DurationFormat.format(Date().timeIntervalSince(began))))")
            }
            return follow(started: started)
        }

        /// Nothing ran. If the worker can't be cleaned up now, the app goes on trying: otherwise the
        /// worktree would stay blocked until the prepare limit.
        private func giveUp(_ f: Failure) -> Attempt {
            showFailedStep(f)
            let clean = !progress.claimed || teardown(tries: 2)
            // Also if something else failed first: a stopped job must not be tried again by `--wait`.
            if let c = monitor.cause { return .done(stopped(c, clean: clean)) }
            switch f {
            case .removed: return .done(removed(clean: clean))
            case .stopped:
                monitor.release(exitCode: nil, reason: clean ? .spawnFailed : .lost)
                ctx.stderr(CgateMessage.prepareFailed(worker.name, "it took longer than \(DurationFormat.format(remote.prepareLimit))"))
                return .done(CgateExit.workerUnavailable)
            case .unavailable(let why):
                monitor.release(exitCode: nil, reason: clean ? .spawnFailed : .lost)
                return .again(why)
            case .failed(let why):
                monitor.release(exitCode: nil, reason: clean ? .spawnFailed : .lost)
                ctx.stderr(CgateMessage.prepareFailed(worker.name, why))
                return .done(CgateExit.workerUnavailable)
            }
        }

        /// The end of the failed step's output. Not after a stop, nor for every try of `--wait`.
        private func showFailedStep(_ f: Failure) {
            switch f {
            case _ where monitor.cause != nil: return
            case .removed: return
            case .unavailable where runner.options.wait: return
            default: break
            }
            guard let t = log.tail else { return }
            ctx.stderr("cgate: \(log.line), failed; "
                + (t.lines < t.total ? "last \(t.lines) of \(t.total) lines" : "output") + " of this step:")
            remote.rawStderr(t.text)
        }

        private func stopped(_ c: StopCause, clean: Bool) -> Int32 {
            switch c {
            case .gate(let r):
                monitor.release(exitCode: nil, reason: clean ? .killed : .lost)
                ctx.stderr(r == .walltime ? CgateMessage.walltimeKilled(max: max, worker: worker.name)
                           : r == .userKill ? CgateMessage.jobStopped(worker.name) : CgateMessage.stoppedByUser)
                return CgateExit.forHardStop(r)
            case .signal(let s):
                monitor.release(exitCode: nil, reason: clean ? .interrupted : .lost)
                return 128 + s
            }
        }

        /// Somebody else stopped the job on the worker.
        private func removed(clean: Bool) -> Int32 {
            monitor.release(exitCode: nil, reason: clean ? .killed : .lost)
            ctx.stderr(CgateMessage.jobStopped(worker.name))
            return CgateExit.stoppedByUser
        }

        // MARK: Steps

        /// Run a script; its `key=value` output. stderr goes to the step log while preparing, then to ours.
        @discardableResult
        private func call(_ s: RemoteScript, until: Date, stoppable: Bool = true) throws -> [String: String] {
            RemoteOutput.parse(String(decoding: try callRaw(s, until: until, stoppable: stoppable), as: UTF8.self))
        }

        private func errorOutput(_ d: Data) {
            if progress.preparing { log.add(d) } else { remote.rawStderr(d) }
        }

        private func callRaw(_ s: RemoteScript, until: Date, stoppable: Bool) throws -> Data {
            var out = Data()
            let r = Exec.run([remote.shell.ssh] + remote.shell.sshArguments(worker), stdin: s.stdin,
                             cancelled: { (stoppable && monitor.cause != nil) || monitor.impatient || Date() >= until },
                             out: { out.append($0) }, err: errorOutput)
            switch r {
            case .exited(0): return out
            case .exited(255), .signalled, .notStarted: throw Failure.unavailable("not reachable over SSH")
            case .exited(3):
                let why = RemoteOutput.parse(String(decoding: out, as: UTF8.self))["error"] ?? "unknown error"
                throw why == RemoteScripts.stopped ? Failure.removed : .failed(why)
            case .exited(let c): throw Failure.failed("remote script failed (\(c))")
            case .cancelled: throw Failure.stopped
            }
        }

        private func prepare(limit: Date) throws -> ContainerSpec {
            log.begin("sync")
            let p = try call(RemoteScripts.probe(keep: project.workspace, minDisk: worker.availability.diskGB,
                                                 meminfo: remote.meminfo), until: limit)
            if let why = Capacity.problem(p, worker.availability) { throw Failure.unavailable(why) }
            guard let uid = p["uid"], let gid = p["gid"], let home = p["home"], home.hasPrefix("/"),
                  let cpus = p["cpus"].flatMap(Double.init) else { throw Failure.failed("unexpected answer from the worker") }
            guard uid != "0" else { throw Failure.failed("the SSH user must not be root") }
            guard ContainerSpec.share(config, worker, workerCPUs: cpus) != nil else {
                throw Failure.failed("the services leave no CPU or memory for the command")
            }
            progress.claimed = true  // also if the answer gets lost
            let c = try call(RemoteScripts.claim(workspace: project.workspace, job: id, worktree: project.worktree,
                                                 prepareLimit: remote.prepareLimit), until: limit)
            guard c["claimed"] == "1" else {
                progress.claimed = false
                throw Failure.unavailable(c["cleaning"] == "1" ? CgateMessage.workerCleaning
                                          : CgateMessage.workspaceInUse(WorkspaceHolder(c)))
            }
            try sync(limit: limit)
            ctx.stderr("cgate: " + log.line)

            log.begin("image")
            let tag = dockerfile.map { "cgate:\(project.id)-\(OffloadNames.sha256(Data($0.utf8)).prefix(12))" } ?? config.image!
            let image = try call(RemoteScripts.image(tag: tag, dockerfile: dockerfile), until: limit)["image"] ?? ""
            guard !image.isEmpty else { throw Failure.failed("no image") }
            ctx.stderr("cgate: " + log.line)
            let spec = ContainerSpec(project: project, config: config, worker: worker, job: id, cwd: ctx.cwd,
                                     command: runner.options.command, remoteHome: home, uid: uid, gid: gid,
                                     workerCPUs: cpus, image: image)
            log.begin("services")
            try call(RemoteScripts.services(workspace: project.workspace, job: id, directories: spec.directories,
                                            spec.services), until: limit)
            if !config.services.isEmpty { ctx.stderr("cgate: " + log.line) }
            log.begin("setup")
            var unchanged = 0
            for (i, s) in config.setup.enumerated() {
                log.reset()
                let stamp = ContainerSpec.stamp(image: image, step: s, env: config.env) {
                    FileManager.default.contents(atPath: project.worktree + "/" + $0)
                }
                let r = try call(RemoteScripts.step(workspace: project.workspace, job: id, stampName: "setup-\(i)", stamp: stamp,
                                            what: "setup step \(i + 1)", directories: spec.directories,
                                            arguments: spec.stepArguments("setup-\(i)", s.run)), until: limit)
                if r["skipped"] == "1" { unchanged += 1 }
            }
            if !config.setup.isEmpty {
                ctx.stderr("cgate: " + log.line + (unchanged > 0 ? " (\(unchanged) of \(config.setup.count) unchanged)" : ""))
            }
            log.begin("before")
            for (i, line) in config.before.enumerated() {
                log.reset()
                try call(RemoteScripts.step(workspace: project.workspace, job: id, stampName: nil, stamp: "",
                                            what: "before step \(i + 1)", directories: spec.directories,
                                            arguments: spec.stepArguments("before-\(i)", line)), until: limit)
            }
            if !config.before.isEmpty { ctx.stderr("cgate: " + log.line) }
            return spec
        }

        private func sync(limit: Date) throws {
            for attempt in 0..<2 {
                log.reset()
                guard let list = FileList.build(worktree: project.worktree, envPatterns: envPatterns,
                                                ignoredEnv: config.envFiles) else {
                    throw Failure.failed("can't list the files of \(project.worktree)")
                }
                let old = FileList.split(try callRaw(RemoteScripts.manifest(workspace: project.workspace, job: id), until: limit, stoppable: true))
                try call(RemoteScripts.applyManifest(workspace: project.workspace, job: id, removed: list.removed(from: old),
                                                     files: list.manifest), until: limit)
                var ok = true
                for (files, flags) in [(list.files, "-rlpt"), (list.linkedEnv, "-Lpt")] where !files.isEmpty {
                    // This process may have been frozen, and the job stopped meanwhile.
                    try call(RemoteScripts.checkOwner(workspace: project.workspace, job: id), until: limit)
                    switch try rsync([flags, "--from0", "--files-from=-", project.worktree + "/",
                                      "\(worker.sshHost):offload/\(project.workspace)/src/"], files,
                                     cancelled: { monitor.cause != nil || Date() >= limit }) {
                    case 0: break
                    case 23, 24: ok = false  // a file changed or vanished meanwhile: list again
                    case 255: throw Failure.unavailable("not reachable over SSH")
                    case let c: throw Failure.failed("rsync failed (\(c))")
                    }
                }
                let env = list.env + list.linkedEnv
                if ok || attempt == 1, !env.isEmpty {
                    try call(RemoteScripts.protect(workspace: project.workspace, job: id, files: env), until: limit)
                }
                if ok { return }
            }
            throw Failure.failed("rsync could not copy all files")
        }

        /// `./`: rsync takes list entries starting with `#` or `;` for comments, even with --from0.
        private func rsync(_ args: [String], _ files: [String], cancelled: () -> Bool) throws -> Int32 {
            var list = Data()
            for f in files { list.append(Data("./\(f)".utf8)); list.append(0) }
            switch Exec.run([remote.shell.rsync, "-e", remote.shell.rsyncTransport, "--timeout=60"] + args, stdin: list,
                            cancelled: cancelled, err: errorOutput) {
            case .exited(let c): return c
            case .cancelled: throw Failure.stopped
            case .signalled, .notStarted: throw Failure.failed("rsync could not run")
            }
        }

        /// Time after which the worker itself has ended the job, with some margin.
        private var lostLimit: TimeInterval { max + grace + Defaults.offloadWatchdogMargin + remote.lostMargin }

        /// true = the command runs. If the connection drops here it may or may not have started, so
        /// this asks again as long as `follow` would. false = still not known then, or when a stop was
        /// requested.
        private func start(_ spec: ContainerSpec) throws -> Bool {
            let script = RemoteScripts.start(workspace: project.workspace, job: id,
                                             limit: max + grace + Defaults.offloadWatchdogMargin,
                                             directories: spec.directories, arguments: spec.jobArguments)
            guard monitor.cause == nil else { throw Failure.stopped }
            let deadline = Date().addingTimeInterval(lostLimit)
            var pause: TimeInterval = 0
            while true {
                do {
                    try call(script, until: Date().addingTimeInterval(60), stoppable: false)
                    return true
                } catch Failure.unavailable {} catch Failure.stopped {}
                if pause == 0 { ctx.stderr("cgate: connection to \(worker.name) lost while starting the command; trying again") }
                pause = min(Swift.max(pause * 2, 1), 15)
                wait(pause) { monitor.cause != nil || Date() >= deadline }
                if monitor.cause != nil || Date() >= deadline { return false }
            }
        }

        private func wait(_ seconds: TimeInterval, unless over: () -> Bool) {
            let until = Date().addingTimeInterval(min(seconds, remote.reconnectMax))
            while Date() < until, !over() { Thread.sleep(forTimeInterval: 0.05) }
        }

        // MARK: Follow

        private func follow(started: Bool) -> Attempt {
            var started = started
            // After a start that stayed unconfirmed until its own deadline only a short look is left;
            // the full time counts again if the command turns out to run.
            let unconfirmed = !started && monitor.cause == nil
            var deadline = Date().addingTimeInterval(unconfirmed ? remote.finalLimit : lostLimit)
            let stopper = Stopper(monitor: monitor, remote: remote, worker: worker, workspace: project.workspace, job: id)
            defer { stopper.finish() }
            var (out, err) = (LogStream(), LogStream())

            /// Read the log until it ends, then look at the container. nil = no result yet.
            func found() {
                if unconfirmed, !started { deadline = Date().addingTimeInterval(lostLimit) }
                started = true
            }

            func round(_ over: () -> Bool) -> Attempt? {
                var complete = false
                if started {
                    let r = Exec.run([remote.shell.ssh] + remote.shell.sshArguments(worker),
                                     stdin: RemoteScripts.logs(job: id, since: LogStream.since(out, err)).stdin,
                                     cancelled: over,
                                     out: { remote.stdout(out.feed($0)) }, err: { remote.rawStderr(err.feed($0)) })
                    complete = r == .exited(0)
                    remote.stdout(out.end(complete: complete))
                    remote.rawStderr(err.end(complete: complete))
                    if over() { return nil }
                }
                guard let s = try? call(RemoteScripts.inspect(workspace: project.workspace, job: id),
                                        until: Date().addingTimeInterval(30), stoppable: false) else { return nil }
                switch s["state"] {
                case "missing"? where s["removed"] == "1":
                    let clean = teardown(tries: 2)
                    return .done(monitor.cause.map { stopped($0, clean: clean) } ?? removed(clean: clean))
                case "exited"?, "dead"?:
                    if complete { return .done(finish(s)) }
                    found()
                case "missing"? where started:  // removed by the app, or by someone on the worker
                    return .done(lost())
                case "missing"?, "created"?:  // never started; the teardown also stops a late start
                    guard teardown(tries: 1) else { return nil }
                    if let c = monitor.cause { return .done(stopped(c, clean: true)) }
                    monitor.release(exitCode: nil, reason: .spawnFailed)
                    return .again("connection lost before the command started")
                case nil: break
                default: found()
                }
                return nil
            }

            var pause: TimeInterval = 0
            func over() -> Bool { Date() >= deadline || monitor.impatient || stopper.gaveUp }
            while !over() {
                let opened = Date()
                if let code = round(over) { return code }
                pause = Date().timeIntervalSince(opened) > 30 ? 1 : min(Swift.max(pause * 2, 1), 15)
                wait(pause, unless: over)
            }
            // The Mac may have slept through the deadline: the result can still be there.
            let limit = Date().addingTimeInterval(unconfirmed && !started ? 0 : remote.finalLimit)
            func reallyOver() -> Bool { Date() >= limit || monitor.impatient }
            while !reallyOver() {
                if let code = round(reallyOver) { return code }
                wait(1, unless: reallyOver)
            }
            if let c = monitor.cause {
                ctx.stderr("cgate: could not confirm the stop; the app keeps trying, and \(worker.name) ends the job at its time limit")
                if case .signal = c { return .done(stopped(c, clean: false)) }
            }
            return .done(lost())
        }

        private func lost() -> Int32 {
            monitor.release(exitCode: nil, reason: .lost)
            ctx.stderr(CgateMessage.workerLost(worker.name))
            return CgateExit.workerLost
        }

        /// The container has ended. Only its own marks say why: a stop request may have come after
        /// the command ended by itself (e.g. while the Mac slept, or during the steps below).
        private func finish(_ s: [String: String]) -> Int32 {
            let wasStopped = s["stopped"] == "1"
            if !wasStopped { fetchArtifacts() }
            let clean = teardown(tries: 3)
            if wasStopped { return monitor.cause.map { stopped($0, clean: clean) } ?? removed(clean: clean) }
            let code = s["code"].flatMap(Int32.init) ?? CgateExit.workerLost
            if s["expired"] == "1" {
                monitor.release(exitCode: code, reason: clean ? .killed : .lost)
                ctx.stderr(CgateMessage.walltimeKilled(max: max, worker: worker.name))
                return CgateExit.walltimeKill
            }
            if s["oom"] == "true" {
                let share = ContainerSpec.share(config, worker, workerCPUs: worker.cpus)?.memoryMB ?? 0
                ctx.stderr("cgate: out of memory on \(worker.name) (limit for the command: \(share) MB)")
            }
            monitor.release(exitCode: code, reason: clean ? .exited : .lost)
            return code
        }

        /// true = nothing of this run is left except the workspace.
        private func teardown(tries: Int) -> Bool {
            for i in 0..<tries {
                if i > 0 { wait(2) { monitor.impatient } }
                if (try? call(RemoteScripts.teardown(workspace: project.workspace, job: id),
                              until: Date().addingTimeInterval(30), stoppable: false)) != nil { return true }
            }
            return false
        }

        private func fetchArtifacts() {
            guard !config.artifacts.isEmpty else { return }
            Self.pruneArtifacts(remote.artifactsDir)
            let limit = Date().addingTimeInterval(600)
            // Not by a gate level: the job is done. `cgate offload stop` frees the workspace, though.
            func interrupted() -> Bool {
                switch monitor.cause {
                case .signal?, .gate(.userKill)?: true
                default: Date() >= limit
                }
            }
            guard let found = try? callRaw(RemoteScripts.artifacts(workspace: project.workspace, paths: config.artifacts),
                                           until: Date().addingTimeInterval(60), stoppable: false) else {
                return ctx.stderr("cgate: artifacts could not be fetched")
            }
            let paths = FileList.split(found)
            let note = paths.count < config.artifacts.count ? " (some were missing or outside the worktree)" : ""
            guard !paths.isEmpty else { return ctx.stderr("cgate: no artifacts\(note)") }
            let dir = "\(remote.artifactsDir)/\(RemoteScripts.id(id))"
            try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true,
                                                     attributes: [.posixPermissions: 0o700])
            // No -l: links are skipped, so nothing can point outside the directory.
            let code = try? rsync(["-rpt", "--from0", "--files-from=-",
                                   "\(worker.sshHost):offload/\(project.workspace)/src/", dir + "/"], paths,
                                  cancelled: interrupted)
            switch code {
            case 0?: ctx.stderr("cgate: artifacts\(note): \(dir)")
            case 23?, 24?: ctx.stderr("cgate: artifacts (incomplete): \(dir)")
            default: ctx.stderr("cgate: artifacts could not be fetched")
            }
        }

        /// Job directories older than a week.
        static func pruneArtifacts(_ root: String) {
            let fm = FileManager.default
            for name in (try? fm.contentsOfDirectory(atPath: root)) ?? [] where UUID(uuidString: name) != nil {
                let p = root + "/" + name
                guard let a = try? fm.attributesOfItem(atPath: p), a[.type] as? FileAttributeType == .typeDirectory,
                      let m = a[.modificationDate] as? Date, Date().timeIntervalSince(m) > 7 * 86400 else { continue }
                try? fm.removeItem(atPath: p)
            }
        }
    }
}

/// Waits for a stop request, then stops the container; the log stream ends by itself after that.
private final class Stopper: @unchecked Sendable {  // guarded by lock
    private let lock = NSLock()
    private var over = false
    private var failed = false

    init(monitor: LeaseMonitor, remote: RemoteContext, worker: Worker, workspace: String, job: UUID) {
        Thread.detachNewThread { [self] in
            while monitor.cause == nil {
                if lock.withLock({ over }) { return }
                Thread.sleep(forTimeInterval: 0.05)
            }
            let limit = Date().addingTimeInterval(remote.stopLimit)
            while !lock.withLock({ over }) {
                let r = Exec.run([remote.shell.ssh] + remote.shell.sshArguments(worker), stdin: RemoteScripts.stop(workspace: workspace, job: job).stdin,
                                 cancelled: { Date() >= limit })
                if r == .exited(0) { return }
                if Date() >= limit { lock.withLock { failed = true }; return }
                Thread.sleep(forTimeInterval: min(2, remote.reconnectMax))
            }
        }
    }

    var gaveUp: Bool { lock.withLock { failed } }
    func finish() { lock.withLock { over = true } }
}

/// Signals of the cgate process: the current job's monitor gets them; between tries they end the wait.
private final class SignalBox: @unchecked Sendable {  // guarded by lock
    private let lock = NSLock()
    private var got: Int32?
    private var _monitor: LeaseMonitor?

    var first: Int32? { lock.withLock { got } }
    var monitor: LeaseMonitor? {
        get { lock.withLock { _monitor } }
        set {
            let pending: Int32? = lock.withLock { _monitor = newValue; return got }
            if let newValue, let pending { newValue.signal(pending) }
        }
    }

    func install() -> [DispatchSourceSignal] {
        [SIGINT, SIGTERM, SIGHUP].map { sig in
            signal(sig, SIG_IGN)
            let s = DispatchSource.makeSignalSource(signal: sig, queue: .global())
            s.setEventHandler { [self] in
                let m: LeaseMonitor? = lock.withLock { if got == nil { got = sig }; return _monitor }
                m?.signal(sig)
            }
            s.resume()
            return s
        }
    }
}
