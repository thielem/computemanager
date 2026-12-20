import Darwin
import Foundation

enum ExecResult: Equatable {
    case exited(Int32)
    case signalled(Int32)
    case notStarted
    /// `cancelled()` turned true; the process group was killed.
    case cancelled
}

/// Child process in its own process group (a terminal's Ctrl-C reaches only cgate) with piped
/// stdio, driven by one poll loop on the calling thread.
enum Exec {
    static func run(_ argv: [String], stdin: Data = Data(), cancelled: () -> Bool = { false },
                    out: (Data) -> Void = { _ in }, err: (Data) -> Void = { _ in }) -> ExecResult {
        var (i, o, e): ([Int32], [Int32], [Int32]) = ([-1, -1], [-1, -1], [-1, -1])
        guard pipe(&i) == 0 else { return .notStarted }
        guard pipe(&o) == 0 else { i.forEach { close($0) }; return .notStarted }
        guard pipe(&e) == 0 else { (i + o).forEach { close($0) }; return .notStarted }

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_adddup2(&actions, i[0], 0)
        posix_spawn_file_actions_adddup2(&actions, o[1], 1)
        posix_spawn_file_actions_adddup2(&actions, e[1], 2)
        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        // CLOEXEC_DEFAULT: no other descriptor (e.g. a pipe of a parallel child) leaks in.
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGDEF
                                                | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_CLOEXEC_DEFAULT))
        posix_spawnattr_setpgroup(&attr, 0)
        var set = sigset_t()
        sigemptyset(&set)
        posix_spawnattr_setsigmask(&attr, &set)
        for s in [SIGINT, SIGTERM, SIGHUP, SIGQUIT, SIGPIPE, SIGCHLD] { sigaddset(&set, s) }
        posix_spawnattr_setsigdefault(&attr, &set)
        let cargv = argv.map { strdup($0) } + [nil]
        defer { cargv.forEach { free($0) } }
        var pid: pid_t = 0
        let rc = posix_spawn(&pid, argv[0], &actions, &attr, cargv, environ)
        for fd in [i[0], o[1], e[1]] { close(fd) }
        guard rc == 0 else {
            for fd in [i[1], o[0], e[0]] { close(fd) }
            return .notStarted
        }

        var input: Int32 = i[1]
        _ = fcntl(input, F_SETNOSIGPIPE, 1)
        _ = fcntl(input, F_SETFL, O_NONBLOCK)
        var sent = 0
        if stdin.isEmpty { close(input); input = -1 }
        var (outFd, errFd) = (o[0], e[0])
        var buffer = [UInt8](repeating: 0, count: 65536)
        var status: Int32?
        var exitedAt: Date?
        var killedAt: Date?

        func drain(_ fd: inout Int32, _ sink: (Data) -> Void) {
            let n = read(fd, &buffer, buffer.count)
            if n > 0 { sink(Data(buffer[0..<n])) } else if n == 0 || errno != EINTR { close(fd); fd = -1 }
        }

        while true {
            // poll ignores negative descriptors.
            var fds = [pollfd(fd: outFd, events: Int16(POLLIN), revents: 0),
                       pollfd(fd: errFd, events: Int16(POLLIN), revents: 0),
                       pollfd(fd: input, events: Int16(POLLOUT), revents: 0)]
            _ = poll(&fds, 3, status == nil ? 100 : 20)
            if outFd >= 0, fds[0].revents != 0 { drain(&outFd, out) }
            if errFd >= 0, fds[1].revents != 0 { drain(&errFd, err) }
            if input >= 0, fds[2].revents != 0 {
                let n = stdin.withUnsafeBytes { Darwin.write(input, $0.baseAddress! + sent, min($0.count - sent, 65536)) }
                if n > 0 { sent += n }
                if sent == stdin.count || (n < 0 && errno != EAGAIN && errno != EINTR) { close(input); input = -1 }
            }
            if status == nil {
                var st: Int32 = 0
                if waitpid(pid, &st, WNOHANG) == pid { status = st; exitedAt = Date() }
            }
            if status != nil, (outFd < 0 && errFd < 0) || Date().timeIntervalSince(exitedAt!) > 1 { break }
            if status == nil {
                if killedAt == nil, cancelled() { kill(-pid, SIGTERM); killedAt = Date() }
                if let k = killedAt, Date().timeIntervalSince(k) > 2 { kill(-pid, SIGKILL) }
            }
        }
        for fd in [outFd, errFd, input] where fd >= 0 { close(fd) }
        if killedAt != nil { return .cancelled }
        let st = status!
        return st & 0x7f == 0 ? .exited((st >> 8) & 0xff) : .signalled(st & 0x7f)
    }

    /// stdout of a local command, nil unless it exits with 0.
    static func capture(_ argv: [String]) -> Data? {
        var d = Data()
        return run(argv, out: { d.append($0) }) == .exited(0) ? d : nil
    }

    /// Plain write(2): a closed stdout must not raise (FileHandle would).
    static func write(_ d: Data, to fd: Int32) {
        d.withUnsafeBytes { p in
            var done = 0
            while done < p.count {
                let n = Darwin.write(fd, p.baseAddress! + done, p.count - done)
                if n > 0 { done += n } else if errno != EINTR && errno != EAGAIN { return }
            }
        }
    }
}
