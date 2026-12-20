import Foundation
import Shared

func fail(_ msg: String, _ code: Int32) -> Never {
    FileHandle.standardError.write(Data((msg + "\n").utf8))
    exit(code)
}

let command: Command
do {
    command = try CLI.parse(Array(CommandLine.arguments.dropFirst()))
} catch {
    fail("cgate: \(error)\n\(CLI.usage)", CgateExit.usage)
}

let link = GateLink(path: Paths.gateSocket)
let stderrLine: (String) -> Void = { FileHandle.standardError.write(Data(($0 + "\n").utf8)) }

switch command {
case .help:
    print(CLI.usage)
case .hook:
    // Fail open: any problem → no output, exit 0.
    let input = FileHandle.standardInput.readDataToEndOfFile()
    if let out = Hook.output(stdin: input, link: link) {
        FileHandle.standardOutput.write(out + Data("\n".utf8))
    }
    exit(0)
case .run(let opts) where opts.worker != nil:
    exit(RemoteRunner.run(opts, on: opts.worker!, .live()))
case .run(let opts):
    exit(Runner.run(opts, .live()))
case .wait(let ticket):
    exit(Waiter.run(ticket: ticket, link: link, stderr: stderrLine))
case .offload(let action):
    exit(OffloadCommand(link: link, cwd: FileManager.default.currentDirectoryPath).run(action))
case .status:
    guard case .status(let s)? = try? link.call(.status) else {
        fail("compute gate: app not running", 1)
    }
    print(StatusCommand.render(s))
case .slots(let n):
    guard case .status(let cur)? = try? link.call(.status),
          case .setGate(let s)? = try? link.call(.setGate(SetGateRequest(level: cur.level, slots: n))) else {
        fail("compute gate: app not running", 1)
    }
    print(StatusCommand.render(s))
case .nice(let n):
    guard case .status(let cur)? = try? link.call(.status) else { fail("compute gate: app not running", 1) }
    var settings = cur.settings
    settings.niceness = n
    guard case .status(let s)? = try? link.call(.setSettings(settings)) else {
        fail("compute gate: app not running", 1)
    }
    guard s.settings.niceness == n else { fail("compute gate: app ignored the setting (app too old?)", 1) }
    print(n.map { "heavy jobs run with nice \($0)" } ?? "heavy jobs run at normal priority")
case .fan(let mode):
    do {
        _ = try link.call(.setFan(mode))
        print("fans \(mode.rawValue)")
    } catch let e as WireError {
        fail("compute gate: \(e.message.isEmpty ? e.code.rawValue : e.message) (app too old?)", 1)
    } catch {
        fail("compute gate: app not running", 1)
    }
}
