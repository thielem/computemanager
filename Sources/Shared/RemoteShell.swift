import Foundation

/// A bash program for a worker, sent over ssh's stdin. Values never reach a command line: they
/// are single-quoted assignments in front of the program (`RemoteShell.quote`). The program is one
/// function, so a connection that drops while it is being sent runs nothing. `data` follows the
/// program and is what the function reads from stdin.
public struct RemoteScript: Sendable, Equatable {
    public var vars: [(name: String, value: String)]
    public var body: String
    public var data: Data

    public init(_ body: String, _ vars: KeyValuePairs<String, String> = [:], data: Data = Data()) {
        self.vars = vars.map { ($0.key, $0.value) }
        self.body = body
        self.data = data
    }

    public static func == (a: RemoteScript, b: RemoteScript) -> Bool { a.stdin == b.stdin }

    public var stdin: Data {
        let assigns = vars.map { "\($0.name)=\(RemoteShell.quote($0.value))\n" }.joined()
        let text = RemoteScripts.library + "main() {\n" + assigns + body + "\n}\nmain; exit $?\n"
        return Data(text.utf8) + data
    }
}

/// How to reach workers. Paths are injectable for tests.
public struct RemoteShell: Sendable {
    public var ssh = "/usr/bin/ssh"
    public var rsync = "/usr/bin/rsync"

    public init() {
        #if DEBUG
        // scripts/e2e/offload.sh: a wrapper that breaks connections at chosen points.
        if let s = ProcessInfo.processInfo.environment["COMPUTEMANAGER_E2E_SSH"] { ssh = s }
        #endif
    }

    public init(ssh: String, rsync: String) {
        self.ssh = ssh
        self.rsync = rsync
    }

    /// The one quoting function for remote shells: always single quotes.
    public static func quote(_ s: String) -> String { ByteText.singleQuoted(s) }

    /// Never prompts, never forwards anything, ignores TTY/multiplexing/command settings of the
    /// user's SSH config (they would break the data stream).
    static let options = [
        "BatchMode=yes", "StrictHostKeyChecking=yes", "ConnectTimeout=10",
        "ServerAliveInterval=10", "ServerAliveCountMax=3",
        "ForwardAgent=no", "ForwardX11=no", "ClearAllForwardings=yes",
        "ControlMaster=no", "ControlPath=none", "PermitLocalCommand=no", "RemoteCommand=none",
        "LogLevel=ERROR",
    ]

    public func sshArguments(_ w: Worker) -> [String] {
        ["-T"] + Self.options.flatMap { ["-o", $0] } + [w.sshHost, "bash --norc --noprofile -s"]
    }

    /// Value for `rsync -e`: rsync splits it at spaces; no option contains one.
    public var rsyncTransport: String {
        ([ssh, "-T"] + Self.options.flatMap { ["-o", $0] }).joined(separator: " ")
    }

    /// Run a script and collect its output; nil on timeout or if ssh could not be started.
    /// For short maintenance calls by the app.
    public func run(_ script: RemoteScript, on w: Worker, timeout: TimeInterval) -> (code: Int32, output: String)? {
        guard w.problem == nil else { return nil }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: ssh)
        p.arguments = sshArguments(w)
        let (input, output) = (Pipe(), Pipe())
        p.standardInput = input
        p.standardOutput = output
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return nil }
        let timer = DispatchSource.makeTimerSource(queue: .global())
        timer.schedule(deadline: .now() + timeout)
        timer.setEventHandler { if p.isRunning { kill(p.processIdentifier, SIGKILL) } }
        timer.resume()
        defer { timer.cancel() }
        let fd = input.fileHandleForWriting
        _ = fcntl(fd.fileDescriptor, F_SETNOSIGPIPE, 1)
        try? fd.write(contentsOf: script.stdin)
        try? fd.close()
        let out = output.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationReason == .exit else { return nil }
        return (p.terminationStatus, String(decoding: out, as: UTF8.self))
    }
}

/// `key=value` lines printed by the scripts; other lines are ignored.
public enum RemoteOutput {
    public static func parse(_ s: String) -> [String: String] {
        var out: [String: String] = [:]
        for line in s.split(separator: "\n") {
            guard let eq = line.firstIndex(of: "="), eq != line.startIndex else { continue }
            out[String(line[..<eq])] = String(line[line.index(after: eq)...])
        }
        return out
    }
}
