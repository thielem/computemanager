import Foundation
@testable import cgate
import Shared

/// A worker on this Mac: `ssh` runs the real scripts with a temp HOME, `rsync` copies locally,
/// `docker` is a small shell stand-in that runs the job natively in the synced src/.
/// `dir/drop`: the next log connection breaks after the first line. `dir/down`: ssh fails.
final class FakeWorker {
    let dir: String
    let repo: String
    var home: String { dir + "/home" }
    var projects: String { dir + "/projects" }

    init() throws {
        let fm = FileManager.default
        let base = "/private/tmp/cm-test-\(getpid())-\(UInt32.random(in: 0...UInt32.max))"
        dir = base
        repo = base + "/my repo's"
        for d in ["home", "bin", "projects", "docker"] {
            try fm.createDirectory(atPath: "\(base)/\(d)", withIntermediateDirectories: true)
        }
        try fm.createDirectory(atPath: repo, withIntermediateDirectories: true)
        try "MemAvailable:    4194304 kB\n".write(toFile: base + "/meminfo", atomically: true, encoding: .utf8)
        try tool("ssh", """
            [ ! -e '\(base)/down' ] || exit 255
            export HOME='\(base)/home' PATH='\(base)/bin':/usr/bin:/bin:/usr/sbin:/sbin
            for last; do :; done
            /bin/bash -c "$last"; rc=$?
            if [ -e '\(base)/dropped' ]; then rm -f '\(base)/dropped'; exit 255; fi
            exit $rc
            """)
        try tool("rsync", """
            args=()
            while [ $# -gt 0 ]; do
              case "$1" in -e) shift;; w1:*) args+=('\(base)/home/'"${1#w1:}");; *) args+=("$1");; esac
              shift
            done
            exec /usr/bin/rsync "${args[@]}"
            """)
        try tool("nproc", "echo 8")
        try tool("setsid", #"exec "$@""#)
        try tool("docker", "T='\(base)'\n" + Self.docker)
        git("init", "-q")
        git("config", "user.email", "t@example.com")
        git("config", "user.name", "t")
    }

    deinit { try? FileManager.default.removeItem(atPath: dir) }

    private func tool(_ name: String, _ body: String) throws {
        let p = "\(dir)/bin/\(name)"
        try ("#!/bin/bash\n" + body + "\n").write(toFile: p, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: p)
    }

    @discardableResult func git(_ args: String...) -> Data? { Exec.capture(["/usr/bin/git", "-C", repo] + args) }

    func put(_ path: String, _ text: String) throws {
        let p = repo + "/" + path
        try FileManager.default.createDirectory(atPath: (p as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try text.write(toFile: p, atomically: true, encoding: .utf8)
    }

    func touch(_ name: String) { FileManager.default.createFile(atPath: "\(dir)/\(name)", contents: nil) }

    var project: Project { Project.locate(repo)! }
    var src: String { "\(home)/offload/\(project.workspace)/src" }
    var dockerLog: String { (try? String(contentsOfFile: dir + "/docker.log", encoding: .utf8)) ?? "" }
    var containers: [String] { (try? FileManager.default.contentsOfDirectory(atPath: dir + "/docker")) ?? [] }

    func config(_ json: String) throws {
        try json.write(toFile: project.userConfigPath(projects), atomically: true, encoding: .utf8)
    }

    /// Run a worker script directly.
    func sh(_ s: RemoteScript) -> (code: Int32, out: String) {
        RemoteShell(ssh: dir + "/bin/ssh", rsync: dir + "/bin/rsync").run(s, on: Worker(name: "w1"), timeout: 20)
            .map { ($0.code, $0.output) } ?? (-1, "")
    }

    func remote(out: Lines, err: Lines) -> RemoteContext {
        var r = RemoteContext()
        r.shell = RemoteShell(ssh: dir + "/bin/ssh", rsync: dir + "/bin/rsync")
        r.projectsDir = projects
        r.artifactsDir = dir + "/artifacts"
        r.retryInterval = 0.1
        r.reconnectMax = 0.05
        r.meminfo = dir + "/meminfo"
        r.stdout = { if !$0.isEmpty { out.add(String(decoding: $0, as: UTF8.self)) } }
        r.rawStderr = { if !$0.isEmpty { err.add(String(decoding: $0, as: UTF8.self)) } }
        return r
    }

    static let docker = #"""
        S=$T/docker; echo "$*" >> "$T/docker.log"
        stamp() { awk -v f="$2" '{printf "2026-01-01T00:00:%02d.%09dZ %s\n", NR, f, $0}' "$1"; }
        exec_job() {  # exec_job <state dir>
          local d=$1 src; src=$(cat "$d/src")
          ( cd "$src" || exit 99
            args=(); while IFS= read -r -d '' a; do args+=("$a"); done < "$d/argv"
            "${args[@]}" )
        }
        case "$1" in
        info) echo /;;
        image) case "$*" in *-f*) echo sha256:img;; esac;;
        build) cat > "$T/dockerfile";;
        ps)
          label=; for a; do case "$a" in label=*) label=${a#label=};; esac; done
          for d in "$S"/*; do
            [ -d "$d" ] && grep -qxF "$label" "$d/labels" || continue
            case "$2" in -aq) basename "$d";; *) [ "$(cat "$d/status")" = running ] && basename "$d";; esac
          done; true;;
        run|create)
          verb=$1; shift; detach=0; name=x; src=; labels=
          while [ $# -gt 0 ]; do
            case "$1" in
            -d) detach=1;; --rm|--init) ;;
            --name) name=$2; shift;;
            --label) labels="$labels$2"$'\n'; shift;;
            --entrypoint) entry=$2; shift;;
            --mount) case "$2" in *"/src,"*|*'/src"'*) src=${2#*source=}; src=${src%%,target*}; src=${src%\"};; esac; shift;;
            -*) shift;;
            *) break;;
            esac; shift
          done
          shift; d=$S/$name; mkdir "$d" || exit 1
          printf %s "$labels" > "$d/labels"; printf %s "$src" > "$d/src"
          if [ $detach = 1 ]; then echo running > "$d/status"; echo "$name"; exit 0; fi
          printf '%s\0' "$entry" "$@" > "$d/argv"
          if [ $verb = run ]; then exec_job "$d"; rc=$?; rm -rf "${d:?}"; exit $rc; fi
          echo created > "$d/status";;
        start)
          d=$S/$2; echo running > "$d/status"
          ( set -m; exec_job "$d" > "$d/o" 2> "$d/e" & p=$!; echo $p > "$d/pid"; wait $p; echo $? > "$d/code"; echo exited > "$d/status" ) </dev/null >/dev/null 2>&1 &
          ;;
        stop) for last; do :; done; kill -TERM -- "-$(cat "$S/$last/pid")"; while [ ! -s "$S/$last/code" ]; do sleep 0.05; done;;
        inspect)
          for last; do :; done; d=$S/$last; [ -d "$d" ] || exit 1
          case "$*" in *ExitCode*) echo "$(cat "$d/status") $(cat "$d/code" 2>/dev/null || echo 0) false";; *) cat "$d/status";; esac;;
        logs)
          for last; do :; done; d=$S/$last
          if [ -e "$T/drop" ]; then
            rm -f "$T/drop"; while [ ! -s "$d/o" ]; do sleep 0.05; done
            stamp "$d/o" 1 | head -1; printf '2026-01-01T00:00:02.0000'; touch "$T/dropped"; exit 1
          fi
          while [ "$(cat "$d/status")" = running ]; do sleep 0.05; done
          stamp "$d/o" 1; stamp "$d/e" 2 >&2;;
        rm) shift; for c; do case "$c" in -*) ;; *) rm -rf "${S:?}/${c:?}";; esac; done;;
        esac
        """#
}
