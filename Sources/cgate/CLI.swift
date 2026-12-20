import Foundation
import Shared

/// Parsed cgate invocation. Hand-rolled parser (no dependencies).
///
///   cgate run [--wait] [--max <dur>] [--session <id>] [--ticket <id>] [--on <worker> | --local] -- <cmd...>
///   cgate wait --ticket <id>
///   cgate hook            (reads Claude Code hook JSON on stdin)
///   cgate status
///   cgate slots <n>
///   cgate fan auto|performance|max
///   cgate nice off|<0-19>
///   cgate offload status|init [--repo]|never [<reason>]|reset|stop [<job id>]|cleanup [--all]
enum Command: Equatable {
    case run(RunOptions)
    case wait(ticket: String)
    case hook
    case status
    case slots(Int)
    case fan(FanMode)
    /// "Reprioritize heavy jobs": nil = off, else the niceness for `cgate run` children.
    case nice(Int?)
    case offload(OffloadAction)
    case help
}

struct RunOptions: Equatable {
    var maxRuntime: TimeInterval?
    var session: String?
    var ticket: String?
    var command: [String]
    /// Busy → keep the ticket, wait for the slot, then run (instead of exit 75).
    var wait = false
    /// Run on this worker instead of this Mac.
    var worker: String?
}

struct UsageError: Error, Equatable, CustomStringConvertible {
    var description: String
}

enum CLI {
    static let usage = """
        usage: cgate run [--wait] [--max <dur>] [--session <id>] [--ticket <id>] -- <cmd...>
               cgate run --on <worker> | --local [--wait] [--max <dur>] [--session <id>] -- <cmd...>
               cgate wait --ticket <id>
               cgate hook
               cgate status
               cgate slots <n>
               cgate fan auto|performance|max
               cgate nice off|<0-19>
               cgate offload status | init [--repo] | never [<reason>] | reset | cleanup [--all]
               cgate offload stop [<job id>]
        dur: 90s, 15m, 1h, 1h30m (bare number = minutes)
        --wait: when busy, wait for the slot and run (default: exit 75 with a ticket)
        nice: run jobs at lower CPU priority (10 recommended, 19 lowest); off = unchanged
        --on: run in a container on a worker. The worktree is copied there; changes are not copied
        back. Put redirections outside the quotes. Exit 80 = did not run, 81 = contact lost
        --local: run on this Mac (default)
        offload stop: stop the worker job of this worktree (or the one with this id) and free its
        workspace, also if only leftovers of an ended job remain. Exit 81 = contact lost, unknown
        exit code = last command of a pipeline: don't pipe into tail/head; redirect
        (> /tmp/x.log 2>&1) and read the file afterwards
        """

    static func parse(_ args: [String]) throws -> Command {
        guard let sub = args.first else { throw UsageError(description: "missing subcommand") }
        let rest = Array(args.dropFirst())
        switch sub {
        case "run": return .run(try parseRun(rest))
        case "wait":
            let opts = try parseOptions(rest, allowed: ["--ticket"])
            guard opts.positional.isEmpty, let t = opts.values["--ticket"] else {
                throw UsageError(description: "wait requires --ticket <id>")
            }
            return .wait(ticket: t)
        case "hook", "status":
            guard rest.isEmpty else { throw UsageError(description: "\(sub) takes no arguments") }
            return sub == "hook" ? .hook : .status
        case "slots":
            guard rest.count == 1, let n = Int(rest[0]), n >= 0 else {
                throw UsageError(description: "slots requires a number >= 0")
            }
            return .slots(n)
        case "fan":
            guard rest.count == 1, let m = FanMode(rawValue: rest[0]) else {
                throw UsageError(description: "fan requires auto|performance|max")
            }
            return .fan(m)
        case "nice":
            guard rest.count == 1 else { throw UsageError(description: "nice requires off or 0-19") }
            if rest[0] == "off" { return .nice(nil) }
            guard let n = Int(rest[0]), Defaults.nicenessRange.contains(n) else {
                throw UsageError(description: "nice requires off or 0-19")
            }
            return .nice(n)
        case "offload": return .offload(try parseOffload(rest))
        case "-h", "--help", "help": return .help
        default: throw UsageError(description: "unknown subcommand '\(sub)'")
        }
    }

