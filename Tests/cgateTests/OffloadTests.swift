import Foundation
import Testing
@testable import cgate
@testable import GateCore
import Shared

/// The disk rule is off unless a test is about it.
private extension RemoteScripts {
    static func probe(keep: String, meminfo: String) -> RemoteScript {
        probe(keep: keep, minDisk: OffloadLimit(on: false, value: 8), meminfo: meminfo)
    }
    static func cleanup(all: Bool) -> RemoteScript { cleanup(all: all, minDisk: OffloadLimit(on: false, value: 8)) }
    // Any job: these workspaces are not claimed.
    static func manifest(workspace: String) -> RemoteScript { manifest(workspace: workspace, job: UUID()) }
    static func applyManifest(workspace: String, removed: [String], files: [String]) -> RemoteScript {
        applyManifest(workspace: workspace, job: UUID(), removed: removed, files: files)
    }
}

private let simple = #"{"image":"img"}"#

private func lines(_ l: Lines) -> String { l.all.joined() }

private func offloadHarness(_ w: Worker = Worker(name: "w1"), level: GateLevel = .on) throws -> Harness {
    try Harness(slots: 1, level: level, offload: OffloadSettings(workers: [w]))
}

private func on(_ cmd: String..., wait: Bool = false) -> RunOptions {
    RunOptions(maxRuntime: 60, session: "s", ticket: nil, command: cmd, wait: wait, worker: "w1")
}

private func runCtx(_ h: Harness, _ f: FakeWorker) -> RunContext {
    var c = h.ctx()
    c.cwd = f.repo
    return c
}

