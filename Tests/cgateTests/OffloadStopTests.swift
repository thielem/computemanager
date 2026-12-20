import Foundation
import Testing
@testable import cgate
@testable import GateCore
import Shared

/// `cgate offload stop` and the message while a workspace is in use.
@Suite(.serialized) struct OffloadStopTests {
    private static let simple = #"{"image":"img"}"#

    private func harness() throws -> Harness {
        try Harness(slots: 1, offload: OffloadSettings(workers: [Worker(name: "w1", slots: 2)]))
    }

    private func stop(_ f: FakeWorker, _ link: GateLink, _ job: UUID? = nil, cwd: String? = nil) async -> (code: Int32, out: String) {
        let (p, s, w, d) = (f.projects, f.dir + "/offload.json", cwd ?? f.repo, f.dir), out = Lines()
        let rc = await offPool {
            var c = OffloadCommand(link: link, cwd: w, projectsDir: p, settingsFile: s,
                                   shell: RemoteShell(ssh: d + "/bin/ssh", rsync: d + "/bin/rsync"),
                                   out: { out.add($0) }, err: { out.add($0) })
            c.stopPatience = 5
            return c.run(.stop(job: job))
        }
        return (rc, out.all.joined(separator: "\n"))
    }

    private func run(_ h: Harness, _ f: FakeWorker, _ cmd: String, wait: Bool = false) -> @Sendable () -> Int32 {
        var c = h.ctx()
        c.cwd = f.repo
        let (ctx, r) = (c, f.remote(out: Lines(), err: Lines()))
        let o = RunOptions(maxRuntime: 60, session: "s", ticket: nil, command: [cmd], wait: wait, worker: "w1")
        return { RemoteRunner.run(o, on: "w1", ctx, r) }
    }

    /// A container in the fake docker.
    private func container(_ f: FakeWorker, _ name: String, _ job: UUID, _ ws: String, _ status: String) throws {
        let d = "\(f.dir)/docker/\(name)"
        try FileManager.default.createDirectory(atPath: d, withIntermediateDirectories: true)
        try "cgate=1\ncgate.job=\(RemoteScripts.id(job))\ncgate.workspace=\(ws)\n\(name.contains("-svc-") ? "cgate.role=aux\n" : "")".write(toFile: d + "/labels", atomically: true, encoding: .utf8)
        try (status + "\n").write(toFile: d + "/status", atomically: true, encoding: .utf8)
    }

    /// What the finara agent saw: cgate is gone, the job has exited, service and `active` are left.
    private func leftovers(_ f: FakeWorker) throws -> UUID {
        let (job, ws) = (UUID(), f.project.workspace)
        _ = f.sh(RemoteScripts.probe(keep: "", minDisk: OffloadLimit(on: false, value: 0), meminfo: f.dir + "/meminfo"))
        #expect(f.sh(RemoteScripts.claim(workspace: ws, job: job, worktree: f.project.worktree, prepareLimit: 600)).out == "claimed=1\n")
        try container(f, "cgate-" + RemoteScripts.id(job), job, ws, "exited")
        try container(f, "cgate-\(RemoteScripts.id(job))-svc-db", job, ws, "running")
        return job
    }

    /// As parsed from the worker's output.
    private func date(_ s: String) -> Date? { WorkspaceHolder(["holder": UUID().uuidString, "since": s])?.since }

    private func active(_ f: FakeWorker, _ ws: String? = nil) -> String? {
        try? String(contentsOfFile: "\(f.home)/offload/\(ws ?? f.project.workspace)/active", encoding: .utf8)
    }

