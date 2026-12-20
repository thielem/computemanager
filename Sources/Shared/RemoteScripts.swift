import Foundation

/// Everything that runs on a worker (docs/design.md §12.5, §12.6). Works with bash 3.2 and
/// BSD tools too, so the tests run the real scripts locally against a fake `docker`.
///
/// Layout: `~/offload/.cgate-root`, `~/offload/.gone-<job id>` (torn down; kept for an hour;
/// contains `stop` after `cgate offload stop`),
/// `~/offload/<workspace>/{.cgate-workspace,active,manifest,src,home,stamps}`,
/// `~/offload/.cache/<project>/<name>`.
/// `~/offload/.lock`: see `lock`.
///   .cgate-workspace   line 1 `cgate-workspace`, line 2 SHA-256 of the worktree path, line 3 the path;
///                      its mtime = last use
///   active             `<job id> <deadline, epoch seconds>` while a run prepares or runs
///
/// Containers and networks carry `cgate=1`, `cgate.job=<id>`, `cgate.workspace=<workspace>`.
/// Exit codes: 3 = refused, reason in `error=`; 255 = ssh failed.
/// Every deletion uses `${var:?}`: an empty variable stops the script instead of widening the path.
public enum RemoteScripts {
    static let library = #"""
        set -u
        export LC_ALL=C
        umask 077
        root="${HOME:?}/offload"
        die() { printf 'error=%s\n' "$*"; exit 3; }
        root_ok() { [ -d "$root" ] && [ ! -L "$root" ] && [ -O "$root" ] && [ -f "$root/.cgate-root" ] && [ ! -L "$root/.cgate-root" ]; }
        # A directory cgate created: direct child of the root, our naming, real directory, valid marker.
        usable() {
          local name=${1##*/} first
          [ "$1" = "$root/$name" ] || return 1
          [[ "$name" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*-[0-9a-f]{8}$ ]] || return 1
          [ -d "$1" ] && [ ! -L "$1" ] && [ -O "$1" ] || return 1
          [ -f "$1/.cgate-workspace" ] && [ ! -L "$1/.cgate-workspace" ] || return 1
          IFS= read -r first < "$1/.cgate-workspace" || return 1
          [ "$first" = cgate-workspace ]
        }
        # is_active <directory>: a run has claimed it.
        is_active() {
          local id until
          read -r id until 2>/dev/null < "$1/active" && [ "${until:-0}" -gt "$(date +%s)" ] 2>/dev/null
        }
        # Being prepared or running. If Docker can't be asked: assume yes.
        in_use() {
          local ids
          ! is_active "$root/$1" || return 0
          ids=$(docker ps -q --filter "label=cgate.workspace=$1" 2>/dev/null) || return 0
          [ -n "$ids" ]
        }
        # Delete a directory directly below the root that was already renamed to .trash.*
        purge() {
          case "$1" in "$root"/.trash.?*) ;; *) return 1;; esac
          [ -d "$1" ] && [ ! -L "$1" ] || return 1
          find "$1" -type d ! -perm -u+rwx -exec chmod u+rwx {} \; 2>/dev/null
          rm -rf -- "${1:?}"
        }
        # Cleanup and claim exclude each other, so a workspace can't be claimed and removed at the same
        # time. 0.2.0 doesn't take the lock, and it may be missing (no flock). Never waits longer
        # than <seconds>; after one failure it isn't tried again.
        lock() {
          command -v flock >/dev/null || return 0
          [ -z "${no_lock:-}" ] && [ ! -L "$root/.lock" ] && { exec 9>"$root/.lock"; } 2>/dev/null || return 1
          flock -w "$1" 9 || { exec 9>&-; no_lock=1; return 1; }
        }
        unlock() { ! command -v flock >/dev/null || { flock -u 9; exec 9>&-; }; }
        # For cleanup only, a claim may take over such a workspace: the container of an ended job is
        # there, so its cgate may still be fetching artifacts. If Docker can't be asked: assume yes.
        has_result() {
          local roles
          roles=$(docker ps -a --filter "label=cgate.workspace=$1" --format '{{.Label "cgate.role"}}/' 2>/dev/null) || return 0
          case $'\n'"$roles"$'\n' in *$'\n/\n'*) return 0;; esac
          return 1
        }
        # Rename first: a deletion that is interrupted is finished by the next cleanup. True = it is
        # no longer a workspace, even if not everything could be deleted yet.
        remove_ws() {
          local name=${1##*/} t
          t="$root/.trash.$name.$$"
          lock 10 || return 1
          if ! usable "$1" || in_use "$name" || has_result "$name" || ! mv -- "$1" "$t"; then unlock; return 1; fi
          # Claimed by 0.2.0 between the check and the renaming: give it back.
          if is_active "$t" && [ ! -e "$1" ] && mv -- "$t" "$1"; then unlock; return 1; fi
          unlock
          purge "$t" && printf 'removed=%s\n' "$name"
          return 0
        }
        # What interrupted cleanups and claims left. One that a run has claimed goes back.
        purge_trash() {
          local d name old=()
          lock 10 || return 0
          for d in "$root"/.trash.*; do
            [ -d "$d" ] && [ ! -L "$d" ] || continue
            name=${d##*/.trash.}; name=${name%.*}
            if is_active "$d" && [ ! -e "$root/$name" ] && mv -- "$d" "$root/$name"; then continue; fi
            old+=("$d")
          done
          unlock
          for d in ${old[@]+"${old[@]}"}; do purge "$d"; done
        }
        # low_disk <KB>: less is free where the workspaces are. 0 = never; also if unknown.
        low_disk() {
          local free
          [ "$1" -gt 0 ] || return 1
          free=$(df -Pk "$root" 2>/dev/null | awk 'NR==2 {print $4}')
          [ -n "$free" ] && [ "$free" -lt "$1" ] 2>/dev/null
        }
        # cleanup_ws <workspace about to be used, or empty> <max count> <max age, minutes> <min free disk, KB>
        # The count includes the one about to be used, even if it doesn't exist yet.
        cleanup_ws() {
          local keep=$1 max=$2 age=$3 min=$4 d name n=0 m
          purge_trash
          find "$root" -maxdepth 1 -type f -name '.gone-*' -mmin +60 -exec rm -f -- {} +
          for d in "$root"/*; do
            name=${d##*/}
            usable "$d" && [ "$name" != "$keep" ] || continue
            [ "$age" -eq 0 ] || [ -n "$(find "$d/.cgate-workspace" -prune -mmin "+$age" 2>/dev/null)" ] || continue
            remove_ws "$d"
          done
          for d in "$root"/*; do usable "$d" && n=$((n + 1)); done
          [ -z "$keep" ] || usable "$root/$keep" || n=$((n + 1))
          while IFS= read -r m; do  # least recently used first
            [ "$n" -gt "$max" ] || low_disk "$min" || break
            d=${m%/.cgate-workspace}; name=${d##*/}
            usable "$d" && [ "$name" != "$keep" ] && remove_ws "$d" && n=$((n - 1))
          done < <(ls -tr "$root"/*/.cgate-workspace 2>/dev/null)
          return 0
        }
        # mkdirs <path below $HOME>: creates it. Follows links only inside src/ and home/.
        mkdirs() {
          local cur=$HOME rest="$1/" part real base
          base=$(cd -P -- "$root/$ws" && pwd -P) || die "workspace missing"
          while [ -n "$rest" ]; do
            part=${rest%%/*}; rest=${rest#*/}
            [ -n "$part" ] || continue
            cur="$cur/$part"
            if [ -L "$cur" ]; then
              real=$(cd -P -- "$cur" 2>/dev/null && pwd -P) ||
                die "${cur#"$root/"} is a link to a folder that doesn't exist on the worker; no cache or working directory can be below it"
              case "$real/" in "$base/src/"*|"$base/home/"*) cur=$real;;
                *) die "${cur#"$root/"} is a link out of the workspace; no cache or working directory can be below it";; esac
            fi
            [ -d "$cur" ] || mkdir -- "$cur" || die "can't create $cur"
          done
        }
        # Uses $meminfo and $dr (Docker's directory).
        capacity() {
          printf 'ram_kb=%s\n' "$(awk '/^MemAvailable:/ {print $2}' "$meminfo" 2>/dev/null)"
          printf 'disk_kb=%s\n' "$(df -Pk "$1" | awk 'NR==2 {print $4}')"
          printf 'docker_disk_kb=%s\n' "$(df -Pk "$dr" 2>/dev/null | awk 'NR==2 {print $4}')"
        }
        set_active() { printf '%s %s\n' "$1" "$2" > "$root/$ws/active.new" && mv -f "$root/$ws/active.new" "$root/$ws/active"; }
        # Ends a script whose run was torn down meanwhile: it goes on after its connection is lost.
        # Call it after creating something; `remove_job` leaves the mark before it looks for things.
        still_wanted() {
          [ -e "$root/.gone-$job" ] || return 0
          remove_job
          die "the run was stopped"
        }
        # still_ours: like still_wanted, also if another run has the workspace by now.
        still_ours() {
          local id rest
          still_wanted
          ! read -r id rest 2>/dev/null < "$root/$ws/active" || [ "$id" = "$job" ] || die "the run was stopped"
        }
        is_id() { [[ "$1" =~ ^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$ ]]; }
        # Who has the workspace: holder, holder_state (running, ended), since. Unknown = not printed.
        print_holder() {
          local id until since=
          if is_active "$root/$ws"; then
            read -r id until < "$root/$ws/active"
            since=$(date -r "$root/$ws/active" +%s 2>/dev/null)
          else
            id=$(docker ps --filter "label=cgate.workspace=$ws" --format '{{.Label "cgate.job"}}' 2>/dev/null)
            id=${id%%$'\n'*}
          fi
          is_id "$id" || return 0
          printf 'holder=%s\n' "$id"
          set -- $(docker inspect --type container -f '{{.State.Status}} {{.State.StartedAt}} {{.State.FinishedAt}}' "cgate-$id" 2>/dev/null)
          case "${1:-}" in
            running) since=$2; echo holder_state=running;;
            exited|dead) since=$3; echo holder_state=ended;;
          esac
          [ -z "$since" ] || printf 'since=%s\n' "$since"
        }
        remove_job() {
          local ids nets id rest
          ! root_ok || [ -e "$root/.gone-$job" ] || : > "$root/.gone-$job"
          ids=$(docker ps -aq --filter "label=cgate.job=$job") || return 1
          [ -z "$ids" ] || docker rm -f -v $ids >/dev/null 2>&1
          nets=$(docker network ls -q --filter "label=cgate.job=$job")
          [ -z "$nets" ] || docker network rm $nets >/dev/null 2>&1
          ids=$(docker ps -aq --filter "label=cgate.job=$job") || return 1
          [ -z "$ids" ] || return 1
          if usable "$root/$ws"; then
            rm -f -- "${root:?}/${ws:?}/expired-${job:?}" "${root:?}/${ws:?}/stopped-${job:?}"
            # Near or after its deadline another run may be claiming the workspace: leave it, it expires.
            read -r id rest 2>/dev/null < "$root/$ws/active" && [ "$id" = "$job" ] && [ "$rest" -gt "$(($(date +%s) + 5))" ] 2>/dev/null &&
              rm -f -- "${root:?}/${ws:?}/active"
            touch "$root/$ws/.cgate-workspace"
          fi
          return 0
        }

        """#

    /// The worker's disk rule in KB, rounded up; 0 = off.
    static func minKB(_ disk: OffloadLimit) -> String {
        disk.on && disk.value > 0 ? String(Int((min(disk.value, 1e9) * 1_048_576).rounded(.up))) : "0"
    }

    /// Create the root if needed, clean up, report capacity. `minDisk`: the worker's availability
    /// rule, so a run is not refused for disk space that idle workspaces take.
    public static func probe(keep: String, minDisk: OffloadLimit, maxWorkspaces: Int = Defaults.offloadMaxWorkspaces,
                             maxAge: TimeInterval = Defaults.offloadWorkspaceAge,
                             meminfo: String = "/proc/meminfo") -> RemoteScript {
        RemoteScript(#"""
            command -v docker >/dev/null || die "Docker is not installed"
            command -v rsync >/dev/null || die "rsync is not installed"
            local dr
            dr=$(docker info --format '{{.DockerRootDir}}' 2>/dev/null) && [ -n "$dr" ] || die "Docker is not usable"
            [ ! -L "$root" ] || die "~/offload is a symlink"
            if [ ! -e "$root" ]; then mkdir -m 700 "$root" && : > "$root/.cgate-root" || die "can't create ~/offload"; fi
            root_ok || die "~/offload exists but was not created by cgate"
            chmod 700 "$root"
            cleanup_ws "$keep" "$max" "$age" "$min"
            capacity "$root"
            printf 'cpus=%s\nuid=%s\ngid=%s\nhome=%s\n' "$(nproc)" "$(id -u)" "$(id -g)" "$HOME"
            """#, ["keep": keep, "max": String(maxWorkspaces), "age": String(Int(maxAge / 60)),
                 "min": minKB(minDisk), "meminfo": meminfo])
    }

    /// Capacity only, changes nothing (`cgate offload status`).
    public static func status() -> RemoteScript {
        RemoteScript(#"""
            local dr d n=0
            dr=$(docker info --format '{{.DockerRootDir}}' 2>/dev/null) && [ -n "$dr" ] || die "Docker is not usable"
            capacity "$HOME"
            for d in "$root"/*; do usable "$d" && n=$((n + 1)); done
            printf 'workspaces=%s\n' "$n"
            """#, ["meminfo": "/proc/meminfo"])
    }

    /// Delete old workspaces; `all`: every workspace not in use, and the caches if none is.
    public static func cleanup(all: Bool, minDisk: OffloadLimit) -> RemoteScript {
        RemoteScript(#"""
            [ -e "$root" ] || return 0
            root_ok || die "~/offload exists but was not created by cgate"
            cleanup_ws "" "$max" "$age" "$min"
            local d busy=0
            if [ "$all" = 1 ]; then
              for d in "$root"/*; do usable "$d" && busy=1; done
              if [ "$busy" = 0 ] && [ -d "$root/.cache" ] && [ ! -L "$root/.cache" ]; then
                mv -- "$root/.cache" "$root/.trash.cache.$$" && purge "$root/.trash.cache.$$" && echo removed=caches
              fi
            fi

            """# + prune,
            ["all": all ? "1" : "0", "max": all ? "0" : String(Defaults.offloadMaxWorkspaces),
             "age": all ? "0" : String(Int(Defaults.offloadWorkspaceAge / 60)), "min": minKB(minDisk)])
    }

    /// Only things with our label, and only what nobody can still be reading results from.
    private static let prune = #"""
        # Not `docker container prune`: it leaves the anonymous volumes of services behind.
        docker ps -a --filter label=cgate=1 --filter status=created --filter status=exited --filter status=dead \
            --format '{{.ID}} {{.CreatedAt}}' 2>/dev/null | while read -r c at; do
          t=$(date -d "${at% *}" +%s 2>/dev/null) || continue
          [ "$(($(date +%s) - t))" -lt 86400 ] || docker rm -v "$c" </dev/null >/dev/null 2>&1
        done
        docker network prune -f --filter label=cgate=1 --filter until=24h >/dev/null 2>&1
        docker image prune -a -f --filter label=cgate=1 --filter until=720h >/dev/null 2>&1
        return 0
        """#

    /// Create or reuse the workspace and mark it active until the prepare limit. `busy=1` if
    /// another run uses it, with `print_holder`'s lines. Leftovers of earlier runs in it are removed.
    public static func claim(workspace: String, job: UUID, worktree: String, prepareLimit: TimeInterval) -> RemoteScript {
        RemoteScript(#"""
            root_ok || die "~/offload exists but was not created by cgate"
            local d="$root/$ws" t="$root/.trash.new.$job" line ids nets
            still_wanted
            # A cleanup by 0.2.0 may take it away at any point: try again then.
            vanished() { [ ! -e "$d" ] && echo busy=1; }
            lock 30 || { printf 'busy=1\ncleaning=1\n'; return 0; }
            [ ! -L "$d" ] || die "the workspace is a symlink"
            if [ ! -e "$d" ]; then
              mkdir "$t" "$t/src" "$t/home" "$t/stamps" &&
                printf 'cgate-workspace\n%s\n%s\n' "$hash" "$shown" > "$t/.cgate-workspace" &&
                mv -- "$t" "$d" || die "can't create the workspace"
            fi
            usable "$d" || { vanished && return 0; die "~/offload/$ws was not created by cgate"; }
            { IFS= read -r line; IFS= read -r line; } 2>/dev/null < "$d/.cgate-workspace"
            [ "$line" = "$hash" ] || { vanished && return 0; } || die "~/offload/$ws belongs to another worktree"
            for line in src home stamps; do
              [ -d "$d/$line" ] && [ ! -L "$d/$line" ] || { vanished && return 0; } || die "~/offload/$ws is damaged; run cgate offload cleanup --all"
            done
            if in_use "$ws"; then echo busy=1; print_holder; return 0; fi
            set_active "$job" "$(($(date +%s) + limit))" || { vanished && return 0; die "can't write to the workspace"; }
            unlock
            rm -f -- "${root:?}/${ws:?}"/expired-* "${root:?}/${ws:?}"/stopped-* "${root:?}/${ws:?}"/incoming*
            ids=$(docker ps -aq --filter "label=cgate.workspace=$ws") || { remove_job; die "Docker is not usable"; }
            nets=$(docker network ls -q --filter "label=cgate.workspace=$ws")
            still_wanted  # after listing: what a later run creates is not in the lists
            [ -z "$ids" ] || docker rm -f -v $ids >/dev/null 2>&1
            [ -z "$nets" ] || docker network rm $nets >/dev/null 2>&1
            vanished && return 0
            touch "$d/.cgate-workspace"
            echo claimed=1

            """# + prune,
            ["ws": workspace, "job": id(job), "hash": OffloadNames.sha256(Data(worktree.utf8)),
             "shown": ByteText.replacing("\n", in: worktree, with: "?"),
             "limit": String(Int(prepareLimit))])
    }

    /// Print the manifest of the last sync (NUL-separated).
    public static func manifest(workspace: String, job: UUID) -> RemoteScript {
        RemoteScript(#"""
            usable "$root/$ws" || die "workspace missing"
            still_ours
            [ ! -f "$root/$ws/manifest" ] || cat "$root/$ws/manifest"
            """#, ["ws": workspace, "job": id(job)])
    }

    /// Fails if the run no longer has its workspace: asked before something that isn't a script
    /// (rsync) writes into it.
    public static func checkOwner(workspace: String, job: UUID) -> RemoteScript {
        RemoteScript(#"""
            usable "$root/$ws" || die "workspace missing"
            still_ours
            """#, ["ws": workspace, "job": id(job)])
    }

    /// Delete `removed` from src/, then store `files` as the manifest (before the copy starts, so
    /// an interrupted copy is still covered). Never leaves src/, whatever a job put there.
    /// Changes nothing unless the whole input arrived: a short list would forget files for good.
    /// So would a file that can't be deleted (perhaps an env file): the sync fails then.
    public static func applyManifest(workspace: String, job: UUID, removed: [String], files: [String]) -> RemoteScript {
        let (gone, kept) = (nulList(removed), nulList(files))
        return RemoteScript(#"""
            usable "$root/$ws" || die "workspace missing"
            local src f p rest part in="$root/$ws/incoming-$job"
            cat > "$in" && [ "$(($(wc -c < "$in")))" -eq "$total" ] || { rm -f -- "${in:?}"; die "the file list did not arrive completely"; }
            still_ours
            src=$(cd -P -- "$root/$ws/src" && pwd -P) && [ -n "$src" ] || die "workspace missing"
            while IFS= read -r -d '' f; do
              case "/$f/" in //*|*/../*) continue;; esac
              p=${f%/*}; [ "$p" != "$f" ] || p=.
              (
                # Down to the folder. A job may have closed one (mode 000): that is not "gone".
                cd -P -- "$src" || exit 1
                rest="$p/"
                while [ -n "$rest" ]; do
                  part=${rest%%/*}; rest=${rest#*/}
                  [ -d "./$part" ] || exit 0
                  if ! cd -P -- "./$part" 2>/dev/null; then
                    [ ! -L "./$part" ] && chmod u+rwx "./$part" && cd -P -- "./$part" || exit 1
                  fi
                  case "$(pwd -P)/" in "$src"/*) ;; *) exit 0;; esac
                done
                f="./${f##*/}"
                if [ -L "$f" ] || [ ! -d "$f" ]; then
                  rm -f -- "${f:?}" 2>/dev/null || { chmod u+rwx . && rm -f -- "${f:?}"; } || exit 1
                fi
                cd -P -- "$src" && [ "$p" != . ] && rmdir -p -- "$p" 2>/dev/null
                exit 0
              ) </dev/null || { rm -f -- "${in:?}"; die "can't delete src/$f"; }
            done < <([ "$gone" -eq 0 ] || head -c "$gone" "$in")
            tail -c "+$((gone + 1))" "$in" > "$root/$ws/manifest.new" && rm -f -- "${in:?}" && mv -f "$root/$ws/manifest.new" "$root/$ws/manifest" || die "can't write the manifest"
            """#, ["ws": workspace, "job": id(job), "gone": String(gone.count), "total": String(gone.count + kept.count)], data: gone + kept)
    }

    /// Make the env files readable by the owner only.
    public static func protect(workspace: String, job: UUID, files: [String]) -> RemoteScript {
        RemoteScript(#"""
            usable "$root/$ws" || die "workspace missing"
            still_ours
            cd -P -- "$root/$ws/src" && xargs -0 chmod 600 || die "can't protect the env files"
            """#, ["ws": workspace, "job": id(job)], data: nulList(files.map { "./" + $0 }))
    }

    /// Build (no context: nothing of the project can get into a layer) or pull the image.
    public static func image(tag: String, dockerfile: String?) -> RemoteScript {
        RemoteScript(#"""
            if ! docker image inspect "$tag" >/dev/null 2>&1; then
              if [ "$build" = 1 ]; then
                printf '%s' "$dockerfile" | docker build --label cgate=1 -t "$tag" - 1>&2 || die "image build failed"
              else
                docker pull "$tag" 1>&2 || die "can't pull $tag"
              fi
            fi
            printf 'image=%s\n' "$(docker image inspect -f '{{.Id}}' "$tag")"
            """#, ["tag": tag, "build": dockerfile == nil ? "0" : "1", "dockerfile": dockerfile ?? ""])
    }

    /// Start the watchdog, then network and services. `services`: name, `docker run` arguments, ready command.
    public static func services(workspace: String, job: UUID, directories: [String],
                                _ services: [(name: String, arguments: [String], ready: String?)]) -> RemoteScript {
        var body = #"""
            usable "$root/$ws" || die "workspace missing"
            still_ours
            setsid nohup bash --norc --noprofile -c "$watchdog" cgate-watchdog "$job" "$root/$ws" </dev/null >/dev/null 2>&1 &
            local n
            """# + "\n"
        body += mkdirs(directories)
        body += #"docker network create --label cgate=1 --label "cgate.job=$job" --label "cgate.workspace=$ws" "cgate-$job" >/dev/null || die "can't create the network""# + "\nstill_wanted\n"
        for s in services {
            let container = "cgate-\(id(job))-svc-\(s.name)"
            body += "docker run -d \(s.arguments.map(RemoteShell.quote).joined(separator: " ")) >/dev/null || { still_wanted; die \"service \(s.name) failed to start\"; }\nstill_wanted\n"
            guard let ready = s.ready else { continue }
            body += """
                n=0
                until docker exec \(container) sh -c \(RemoteShell.quote(ready)) >/dev/null 2>&1 </dev/null; do
                  n=$((n + 1)); still_wanted
                  if [ "$n" -ge 90 ]; then docker logs --tail 20 \(container) 1>&2; die "service \(s.name) did not get ready"; fi
                  sleep 1
                done

                """
        }
        return RemoteScript(body, ["ws": workspace, "job": id(job), "watchdog": watchdog])
    }

    /// Runs detached on the worker. Stops the job at the deadline in `active` even if the Mac is
    /// gone, and removes services a vanished cgate left behind. The finished job container stays
    /// (24 h) so cgate can still read its log and exit code. Ends once the run is torn down.
    static let watchdog = #"""
        export LC_ALL=C
        job=${1:?} d=${2:?} ended=0
        # Only our own: after a stop the workspace may already belong to the next run.
        release() { read -r id until < "$d/active" && [ "$id" = "$job" ] && rm -f -- "${d:?}/active"; }
        aux() {
          ids=$(docker ps -aq --filter "label=cgate.job=$job" --filter label=cgate.role=aux)
          [ -z "$ids" ] || docker rm -f -v $ids
          docker network rm "cgate-$job"
        }
        while sleep 2; do
          read -r id until < "$d/active" && [ "$id" = "$job" ] || exit 0
          now=$(date +%s)
          state=$(docker inspect -f '{{.State.Status}}' "cgate-$job" 2>/dev/null)
          if [ "$state" = exited ] || [ "$state" = dead ]; then
            [ "$ended" -ne 0 ] || ended=$now
            [ $((now - ended)) -ge 300 ] || continue
            aux; release; exit 0
          fi
          [ "$now" -ge "$until" ] || continue
          if [ "$state" = running ]; then
            : > "$d/expired-$job"
            docker stop -t 5 "cgate-$job"
          else
            docker rm -f -v "cgate-$job"
            aux; release; exit 0
          fi
        done
        """#

    /// One foreground step (setup with a stamp, before without). Output goes to stderr.
    public static func step(workspace: String, job: UUID, stampName: String?, stamp: String, what: String,
                            directories: [String] = [], arguments: [String]) -> RemoteScript {
        RemoteScript(#"""
            usable "$root/$ws" || die "workspace missing"
            \#(mkdirs(directories))
            local f="$root/$ws/stamps/$name" code
            if [ -n "$name" ]; then
              [ ! -f "$f" ] || [ "$(cat "$f")" != "$stamp" ] || { echo skipped=1; return 0; }
              rm -f -- "${root:?}/${ws:?}/stamps/${name:?}"
            fi
            still_ours
            docker run --rm \#(arguments.map(RemoteShell.quote).joined(separator: " ")) 1>&2 </dev/null
            code=$?
            still_wanted  # stopped: the exit code says nothing
            [ "$code" -eq 0 ] || die "$what failed (exit $code)"
            [ -z "$name" ] || printf '%s' "$stamp" > "$f"
            """#, ["ws": workspace, "job": id(job), "name": stampName ?? "", "stamp": stamp, "what": what])
    }

    private static func mkdirs(_ directories: [String]) -> String {
        directories.map { "mkdirs \(RemoteShell.quote($0))\n" }.joined()
    }

    /// Create and start the job container; safe to repeat if the connection dropped meanwhile.
    /// Refused once the preparation expired or was torn down: no watchdog would be left.
    public static func start(workspace: String, job: UUID, limit: TimeInterval, directories: [String] = [], arguments: [String]) -> RemoteScript {
        RemoteScript(#"""
            usable "$root/$ws" || die "workspace missing"
            local state id until
            still_wanted
            state=$(docker inspect -f '{{.State.Status}}' "cgate-$job" 2>/dev/null)
            if [ -z "$state" ]; then
              \#(mkdirs(directories))
              docker create \#(arguments.map(RemoteShell.quote).joined(separator: " ")) >/dev/null || die "can't create the container"
              state=created
            fi
            if [ "$state" = created ]; then
              read -r id until 2>/dev/null < "$root/$ws/active" && [ "$id" = "$job" ] && [ "$until" -gt "$(date +%s)" ] || {
                docker rm -f -v "cgate-$job" >/dev/null 2>&1
                still_wanted
                die "the preparation expired"
              }
              set_active "$job" "$(($(date +%s) + limit))" || die "can't write to the workspace"
              still_wanted
              docker start "cgate-$job" >/dev/null || { still_wanted; die "can't start the command"; }
            fi
            echo started=1
            """#, ["ws": workspace, "job": id(job), "limit": String(Int(limit.rounded(.up)))])
    }

    /// Follow the output. Every log entry is prefixed with its timestamp (see `LogStream`).
    public static func logs(job: UUID, since: String?) -> RemoteScript {
        RemoteScript(#"""
            if [ -n "$since" ]; then docker logs -f --timestamps --since "$since" "cgate-$job"
            else docker logs -f --timestamps "cgate-$job"; fi
            """#, ["job": id(job), "since": since ?? ""])
    }

    /// Which of `paths` (relative to src/) can be fetched, NUL-separated, parent directories
    /// resolved: a job may have replaced one by a link, and rsync would follow it out of src/.
    /// Called when the job container has ended; services don't mount src/, so nothing changes it.
    public static func artifacts(workspace: String, paths: [String]) -> RemoteScript {
        RemoteScript(#"""
            usable "$root/$ws" || die "workspace missing"
            local src f p dir
            src=$(cd -P -- "$root/$ws/src" && pwd -P) && [ -n "$src" ] || die "workspace missing"
            while IFS= read -r -d '' f; do
              p=${f%/*}; [ "$p" != "$f" ] || p=.
              dir=$(cd -P -- "$src/$p" 2>/dev/null && printf '%s/' "$PWD") || continue
              case "$dir" in "$src"/*) ;; *) continue;; esac
              f="$dir${f##*/}"
              [ -e "$f" ] && [ ! -L "$f" ] || continue
              printf '%s\0' "${f#"$src"/}"
            done
            return 0
            """#, ["ws": workspace], data: nulList(paths))
    }

    /// `state=` (docker status, or `missing`), `code=`, `oom=`, `expired=` (by the watchdog),
    /// `stopped=` (by `stop` or `cgate offload stop`), `removed=1` (by `cgate offload stop`).
    public static func inspect(workspace: String, job: UUID) -> RemoteScript {
        RemoteScript(#"""
            local s
            if s=$(docker inspect -f '{{.State.Status}} {{.State.ExitCode}} {{.State.OOMKilled}}' "cgate-$job" 2>/dev/null); then
              set -- $s
              printf 'state=%s\ncode=%s\noom=%s\n' "$1" "$2" "$3"
            else
              docker ps -q >/dev/null 2>&1 || die "Docker is not usable"
              echo state=missing
            fi
            [ ! -e "$root/$ws/expired-$job" ] || echo expired=1
            [ ! -e "$root/$ws/stopped-$job" ] || echo stopped=1
            [ "$(cat "$root/.gone-$job" 2>/dev/null)" != stop ] || echo removed=1
            """#, ["ws": workspace, "job": id(job)])
    }

    /// Leaves a mark if the container was still running, so a job that ended by itself is not
    /// reported as stopped.
    public static func stop(workspace: String, job: UUID) -> RemoteScript {
        RemoteScript(#"""
            local s
            s=$(docker inspect -f '{{.State.Status}}' "cgate-$job" 2>/dev/null) || { docker ps -q >/dev/null 2>&1; return; }
            [ "$s" = running ] || return 0
            ! usable "$root/$ws" || : > "$root/$ws/stopped-$job"
            docker stop -t 5 "cgate-$job" >/dev/null
            """#, ["ws": workspace, "job": id(job)])
    }

    /// Remove everything of one run except the workspace itself. Repeatable.
    public static func teardown(workspace: String, job: UUID) -> RemoteScript {
        RemoteScript("remove_job || die \"can't remove the containers\"", ["ws": workspace, "job": id(job)])
    }

    /// `cgate offload stop`, first look: `jobs=` ids of all jobs that still have something in this
    /// workspace. Changes nothing. Containers are read before `active`: cgate leaves out a run that
    /// began meanwhile, and that one shows up there last.
    public static func jobs(workspace: String) -> RemoteScript {
        RemoteScript(#"""
            [ -e "$root" ] || return 0
            root_ok || die "~/offload exists but was not created by cgate"
            local ids nets id until
            ids=$(docker ps -a --filter "label=cgate.workspace=$ws" --format '{{.Label "cgate.job"}}') || die "Docker is not usable"
            nets=$(docker network ls --filter "label=cgate.workspace=$ws" --format '{{.Label "cgate.job"}}')
            if is_active "$root/$ws"; then read -r id until < "$root/$ws/active"; else id=; fi
            printf 'jobs='
            printf '%s\n' $ids $nets $id | sort -u | while read -r id; do ! is_id "$id" || printf '%s ' "$id"; done
            echo
            """#, ["ws": workspace])
    }

    /// `cgate offload stop`, for exactly one job: stop its command, then remove its containers,
    /// network and `active`. Finds the workspace by the job id. `was=` running, ended or leftovers;
    /// nothing if nothing was there. `free=1`: nobody has the workspace afterwards. Repeatable.
    public static func free(job: UUID) -> RemoteScript {
        RemoteScript(#"""
            [ -e "$root" ] || return 0
            root_ok || die "~/offload exists but was not created by cgate"
            # First, so that a script of the run that is still going on creates nothing more.
            echo stop > "$root/.gone-$job" || die "can't write to ~/offload"
            local ws="" d id rest n=0 was=
            ws=$(docker ps -a --filter "label=cgate.job=$job" --format '{{.Label "cgate.workspace"}}') || die "Docker is not usable"
            [ -n "$ws" ] || ws=$(docker network ls --filter "label=cgate.job=$job" --format '{{.Label "cgate.workspace"}}')
            ws=${ws%%$'\n'*}
            for d in "$root"/*; do
              [ -z "$ws" ] || break
              usable "$d" && is_active "$d" && read -r id rest < "$d/active" && [ "$id" = "$job" ] && ws=${d##*/}
            done
            [ -n "$ws" ] || return 0
            case "$(docker inspect --type container -f '{{.State.Status}}' "cgate-$job" 2>/dev/null)" in
              running)
                was=running
                ! usable "$root/$ws" || : > "$root/$ws/stopped-$job"
                docker stop -t 5 "cgate-$job" >/dev/null 2>&1;;
              exited|dead) was=ended;;
              *) was=leftovers;;
            esac
            until remove_job; do  # a second stop may be removing the same things
              n=$((n + 1)); [ "$n" -lt 10 ] || die "can't remove the containers"
              sleep 1
            done
            printf 'was=%s\n' "$was"
            ! usable "$root/$ws" || in_use "$ws" || echo free=1
            return 0
            """#, ["job": id(job)])
    }

    /// What a script says (`error=`) when its run was torn down meanwhile.
    public static let stopped = "the run was stopped"

    /// Job ids in lower case: container names and labels.
    public static func id(_ job: UUID) -> String { job.uuidString.lowercased() }

    static func nulList(_ items: [String]) -> Data {
        var d = Data()
        for i in items { d.append(Data(i.utf8)); d.append(0) }
        return d
    }
}
