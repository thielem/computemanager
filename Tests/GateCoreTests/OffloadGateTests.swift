import Foundation
import Testing
@testable import GateCore
import Shared

private func wreq(_ ws: String = "p-00000001", worker: String = "w1", session: String = "s1", max: TimeInterval? = 600,
                  pid: Int32 = 100) -> AcquireRequest {
    AcquireRequest(sessionId: session, cwd: "/p/a", command: "make", pid: pid, maxRuntimeSeconds: max,
                   worker: worker, workspace: ws)
}

private func job(_ r: AcquireResult) -> UUID? {
    if case .workerGranted(let id, _, _, _) = r { return id }
    return nil
}

private func refused(_ r: AcquireResult) -> (reason: String, retry: Bool)? {
    if case .workerUnavailable(let w, let retry) = r { return (w, retry) }
    return nil
}

private func box(slots: Int = 1, level: GateLevel = .on, workerSlots: Int = 1) -> MBox {
    var m = GateMachine(settings: GateSettings(slots: slots), level: level)
    m.offload = OffloadSettings(workers: [Worker(name: "w1", slots: workerSlots), Worker(name: "off", enabled: false)])
    return MBox(m)
}

@Suite struct OffloadGateTests {
    @Test func workerLeasesNeverTouchLocalSlots() {
        let b = box()
        #expect(job(b.acquire(wreq(), now: t0)) != nil)
        #expect(b.freeSlots == 1 && b.nextSlotETA(t0) == nil)
        let local = granted(b.acquire(req("a"), now: t0))
        #expect(local != nil)
        // Local queue as before; the ETA is the local job's, not the (shorter) worker job's.
        let t = busy(b.acquire(req("b", cwd: "/p/b"), now: t0))
        #expect(t?.eta == t0 + Defaults.defaultMaxRuntime)
        b.release(local!, now: t0)
        #expect(b.held.map(\.ticketId) == [t!.id])
        #expect(b.m.snapshot(now: t0).localLeases.isEmpty)
    }

    @Test func localFullDoesNotBlockWorkers() {
        let b = box()
        _ = b.acquire(req("a"), now: t0)
        #expect(job(b.acquire(wreq(), now: t0)) != nil && b.tickets.isEmpty)
        let none = box(slots: 0)
        #expect(job(none.acquire(wreq(), now: t0)) != nil)
    }

    @Test func refusals() {
        let b = box(workerSlots: 2)
        #expect(refused(b.acquire(wreq(worker: "x"), now: t0))?.retry == false)
        #expect(refused(b.acquire(wreq(worker: "off"), now: t0))?.retry == false)
        #expect(refused(b.acquire(wreq("../x"), now: t0))?.retry == false)
        let id = job(b.acquire(wreq(), now: t0))
        #expect(refused(b.acquire(wreq(), now: t0))?.reason == CgateMessage.workspaceInUse(WorkspaceHolder(job: id!, state: .preparing, since: t0)))
        _ = b.m.heartbeat(JobHeartbeatRequest(jobId: id!, phase: .running), now: t0 + 1)
        #expect(refused(b.acquire(wreq(), now: t0 + 2))?.reason == CgateMessage.workspaceInUse(WorkspaceHolder(job: id!, state: .running, since: t0 + 1)))
        #expect(job(b.acquire(wreq("p-00000002"), now: t0)) != nil)
        #expect(refused(b.acquire(wreq("p-00000003"), now: t0))?.retry == true)
        b.release(id!, now: t0)
        #expect(job(b.acquire(wreq("p-00000003"), now: t0)) != nil)
        b.m.offload.enabled = false
        #expect(refused(b.acquire(wreq("p-00000004"), now: t0))?.retry == false)
        for l in [GateLevel.noMore, .softStop, .hardStop] {
            #expect(box(level: l).acquire(wreq(), now: t0) == .off(message: CgateMessage.gateOff))
        }
    }

    @Test func walltimeStartsWithTheCommand() {
        let b = box()
        let id = job(b.acquire(wreq(max: 60), now: t0))!
        func beat(_ p: LeasePhase, _ s: TimeInterval) -> HeartbeatDirective {
            b.heartbeat(JobHeartbeatRequest(jobId: id, phase: p), now: t0 + s)
        }
        #expect(beat(.preparing, 500) == .continue)
        #expect(beat(.running, 600) == .continue)
        #expect(beat(.running, 659) == .continue)
        #expect(b.leases[0].startedAt == t0 + 600)
        #expect(beat(.running, 660) == .softStop(reason: .walltime))
        #expect(beat(.running, 720) == .hardStop(reason: .walltime))
    }

    @Test func gateLevelsAndReattach() {
        let b = box()
        let id = job(b.acquire(wreq(), now: t0))!
        b.setGate(.hardStop, slots: nil, now: t0)
        #expect(b.heartbeat(JobHeartbeatRequest(jobId: id, phase: .preparing), now: t0) == .hardStop(reason: .userHardStop))
        // App restarted: registered again as a worker lease with its phase and start time.
        let fresh = box()
        var r = wreq()
        r.reattach = Reattach(jobId: id, startedAt: t0 - 30)
        r.phase = .running
        #expect(granted(fresh.acquire(r, now: t0)) == id)
        #expect(fresh.freeSlots == 1 && fresh.leases[0].worker == "w1")
        _ = fresh.heartbeat(JobHeartbeatRequest(jobId: id, phase: .running), now: t0 + 1)
        #expect(fresh.leases[0].startedAt == t0 - 30)
    }

