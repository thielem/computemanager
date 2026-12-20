import Darwin
import Foundation
import Shared

/// `cgate offload stop [<job id>]` (docs/design.md §12.6). Works with job ids only: which jobs
/// it is about is settled at the start, and a run that begins meanwhile is never one of them.
extension OffloadCommand {
    private enum Outcome {
        case stopped(String), nothing
        /// No answer: the job may or may not have been stopped.
        case unknown, failed(String)
    }

    func stop(_ job: UUID?) -> Int32 {
        let began = Date()
        var workspace: String?
        if job == nil {
            guard let p = Project.locate(cwd) else {
                err("cgate: \(cwd) is not in a git repository; give the job id")
                return 1
            }
            workspace = p.workspace
        }
        // Before looking at the worker. Without the app no new run can start, but what is left on
        // the worker can still be removed.
        let before: OffloadStatus?
        switch ask() {
        case .status(let s): before = s
        case .notRunning:
            before = nil
            err("cgate: \(CgateMessage.appNotRunning); looking only at the workers")
        case .failed(let why):
            // Without its leases a new run can't be told apart; a given id is exact anyway.
            guard job != nil else { err("cgate: \(why); nothing was stopped"); return 1 }
            before = nil
            err("cgate: \(why); looking only at the workers")
        }
        if let p = before?.problem { err("cgate: \(p)"); return 1 }
        guard let settings = before?.settings ?? (try? OffloadSettings.load(path: settingsFile)) else {
            err("cgate: \(settingsFile) can't be read")
            return 1
        }
        let leases = (before?.leases ?? []).filter { job != nil ? $0.jobId == job : $0.workspace == workspace }
        let workers = settings.workers.filter { w in
            w.problem == nil && (leases.isEmpty || leases.contains { $0.worker == w.name })
        }
        guard !workers.isEmpty else {
            err("cgate: " + (leases.first?.worker.map { "worker \($0) is not configured any more" } ?? "no workers in \(settingsFile)"))
            return 1
        }

        var (stopped, unknown, failed, leftOut) = (false, false, false, false)
        for w in workers {
            var here = leases.filter { $0.worker == w.name }
            var ids = here.map(\.jobId)
            if let job {
                ids = [job]
            } else {
                let look = shell.run(RemoteScripts.jobs(workspace: workspace!), on: w, timeout: 60)
                if let r = look, r.code == 0 {
                    var found = (RemoteOutput.parse(r.output)["jobs"] ?? "").split(separator: " ").compactMap { UUID(uuidString: String($0)) }
                    switch ask() {
                    case .status(let after):
                        let more = after.leases.filter { l in
                            l.worker == w.name && l.workspace == workspace && !here.contains { $0.jobId == l.jobId }
                        }
                        // Began after this command: not the job it was meant for. An older one has
                        // only registered again, after a restart of the app.
                        let new = more.filter { $0.startedAt >= began }.map(\.jobId)
                        here += more.filter { $0.startedAt < began }
                        for id in found where new.contains(id) {
                            leftOut = true
                            out("job \(RemoteScripts.id(id)) on \(w.name): not stopped, it began after this command")
                        }
                        found.removeAll(where: new.contains)
                    case .notRunning where before == nil: break
                    case .notRunning, .failed:
                        err("cgate: Compute Manager stopped answering; nothing \(stopped ? "more " : "")was stopped")
                        return 1
                    }
                    ids += found.filter { !ids.contains($0) }
                } else if let r = look, r.code != 255 {
                    err("\(w.name): \(RemoteOutput.parse(r.output)["error"] ?? "check failed")")
                    failed = true
                } else if ids.isEmpty {
                    err("\(w.name): not reachable; it is unknown whether a job of this worktree is there")
                    unknown = true
                }
            }
            for id in ids {
                let name = "job \(RemoteScripts.id(id)) on \(w.name)"
                switch stopOne(id, here.first { $0.jobId == id }, w) {
                case .stopped(let how): stopped = true; out("\(name): \(how)")
                case .nothing: break
                case .unknown:
                    unknown = true
                    err("\(name): no contact to the worker; it is unknown whether the job was stopped. "
                        + "Try again: cgate offload stop \(RemoteScripts.id(id))")
                case .failed(let why): failed = true; err("\(name): \(why)")
                }
            }
        }
        if failed { return 1 }
        // For a given id one answer is enough; a worker that is away has nothing to do with it then.
        if unknown, job == nil || !stopped { return CgateExit.workerLost }
        if !stopped, !leftOut {
            out("nothing to stop: " + (job.map { "no job \(RemoteScripts.id($0))" } ?? "no job of this worktree")
                + " on " + workers.map(\.name).joined(separator: ", "))
        }
        return 0
    }

    private enum Answer { case status(OffloadStatus), notRunning, failed(String) }

    /// Only a refused connection means that the app isn't running.
    private func ask() -> Answer {
        do {
            if case .offloadStatus(let s) = try link.call(.offloadStatus) { return .status(s) }
            return .failed(CgateMessage.appTooOld)
        } catch SocketError.syscall("connect", _) {
            return .notRunning
        } catch {
            return .failed(error is WireError ? CgateMessage.appTooOld : "Compute Manager doesn't answer (\(error))")
        }
    }

    /// The running `cgate run` is asked first: it ends its own steps and reports why. Then
    /// everything of the job is removed on the worker, whether or not that worked.
    private func stopOne(_ id: UUID, _ lease: Lease?, _ w: Worker) -> Outcome {
        var asked = false
        if let lease {
            if case .killJob? = try? link.call(.killJob(KillJobRequest(jobId: id, quiet: true))) { asked = true }
            let alive = kill(lease.pid, 0) == 0 || errno == EPERM
            if asked, alive { _ = leaseGone(id, within: stopPatience) }
        }
        guard let r = shell.run(RemoteScripts.free(job: id), on: w, timeout: 90), r.code != 255 else { return .unknown }
        let o = RemoteOutput.parse(r.output)
        guard r.code == 0 else { return .failed(o["error"] ?? "could not be stopped") }
        // Nothing is left there. A `cgate run` that doesn't react keeps its lease: give the slot back.
        if lease != nil, !leaseGone(id, within: 3) {
            _ = try? link.call(.release(ReleaseRequest(jobId: id, exitCode: nil, reason: .killed)))
        }
        let free = o["free"] == "1" ? "; its workspace is free" : ""
        switch o["was"] {
        case "running": return .stopped("stopped" + free)
        case "ended": return .stopped("had already ended; removed what was left of it" + free)
        case _?: return .stopped((lease?.phase == .preparing ? "stopped while preparing" : "removed what was left of it") + free)
        case nil: return asked ? .stopped("has ended after the request to stop; nothing is left there") : .nothing
        }
    }

    private func leaseGone(_ id: UUID, within limit: TimeInterval) -> Bool {
        let end = Date().addingTimeInterval(limit)
        while true {
            switch ask() {
            case .status(let s): if !s.leases.contains(where: { $0.jobId == id }) { return true }
            case .notRunning: return true  // the lease is gone with the app
            case .failed: break
            }
            guard Date() < end else { return false }
            Thread.sleep(forTimeInterval: 0.2)
        }
    }
}