@Suite(.serialized) struct RemoteRunTests {
    @Test func runsInTheSyncedWorktreeAndCleansUp() async throws {
        let (f, h) = (try FakeWorker(), try offloadHarness())
        // A missing artifact is covered by scripts/e2e/offload.sh: openrsync as the sender gives up there.
        try f.config(#"{"image":"img","artifacts":["out"]}"#)
        try f.put("a.txt", "A"); try f.put("sub/b 'q'.txt", "B"); try f.put(".gitignore", ".env*\n*.key\n")
        try f.put(".env.local", "SECRET=1"); try f.put("sa.key", "no")
        // Linked worktrees often link their env file to the main checkout: the content is copied.
        try "LINKED=1".write(toFile: f.dir + "/shared", atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(atPath: f.repo + "/.env", withDestinationPath: f.dir + "/shared")
        let (out, err) = (Lines(), Lines())
        let (c, r) = (runCtx(h, f), f.remote(out: out, err: err))
        let code = await offPool {
            RemoteRunner.run(on("cat a.txt sub/*; ls; mkdir -p out; echo art > out/x; echo oops >&2; exit 7"), on: "w1", c, r)
        }
        #expect(code == 7)
        #expect(lines(out).hasPrefix("AB") && lines(out).contains("a.txt") && !lines(out).contains("sa.key"))
        #expect(!lines(out).contains("oops") && lines(err).contains("oops\n"))
        for (name, text) in [(".env.local", "SECRET=1"), (".env", "LINKED=1")] {
            let a = try FileManager.default.attributesOfItem(atPath: f.src + "/" + name)
            #expect(a[.posixPermissions] as? Int == 0o600 && a[.type] as? FileAttributeType == .typeRegular)
            #expect(try String(contentsOfFile: f.src + "/" + name, encoding: .utf8) == text)
        }
        #expect(await h.status().leases.isEmpty)
        #expect(f.containers.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: "\(f.home)/offload/\(f.project.workspace)/active"))
        let jobs = try FileManager.default.contentsOfDirectory(atPath: f.dir + "/artifacts")
        #expect(try String(contentsOfFile: "\(f.dir)/artifacts/\(jobs[0])/out/x", encoding: .utf8) == "art\n")
        #expect(!FileManager.default.fileExists(atPath: f.repo + "/out"))
        #expect(!h.stderr.all.joined().contains("SECRET") && !f.dockerLog.contains("SECRET"))

        // Next run: a file deleted here disappears there, files made there stay.
        try FileManager.default.removeItem(atPath: f.repo + "/sub/b 'q'.txt")
        let (out2, err2) = (Lines(), Lines())
        let r2 = f.remote(out: out2, err: err2)
        #expect(await offPool { RemoteRunner.run(on("ls; cat out/x"), on: "w1", c, r2) } == 0)
        #expect(!lines(out2).contains("sub") && lines(out2).contains("art"))
    }

    @Test func reconnectsWithoutLosingOrRepeatingOutput() async throws {
        let (f, h) = (try FakeWorker(), try offloadHarness())
        try f.config(simple); try f.put("a", "a"); f.touch("drop")
        let (out, err) = (Lines(), Lines())
        let (c, r) = (runCtx(h, f), f.remote(out: out, err: err))
        #expect(await offPool { RemoteRunner.run(on("echo one; echo two; echo three; echo e >&2"), on: "w1", c, r) } == 0)
        #expect(lines(out) == "one\ntwo\nthree\n")
        #expect(lines(err).hasSuffix("e\n"))
    }

    @Test func hardStopStopsTheContainer() async throws {
        let (f, h) = (try FakeWorker(), try offloadHarness())
        try f.config(simple); try f.put("a", "a")
        let (c, r) = (runCtx(h, f), f.remote(out: Lines(), err: Lines()))
        async let code = offPool { RemoteRunner.run(on("sleep 60"), on: "w1", c, r) }
        #expect(await eventually(20) { await h.status().leases.first?.phase == .running })
        let s = await h.status()
        #expect(s.localLeases.isEmpty && s.leases[0].worker == "w1")
        _ = await h.svc.handle(.setGate(SetGateRequest(level: .hardStop)))
        #expect(await code == 78)
        #expect(f.containers.isEmpty)
        #expect(h.stderr.all.contains(CgateMessage.stoppedByUser))
    }

    @Test func setupRunsOnlyWhenItsInputsChange() async throws {
        let (f, h) = (try FakeWorker(), try offloadHarness())
        try f.config(#"{"image":"img","setup":[{"run":"echo x >> ran","inputs":["lock"]}],"before":["echo b >> before"]}"#)
        try f.put("lock", "1")
        let c = runCtx(h, f)
        func go() async -> String {
            let out = Lines(), r = f.remote(out: out, err: Lines())
            #expect(await offPool { RemoteRunner.run(on("cat ran before"), on: "w1", c, r) } == 0)
            return lines(out)
        }
        #expect(await go() == "x\nb\n")
        #expect(await go() == "x\nb\nb\n")
        try f.put("lock", "2")
        #expect(await go() == "x\nx\nb\nb\nb\n")
        // Another image: e.g. a .venv points to the Python of the image it was made with.
        try "sha256:other".write(toFile: f.dir + "/image-id", atomically: true, encoding: .utf8)
        #expect(await go() == "x\nx\nx\nb\nb\nb\nb\n")
    }

    /// Elements look like options, shell syntax and (joined to the quote) one character.
    @Test func serviceCommandArrivesUnchanged() async throws {
        let (f, h) = (try FakeWorker(), try offloadHarness())
        let command = ["server", "/data", "--privileged", "-v=/:/host", "", "a'b", "a'\u{301}; touch \(f.dir)/pwned; '\u{301}",
                       "$(touch \(f.dir)/pwned) `id` \"x\" \\ ; &\n>x", "*"]
        let json: [String: Any] = ["image": "img", "services": ["s3": ["image": "minio/minio", "command": command]]]
        try f.config(String(decoding: JSONSerialization.data(withJSONObject: json), as: UTF8.self))
        try f.put("a", "a")
        let (c, r) = (runCtx(h, f), f.remote(out: Lines(), err: Lines()))
        #expect(await offPool { RemoteRunner.run(on("true"), on: "w1", c, r) } == 0, "\(h.stderr.all)")
        let got = try Data(contentsOf: URL(fileURLWithPath: f.dir + "/service-argv"))
        #expect(got == command.reduce(into: Data()) { $0.append(Data($1.utf8)); $0.append(0) })
        #expect(!f.exists("pwned"))
    }

    /// `envFiles: false`: copies of earlier runs are gone before the first step; what git doesn't
    /// ignore is copied as ever, and a link is not replaced by the ignored file behind it.
    @Test func envFilesCanStayHere() async throws {
        let (f, h) = (try FakeWorker(), try offloadHarness())
        let fm = FileManager.default
        try f.put(".gitignore", ".env*\nx/*.env\n!.env.public\n")
        for n in [".env.local", "x/prod.env", "sub/.env", ".env.tracked", ".env.public", "open.env"] { try f.put(n, n) }
        try "LINKED".write(toFile: f.dir + "/shared", atomically: true, encoding: .utf8)
        for n in [".env", "link.env"] { try fm.createSymbolicLink(atPath: f.repo + "/" + n, withDestinationPath: f.dir + "/shared") }
        f.git("add", "-f", ".env.tracked")
        func go(_ extra: String) async throws -> Set<String> {
            try f.config(#"{"image":"img","before":["find . -name '*.env*' > seen; mkdir -p x && chmod 500 x"]\#(extra)}"#)
            let (c, r) = (runCtx(h, f), f.remote(out: Lines(), err: Lines()))
            #expect(await offPool { RemoteRunner.run(on("true"), on: "w1", c, r) } == 0, "\(h.stderr.all)")
            return Set(try String(contentsOfFile: f.src + "/seen", encoding: .utf8).split(separator: "\n").map { String($0.dropFirst(2)) })
        }
        func isLink(_ n: String) -> Bool { (try? fm.destinationOfSymbolicLink(atPath: f.src + "/" + n)) != nil }
        let open: Set = [".env.tracked", ".env.public", "open.env", "link.env"]
        let all = open.union([".env.local", "x/prod.env", "sub/.env", ".env"])
        #expect(try await go("") == all)
        #expect(!isLink("link.env"))
        for _ in 1...2 { #expect(try await go(#","envFiles":false"#) == open) }
        #expect(isLink("link.env"))
        let mode = try fm.attributesOfItem(atPath: f.src + "/.env.tracked")[.posixPermissions] as? Int
        #expect(mode == 0o600)
        #expect(try await go(#","envFiles":true"#) == all)
        #expect(!isLink("link.env"))
    }

    /// Idle workspaces make room before the disk rule is checked; if that is not enough, nothing runs.
    @Test func idleWorkspacesMakeRoomForARun() async throws {
        let (f, h) = (try FakeWorker(), try offloadHarness())
        try f.config(simple); try f.put("a", "a")
        for i in 1...4 { _ = try workspace(f, "p-0000000\(i)", age: Double(i) * 3600) }
        FileManager.default.createFile(atPath: f.home + "/offload/.cgate-root", contents: nil)
        func go(_ gb: String) async throws -> Int32 {
            try gb.write(toFile: f.dir + "/disk", atomically: true, encoding: .utf8)
            let (c, r) = (runCtx(h, f), f.remote(out: Lines(), err: Lines()))
            return await offPool { RemoteRunner.run(on("true"), on: "w1", c, r) }
        }
        #expect(try await go("10") == 0)
        #expect(try workspaces(f) == ["p-00000001", "p-00000002", f.project.workspace])
        #expect(try await go("8") == 80)  // its own copy takes 1 GB and stays
        #expect(h.stderr.all.last?.contains("7.0 GB disk free, needs 8 GB") == true)
        #expect(try workspaces(f) == [f.project.workspace])
    }

    @Test func nothingRunsIfPreparingFails() async throws {
        let (f, h) = (try FakeWorker(), try offloadHarness())
        try f.put("a", "a")
        let c = runCtx(h, f)
        func go(_ config: String?, _ wanted: String) async throws {
            if let config { try f.config(config) }
            let r = f.remote(out: Lines(), err: Lines())
            let o = on("touch \(f.dir)/ran")
            #expect(await offPool { RemoteRunner.run(o, on: "w1", c, r) } == 80)
            #expect(h.stderr.all.last?.contains(wanted) == true, "\(h.stderr.all)")
            #expect(await h.status().leases.isEmpty && f.containers.isEmpty)
        }
        try await go(nil, "cgate offload init")
        try await go(#"{"image":"img","setup":[{"run":"exit 4"}]}"#, "setup step 1 failed (exit 4)")
        try await go(#"{"offload":false}"#, "local-only")
        try await go(#"{"image":"img","servics":{}}"#, "unknown field 'servics'")
        // The Dockerfile belongs to the folder of its config file, also through links.
        try "FROM x".write(toFile: f.dir + "/Dockerfile", atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(atPath: f.projects + "/linked", withDestinationPath: f.dir + "/Dockerfile")
        for d in ["../Dockerfile", f.dir + "/Dockerfile", "linked"] {
            try await go(#"{"dockerfile":"\#(d)"}"#, "inside the folder of the config file")
        }
        try "MemAvailable: 500000 kB\n".write(toFile: f.dir + "/meminfo", atomically: true, encoding: .utf8)
        try await go(simple, "0.5 GB RAM free, needs 1 GB")
        f.touch("down")
        try await go(simple, "not reachable")
        #expect(!FileManager.default.fileExists(atPath: f.dir + "/ran"))
    }

    private static let noisy = "for i in $(seq 1 200); do echo out $i; echo err $i >&2; done; cat .env"

    /// One line per step; nothing of what the steps printed. The job's own output is unchanged.
    @Test func preparingIsQuiet() async throws {
        let (f, h) = (try FakeWorker(), try offloadHarness())
        try f.config(#"{"image":"img","setup":[{"run":"\#(Self.noisy)"}],"before":["\#(Self.noisy)","\#(Self.noisy)"]}"#)
        try f.put(".env", "SECRET=hush"); try f.put("a", "a")
        func go() async -> (steps: [String], out: String, err: String) {
            let (out, err) = (Lines(), Lines()), before = h.stderr.all.count
            let (c, r) = (runCtx(h, f), f.remote(out: out, err: err))
            #expect(await offPool { RemoteRunner.run(on("echo one; echo two >&2"), on: "w1", c, r) } == 0)
            let steps = h.stderr.all.dropFirst(before).map { $0.replacingOccurrences(of: #"[0-9.]+s\b"#, with: "T", options: .regularExpression) }
            return (steps, lines(out), lines(err))
        }
        let first = await go(), second = await go()
        let rest = ["cgate: before T", "cgate: start T", "cgate: running on w1 (prepared in T)"]
        #expect(first.steps == ["cgate: sync T", "cgate: image T", "cgate: setup T"] + rest)
        #expect(second.steps == ["cgate: sync T", "cgate: image T", "cgate: setup T (1 of 1 unchanged)"] + rest)
        for r in [first, second] { #expect(r.out == "one\n" && r.err == "two\n") }
    }

    @Test func failedStepShowsItsEnd() async throws {
        let (f, h) = (try FakeWorker(), try offloadHarness())
        try f.config(#"{"image":"img","before":["echo early","for i in $(seq 1 200); do echo line $i; done; echo the cause >&2; exit 4"]}"#)
        try f.put("a", "a")
        let err = Lines(), (c, r) = (runCtx(h, f), f.remote(out: Lines(), err: err))
        #expect(await offPool { RemoteRunner.run(on("true"), on: "w1", c, r) } == 80)
        let shown = lines(err).split(separator: "\n")
        #expect(shown.count == StepLog.maxLines && shown.first == "line 162" && shown.last == "the cause")
        #expect(h.stderr.all.contains { $0.hasPrefix("cgate: before ") && $0.hasSuffix("failed; last 40 of 201 lines of this step:") })
        #expect(h.stderr.all.last?.contains("before step 2 failed (exit 4)") == true)
    }

    @Test func waitTriesAgain() async throws {
        let (f, h) = (try FakeWorker(), try offloadHarness())
        try f.config(simple); try f.put("a", "a"); f.touch("down")
        let (c, r) = (runCtx(h, f), f.remote(out: Lines(), err: Lines()))
        async let code = offPool { RemoteRunner.run(on("exit 5", wait: true), on: "w1", c, r) }
        #expect(await eventually { h.stderr.all.contains { $0.contains("not reachable over SSH; waiting") } })
        try FileManager.default.removeItem(atPath: f.dir + "/down")
        #expect(await code == 5)
    }

    @Test func gateOffAndNoApp() async throws {
        let (f, h) = (try FakeWorker(), try offloadHarness(level: .noMore))
        try f.config(simple); try f.put("a", "a")
        let (c, r) = (runCtx(h, f), f.remote(out: Lines(), err: Lines()))
        #expect(await offPool { RemoteRunner.run(on("true"), on: "w1", c, r) } == 76)
        var down = c
        down.link = GateLink(path: "/tmp/cm-test-none.sock")
        let d = down
        #expect(await offPool { RemoteRunner.run(on("true"), on: "w1", d, r) } == 80)
        #expect(h.stderr.all.last?.contains(CgateMessage.appNotRunning) == true)
        #expect(f.dockerLog.isEmpty)
    }

    /// An app without offloading would treat `acquire` as a local run and use up a ticket.
    @Test func oldAppIsNeverAskedForASlot() async throws {
        let f = try FakeWorker()
        try f.config(simple); try f.put("a", "a")
        let path = "/tmp/cm-test-\(getpid())-\(UInt32.random(in: 0...UInt32.max)).sock"
        let (id, seen) = (UUID(), Lines())
        let server = GateServer(path: path) { req, _ in
            switch req {
            case .acquire: seen.add("acquire"); return .success(.acquire(.granted(jobId: id, maxRuntimeSeconds: 60)))
            case .cancelTicket: seen.add("cancel"); return .success(.cancelTicket)
            default: return .failure(WireError(.unknownOp, ""))
            }
        }
        try server.start()
        defer { server.stop() }
        let err = Lines()
        let c = RunContext(link: GateLink(path: path), env: [:], cwd: f.repo, stderr: { err.add($0) })
        let r = f.remote(out: Lines(), err: Lines())
        #expect(await offPool { RemoteRunner.run(on("true"), on: "w1", c, r) } == 80)
        #expect(seen.all.isEmpty && err.all.last?.contains("too old") == true)
    }
}

/// What a lost connection, a late stop or a hostile job may do (review round 1).
@Suite(.serialized) struct RemoteFailureTests {
    private static let full = #"{"image":"img","setup":[{"run":"true"}],"before":["true"]}"#

    @Test(arguments: [("claim", "belongs to another worktree"), ("sync", "did not arrive completely"),
                      ("image", "image build failed"), ("services", "cgate-watchdog \"$job\""), ("setup", "what='setup step 1'"),
                      ("before", "what='before step 1'"), ("rsync", "")])
    func dropWhilePreparing(_ step: String, _ text: String) async throws {
        let (f, h) = (try FakeWorker(), try offloadHarness())
        try f.config(Self.full); try f.put("a", "a")
        if step == "rsync" { f.touch("rsync-drop") } else { try f.cut("cut-after", text) }
        let (c, r) = (runCtx(h, f), f.remote(out: Lines(), err: Lines()))
        let o = on("echo x >> ran")
        #expect(await offPool { RemoteRunner.run(o, on: "w1", c, r) } == 80)
        #expect(h.stderr.all.last?.contains("not reachable over SSH") == true)
        #expect(!f.exists("cut-after") && !f.exists("rsync-drop"))
        #expect(await h.status().leases.isEmpty && f.containers.isEmpty)
        // The worktree is not blocked, and nothing ran the first time.
        let out = Lines(), r2 = f.remote(out: out, err: Lines())
        #expect(await offPool { RemoteRunner.run(on("cat a; cat ran"), on: "w1", c, r2) } == 1)
        #expect(lines(out) == "a\n")
    }

    @Test func appCleansUpIfThePreparationCannot() async throws {
        let (f, h) = (try FakeWorker(), try offloadHarness())
        try f.config(Self.full); try f.put("a", "a")
        try f.cut("cut-after", "what='before step 1'"); f.touch("then-down")
        let (c, r) = (runCtx(h, f), f.remote(out: Lines(), err: Lines()))
        #expect(await offPool { RemoteRunner.run(on("true"), on: "w1", c, r) } == 80)
        #expect(await eventually { h.sentByApp.all.count == 1 })
        #expect(h.sentByApp.all.first?.contains("remove_job || die") == true)
    }

    @Test(arguments: ["cut-before", "cut-after"]) func dropWhileStarting(_ when: String) async throws {
        let (f, h) = (try FakeWorker(), try offloadHarness())
        try f.config(simple); try f.put("a", "a"); try f.cut(when, "docker create ")
        let out = Lines()
        let (c, r) = (runCtx(h, f), f.remote(out: out, err: Lines()))
        #expect(await offPool { RemoteRunner.run(on("echo x >> ran; cat ran; exit 3"), on: "w1", c, r) } == 3)
        #expect(lines(out) == "x\n" && !f.exists(when))
        #expect(h.stderr.all.contains { $0.contains("trying again") })
    }

    /// The worker is away until the start is given up, and the command never got there.
    @Test(arguments: [false, true]) func startNeverArrived(_ wait: Bool) async throws {
        let (f, h) = (try FakeWorker(), try offloadHarness())
        try f.config(simple); try f.put("a", "a"); try f.cut("cut-before", "docker create "); f.touch("then-down")
        var r = f.remote(out: Lines(), err: Lines())
        // Short for the start; a second full deadline would be seen as a hang below.
        r.lostMargin = -(60 + GateSettings().walltimeGraceSeconds + Defaults.offloadWatchdogMargin) + 1
        r.finalLimit = 20
        let (c, remote) = (runCtx(h, f), r)
        async let code = offPool { RemoteRunner.run(on("echo x >> ran; cat ran; exit 5", wait: wait), on: "w1", c, remote) }
        #expect(await eventually(20) { f.exists("down") })
        try await Task.sleep(nanoseconds: 1_500_000_000)
        f.remove("down")
        #expect(await code == (wait ? 5 : 80))
        #expect(h.stderr.all.contains { $0.contains("connection lost before the command started") })
        #expect(FileManager.default.fileExists(atPath: f.src + "/ran") == wait)
        #expect(await h.status().leases.isEmpty && f.containers.isEmpty && h.sentByApp.all.isEmpty)
    }

    /// `link/deep` is below a linked folder of the repository.
    @Test func cacheBelowALinkedFolder() async throws {
        let (f, h) = (try FakeWorker(), try offloadHarness())
        try f.config(#"{"image":"img","caches":{"c":"link/deep"}}"#); try f.put("real/keep", "k")
        let fm = FileManager.default
        // A link to nothing must not stop the sync; `ignored` exists only on this side.
        try fm.createSymbolicLink(atPath: f.repo + "/dangling", withDestinationPath: "nowhere")
        try f.put(".gitignore", "ignored/\n"); try f.put("ignored/x", "x")
        let (c, r) = (runCtx(h, f), f.remote(out: Lines(), err: Lines()))
        func go(_ target: String) async throws -> Int32 {
            try? fm.removeItem(atPath: f.repo + "/link")
            try fm.createSymbolicLink(atPath: f.repo + "/link", withDestinationPath: target)
            return await offPool { RemoteRunner.run(on("true"), on: "w1", c, r) }
        }
        #expect(try await go("real") == 0)
        #expect(fm.fileExists(atPath: f.src + "/real/deep"))
        try fm.createDirectory(atPath: f.dir + "/outside", withIntermediateDirectories: true)
        #expect(try await go(f.dir + "/outside") == 80)
        #expect(h.stderr.all.last?.contains("src/link is a link out of the workspace") == true && !f.exists("outside/deep"))
        #expect(try await go("ignored") == 80)
        #expect(h.stderr.all.last?.contains("doesn't exist on the worker") == true, "\(h.stderr.all.last ?? "")")
        #expect(await h.status().leases.isEmpty)
    }

    /// Started, but nobody knows; then the worker stays away and the user kills the job.
    @Test func unconfirmedStopIsNotReportedAsOne() async throws {
        let (f, h) = (try FakeWorker(), try offloadHarness())
        try f.config(simple); try f.put("a", "a"); try f.cut("cut-after", "docker create "); f.touch("then-down")
        var r = f.remote(out: Lines(), err: Lines())
        r.stopLimit = 0.3
        r.finalLimit = 0.3
        let (c, remote) = (runCtx(h, f), r)
        async let code = offPool { RemoteRunner.run(on("sleep 2"), on: "w1", c, remote) }
        #expect(await eventually(20) { f.exists("down") })
        _ = await h.svc.handle(.setGate(SetGateRequest(level: .hardStop)))
        #expect(await code == 81)
        #expect(h.stderr.all.contains { $0.contains("could not confirm the stop") })
        #expect(await eventually { h.sentByApp.all.count == 1 })
        #expect(await h.status().leases.isEmpty)
    }

    /// Back within the stop limit: the container is stopped, also if its start was never confirmed.
    @Test func stopAfterUnconfirmedStart() async throws {
        let (f, h) = (try FakeWorker(), try offloadHarness())
        try f.config(simple); try f.put("a", "a"); try f.cut("cut-after", "docker create "); f.touch("then-down")
        let (c, r) = (runCtx(h, f), f.remote(out: Lines(), err: Lines()))
        async let code = offPool { RemoteRunner.run(on("sleep 60"), on: "w1", c, r) }
        #expect(await eventually(20) { f.exists("down") })
        _ = await h.svc.handle(.setGate(SetGateRequest(level: .hardStop)))
        #expect(await eventually { await h.status().leases.first?.state == .killing })
        try await Task.sleep(nanoseconds: 300_000_000)
        f.remove("down")
        #expect(await code == 78 && f.containers.isEmpty && h.sentByApp.all.isEmpty)
    }

    /// The deadline passed while nobody looked (Mac asleep): the finished result still counts.
    @Test func resultIsReadAfterTheDeadline() async throws {
        let (f, h) = (try FakeWorker(), try offloadHarness())
        try f.config(simple); try f.put("a", "a")
        let out = Lines()
        var r = f.remote(out: out, err: Lines())
        r.lostMargin = -(60 + GateSettings().walltimeGraceSeconds + Defaults.offloadWatchdogMargin) + 0.3
        r.finalLimit = 20
        let (c, remote) = (runCtx(h, f), r)
        #expect(await offPool { RemoteRunner.run(on("echo one; sleep 2; echo two; exit 6"), on: "w1", c, remote) } == 6)
        #expect(lines(out) == "one\ntwo\n")
    }

    @Test func stopAfterTheCommandEndedKeepsItsResult() async throws {
        let (f, h) = (try FakeWorker(), try offloadHarness())
        try f.config(#"{"image":"img","artifacts":["x"]}"#); try f.put("a", "a"); f.touch("rsync-hold")
        let (c, r) = (runCtx(h, f), f.remote(out: Lines(), err: Lines()))
        async let code = offPool { RemoteRunner.run(on("echo art > x; exit 4"), on: "w1", c, r) }
        #expect(await eventually(20) { f.exists("pulling") })
        _ = await h.svc.handle(.setGate(SetGateRequest(level: .hardStop)))
        try await Task.sleep(nanoseconds: 500_000_000)  // several heartbeats and a stop attempt
        f.remove("rsync-hold")
        #expect(await code == 4)
        let jobs = try FileManager.default.contentsOfDirectory(atPath: f.dir + "/artifacts")
        #expect(FileManager.default.fileExists(atPath: "\(f.dir)/artifacts/\(jobs[0])/x"))
    }

    @Test func outOfMemoryAndExpired() async throws {
        let (f, h) = (try FakeWorker(), try offloadHarness())
        try f.config(simple); try f.put("a", "a"); f.touch("oom")
        let (c, r) = (runCtx(h, f), f.remote(out: Lines(), err: Lines()))
        #expect(await offPool { RemoteRunner.run(on("exit 137"), on: "w1", c, r) } == 137)
        #expect(h.stderr.all.last?.contains("out of memory on w1") == true)
        f.remove("oom")
        // The watchdog's mark.
        let o = on("for d in '\(f.dir)'/docker/cgate-*; do : > '\(f.home)/offload/\(f.project.workspace)'/expired-${d##*/cgate-}; done; exit 143")
        #expect(await offPool { RemoteRunner.run(o, on: "w1", c, r) } == 77)
        #expect(h.stderr.all.last == CgateMessage.walltimeKilled(max: 60, worker: "w1"))
        #expect(h.stderr.all.last?.contains("higher --max") == true)
    }

    @Test func oddNamesAndLinkedArtifactParents() async throws {
        let (f, h) = (try FakeWorker(), try offloadHarness())
        try f.config(##"{"image":"img","artifacts":["#art","evil/secret","in/y"]}"##)
        for n in ["#a", ";b", "c"] { try f.put(n, n) }
        try FileManager.default.createDirectory(atPath: f.dir + "/outside", withIntermediateDirectories: true)
        try "secret".write(toFile: f.dir + "/outside/secret", atomically: true, encoding: .utf8)
        let out = Lines()
        let (c, r) = (runCtx(h, f), f.remote(out: out, err: Lines()))
        let o = on("cat '#a' ';b' c; echo 1 > '#art'; ln -s '\(f.dir)/outside' evil; mkdir real; ln -s real in; echo y > in/y")
        #expect(await offPool { RemoteRunner.run(o, on: "w1", c, r) } == 0)
        #expect(lines(out) == "#a;bc\n")  // the fake `docker logs` ends every line
        #expect(h.stderr.all.last?.contains("missing or outside") == true)
        let root = f.dir + "/artifacts/" + (try FileManager.default.contentsOfDirectory(atPath: f.dir + "/artifacts")[0])
        #expect(try Set(FileManager.default.subpathsOfDirectory(atPath: root)) == ["#art", "real", "real/y"])
    }

    /// Empty or ignored directories are not copied; Docker would create them as root.
    @Test func workingDirectoryIsCreatedFirst() async throws {
        let (f, h) = (try FakeWorker(), try offloadHarness())
        try f.config(simple); try f.put("a", "a")
        try FileManager.default.createDirectory(atPath: f.repo + "/empty/x", withIntermediateDirectories: true)
        var c = runCtx(h, f)
        c.cwd = f.repo + "/empty/x"
        let (ctx, r, out) = (c, f.remote(out: Lines(), err: Lines()), Lines())
        var r2 = r
        r2.stdout = { out.add(String(decoding: $0, as: UTF8.self)) }
        let remote = r2
        #expect(await offPool { RemoteRunner.run(on("ls empty"), on: "w1", ctx, remote) } == 0)
        #expect(lines(out) == "x\n")
        // A link a job left there is refused, not followed.
        #expect(await offPool { RemoteRunner.run(on("rm -r empty; ln -s '\(f.dir)' empty"), on: "w1", ctx, r) } == 0)
        #expect(await offPool { RemoteRunner.run(on("true"), on: "w1", ctx, r) } == 80)
        #expect(h.stderr.all.last?.contains("empty is a link out of the workspace") == true && !f.exists("x"))
    }
}

private func workspace(_ f: FakeWorker, _ name: String, age: TimeInterval = 0) throws -> String {
    let d = "\(f.home)/offload/\(name)"
    try FileManager.default.createDirectory(atPath: d + "/src", withIntermediateDirectories: true)
    try "cgate-workspace\nx\ny\n".write(toFile: d + "/.cgate-workspace", atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -age)], ofItemAtPath: d + "/.cgate-workspace")
    return d
}

private func claimed(_ ws: String) throws {
    try "job \(Int(Date().timeIntervalSince1970) + 600)\n".write(toFile: ws + "/active", atomically: true, encoding: .utf8)
}

/// What is in the worker's root, without our dot files.
private func workspaces(_ f: FakeWorker) throws -> Set<String> {
    Set(try FileManager.default.contentsOfDirectory(atPath: f.home + "/offload").filter { !$0.hasPrefix(".") || $0.hasPrefix(".trash") })
}

/// The real scripts, run by the local bash.
@Suite(.serialized) struct RemoteScriptTests {
    @Test func quotingSurvivesTheShell() throws {
        let f = try FakeWorker()
        // U+0301 and U+FE0F join the character before them: no quote to be seen for Foundation.
        let joined = ["\u{301}", "\u{FE0F}"].map { "a'\($0); touch \(f.dir)/pwned; '\($0)" }
        #expect(joined.allSatisfy { !$0.contains("'") })
        for s in joined + ["", "a'b", "$(touch \(f.dir)/pwned) `id` \\ \"x\" ; & | \n newline", "-n", "ü*?[a]"] {
            let r = f.sh(RemoteScript(#"printf '%s' "$v""#, ["v": s]))
            #expect(r.out == s && r.code == 0)
        }
        #expect(!FileManager.default.fileExists(atPath: f.dir + "/pwned"))
    }

    @Test func aCutOffScriptRunsNothing() throws {
        let f = try FakeWorker()
        let full = RemoteScript("touch \"$HOME/x\"").stdin
        for cut in [full.count / 2, full.count - 14] {
            _ = Exec.run(["/bin/bash", "-s"], stdin: full.prefix(cut))
        }
        _ = Exec.run([f.dir + "/bin/ssh", "w1", "bash -s"], stdin: full.prefix(full.count - 14))
        #expect(!FileManager.default.fileExists(atPath: f.home + "/x"))
    }

    @Test func cleanupDeletesOnlyOwnOldWorkspaces() throws {
        let f = try FakeWorker()
        let fm = FileManager.default
        let root = f.home + "/offload"
        // A root cgate did not create is refused.
        try fm.createDirectory(atPath: root + "/data", withIntermediateDirectories: true)
        #expect(f.sh(RemoteScripts.cleanup(all: true)).code == 3)
        #expect(f.sh(RemoteScripts.probe(keep: "", meminfo: f.dir + "/meminfo")).code == 3)
        fm.createFile(atPath: root + "/.cgate-root", contents: nil)

        let outside = f.dir + "/outside"
        try fm.createDirectory(atPath: outside + "/src", withIntermediateDirectories: true)
        try "cgate-workspace\n".write(toFile: outside + "/.cgate-workspace", atomically: true, encoding: .utf8)
        try fm.createSymbolicLink(atPath: root + "/link-00000001", withDestinationPath: outside)
        let week: TimeInterval = 8 * 86400
        let old = try workspace(f, "old-00000002", age: week)
        try fm.createSymbolicLink(atPath: old + "/src/out", withDestinationPath: outside)
        try fm.createDirectory(atPath: old + "/src/ro", withIntermediateDirectories: true)
        fm.createFile(atPath: old + "/src/ro/f", contents: nil)
        try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: old + "/src/ro")
        let busy = try workspace(f, "busy-00000003", age: week)
        try claimed(busy)
        let unmarked = root + "/unmarked-00000004"
        try fm.createDirectory(atPath: unmarked, withIntermediateDirectories: true)
        let badName = try workspace(f, "no-hash", age: week)
        let fresh = try workspace(f, "fresh-00000005")

        let r = f.sh(RemoteScripts.cleanup(all: false))
        #expect(r.code == 0 && r.out == "removed=old-00000002\n")
        for p in [outside + "/src", outside + "/.cgate-workspace", root + "/data", busy, unmarked, badName, fresh] {
            #expect(fm.fileExists(atPath: p), "\(p)")
        }
        #expect(!fm.fileExists(atPath: old))
        #expect(try fm.contentsOfDirectory(atPath: root).filter { $0.hasPrefix(".trash") }.isEmpty)
    }

    /// With their anonymous volumes (`-v`), which `docker container prune` would leave behind.
    @Test func oldContainersAreRemovedWithTheirVolumes() throws {
        let f = try FakeWorker()
        _ = f.sh(RemoteScripts.probe(keep: "", meminfo: f.dir + "/meminfo"))
        try "old1 2020-01-01 00:00:00 +0100 CET\nodd2 whenever\n".write(toFile: f.dir + "/old-containers", atomically: true, encoding: .utf8)
        #expect(f.sh(RemoteScripts.cleanup(all: false)).code == 0)
        #expect(f.dockerLog.contains("rm -v old1\n") && !f.dockerLog.contains("odd2") && !f.dockerLog.contains("container prune"))
    }

    /// `count` idle workspaces, p-00000001 the most recently used.
    private func filled(_ count: Int) throws -> FakeWorker {
        let f = try FakeWorker()
        for i in 1...count { _ = try workspace(f, "p-0000000\(i)", age: Double(i) * 3600) }
        FileManager.default.createFile(atPath: f.home + "/offload/.cgate-root", contents: nil)
        return f
    }

    private func names(_ i: [Int]) -> Set<String> { Set(i.map { "p-0000000\($0)" }) }

    @Test func cleanupKeepsTheNewestFive() throws {
        let f = try filled(7)
        #expect(f.sh(RemoteScripts.cleanup(all: false)).out == "removed=p-00000007\nremoved=p-00000006\n")
        #expect(f.sh(RemoteScripts.cleanup(all: false)).out.isEmpty)
        #expect(f.sh(RemoteScripts.cleanup(all: true)).out.contains("removed=p-00000001"))
        #expect(try workspaces(f).isEmpty)
    }

    /// Five with the one about to be used, whether it is new or the oldest. Those in use count, but stay.
    @Test func countIncludesTheNextWorkspace() throws {
        for (keep, left) in [("new-00000009", [1, 2, 3, 4]), ("p-00000007", [1, 2, 3, 4, 7])] {
            let f = try filled(7)
            #expect(f.sh(RemoteScripts.probe(keep: keep, meminfo: f.dir + "/meminfo")).code == 0)
            #expect(try workspaces(f) == names(left))
        }
        let f = try filled(7)
        for i in [6, 7] { try claimed(f.home + "/offload/p-0000000\(i)") }
        #expect(f.sh(RemoteScripts.cleanup(all: false)).out == "removed=p-00000005\nremoved=p-00000004\n")
    }

    @Test func lowDiskRemovesTheLeastRecentlyUsed() throws {
        let rule = OffloadLimit(value: 8)
        func left(_ disk: String, _ rule: OffloadLimit, keep: String = "", busy: Int? = nil, docker: String = "100") throws -> Set<String> {
            let f = try filled(4)
            if let busy { try claimed(f.home + "/offload/p-0000000\(busy)") }
            try disk.write(toFile: f.dir + "/disk", atomically: true, encoding: .utf8)
            try docker.write(toFile: f.dir + "/docker-disk", atomically: true, encoding: .utf8)
            #expect(f.sh(RemoteScripts.probe(keep: keep, minDisk: rule, meminfo: f.dir + "/meminfo")).code == 0)
            let after = try workspaces(f)
            // The daily cleanup and `cgate offload cleanup` do the same.
            if keep.isEmpty { #expect(f.sh(RemoteScripts.cleanup(all: false, minDisk: rule)).out.isEmpty || after.isEmpty) }
            return after
        }
        #expect(try left("12", rule) == names([1, 2, 3, 4]))  // exactly 8 GB free
        #expect(try left("11", rule) == names([1, 2, 3]))
        #expect(try left("10", rule) == names([1, 2]))
        #expect(try left("3", rule).isEmpty)
        #expect(try left("3", rule, keep: "p-00000004", busy: 2) == names([2, 4]))
        #expect(try left("3", OffloadLimit(on: false, value: 8)) == names([1, 2, 3, 4]))
        #expect(try left("3", OffloadLimit(value: -1)) == names([1, 2, 3, 4]))
        #expect(try left("unknown", rule) == names([1, 2, 3, 4]))
        #expect(try left("100", rule, docker: "1") == names([1, 2, 3, 4]))  // removing them would not help there
        for (gb, kb) in [(0.5, "524288"), (1e300, "1048576000000000")] {
            #expect(RemoteScripts.cleanup(all: false, minDisk: OffloadLimit(value: gb)).vars.contains { $0.name == "min" && $0.value == kb })
        }
    }

    /// A run claims a workspace after the cleanup looked and before it removes it.
    @Test func workspaceClaimedDuringTheCleanupStays() async throws {
        let f = try filled(6)
        f.touch("hold-ps")
        async let out = offPool { f.sh(RemoteScripts.cleanup(all: false)).out }
        #expect(await eventually(20) { f.exists("holding") })
        try claimed(f.home + "/offload/p-00000006")
        f.remove("hold-ps")
        #expect(await out == "removed=p-00000005\n")
        #expect(try workspaces(f) == names([1, 2, 3, 4, 6]))
        #expect(FileManager.default.fileExists(atPath: f.home + "/offload/p-00000006/src"))
    }

    /// Cleanup and claim take turns; whoever doesn't get the lock in time touches nothing.
    @Test func cleanupAndClaimExcludeEachOther() async throws {
        let f = try filled(6)
        f.touch("hold-ps")
        async let cleaned = offPool { f.sh(RemoteScripts.cleanup(all: false)).out }
        #expect(await eventually(20) { f.exists("holding") })
        let claim = RemoteScripts.claim(workspace: "p-00000006", job: UUID(), worktree: "/a", prepareLimit: 600)
        async let claimed = offPool { f.sh(claim).out }
        try await Task.sleep(nanoseconds: 300_000_000)
        f.remove("hold-ps")
        #expect(await cleaned == "removed=p-00000006\n")
        #expect(await claimed == "claimed=1\n")
        #expect(FileManager.default.fileExists(atPath: f.home + "/offload/p-00000006/active"))

        let g = try filled(7)
        g.touch("locked")
        #expect(g.sh(RemoteScripts.cleanup(all: false)).code == 0)
        #expect(g.sh(claim).out == "busy=1\ncleaning=1\n")
        #expect(try workspaces(g) == names([1, 2, 3, 4, 5, 6, 7]))
    }

    /// Between renaming and giving back (a cleanup next to 0.2.0) another cleanup must not delete it.
    @Test func trashThatIsInUseGoesBack() throws {
        let f = try filled(2)
        let (fm, root) = (FileManager.default, f.home + "/offload")
        for (i, active) in [(1, true), (2, false)] {
            let t = "\(root)/.trash.p-0000000\(i).77"
            try fm.moveItem(atPath: "\(root)/p-0000000\(i)", toPath: t)
            if active { try claimed(t) }
        }
        #expect(f.sh(RemoteScripts.cleanup(all: false)).code == 0)
        #expect(try workspaces(f) == names([1]) && fm.fileExists(atPath: root + "/p-00000001/src"))
    }

    /// What can't be deleted at once is no workspace any more: it must not cost another one.
    @Test func failedDeletionCountsOnce() throws {
        let f = try filled(7)
        let file = f.home + "/offload/p-00000007/src/x"
        FileManager.default.createFile(atPath: file, contents: nil)
        #expect(chflags(file, UInt32(UF_IMMUTABLE)) == 0)
        defer { _ = Exec.capture(["/usr/bin/chflags", "-R", "nouchg", f.home]) }
        #expect(f.sh(RemoteScripts.cleanup(all: false)).out == "removed=p-00000006\n")
        #expect(try workspaces(f).filter { !$0.hasPrefix(".trash") } == names([1, 2, 3, 4, 5]))
    }

    /// A job may close a folder; the file in it is still there.
    @Test(arguments: [0o000, 0o600]) func closedFoldersAreOpenedForDeletion(_ mode: Int) throws {
        let f = try FakeWorker()
        let fm = FileManager.default
        let ws = try workspace(f, "p-00000001"), outside = f.dir + "/outside"
        for d in [ws + "/src/conf", ws + "/src/a/b", ws + "/src/kept", outside] {
            try fm.createDirectory(atPath: d, withIntermediateDirectories: true)
            fm.createFile(atPath: d + "/.env", contents: nil)
        }
        try fm.createSymbolicLink(atPath: ws + "/src/link", withDestinationPath: outside)
        let closed = [ws + "/src/conf", ws + "/src/a/b", ws + "/src/a", outside]
        for d in closed { try fm.setAttributes([.posixPermissions: mode], ofItemAtPath: d) }
        defer { for d in closed.reversed() { try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: d) } }
        let r = f.sh(RemoteScripts.applyManifest(workspace: "p-00000001", removed: ["conf/.env", "a/b/.env", "gone/.env"], files: ["kept/.env"]))
        #expect(r.code == 0, "\(r.out)")
        #expect(try Set(fm.contentsOfDirectory(atPath: ws + "/src")) == ["kept", "link"])
        // Behind a link nothing is opened, and it can't be told whether the file is gone.
        #expect(f.sh(RemoteScripts.applyManifest(workspace: "p-00000001", removed: ["link/.env"], files: [])).code == 3)
        #expect(try fm.attributesOfItem(atPath: outside)[.posixPermissions] as? Int == mode)
        #expect(f.sh(RemoteScripts.manifest(workspace: "p-00000001")).out == "kept/.env\0")
    }

    /// Forgetting it would leave it there for good.
    @Test func fileThatCannotBeDeletedIsNotForgotten() throws {
        let f = try FakeWorker()
        let ws = try workspace(f, "p-00000001")
        try "SECRET".write(toFile: ws + "/src/.env", atomically: true, encoding: .utf8)
        try Data(".env\0".utf8).write(to: URL(fileURLWithPath: ws + "/manifest"))
        let script = RemoteScripts.applyManifest(workspace: "p-00000001", removed: [".env"], files: ["a"])
        #expect(chflags(ws + "/src/.env", UInt32(UF_IMMUTABLE)) == 0)
        let r = f.sh(script)
        #expect(chflags(ws + "/src/.env", 0) == 0)
        #expect(r.code == 3 && r.out == "error=can't delete src/.env\n")
        #expect(f.sh(RemoteScripts.manifest(workspace: "p-00000001")).out == ".env\0")
        #expect(f.sh(script).code == 0 && !FileManager.default.fileExists(atPath: ws + "/src/.env"))
    }

    @Test func deletionsStayInsideSrc() throws {
        let f = try FakeWorker()
        let fm = FileManager.default
        let ws = try workspace(f, "p-00000001")
        let outside = f.dir + "/outside"
        try fm.createDirectory(atPath: outside + "/empty", withIntermediateDirectories: true)
        fm.createFile(atPath: outside + "/keep", contents: nil)
        fm.createFile(atPath: ws + "/src2", contents: nil)
        try fm.createSymbolicLink(atPath: ws + "/src/evil", withDestinationPath: outside)
        try fm.createDirectory(atPath: ws + "/src/a/b", withIntermediateDirectories: true)
        for n in ["a/b/gone", "-rf", "new\nline", "stay"] { fm.createFile(atPath: ws + "/src/" + n, contents: nil) }
        let removed = ["evil/keep", "evil/empty/x", "../src2", "/etc/nothing", "a/../../src2", "a/b/gone", "-rf", "new\nline", "missing/x"]
        let r = f.sh(RemoteScripts.applyManifest(workspace: "p-00000001", removed: removed, files: ["stay", "n\new"]))
        #expect(r.code == 0)
        #expect(fm.fileExists(atPath: outside + "/keep") && fm.fileExists(atPath: outside + "/empty") && fm.fileExists(atPath: ws + "/src2"))
        #expect(try Set(fm.contentsOfDirectory(atPath: ws + "/src")) == ["evil", "stay"])
        #expect(f.sh(RemoteScripts.manifest(workspace: "p-00000001")).out == "stay\0n\new\0")
        #expect(f.sh(RemoteScripts.manifest(workspace: "../x")).code == 3)
    }

    @Test func incompleteFileListChangesNothing() throws {
        let f = try FakeWorker()
        let fm = FileManager.default
        let ws = try workspace(f, "p-00000001")
        for n in ["gone", "stay"] { fm.createFile(atPath: ws + "/src/" + n, contents: nil) }
        try Data("gone\0stay\0".utf8).write(to: URL(fileURLWithPath: ws + "/manifest"))
        let script = RemoteScripts.applyManifest(workspace: "p-00000001", removed: ["gone"], files: ["new", "stay"])
        for missing in [1, 5, 9, script.data.count] {
            let r = Exec.run([f.dir + "/bin/ssh", "w1", "bash --norc --noprofile -s"], stdin: script.stdin.dropLast(missing))
            #expect(r == .exited(3))
            #expect(f.sh(RemoteScripts.manifest(workspace: "p-00000001")).out == "gone\0stay\0")
            #expect(fm.fileExists(atPath: ws + "/src/gone"))
            #expect(try !fm.contentsOfDirectory(atPath: ws).contains { $0.hasPrefix("incoming") })
        }
        #expect(f.sh(script).code == 0 && !fm.fileExists(atPath: ws + "/src/gone"))
        #expect(f.sh(RemoteScripts.applyManifest(workspace: "p-00000001", removed: [], files: [])).code == 0)
        #expect(f.sh(RemoteScripts.manifest(workspace: "p-00000001")).out.isEmpty)
    }

    @Test func noStartAfterThePreparationExpired() throws {
        let f = try FakeWorker()
        let ws = "p-00000001"
        var job = UUID()
        _ = f.sh(RemoteScripts.probe(keep: "", meminfo: f.dir + "/meminfo"))
        func start() -> (code: Int32, out: String) {
            f.sh(RemoteScripts.start(workspace: ws, job: job, limit: 60,
                                     arguments: ["--name", "cgate-" + RemoteScripts.id(job), "--entrypoint", "true", "img"]))
        }
        func claim(_ limit: TimeInterval) { _ = f.sh(RemoteScripts.claim(workspace: ws, job: job, worktree: "/a", prepareLimit: limit)) }
        claim(0)
        #expect(start().out == "error=the preparation expired\n" && f.containers.isEmpty)
        _ = f.sh(RemoteScripts.teardown(workspace: ws, job: job))
        #expect(start().code == 3 && f.containers.isEmpty)
        job = UUID()  // a torn down id can't come back
        claim(60)
        #expect(start().out == "started=1\n" && start().out == "started=1\n")
    }

    /// A script goes on after its connection is lost, so a teardown can overtake it.
    @Test(arguments: ["rm", "create"]) func teardownOvertakesAScript(_ held: String) async throws {
        let f = try FakeWorker()
        let (ws, job) = ("p-00000001", UUID())
        _ = f.sh(RemoteScripts.probe(keep: "", meminfo: f.dir + "/meminfo"))
        let claim = RemoteScripts.claim(workspace: ws, job: job, worktree: "/a", prepareLimit: 600)
        let script: RemoteScript
        if held == "rm" {  // claim, busy with what an earlier run left
            try FileManager.default.createDirectory(atPath: f.dir + "/docker/left", withIntermediateDirectories: true)
            try "cgate.workspace=\(ws)\n".write(toFile: f.dir + "/docker/left/labels", atomically: true, encoding: .utf8)
            try "exited\n".write(toFile: f.dir + "/docker/left/status", atomically: true, encoding: .utf8)
            script = claim
        } else {
            #expect(f.sh(claim).code == 0)
            script = RemoteScripts.start(workspace: ws, job: job, limit: 600,
                                         arguments: ["--name", "cgate-" + RemoteScripts.id(job), "--entrypoint", "true", "img"])
        }
        f.touch("hold-" + held)
        async let late = offPool { f.sh(script) }
        #expect(await eventually(20) { f.exists("holding") })
        #expect(f.sh(RemoteScripts.teardown(workspace: ws, job: job)).code == 0)
        f.remove("hold-" + held)
        let code = await late.code
        #expect(held == "rm" || code == 3)
        #expect(f.containers.isEmpty && !FileManager.default.fileExists(atPath: "\(f.home)/offload/\(ws)/active"))
        #expect(f.sh(RemoteScripts.claim(workspace: ws, job: UUID(), worktree: "/a", prepareLimit: 600)).out == "claimed=1\n")
    }

    /// The teardown came first; also the steps create nothing any more. Marks go after an hour.
    @Test func tornDownRunsCreateNothing() throws {
        let f = try FakeWorker()
        let (ws, job) = ("p-00000001", UUID())
        let mark = "\(f.home)/offload/.gone-" + RemoteScripts.id(job)
        _ = f.sh(RemoteScripts.probe(keep: "", meminfo: f.dir + "/meminfo"))
        #expect(f.sh(RemoteScripts.teardown(workspace: ws, job: job)).code == 0)  // before the workspace exists
        let claim = RemoteScripts.claim(workspace: ws, job: job, worktree: "/a", prepareLimit: 600)
        #expect(f.sh(claim).out == "error=the run was stopped\n")
        #expect(!FileManager.default.fileExists(atPath: "\(f.home)/offload/\(ws)/active"))
        #expect(f.sh(RemoteScripts.services(workspace: ws, job: job, directories: [],
                                            [("db", ["--name", "svc", "img"], nil)])).code == 3)
        #expect(f.sh(RemoteScripts.step(workspace: ws, job: job, stampName: nil, stamp: "", what: "x",
                                        arguments: ["--name", "step", "--entrypoint", "true", "img"])).code == 3)
        #expect(f.containers.isEmpty && !f.dockerLog.contains("run "))
        #expect(f.sh(RemoteScripts.cleanup(all: false)).code == 0 && FileManager.default.fileExists(atPath: mark))
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -7200)], ofItemAtPath: mark)
        #expect(f.sh(RemoteScripts.cleanup(all: false)).code == 0 && !FileManager.default.fileExists(atPath: mark))
    }

    @Test func stopMarksOnlyWhatItStopped() throws {
        let f = try FakeWorker()
        let ws = "p-00000001"
        _ = f.sh(RemoteScripts.probe(keep: "", meminfo: f.dir + "/meminfo"))
        for (command, stopped) in [("exit 0", false), ("sleep 60", true)] {
            let job = UUID()
            _ = f.sh(RemoteScripts.claim(workspace: ws, job: job, worktree: "/a", prepareLimit: 60))
            _ = f.sh(RemoteScripts.start(workspace: ws, job: job, limit: 60,
                                         arguments: ["--name", "cgate-" + RemoteScripts.id(job), "--mount", "type=bind,source=\(f.repo)/src,target=/x",
                                                     "--entrypoint", "/bin/sh", "img", "-c", command]))
            try FileManager.default.createDirectory(atPath: f.repo + "/src", withIntermediateDirectories: true)
            if !stopped {
                let end = Date() + 10
                while !f.sh(RemoteScripts.inspect(workspace: ws, job: job)).out.contains("state=exited"), Date() < end {}
            }
            #expect(f.sh(RemoteScripts.stop(workspace: ws, job: job)).code == 0)
            #expect(f.sh(RemoteScripts.inspect(workspace: ws, job: job)).out.contains("stopped=1") == stopped)
            #expect(f.sh(RemoteScripts.teardown(workspace: ws, job: job)).code == 0)
            #expect(try !FileManager.default.contentsOfDirectory(atPath: "\(f.home)/offload/\(ws)").contains { $0.hasPrefix("stopped-") })
        }
    }

    @Test func claimRefusesForeignDirectoriesAndSecondRuns() throws {
        let f = try FakeWorker()
        #expect(f.sh(RemoteScripts.probe(keep: "", meminfo: f.dir + "/meminfo")).code == 0)
        func claim(_ tree: String, _ job: UUID = UUID()) -> (code: Int32, out: String) {
            f.sh(RemoteScripts.claim(workspace: "p-00000001", job: job, worktree: tree, prepareLimit: 60))
        }
        let job = UUID()
        #expect(claim("/a", job).out == "claimed=1\n")
        #expect(claim("/a").out.hasPrefix("busy=1\nholder=\(RemoteScripts.id(job))\nsince="))
        #expect(f.sh(RemoteScripts.teardown(workspace: "p-00000001", job: UUID())).code == 0)
        #expect(claim("/a").out.hasPrefix("busy=1\n"))  // another job's teardown doesn't free it
        #expect(f.sh(RemoteScripts.teardown(workspace: "p-00000001", job: job)).code == 0)
        #expect(claim("/b").code == 3)
        #expect(claim("/a").out == "claimed=1\n")
    }
}

@Suite struct OffloadLogicTests {
    @Test func logStreamStripsJoinsAndSkips() {
        func e(_ s: Int, _ t: String) -> Data { Data((String(format: "2026-01-01T00:00:%02d.000000000Z ", s) + t).utf8) }
        var l = LogStream()
        let first = e(1, "one\n") + e(1, "same\n") + e(2, "two\n")
        var got = Data()
        for b in first { got.append(l.feed(Data([b]))) }  // any fragmentation
        #expect(String(decoding: got, as: UTF8.self) == "one\nsame\ntwo\n")
        #expect(l.feed(e(3, "cut")).isEmpty && l.end(complete: false).isEmpty)
        let again = l.feed(e(1, "same\n") + e(2, "two\n") + e(2, "two-b\n") + e(3, "cut off\n"))
        #expect(String(decoding: again, as: UTF8.self) == "two-b\ncut off\n")
        // Long lines come in 16 KiB entries; the last one may lack a newline.
        let long = String(repeating: "x", count: LogStream.chunk)
        var m = LogStream()
        let d = m.feed(e(1, long) + e(2, "tail\n") + e(3, "end"))
        #expect(String(decoding: d + m.end(complete: true), as: UTF8.self) == long + "tail\nend")
        #expect(LogStream.since(l, LogStream()) == "2026-01-01T00:00:01Z")
        var plain = LogStream()
        #expect(plain.feed(Data("Error response from daemon: something went wrong here\n".utf8)).count == 54)
    }

    @Test func stepLogIsCapped() {
        let l = StepLog()
        l.begin("image")
        #expect(l.tail == nil && l.line.hasPrefix("image 0."))
        for i in 0..<5000 { l.add(Data("\(i) \(String(repeating: "x", count: 500))\n".utf8)) }
        let t = l.tail
        #expect(t?.total == 5000 && (t?.text.count ?? 0) <= StepLog.maxBytes + 1)
        #expect(t.map { String(decoding: $0.text, as: UTF8.self).hasPrefix("49") } == true)
        l.reset()
        l.add(Data(String(repeating: "ü", count: 10000).utf8))  // one endless line, cut between characters
        #expect(l.tail.map { String(decoding: $0.text, as: UTF8.self).allSatisfy { $0 == "ü" || $0 == "\n" } } == true)
        l.reset()
        #expect(l.tail == nil)
        #expect(StepLog.duration(61) == DurationFormat.format(61))
    }

    @Test func fileSelection() {
        let kinds: [String: FileList.Kind] = ["gone": .other, "link": .link, ".env": .linkToFile, "l2": .linkToFile]
        let l = FileList.select(normal: ["a", "a", "gone", "link", "l2", ".env.example"],
                                ignored: [".env", "x/prod.env", "node_modules/p/.env", "a/.venv/.env", "key.json"],
                                envPatterns: [".env*", "*.env"]) { kinds[$0] ?? .file }
        #expect(l == FileList(files: ["a", "link", "l2", ".env.example", "x/prod.env"], env: [".env.example", "x/prod.env"],
                              linkedEnv: [".env"]))
        #expect(l.removed(from: ["a", "old", ".env"]) == ["old"])
    }

    @Test func leadingCd() {
        #expect(Project.leadingCd("cd /a/b && make") == "/a/b")
        #expect(Project.leadingCd(" cd 'a b' && make") == "a b")
        #expect(Project.leadingCd("cd \"a b\"&& make") == "a b")
        for s in ["make", "cd a; make", "cd $X && make", "cd a b && make", "cd \"$X\" && make", "echo cd a && b"] {
            #expect(Project.leadingCd(s) == nil, "\(s)")
        }
        #expect(Project.directory(command: ["cd sub && x"], cwd: "/w") == "/w/sub")
        #expect(Project.directory(command: ["cd ~/p && x"], cwd: "/w", home: "/h") == "/h/p")
        #expect(Project.directory(command: ["cd", "sub"], cwd: "/w") == "/w")
    }

    @Test func projectIdentity() {
        let a = Project(worktree: "/d/finara-wt-1", commonDir: "/d/finara/.git")
        let b = Project(worktree: "/d/finara-wt-2", commonDir: "/d/finara/.git")
        #expect(a.id == b.id && a.workspace != b.workspace && a.workspace.hasPrefix("finara-"))
        #expect(OffloadNames.id(name: "-ü x/..", path: "/").range(of: #"^x-\.\.-[0-9a-f]{8}$"#, options: .regularExpression) != nil)
    }

    @Test func containerArguments() throws {
        var c = ProjectConfig()
        c.image = "img"
        c.caches = ["uv": "/home/cgate/.cache/uv", "nm": "web/node_modules"]
        c.env = ["B": "2 $x", "A": "1"]
        c.services = ["db": .init(image: "postgres:16", cpus: 1, memoryMB: 1024, readyCommand: "pg_isready")]
        let p = Project(worktree: "/w/a,b", commonDir: "/w/a/.git")
        let s = ContainerSpec(project: p, config: c, worker: Worker(name: "w"), job: UUID(), cwd: "/w/a,b/x",
                              command: ["a 'b'"], remoteHome: "/home/u", uid: "1000", gid: "1000", workerCPUs: 4, image: "sha")
        let a = s.jobArguments
        func value(_ k: String, _ a: [String]) -> String? { a.firstIndex(of: k).map { a[$0 + 1] } }
        #expect(value("--cpus", a) == "3.00" && value("--memory", a) == "3072m" && value("--memory-swap", a) == "3072m")
        #expect(value("--user", a) == "1000:1000" && value("--cap-drop", a) == "ALL" && value("-w", a) == "/w/a,b/x")
        #expect(a.contains("no-new-privileges") && !a.contains("--privileged") && !a.joined().contains("docker.sock"))
        #expect(a.contains("type=bind,source=/home/u/offload/\(p.workspace)/src,\"target=/w/a,b\""))
        #expect(a.contains("B=2 $x") && value("--entrypoint", a) == "/bin/sh")
        #expect(a.suffix(5).map { $0 } == ["sha", "-c", ContainerSpec.argv(["x"])[2], "sh", "a 'b'"])
        #expect(!a.contains("--cap-add") && !a.contains("-p") && !a.contains("cgate.role=aux"))
        #expect(s.directories.contains("offload/\(p.workspace)/src/web/node_modules"))
        #expect(s.directories.contains("offload/\(p.workspace)/home/.cache/uv"))
        #expect(s.services[0].arguments.last == "postgres:16" && s.services[0].arguments.contains("cgate.role=aux"))
        c.services["db"]!.command = ["server", "--privileged"]
        let withCommand = ContainerSpec(project: p, config: c, worker: Worker(name: "w"), job: s.job, cwd: "/", command: ["x"],
                                        remoteHome: "/h", uid: "1", gid: "1", workerCPUs: 4, image: "i").services[0].arguments
        #expect(withCommand == s.services[0].arguments + ["server", "--privileged"])
        #expect(ContainerSpec.argv(["make", "-j"]) == ["make", "-j"])
        c.services["db"]!.cpus = 2
        let split = ContainerSpec.share(c, Worker(name: "w"), workerCPUs: 8)
        #expect(split?.cpus == 4 && split?.memoryMB == 3072)
        c.services["db"]!.memoryMB = 4096
        #expect(ContainerSpec.share(c, Worker(name: "w"), workerCPUs: 8) == nil)
    }

    /// Every mount point and the working directory exist before Docker sees them.
    @Test func directoriesBelowMounts() {
        var c = ProjectConfig()
        c.image = "img"
        c.caches = ["a": "x", "b": "x/y", "c": "/opt/c", "d": "/w"]
        let p = Project(worktree: "/w/p", commonDir: "/w/p/.git")
        func dirs(_ cwd: String) -> [String] {
            ContainerSpec(project: p, config: c, worker: Worker(name: "w"), job: UUID(), cwd: cwd, command: ["x"],
                          remoteHome: "/h", uid: "1", gid: "1", workerCPUs: 4, image: "i").directories
        }
        let (cache, root) = ("offload/.cache/\(p.id)", "offload/\(p.workspace)")
        #expect(dirs("/elsewhere") == ["a", "b", "c", "d"].map { "\(cache)/\($0)" }
            + ["\(cache)/d/p", "\(root)/src/x", "\(cache)/a/y"])
        #expect(dirs("/w/p/sub/dir").last == "\(root)/src/sub/dir")
        #expect(dirs("/w/p/x/y/z").last == "\(cache)/b/z")
        #expect(dirs("/w/p\u{301}").last == "\(cache)/d/p\u{301}")  // another directory, not /w/p
    }

    @Test func checksSeeBytes() {
        for m in ["\u{301}", "\u{FE0F}"] {
            #expect(shellQuote("a'\(m)").utf8.elementsEqual("'a'\\''\(m)'".utf8))
            #expect(ContainerSpec.mount("/a", "/b,\(m)\"\(m)")[1].utf8
                .elementsEqual("type=bind,source=/a,\"target=/b,\(m)\"\"\(m)\"".utf8))
            for path in ["../\(m)x", "a/../\(m)x", "a\n\(m)"] {
                for json in [["image": "a", "artifacts": [path]], ["image": "a", "caches": ["c": path]],
                             ["image": "a", "caches": ["c": "/\(m)/../\(m)"]]] as [[String: Any]] {
                    let d = (try? JSONSerialization.data(withJSONObject: json)) ?? Data()
                    #expect(throws: ProjectConfigError.self) { try ProjectConfig.parse(d) }
                }
            }
        }
        // Same text for Swift, different files for the worker.
        #expect(FileList(files: ["u\u{308}"]).removed(from: ["\u{FC}", "u\u{308}"]).count == 1)
    }

    @Test func configErrors() {
        for (json, text) in [(#"{}"#, "either image or dockerfile"), (#"{"image":"a","dockerfile":"b"}"#, "either"),
                             (#"{"image":"-v"}"#, "invalid image"), (#"{"image":"a","x":1}"#, "unknown field 'x'"),
                             (#"{"image":"a","artifacts":["../x"]}"#, "inside the worktree"),
                             (#"{"image":"a","artifacts":["/x"]}"#, "inside the worktree"),
                             (#"{"image":"a","caches":{"../c":"/x"}}"#, "invalid name"),
                             (#"{"image":"a","caches":{"c":"/a/../x"}}"#, "invalid cache path"),
                             (#"{"image":"a","env":{"A=B":"x"}}"#, "invalid variable name"),
                             (#"{"image":"a","services":{"d":{"image":"p","memory":"5"}}}"#, "memory"),
                             (#"{"image":"a","services":{"d":{"image":"p","privileged":true}}}"#, "unknown field"),
                             (#"{"image":"a","services":{"d":{"image":"p","command":"server /data"}}}"#, "wrong type at 'services.d.command'"),
                             (#"{"image":"a","services":{"d":{"image":"p","command":["a",1]}}}"#, "wrong type"),
                             (#"{"image":"a","services":{"d":{"image":"p","command":["a","b\u0000\u0301"]}}}"#, "NUL"),
                             (#"{"image":"a","envFiles":"no"}"#, "wrong type at 'envFiles'"), (#"{"image":"a","envfiles":false}"#, "unknown field"),
                             (#"{"image":1}"#, "wrong type"), (#"{"#, "not valid JSON")] {
            do {
                _ = try ProjectConfig.parse(Data(json.utf8))
                Issue.record("accepted \(json)")
            } catch { #expect("\(error)".contains(text), "\(json): \(error)") }
        }
        #expect(throws: Never.self) { try ProjectConfig.parse(Data(OffloadCommand.template.utf8)) }
        let c = try? ProjectConfig.parse(Data(#"{"image":"a","services":{"d":{"image":"p","memory":"1.5g"}}}"#.utf8))
        #expect(c?.services["d"]?.memoryMB == 1536 && c?.services["d"]?.command == [] && c?.envFiles == true)
        for (json, command) in [("[]", []), ("null", []), (#"["server","/data"]"#, ["server", "/data"])] {
            let c = try? ProjectConfig.parse(Data(#"{"image":"a","envFiles":false,"services":{"d":{"image":"p","command":\#(json)}}}"#.utf8))
            #expect(c?.services["d"]?.command == command && c?.envFiles == false)
        }
    }

    @Test func stampChangesWithEachInput() {
        let s = ProjectConfig.Step(run: "r", inputs: ["l"])
        func stamp(_ i: String, _ s: ProjectConfig.Step, _ e: [String: String] = [:], _ c: String? = "c") -> String {
            ContainerSpec.stamp(image: i, step: s, env: e) { _ in c.map { Data($0.utf8) } }
        }
        let all = [stamp("i", s), stamp("j", s), stamp("i", .init(run: "q", inputs: ["l"])), stamp("i", s, ["A": "1"]), stamp("i", s, [:], "d"), stamp("i", s, [:], nil)]
        #expect(Set(all).count == all.count && stamp("i", s) == all[0])
    }

    @Test func offloadCommandFiles() throws {
        let f = try FakeWorker()
        let out = Lines()
        let cmd = OffloadCommand(link: GateLink(path: "/none"), cwd: f.repo, projectsDir: f.projects,
                                 out: { out.add($0) }, err: { out.add($0) })
        #expect(cmd.run(.initialize(repo: false)) == 0 && cmd.run(.initialize(repo: true)) == 1)
        #expect(f.project.configPath(projects: f.projects) == f.project.userConfigPath(f.projects))
        #expect(cmd.run(.never(reason: "why")) == 0)
        #expect(f.project.answer(projects: f.projects) == ProjectAnswer(never: true, reason: "why"))
        #expect(cmd.run(.reset) == 0 && f.project.answer(projects: f.projects) == nil)
        #expect(cmd.run(.status) == 1 && out.all.last?.contains("not running") == true)
    }
}