    @Test func reapedWorkerJobsAreStoppedThereWithRetry() async throws {
        let clock = FakeClock(t0)
        let calls = Recorder<RemoteScript>()
        let svc = GateService(settings: GateSettings(), level: .on, clock: { clock.now }, isAlive: { $0 != 666 },
                              pusher: .none, pollWindow: 0.1, autoTick: false, signalGroup: { _, _ in -1 },
                              offload: { OffloadSettings(workers: [Worker(name: "w1")]) },
                              runOnWorker: { _, s in calls.add(s); return calls.all.count == 2 }, workerRetry: 0.01)
        guard case .success(.acquire(let r)) = await svc.handle(.acquire(wreq(pid: 666))), let id = job(r) else {
            Issue.record("no lease"); return
        }
        svc.tick()
        #expect(waitUntil { calls.all.count == 2 })
        #expect(calls.all.allSatisfy { $0 == RemoteScripts.teardown(workspace: "p-00000001", job: id) })
        guard case .success(.offloadStatus(let s)) = await svc.handle(.offloadStatus) else { Issue.record("status"); return }
        #expect(s.leases.isEmpty && s.settings.workers.map(\.name) == ["w1"])
    }

    /// The daily cleanup uses each worker's own disk rule.
    @Test func cleanupGetsTheDiskRule() {
        let calls = Recorder<RemoteScript>()
        var w = Worker(name: "w1")
        w.availability.diskGB.value = 20
        let worker = w
        let svc = GateService(settings: GateSettings(), level: .on, clock: { t0 }, isAlive: { _ in true }, pusher: .none,
                              pollWindow: 0.1, autoTick: false, offload: { OffloadSettings(workers: [worker]) },
                              runOnWorker: { _, s in calls.add(s); return true })
        svc.cleanUpWorkers()
        #expect(waitUntil { calls.all == [RemoteScripts.cleanup(all: false, minDisk: OffloadLimit(value: 20))] })
    }

    @Test func lostJobsAreRemovedByTheApp() async {
        let calls = Recorder<RemoteScript>()
        let svc = GateService(settings: GateSettings(), level: .on, clock: { t0 }, isAlive: { _ in true }, pusher: .none,
                              pollWindow: 0.1, autoTick: false, offload: { OffloadSettings(workers: [Worker(name: "w1")]) },
                              runOnWorker: { _, s in calls.add(s); return calls.all.count == 6 }, workerRetry: 0.005)
        for reason in [ReleaseReason.exited, .lost] {
            guard case .success(.acquire(let r)) = await svc.handle(.acquire(wreq())), let id = job(r) else {
                Issue.record("no lease"); return
            }
            _ = await svc.handle(.release(ReleaseRequest(jobId: id, exitCode: nil, reason: reason)))
            if reason == .lost {
                #expect(waitUntil { calls.all.count == 6 })
                #expect(calls.all.allSatisfy { $0 == RemoteScripts.teardown(workspace: "p-00000001", job: id) })
            }
        }
    }

    /// `--wait` acquires again after a refusal or a failed preparation; the hook saw it once.
    @Test func retriesKeepTheirSubagent() {
        let b = box()
        _ = b.m.hookCheck(HookCheckRequest(sessionId: "s1", toolName: "Bash", command: "cgate run --on w1 --wait -- make",
                                           cwd: "/p/a", agentId: "A"), now: t0)
        let other = job(b.acquire(wreq("p-00000009", session: "s2", pid: 7), now: t0))!
        #expect(refused(b.acquire(wreq(), now: t0))?.retry == true)
        b.release(other, now: t0 + 100)
        let first = job(b.acquire(wreq(), now: t0 + 100))!
        #expect(b.leases.map(\.agentId) == ["A"])
        b.release(first, now: t0 + 1000)  // a long preparation that failed
        let second = job(b.acquire(wreq(), now: t0 + 1005))!
        #expect(b.leases.map(\.agentId) == ["A"])
        b.release(second, now: t0 + 1005)
        _ = b.acquire(wreq(pid: 101), now: t0 + 1006)  // another process
        #expect(b.leases.map(\.agentId) == [nil])
        b.m.advance(now: t0 + 5000)
        #expect(b.m.workerCallers.isEmpty)
    }

    @Test func unreadableSettings() async {
        struct Bad: Error {}
        let svc = GateService(settings: GateSettings(), level: .on, clock: { t0 }, isAlive: { _ in true }, pusher: .none,
                              pollWindow: 0.1, autoTick: false, offload: { throw Bad() }, runOnWorker: { _, _ in true })
        guard case .success(.acquire(let r)) = await svc.handle(.acquire(wreq())) else { return }
        #expect(refused(r)?.reason.contains("offload.json") == true)
        guard case .success(.offloadStatus(let s)) = await svc.handle(.offloadStatus) else { return }
        #expect(s.problem != nil && !s.settings.enabled)
    }
}
