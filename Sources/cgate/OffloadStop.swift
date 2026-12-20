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
        let before = ask()
        if let p = before?.problem { err("cgate: \(p)"); return 1 }
        guard let settings = before?.settings ?? (try? OffloadSettings.load(path: settingsFile)) else {
            err("cgate: \(settingsFile) can't be read")
            return 1
        }
        if before == nil { err("cgate: \(CgateMessage.appNotRunning); looking only at the workers") }
        let leases = (before?.leases ?? []).filter { job != nil ? $0.jobId == job : $0.workspace == workspace }
        let workers = settings.workers.filter { w in
            w.problem == nil && (leases.isEmpty || leases.contains { $0.worker == w.name })
        }
        guard !workers.isEmpty else {
            err("cgate: " + (leases.first?.worker.map { "worker \($0) is not configured any more" } ?? "no workers in \(settingsFile)"))
            return 1
        }

        var (stopped, unknown, failed) = (false, false, false)
        for w in workers {
            let here = leases.filter { $0.worker == w.name }
            var ids = here.map(\.jobId)
            if let job {
                ids = [job]
            } else {
                let look = shell.run(RemoteScripts.jobs(workspace: workspace!), on: w, timeout: 60)
                if let r = look, r.code == 0 {
                    var found = (RemoteOutput.parse(r.output)["jobs"] ?? "").split(separator: " ").compactMap { UUID(uuidString: String($0)) }
                    if let before {
                        guard let after = ask() else {
                            err("cgate: Compute Manager stopped answering; nothing was stopped")
                            return 1
                        }
                        // Began after this command: not the job it was meant for.
                        let new = Set(after.leases.map(\.jobId)).subtracting(before.leases.map(\.jobId))
                        found.removeAll { new.contains($0) }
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
        if !stopped {
            out("nothing to stop: " + (job.map { "no job \(RemoteScripts.id($0))" } ?? "no job of this worktree")
                + " on " + workers.map(\.name).joined(separator: ", "))
        }
        return 0
    }

    private func ask() -> OffloadStatus? {
        if case .offloadStatus(let s)? = try? link.call(.offloadStatus) { return s }
        return nil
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
            guard let s = ask() else { return true }  // the app is gone, and the lease with it
            if !s.leases.contains(where: { $0.jobId == id }) { return true }
            guard Date() < end else { return false }
            Thread.sleep(forTimeInterval: 0.2)
        }
    }
}
