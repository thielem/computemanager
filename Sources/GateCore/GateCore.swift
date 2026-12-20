import Darwin
import Foundation
import Shared

/// Gate state machine host + socket server.
///
/// UI API: the app creates `GateService` with persisted settings/level, subscribes via
/// `onChange`, mutates only via `handle(...)`. `onChange` is invoked after every state change
/// (lease added/removed, ticket change, level/slots/settings change, reaper).
///
/// Threading: thread-safe; `handle` may be called from any task/thread. `onChange` is called on a
/// private serial queue (never the main thread), in order, only when the `GateStatus` snapshot
/// actually changed (heartbeats that change nothing do not fire). The UI hops to the main actor
/// itself and runs its own timer for elapsed times.
///
/// Background work (started by `init`): a 1 s tick (walltime, ticket-hold expiry) and a reaper
/// every `Defaults.reaperInterval` (leases whose cgate pid is dead or that sent no heartbeat for
/// `GateMachine.heartbeatTimeout`; a reaped lease's live process group gets SIGTERM, then
/// SIGKILL after `Defaults.killGrace`). Notices are also pushed to the session's Claude Code
/// messaging socket on a background queue.
public final class GateService: @unchecked Sendable {  // all mutable state guarded by `lock`
    private let lock = NSLock()
    private var machine: GateMachine
    private var _onChange: (@Sendable (GateStatus) -> Void)?
    private var lastReap = Date.distantPast
    /// Wall clock vs uptime at the last tick, to detect system sleep.
    private var lastTickWall = Date()
    private var lastTickUptime = ProcessInfo.processInfo.systemUptime
    private var timer: DispatchSourceTimer?

    private let clock: @Sendable () -> Date
    private let isAlive: @Sendable (Int32) -> Bool
    /// `kill(-pgid, sig)`.
    private let signalGroup: @Sendable (Int32, Int32) -> Int32
    private let killGrace: TimeInterval
    private let isStopped: @Sendable (Int32) -> Bool
    /// Process start time (identity check against pid reuse); nil if no such process.
    private let startTime: @Sendable (Int32) -> UInt64?
    private let pusher: NoticePusher
    /// Reads offload.json; called for every worker acquire, so edits apply at once.
    private let offload: @Sendable () throws -> OffloadSettings
    /// Runs a script on a worker; true = done.
    private let runOnWorker: @Sendable (Worker, RemoteScript) -> Bool
    private let workerRetry: TimeInterval
    private let pollWindow: TimeInterval
    private let pollStep: TimeInterval
    private let notifyQueue = DispatchQueue(label: "computemanager.gate.onChange")
    private let pushQueue = DispatchQueue(label: "computemanager.gate.push")
    private let workerQueue = DispatchQueue(label: "computemanager.gate.worker", attributes: .concurrent)
    /// Uptime of the next daily worker cleanup (tick queue only).
    private var nextCleanup = ProcessInfo.processInfo.systemUptime + 300

    public convenience init(settings: GateSettings, level: GateLevel,
                            offload: @escaping @Sendable () throws -> OffloadSettings = { OffloadSettings() }) {
        self.init(settings: settings, level: level, clock: { Date() }, isAlive: Self.pidAlive,
                  pusher: .live, pollWindow: Defaults.waitTicketPollWindow, autoTick: true, offload: offload)
    }

    /// Test/DI initializer.
    init(settings: GateSettings, level: GateLevel, clock: @escaping @Sendable () -> Date,
         isAlive: @escaping @Sendable (Int32) -> Bool, pusher: NoticePusher,
         pollWindow: TimeInterval, pollStep: TimeInterval = 0.2, autoTick: Bool,
         signalGroup: @escaping @Sendable (Int32, Int32) -> Int32 = { kill(-$0, $1) },
         killGrace: TimeInterval = Defaults.killGrace,
         isStopped: @escaping @Sendable (Int32) -> Bool = GateService.pidStopped,
         startTime: @escaping @Sendable (Int32) -> UInt64? = GateService.pidStartTime,
         offload: @escaping @Sendable () throws -> OffloadSettings = { OffloadSettings() },
         runOnWorker: @escaping @Sendable (Worker, RemoteScript) -> Bool = {
             RemoteShell().run($1, on: $0, timeout: 120)?.code == 0
         },
         workerRetry: TimeInterval = 15) {
        machine = GateMachine(settings: settings, level: level)
        self.clock = clock
        self.isAlive = isAlive
        self.signalGroup = signalGroup
        self.killGrace = killGrace
        self.isStopped = isStopped
        self.startTime = startTime
        self.offload = offload
        self.runOnWorker = runOnWorker
        self.workerRetry = workerRetry
        self.pusher = pusher
        self.pollWindow = pollWindow
        self.pollStep = pollStep
        if autoTick { startTimer() }
    }

