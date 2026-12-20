import Foundation
import Testing
@testable import cgate
import Shared

@Suite struct CLITests {
    @Test func run() throws {
        #expect(try CLI.parse(["run", "--max", "20m", "--session", "abc", "--", "make", "-j8"]) ==
            .run(RunOptions(maxRuntime: 1200, session: "abc", ticket: nil, command: ["make", "-j8"])))
        #expect(try CLI.parse(["run", "--ticket=t1", "--", "pytest", "--", "x"]) ==
            .run(RunOptions(maxRuntime: nil, session: nil, ticket: "t1", command: ["pytest", "--", "x"])))
        #expect(try CLI.parse(["run", "--wait", "--max", "5m", "--", "make"]) ==
            .run(RunOptions(maxRuntime: 300, session: nil, ticket: nil, command: ["make"], wait: true)))
    }

    @Test func offload() throws {
        #expect(try CLI.parse(["run", "--on", "ubuntu1", "--wait", "--max", "5m", "--", "make"]) ==
            .run(RunOptions(maxRuntime: 300, session: nil, ticket: nil, command: ["make"], wait: true, worker: "ubuntu1")))
        #expect(try CLI.parse(["run", "--local", "--ticket", "t1", "--", "make", "--on", "--local"]) ==
            .run(RunOptions(maxRuntime: nil, session: nil, ticket: "t1", command: ["make", "--on", "--local"])))
        #expect(try CLI.parse(["offload", "status"]) == .offload(.status))
        #expect(try CLI.parse(["offload", "init", "--repo"]) == .offload(.initialize(repo: true)))
        #expect(try CLI.parse(["offload", "never", "too", "small"]) == .offload(.never(reason: "too small")))
        #expect(try CLI.parse(["offload", "cleanup", "--all"]) == .offload(.cleanup(all: true)))
        let id = UUID()
        #expect(try CLI.parse(["offload", "stop"]) == .offload(.stop(job: nil)))
        #expect(try CLI.parse(["offload", "stop", id.uuidString.lowercased()]) == .offload(.stop(job: id)))
        for arg in ["*", "", "--all", "all", String(id.uuidString.prefix(8)), id.uuidString + " "] {
            #expect(throws: UsageError.self, "\(arg)") { try CLI.parse(["offload", "stop", arg]) }
        }
        #expect(throws: UsageError.self) { try CLI.parse(["offload", "stop", id.uuidString, id.uuidString]) }
        for args in [["run", "--on", "a", "--local", "--", "x"], ["run", "--on", "a", "--ticket", "t", "--", "x"],
                     ["run", "--on", "-x", "--", "x"], ["run", "--on", "--", "x"], ["offload"], ["offload", "x"],
                     ["offload", "status", "x"], ["offload", "cleanup", "--al"]] {
            #expect(throws: UsageError.self, "\(args)") { try CLI.parse(args) }
        }
    }

    @Test func gitLabel() {
        #expect(GitLabel.format(toplevel: "/x/myrepo", branch: "feature-x")
                == "myrepo (feature-x)")
        #expect(GitLabel.format(toplevel: "/x/computemanager", branch: "main") == "computemanager")
        #expect(GitLabel.format(toplevel: "/x/repo", branch: "HEAD") == "repo")  // detached
        #expect(GitLabel.compute(cwd: "/") == nil)  // not a repo
    }

    @Test func others() throws {
        #expect(try CLI.parse(["wait", "--ticket", "t2"]) == .wait(ticket: "t2"))
        #expect(try CLI.parse(["hook"]) == .hook)
        #expect(try CLI.parse(["status"]) == .status)
        #expect(try CLI.parse(["slots", "4"]) == .slots(4))
        #expect(try CLI.parse(["fan", "max"]) == .fan(.max))
        #expect(try CLI.parse(["nice", "10"]) == .nice(10))
        #expect(try CLI.parse(["nice", "19"]) == .nice(19))
        #expect(try CLI.parse(["nice", "0"]) == .nice(0))
        #expect(try CLI.parse(["nice", "off"]) == .nice(nil))
    }

    @Test func usageErrors() {
        for args in [[], ["run", "make"], ["run", "--"], ["run", "--max", "x", "--", "a"],
                     ["run", "--bogus", "1", "--", "a"], ["wait"], ["status", "x"], ["frob"],
                     ["run", "--max"], ["slots"], ["slots", "-1"], ["fan", "turbo"],
                     ["nice"], ["nice", "20"], ["nice", "-20"], ["nice", "-1"], ["nice", "x"], ["nice", "1", "2"]] {
            #expect(throws: UsageError.self, "\(args)") { try CLI.parse(args) }
        }
    }
}