    private static func parseRun(_ args: [String]) throws -> RunOptions {
        guard let dd = args.firstIndex(of: "--") else {
            throw UsageError(description: "run requires -- <cmd>")
        }
        var pre = Array(args[..<dd])
        let wait = pre.contains("--wait")
        let local = pre.contains("--local")
        pre.removeAll { $0 == "--wait" || $0 == "--local" }
        let opts = try parseOptions(pre, allowed: ["--max", "--session", "--ticket", "--on"])
        guard opts.positional.isEmpty else {
            throw UsageError(description: "unexpected argument '\(opts.positional[0])'")
        }
        let worker = opts.values["--on"]
        if let worker {
            guard !local else { throw UsageError(description: "--on and --local exclude each other") }
            guard opts.values["--ticket"] == nil else {
                throw UsageError(description: "--ticket is for slots on this Mac, not for --on")
            }
            guard OffloadNames.isSafe(worker) else { throw UsageError(description: "invalid worker name") }
        }
        let cmd = Array(args[(dd + 1)...])
        guard !cmd.isEmpty else { throw UsageError(description: "empty command after --") }
        var max: TimeInterval?
        if let m = opts.values["--max"] {
            guard let d = DurationFormat.parse(m) else {
                throw UsageError(description: "invalid --max '\(m)'")
            }
            max = d
        }
        return RunOptions(maxRuntime: max, session: opts.values["--session"],
                          ticket: opts.values["--ticket"], command: cmd, wait: wait, worker: worker)
    }

    private static func parseOffload(_ args: [String]) throws -> OffloadAction {
        let rest = Array(args.dropFirst())
        func flag(_ name: String) throws -> Bool {
            guard rest.isEmpty || rest == [name] else {
                throw UsageError(description: "offload \(args[0]) takes only \(name)")
            }
            return !rest.isEmpty
        }
        switch args.first {
        case "status"? where rest.isEmpty: return .status
        case "reset"? where rest.isEmpty: return .reset
        case "init"?: return .initialize(repo: try flag("--repo"))
        case "stop"? where rest.isEmpty: return .stop(job: nil)
        case "stop"?:
            guard rest.count == 1, let id = UUID(uuidString: rest[0]) else {
                throw UsageError(description: "offload stop takes one complete job id, or nothing for this worktree")
            }
            return .stop(job: id)
        case "cleanup"?: return .cleanup(all: try flag("--all"))
        case "never"?: return .never(reason: rest.isEmpty ? nil : rest.joined(separator: " "))
        default: throw UsageError(description: "offload requires status|init|never|reset|stop|cleanup")
        }
    }

    private static func parseOptions(_ args: [String], allowed: Set<String>) throws
        -> (values: [String: String], positional: [String])
    {
        var values: [String: String] = [:]
        var positional: [String] = []
        var i = 0
        while i < args.count {
            var a = args[i]
            var inline: String?
            if a.hasPrefix("--"), let eq = a.firstIndex(of: "=") {
                inline = String(a[a.index(after: eq)...])
                a = String(a[..<eq])
            }
            if a.hasPrefix("-") {
                guard allowed.contains(a) else { throw UsageError(description: "unknown option '\(a)'") }
                if let inline {
                    values[a] = inline
                } else {
                    guard i + 1 < args.count else { throw UsageError(description: "\(a) needs a value") }
                    values[a] = args[i + 1]
                    i += 1
                }
            } else {
                positional.append(a)
            }
            i += 1
        }
        return (values, positional)
    }
}