    deinit { timer?.cancel() }

    public var onChange: (@Sendable (GateStatus) -> Void)? {
        get { lock.withLock { _onChange } }
        set { lock.withLock { _onChange = newValue } }
    }

    public func handle(_ request: GateRequest) async -> Result<GateReply, WireError> {
        switch request {
        case .acquire(let r) where r.worker != nil && r.reattach == nil:
            do {
                let settings = try offload()
                return .success(.acquire(mutate { m, now in
                    m.offload = settings
                    return m.acquire(r, now: now)
                }))
            } catch {
                return .success(.acquire(.workerUnavailable(reason: "offload.json can't be read", retry: false)))
            }
        case .offloadStatus:
            let leases = mutate { m, _ in m.leases.filter { $0.worker != nil } }
            do {
                return .success(.offloadStatus(OffloadStatus(settings: try offload(), leases: leases)))
            } catch {
                return .success(.offloadStatus(OffloadStatus(settings: OffloadSettings(enabled: false),
                                                             problem: "offload.json can't be read: \(error)", leases: leases)))
            }
        case .acquire(let r):
            return .success(.acquire(mutate { $0.acquire(r, now: $1) }))
        case .release(let r):
            let lease = mutate { m, now in
                let l = m.leases.first { $0.jobId == r.jobId }
                m.release(r.jobId, now: now)
                return l
            }
            if r.reason == .lost, let lease { removeFromWorkers([lease]) }
            return .success(.release)
        case .heartbeat(let r):
            return .success(.heartbeat(mutate { $0.heartbeat(r, now: $1) }))
        case .hookCheck(let r):
            return .success(.hookCheck(mutate { $0.hookCheck(r, now: $1) }))
        case .waitTicket(let r):
            return .success(.waitTicket(await waitTicket(r.ticket)))
        case .status:
            return .success(.status(mutate { m, now in m.advance(now: now); return m.snapshot(now: now) }))
        case .setGate(let r):
            return .success(.setGate(mutate { m, now in
                m.setGate(r.level, slots: r.slots, now: now)
                return m.snapshot(now: now)
            }))
        case .meeting:
            return .success(.meeting(mutate { m, now in
                m.meeting(now: now)
                return m.snapshot(now: now)
            }))
        case .killJob(let r):
            let s: GateStatus? = mutate { m, now in m.killJob(r.jobId, soft: r.soft == true, quiet: r.quiet == true, now: now) ? m.snapshot(now: now) : nil }
            guard let s else { return .failure(WireError(.invalidState, "unknown job \(r.jobId)")) }
            return .success(.killJob(s))
        case .cancelTicket(let r):
            mutate { $0.cancelTicket(r.ticket, now: $1) }
            return .success(.cancelTicket)
        case .setFan:
            // Fans live in the app (AppRuntime intercepts setFan before it gets here).
            return .failure(.notImplemented("setFan"))
        case .setSettings(let g):
            return .success(.setSettings(mutate { m, now in
                m.setSettings(g, now: now)
                return m.snapshot(now: now)
            }))
        }
    }

    /// Start serving `gate.sock` (mode 0600).
    public func makeServer(path: String = Paths.gateSocket) -> GateServer {
        GateServer(path: path) { [self] req, _ in await handle(req) }
    }

    // MARK: Internals

    /// Run one state transition under the lock; fire `onChange` if the snapshot changed and
    /// deliver queued pushes outside the lock.
    @discardableResult
    func mutate<T>(_ body: (inout GateMachine, Date) -> T) -> T {
        let (result, pushes) = lock.withLock {
            let now = clock()
            let before = machine.snapshot(now: now)
            let result = body(&machine, now)
            let after = machine.snapshot(now: now)
            if before != after, let cb = _onChange { notifyQueue.async { cb(after) } }
            let pushes = machine.outbox
            machine.outbox = []
            return (result, pushes)
        }
        deliver(pushes)
        return result
    }

    private func deliver(_ pushes: [Push]) {
        guard !pushes.isEmpty else { return }
        let pusher = pusher
        pushQueue.async {
            for p in pushes {
                guard let socket = p.socket ?? pusher.resolveSocket(p.sessionId) else { continue }
                pusher.push(socket, p.text)
            }
        }
    }