    @Test func endsARunningJob() async throws {
        let (f, h) = (try FakeWorker(), try harness())
        try f.config(Self.simple); try f.put("a", "a")
        let go = run(h, f, "sleep 60", wait: true)
        async let code = offPool(go)
        #expect(await eventually(20) { await h.status().leases.first?.phase == .running })
        let id = try #require(await h.status().leases.first?.jobId)
        let r = await stop(f, h.link)
        #expect(r.code == 0 && r.out.hasPrefix("job \(RemoteScripts.id(id)) on w1: "), "\(r.out)")
        #expect(await code == CgateExit.stoppedByUser)
        #expect(h.stderr.all.last == CgateMessage.jobStopped("w1"))
        let s = await h.status()
        #expect(s.leases.isEmpty && s.pendingNotices.isEmpty)  // the agent that stopped it is not told off
        #expect(f.containers.isEmpty && active(f) == nil)
        let again = await stop(f, h.link)
        #expect(again.code == 0 && again.out == "nothing to stop: no job of this worktree on w1", "\(again.out)")
    }

    /// `--wait` must not start it again.
    @Test func endsAPreparingJob() async throws {
        let (f, h) = (try FakeWorker(), try harness())
        try f.config(#"{"image":"img","setup":[{"run":"touch '\#(f.dir)/preparing'; sleep 30"}]}"#); try f.put("a", "a")
        let go = run(h, f, "touch '\(f.dir)/ran'", wait: true)
        async let code = offPool(go)
        #expect(await eventually(20) { f.exists("preparing") })
        let r = await stop(f, h.link)
        #expect(r.code == 0, "\(r.out)")
        #expect(await code == CgateExit.stoppedByUser)
        #expect(h.stderr.all.last == CgateMessage.jobStopped("w1") && !f.exists("ran"))
        #expect(f.containers.isEmpty && active(f) == nil)
        #expect(await h.status().leases.isEmpty)
    }

    /// Only the worker knows of the stop: no directive from the app reached this cgate.
    @Test(arguments: [false, true]) func runLearnsItFromTheWorker(_ preparing: Bool) async throws {
        let (f, h) = (try FakeWorker(), try harness())
        let slow = #"{"image":"img","before":["touch '\#(f.dir)/preparing'; sleep 3"]}"#
        try f.config(preparing ? slow : Self.simple); try f.put("a", "a")
        let go = run(h, f, preparing ? "touch '\(f.dir)/ran'" : "sleep 60", wait: true)
        async let code = offPool(go)
        #expect(await eventually(20) {
            let l = await h.status().leases.first
            return preparing ? f.exists("preparing") : l?.phase == .running && !f.containers.isEmpty
        })
        let id = try #require(await h.status().leases.first?.jobId)
        let out = f.sh(RemoteScripts.free(job: id)).out
        #expect(out.hasPrefix(preparing ? "was=leftovers\n" : "was=running\n") && out.hasSuffix("free=1\n"), "\(out)")
        #expect(await code == CgateExit.stoppedByUser)
        #expect(h.stderr.all.last == CgateMessage.jobStopped("w1") && !f.exists("ran"))
        #expect(await h.status().leases.isEmpty && f.containers.isEmpty)
    }

    @Test func freesLeftoversAtOnce() async throws {
        let (f, h) = (try FakeWorker(), try harness())
        try f.config(Self.simple); try f.put("a", "a")
        let job = try leftovers(f)
        let go = run(h, f, "exit 5", wait: true)
        async let waiting = offPool(go)
        let wanted = "in use by job \(RemoteScripts.id(job)), which ended at \(CgateMessage.clock(date("2026-01-01T10:05:00Z")))"
        #expect(await eventually(20) { h.stderr.all.contains { $0.contains(wanted) } }, "\(h.stderr.all)")
        #expect(h.stderr.all.filter { $0.contains("in use by job") }.count == 1)
        #expect(h.stderr.all.contains { $0.contains("`cgate offload stop \(RemoteScripts.id(job))`") })
        let r = await stop(f, h.link, job)
        #expect(r.code == 0 && r.out == "job \(RemoteScripts.id(job)) on w1: had already ended; removed what was left of it; its workspace is free", "\(r.out)")
        #expect(await waiting == 5)  // the waiting run gets the workspace and is not touched
    }

    /// From the worktree, without the app, twice at the same time.
    @Test func leftoversWithoutAppAndTwice() async throws {
        let f = try FakeWorker()
        try #"{"workers":[{"name":"w1"}]}"#.write(toFile: f.dir + "/offload.json", atomically: true, encoding: .utf8)
        _ = try leftovers(f)
        let none = GateLink(path: "/tmp/cm-test-none.sock")
        async let (a, b) = (stop(f, none), stop(f, none))
        let both = await [a, b]
        #expect(both.allSatisfy { $0.code == 0 } && both.contains { $0.out.contains("removed what was left") }, "\(both)")
        #expect(f.containers.isEmpty && active(f) == nil)
    }

    /// The next run has claimed the workspace: stopping the old job must not touch it.
    @Test func neverTouchesTheNextRun() async throws {
        let (f, h) = (try FakeWorker(), try harness())
        let (old, next, other) = (try leftovers(f), UUID(), UUID())
        let (ws, tree) = (f.project.workspace, f.project.worktree)
        #expect(f.sh(RemoteScripts.teardown(workspace: ws, job: old)).code == 0)
        #expect(f.sh(RemoteScripts.claim(workspace: ws, job: next, worktree: tree, prepareLimit: 600)).out == "claimed=1\n")
        try container(f, "cgate-" + RemoteScripts.id(next), next, ws, "running")
        try container(f, "cgate-\(RemoteScripts.id(old))-svc-db", old, ws, "running")  // late leftover
        let before = active(f)
        for id in [old, old, other] { #expect(await stop(f, h.link, id).code == 0) }
        #expect(f.containers == ["cgate-" + RemoteScripts.id(next)] && active(f) == before && before != nil)
        // Late scripts of the old run don't write into the workspace either.
        for s in [RemoteScripts.applyManifest(workspace: ws, job: old, removed: [], files: ["x"]),
                  RemoteScripts.manifest(workspace: ws, job: UUID()), RemoteScripts.checkOwner(workspace: ws, job: old), RemoteScripts.protect(workspace: ws, job: old, files: ["x"])] {
            #expect(f.sh(s).out == "error=\(RemoteScripts.stopped)\n")
        }
        #expect(active(f) == before && f.containers.count == 1)
    }

    /// A run that begins between the question to the app and the look at the worker is left out.
    /// One that registers again after a restart of the app is older, and is stopped.
    @Test(arguments: [false, true]) func aRunThatBeginsMeanwhileIsLeftOut(_ older: Bool) async throws {
        let f = try FakeWorker()
        let job = try leftovers(f)  // stands for the new run: the app knows it only the second time
        let path = "/tmp/cm-test-\(getpid())-\(UInt32.random(in: 0...UInt32.max)).sock"
        let asked = Lines(), ws = f.project.workspace
        let start = older ? Date(timeIntervalSinceNow: -60) : .distantFuture
        let lease = Lease(jobId: job, sessionId: "s", cwd: f.repo, command: "x", pid: getpid(), pgid: nil, startedAt: start,
                          maxRuntimeSeconds: 60, autoWrapped: false, worker: "w1", workspace: ws, phase: .preparing)
        let server = GateServer(path: path) { req, _ in
            guard case .offloadStatus = req else { asked.add("kill"); return .failure(WireError(.unknownOp, "")) }
            asked.add("status")
            return .success(.offloadStatus(OffloadStatus(settings: OffloadSettings(workers: [Worker(name: "w1")]),
                                                         leases: asked.all.count == 2 ? [lease] : [])))
        }
        try server.start()
        defer { server.stop() }
        let r = await stop(f, GateLink(path: path))
        let name = "job \(RemoteScripts.id(job)) on w1: "
        if older {
            #expect(r.code == 0 && r.out.hasPrefix(name + "had already ended; removed"), "\(r.out)")
            #expect(asked.all.contains("kill") && f.containers.isEmpty && active(f) == nil)
        } else {
            #expect(r.code == 0 && r.out == name + "not stopped, it began after this command")
            #expect(asked.all == ["status", "status"] && f.containers.count == 2 && active(f) != nil)
        }
    }

    /// An app that answers with an error is running: without its leases only an exact id is safe.
    @Test func anAppThatFailsIsNotAnAppThatIsOff() async throws {
        let f = try FakeWorker()
        try #"{"workers":[{"name":"w1"}]}"#.write(toFile: f.dir + "/offload.json", atomically: true, encoding: .utf8)
        let job = try leftovers(f)
        let path = "/tmp/cm-test-\(getpid())-\(UInt32.random(in: 0...UInt32.max)).sock"
        let server = GateServer(path: path) { _, _ in .failure(WireError(.unknownOp, "")) }
        try server.start()
        defer { server.stop() }
        let r = await stop(f, GateLink(path: path))
        #expect(r.code == 1 && r.out.contains("too old") && !r.out.contains("not running") && f.containers.count == 2, "\(r.out)")
        #expect(await stop(f, GateLink(path: path), job).code == 0)
        #expect(f.containers.isEmpty)
    }

    /// Only the lock is taken: say so, and `--wait` goes on.
    @Test func waitsForACleanup() async throws {
        let (f, h) = (try FakeWorker(), try harness())
        try f.config(Self.simple); try f.put("a", "a"); f.touch("locked")
        let go = run(h, f, "exit 5", wait: true)
        async let code = offPool(go)
        #expect(await eventually(20) { h.stderr.all.contains { $0.contains(CgateMessage.workerCleaning) } }, "\(h.stderr.all)")
        f.remove("locked")
        #expect(await code == 5 && !h.stderr.all.contains { $0.contains("in use") })
    }

    @Test func contactLost() async throws {
        let (f, h) = (try FakeWorker(), try harness())
        let job = try leftovers(f)
        try f.cut("cut-after", "echo stop >")
        let r = await stop(f, h.link, job)
        #expect(r.code == CgateExit.workerLost && r.out.contains("unknown whether the job was stopped"), "\(r.out)")
        f.touch("down")
        #expect(await stop(f, h.link).code == CgateExit.workerLost)
    }

    /// A cgate that doesn't react (frozen) keeps neither the worker's workspace nor the slot.
    @Test func leaseOfASilentRunIsReleased() async throws {
        let (f, h) = (try FakeWorker(), try harness())
        guard case .success(.acquire(.workerGranted(let id, _, _, _))) = await h.svc.handle(.acquire(AcquireRequest(
            sessionId: "s", cwd: f.repo, command: "x", pid: getpid(), maxRuntimeSeconds: 60, worker: "w1", workspace: f.project.workspace)))
        else { Issue.record("no lease"); return }
        let r = await stop(f, h.link)
        #expect(r.code == 0 && r.out.contains(RemoteScripts.id(id)), "\(r.out)")
        #expect(await h.status().leases.isEmpty)
    }

    /// The job has ended, cgate is fetching: a stop ends that too, and the result still counts.
    @Test func stopDuringTheArtifactFetch() async throws {
        let (f, h) = (try FakeWorker(), try harness())
        try f.config(#"{"image":"img","artifacts":["x"]}"#); try f.put("a", "a"); f.touch("rsync-hold")
        let go = run(h, f, "echo art > x; exit 4")
        async let code = offPool(go)
        #expect(await eventually(20) { f.exists("pulling") })
        let r = await stop(f, h.link)
        #expect(r.code == 0 && f.exists("rsync-hold"), "\(r.out)")
        #expect(await code == 4)
        #expect(await h.status().leases.isEmpty && f.containers.isEmpty && active(f) == nil)
    }

    /// The container of an ended job keeps its workspace from being cleaned up until it is
    /// stopped or pruned: its cgate may still be fetching artifacts. Services don't count.
    @Test func cleanupLeavesUnfetchedResults() throws {
        let f = try FakeWorker()
        let (job, ws) = (try leftovers(f), f.project.workspace)
        let root = "\(f.home)/offload"
        try FileManager.default.removeItem(atPath: "\(f.dir)/docker/cgate-\(RemoteScripts.id(job))-svc-db")
        try FileManager.default.removeItem(atPath: "\(root)/\(ws)/active")  // by the watchdog
        let other = "other-00000002", svc = UUID()
        try FileManager.default.copyItem(atPath: "\(root)/\(ws)", toPath: "\(root)/\(other)")
        try container(f, "cgate-\(RemoteScripts.id(svc))-svc-db", svc, other, "exited")
        try "0".write(toFile: f.dir + "/disk", atomically: true, encoding: .utf8)
        let clean = RemoteScripts.cleanup(all: false, minDisk: OffloadLimit(value: 8))
        #expect(f.sh(clean).out == "removed=\(other)\n")
        #expect(f.sh(RemoteScripts.cleanup(all: true, minDisk: OffloadLimit(value: 8))).out.isEmpty)
        // It doesn't block the next run of its worktree, and after a stop it is free at once.
        #expect(f.sh(RemoteScripts.free(job: job)).out == "was=ended\nfree=1\n")
        #expect(f.sh(clean).out == "removed=\(ws)\n")
    }

    /// 0.2.0 writes the same `active` and labels. What isn't known is left out.
    @Test func holderOfABusyWorkspace() throws {
        let f = try FakeWorker()
        let (job, ws) = (try leftovers(f), f.project.workspace)
        let name = "\(f.dir)/docker/cgate-" + RemoteScripts.id(job)
        func busy() -> WorkspaceHolder? {
            let o = RemoteOutput.parse(f.sh(RemoteScripts.claim(workspace: ws, job: UUID(), worktree: f.project.worktree, prepareLimit: 60)).out)
            #expect(o["busy"] == "1")
            return WorkspaceHolder(o)
        }
        let ended = date("2026-01-01T10:05:00.5Z"), began = date("2026-01-01T10:00:00Z")
        #expect(busy() == WorkspaceHolder(job: job, state: .ended, since: ended) && ended != nil)
        try "running\n".write(toFile: name + "/status", atomically: true, encoding: .utf8)
        #expect(busy() == WorkspaceHolder(job: job, state: .running, since: began))
        try FileManager.default.removeItem(atPath: name)
        let claimed = busy()
        #expect(claimed?.job == job && claimed?.state == nil && abs(claimed?.since?.timeIntervalSinceNow ?? 99) < 30)
        // Only the service is left, `active` is gone or unreadable.
        let file = "\(f.home)/offload/\(ws)/active"
        try FileManager.default.removeItem(atPath: file)
        #expect(busy() == WorkspaceHolder(job: job))
        try "$(x) \(Int(Date().timeIntervalSince1970) + 600)\n".write(toFile: file, atomically: true, encoding: .utf8)
        #expect(busy() == nil)
    }

    @Test func messages() {
        let id = UUID(), t = Date(), at = CgateMessage.clock(t), s = RemoteScripts.id(id)
        func text(_ st: WorkspaceHolder.State?, _ d: Date?) -> String { CgateMessage.workspaceInUse(WorkspaceHolder(job: id, state: st, since: d)) }
        let base = "the workspace of this worktree is in use"
        #expect(CgateMessage.workspaceInUse(nil) == base)
        #expect(text(nil, nil) == base + " by job \(s) (stop it: `cgate offload stop \(s)`)")
        #expect(text(nil, t) == base + " by job \(s), since \(at) (stop it: `cgate offload stop \(s)`)")
        #expect(text(.running, t) == base + " by job \(s), running since \(at) (stop it: `cgate offload stop \(s)`)")
        #expect(text(.ended, nil) == base + " by job \(s), which ended and is being cleaned up (free it now: `cgate offload stop \(s)`)")
        #expect(date("0001-01-01T00:00:00Z") == nil && date("") == nil)
    }
}