    /// Long-poll: until the ticket is held (ready) or gone (expired), at most `pollWindow`.
    func waitTicket(_ id: String) async -> WaitTicketResult {
        mutate { m, _ in m.waiters[id, default: 0] += 1 }
        defer {
            mutate { m, now in m.endWait(id, now: now) }
        }
        let start = Date()
        while true {
            let r = mutate { $0.waitStatus(id, now: $1) }
            guard case .pending = r, Date().timeIntervalSince(start) < pollWindow else { return r }
            try? await Task.sleep(nanoseconds: UInt64(pollStep * 1e9))
        }
    }

    /// Walltime / hold expiry; reaper when due.
    func tick() {
        let wall = Date(), up = ProcessInfo.processInfo.systemUptime
        let slept = wall.timeIntervalSince(lastTickWall) - (up - lastTickUptime) > 5
        (lastTickWall, lastTickUptime) = (wall, up)  // only touched on the tick queue
        mutate { m, now in
            if slept { m.touchAll(now: now) }  // nobody could heartbeat while asleep
            m.advance(now: now)
        }
        if up >= nextCleanup {
            nextCleanup = up + 86400
            cleanUpWorkers()
        }
        let due: [Int32]? = lock.withLock {
            let now = clock()
            guard now.timeIntervalSince(lastReap) >= Defaults.reaperInterval else { return nil }
            lastReap = now
            return machine.leases.map(\.pid)
        }
        guard let pids = due else { return }
        let dead = Set(pids.filter { !isAlive($0) })
        let stopped = Set(pids.filter { !dead.contains($0) && isStopped($0) })
        let gone = mutate { $0.reap(dead: dead, stopped: stopped, now: $1) }
        killGroups(gone.compactMap(\.pgid))
        removeFromWorkers(gone)
    }

    /// Containers of worker leases that were reaped (cgate is gone) or released as lost. Keeps
    /// trying for about 20 min; the watchdog on the worker is the backstop.
    private func removeFromWorkers(_ gone: [Lease]) {
        let gone = gone.filter { $0.worker != nil }
        guard !gone.isEmpty, let workers = try? offload().workers else { return }
        for l in gone {
            guard let w = workers.first(where: { $0.name == l.worker }), let ws = l.workspace else { continue }
            tearDown(w, RemoteScripts.teardown(workspace: ws, job: l.jobId), attempt: 0)
        }
    }

    private func tearDown(_ w: Worker, _ script: RemoteScript, attempt: Int) {
        let delay = attempt == 0 ? 0 : min(workerRetry * pow(2, Double(attempt - 1)), workerRetry * 4)
        workerQueue.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, !runOnWorker(w, script), attempt < 21 else { return }
            tearDown(w, script, attempt: attempt + 1)
        }
    }

    /// Once a day: old workspaces (with their env files) go even if nothing is offloaded any more.
    func cleanUpWorkers() {
        guard let s = try? offload() else { return }
        for w in s.workers where w.problem == nil {
            workerQueue.async { [runOnWorker] in _ = runOnWorker(w, RemoteScripts.cleanup(all: false, minDisk: w.availability.diskGB)) }
        }
    }

    /// Orphaned process groups of reaped leases: SIGTERM, SIGKILL after `killGrace` if the group
    /// still exists and its leader is the same process (start time unchanged; pid reuse guard).
    private func killGroups(_ pgids: [Int32]) {
        let (signalGroup, startTime) = (signalGroup, startTime)
        for g in pgids where g > 1 && g != getpgrp() && signalGroup(g, 0) == 0 {
            let leader = startTime(g)
            _ = signalGroup(g, SIGTERM)
            DispatchQueue.global().asyncAfter(deadline: .now() + killGrace) {
                if signalGroup(g, 0) == 0 && startTime(g) == leader { _ = signalGroup(g, SIGKILL) }
            }
        }
    }

    private func startTimer() {
        let t = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "computemanager.gate.tick"))
        t.schedule(deadline: .now() + 1, repeating: 1, leeway: .milliseconds(100))
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume()
        timer = t
    }

    static let pidAlive: @Sendable (Int32) -> Bool = { pid in
        pid > 0 && (kill(pid, 0) == 0 || errno == EPERM)
    }

    static func bsdInfo(_ pid: Int32) -> proc_bsdinfo? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard pid > 0, proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return info
    }

    static let pidStopped: @Sendable (Int32) -> Bool = { bsdInfo($0)?.pbi_status == UInt32(SSTOP) }

    static let pidStartTime: @Sendable (Int32) -> UInt64? = { pid in
        bsdInfo(pid).map { $0.pbi_start_tvsec &* 1_000_000 &+ $0.pbi_start_tvusec }
    }
}
