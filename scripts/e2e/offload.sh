#!/usr/bin/env bash
# Scenario C (opt-in): offload to a real worker. Takes ~10 min, needs SSH access and Docker there.
#   E2E_WORKER=ubuntu1 scripts/e2e/offload.sh
# Headless gate host on its own socket, own offload.json, throw-away repository; jobs are tiny.
#
# The worker may be in use. Cleanup looks at all workspaces below ~/offload and at everything with
# the cgate label, so nothing here may see the real ones:
#   - All connections of cgate and gatehost go through $T/ssh, which changes HOME on the worker to
#     a new directory ~/.cme2e-XXXXXXXX. Every path of the scripts and of rsync is relative to it.
#   - There `docker` is a wrapper that skips `prune` and the search for old containers by the cgate
#     label. Everything else is found by job id or by workspace name, both unique to this run.
[[ -n "${E2E_WORKER:-}" ]] || { echo "set E2E_WORKER=<ssh host>"; exit 64; }
source "$(dirname "$0")/lib.sh"
build || exit 1
T=$E2E_TMP W=$E2E_WORKER
REPO="$(cd "$T" && pwd -P)/cme2e"
export COMPUTEMANAGER_SUPPORT_DIR="$T/support" COMPUTEMANAGER_ARTIFACTS_DIR="$T/artifacts"
mkdir -p "$COMPUTEMANAGER_SUPPORT_DIR" "$REPO/sub dir" "$REPO/empty/dir"
cat >"$COMPUTEMANAGER_SUPPORT_DIR/offload.json" <<J
{"workers":[{"name":"w","sshHost":"$W","cpus":1,"memoryGB":0.25,"availability":{"ramGB":{"on":true,"value":0.5},"diskGB":{"on":true,"value":8}}},
 {"name":"p","sshHost":"$W","cpus":1.5,"memoryGB":0.5,"availability":{"ramGB":{"on":true,"value":0.5},"diskGB":{"on":true,"value":8}}}]}
J
# The wrapper below only counts in builds that read this variable.
for b in cgate gatehost; do grep -q COMPUTEMANAGER_E2E_SSH "$BIN/$b" || { echo "$b would use the real ~/offload"; exit 1; }; done
R=$(ssh -T -o BatchMode=yes -o ConnectTimeout=10 "$W" 'd=$(mktemp -d "$HOME/.cme2e-XXXXXXXX") && mkdir "$d/bin" && real=$(command -v docker) && cat >"$d/bin/docker" <<J && chmod +x "$d/bin/docker" && basename "$d"
#!/bin/sh
case "\$2" in prune) exit 0;; esac
case "\$1 \$*" in "ps "*" label=cgate=1 "*) exit 0;; esac
exec $real "\$@"
J')
[[ "$R" =~ ^\.cme2e-[A-Za-z0-9]{8}$ ]] || { echo "can't create a directory on $W"; exit 1; }
hash8() { printf %s "$1" | shasum -a 256 | cut -c1-8; }
REPO2="$(dirname "$REPO")/second/cme2e"
WS="cme2e-$(hash8 "$REPO")" WS2="cme2e-$(hash8 "$REPO2")" CACHE="cme2e-$(hash8 "$REPO/.git")"
# Retries while the worker can't be reached, so an outage never looks like "nothing there".
remote() {
  local out rc
  for _ in $(seq 24); do
    out=$(ssh -T -o BatchMode=yes -o ConnectTimeout=10 "$W" "$@" </dev/null); rc=$?
    [[ $rc -ne 255 ]] && { [[ -z "$out" ]] || printf '%s\n' "$out"; return $rc; }
    sleep 5
  done
  echo UNREACHABLE; return 255
}
# Everything this run made on the worker, also after an abort: first our processes here, then
# containers and networks of our two workspaces, the directory, and the image of our repository.
clean_worker() {
  local p ws there="" left=""
  [[ "$R $WS $WS2 $CACHE" =~ ^\.cme2e-[A-Za-z0-9]{8}(\ cme2e-[0-9a-f]{8}){3}$ ]] || return 0
  for p in $(jobs -p); do pkill -KILL -P "$p"; kill -KILL "$p"; done 2>/dev/null
  stop_host
  for ws in "$WS" "$WS2"; do
    there+="docker ps -aq --filter label=cgate.workspace=$ws | xargs -r docker rm -f -v >/dev/null; "
    there+="docker network ls -q --filter label=cgate.workspace=$ws | xargs -r docker network rm >/dev/null; "
  done
  for ws in "$WS" "$WS2"; do left+="docker ps -a --filter label=cgate.workspace=$ws --format '{{.Names}}'; "; done
  # A script that was still going on (e.g. pulling an image) can create one more container after
  # the directory is gone. So again after a few seconds; what comes even later is not found.
  if remote "$there rm -rf -- \"\${HOME:?}/$R\"; $there sleep 8; $there docker images --format '{{.Repository}}:{{.Tag}}' --filter 'reference=cgate:$CACHE-*' | xargs -r docker rmi >/dev/null; [ ! -e \"\$HOME/$R\" ]"; then R=""
  else echo "could not clean up on $W: ~/$R, workspaces $WS $WS2"; R=""; fi
  left=$(remote "$left")
  [[ -z "$left" ]] || echo "left on $W: $left"
}
trap clean_worker EXIT
trap 'exit 130' INT TERM
echo "directory on $W: ~/$R"
# Breaks one connection when $T/drop holds a text that is in the script being sent:
# `lost <text>` = the script runs, its answer is lost; `kill <text>` = ssh is killed after 3 s.
cat >"$T/ssh" <<J
#!/bin/bash
echo x >>"$T/ssh.log"
enter='cd "\$HOME/$R" && export DOCKER_CONFIG="\$HOME/.docker" PATH="\$PWD/bin:\$PATH" HOME="\$PWD" && exec '
args=() entered=0
for a; do
  if [ \$entered = 0 ]; then case "\$a" in "bash --norc --noprofile -s"|rsync) a=\$enter\$a; entered=1;; esac; fi
  args+=("\$a")
done
[ \$entered = 1 ] || { echo "e2e: unexpected ssh call" >&2; exit 99; }
set -- "\${args[@]}"
case "\$a" in *"bash --norc --noprofile -s") ;; *) exec /usr/bin/ssh "\$@";; esac
in=\$(mktemp "$T/stdin.XXXXXX"); cat >"\$in"
if read -r how text 2>/dev/null <"$T/drop" && grep -qaF -- "\$text" "\$in"; then
  rm -f "$T/drop"
  if [ "\$how" = lost ]; then /usr/bin/ssh "\$@" <"\$in" >/dev/null
  else /usr/bin/ssh "\$@" <"\$in" & sleep 3; kill -9 \$!; fi
  exit 255
fi
exec /usr/bin/ssh "\$@" <"\$in"
J
chmod +x "$T/ssh"; export COMPUTEMANAGER_E2E_SSH="$T/ssh"
git -C "$REPO" init -q
printf 'FROM busybox:1.36\n' >"$REPO/Dockerfile.ci"
cat >"$REPO/.cgate.json" <<'J'
{"dockerfile":"Dockerfile.ci","env":{"GREETING":"it's $HOME"},"artifacts":["nope","out","#art","evil/hostname"],
 "setup":[{"run":"echo setup >> ran","inputs":["lock"]}],"caches":{"c":"/cache","l":"link/deep"}}
J
mkdir "$REPO/real"; echo k >"$REPO/real/keep"; ln -s real "$REPO/link"; ln -s nowhere "$REPO/dangling"
echo 1 >"$REPO/lock"; echo data >"$REPO/sub dir/ü 'x'.txt"; printf '.env*\n*.key\n' >"$REPO/.gitignore"
echo hash >"$REPO/#notes"; echo semi >"$REPO/;semi"
echo "SECRET=s3cret" >"$REPO/.env"; echo no >"$REPO/a.key"
cd "$REPO" || exit 1

# Containers and networks of our workspace.
jobs_there() { remote "docker ps -aq --filter label=cgate.workspace=$WS; docker network ls -q --filter label=cgate.workspace=$WS" | wc -l | tr -d ' '; }
# --wait: a network outage while preparing is retried by cgate itself. run_once: one try.
run() { iso cgate run --on "${ON:-w}" --wait --session e2e "$@"; }
run_once() { iso cgate run --on "${ON:-w}" --session e2e "$@"; }
# note_volumes <workspace>: remember the anonymous volumes of its containers; fails if there are none.
note_volumes() {
  local v
  for _ in $(seq 40); do
    v=$(remote "docker ps -q --filter label=cgate.workspace=$1 --filter label=cgate.role=aux | xargs -r docker inspect -f '{{range .Mounts}}{{if eq .Type \"volume\"}}{{.Name}} {{end}}{{end}}' 2>/dev/null" | tr -s ' \n' '\n' | sed '/^$/d')
    [[ -n "$v" ]] && { echo "$v" >>"$T/volumes"; return 0; }
    sleep 0.3
  done
  return 1
}
PG='"image":"postgres:16","env":{"PGHOST":"db","PGUSER":"postgres","PGPASSWORD":"x"},
 "services":{"db":{"image":"postgres:16","cpus":0.5,"memory":"256m","env":{"POSTGRES_PASSWORD":"x"},"readyCommand":"pg_isready -h localhost"}}'
wait_running() { for _ in $(seq 900); do has "$1" 'cgate: running on [wp] ' && return 0; sleep 0.2; done; return 1; }
before=$(jobs_there)
start_host --slots 1 --grace 10
iso cgate offload status
[[ -s "$T/ssh.log" ]] || { echo "connections don't go through $T/ssh"; exit 1; }

echo "-- first run: output, exit code, sync"
run --max 2m -- 'cat "sub dir/"*; ls -A; stat -c "%a %u" .env; echo "$GREETING"; id -u; pwd; echo err >&2; mkdir -p out; echo art > out/f; echo c > /cache/f; cat "#notes" ";semi"; echo 1 > "#art"; ln -s /etc evil; exit 7' >"$T/1.out" 2>"$T/1.err"; rc=$?
check "exit code 7 (got $rc)" test $rc -eq 7
check "file with odd name arrived" has "$T/1.out" '^data$'
check "ignored file stays here, env file is copied" bash -c "grep -qx .env '$T/1.out' && ! grep -q a.key '$T/1.out'"
check "env file mode 600: $(grep ^600 "$T/1.out")" has "$T/1.out" '^600 [1-9]'
check "plain env value unchanged" grep -qxF "it's \$HOME" "$T/1.out"
check "not root, same path" bash -c "! grep -qx 0 '$T/1.out' && grep -qxF '$REPO' '$T/1.out'"
check "only step lines before the job: $(grep -c "^cgate: " "$T/1.err")" test -z "$(grep -vE "^cgate: (sync|image|setup|start) [0-9.]+(s|m[0-9s]*)( \(.*\))?$|^cgate: (running on w|artifacts)|^err$|^worker w unavailable.*waiting" "$T/1.err")"
check "stderr separate" bash -c "grep -qx err '$T/1.err' && ! grep -qx err '$T/1.out'"
check "artifact fetched, worktree untouched" bash -c "[[ \$(cat '$T'/artifacts/*/out/f) == art && ! -e '$REPO/out' ]]"
check "names starting with # and ; copied both ways" bash -c "grep -qx hash '$T/1.out' && grep -qx semi '$T/1.out' && ls '$T'/artifacts/*/'#art' >/dev/null"
check "artifact behind a link out of the worktree not fetched" test -z "$(find "$T/artifacts" -name hostname)"
check "missing artifact is reported" has "$T/1.err" "some were missing"
check "nothing left but the workspace" test "$(jobs_there)" = "$before"
check "modes of root and workspace" test "$(remote "stat -c %a $R/offload $R/offload/$WS" | xargs)" = "700 700"
check "no secret in output or host log" bash -c "! grep -rq s3cret '$T/1.out' '$T/1.err' '$HOSTLOG'"

echo "-- in the background, own app and worktree: cgate and app die, nobody comes back (checked at the end)"
mkdir -p "$(dirname "$REPO2")"; cp -R "$REPO" "$REPO2"
echo "{$PG}" >"$REPO2/.cgate.json"
SOCK1=$SOCK HOST1=$HOST_PID SOCK="/tmp/cm-e2e-$$-2.sock"
start_host --slots 1 --grace 10
(cd "$REPO2" && ON=p run --max 5s -- 'sleep 300') >"$T/ws2.out" 2>"$T/ws2.err" & P=$!
wait_running "$T/ws2.err"; note_volumes "$WS2"; check "service there uses an anonymous volume" test $? -eq 0
kill -9 "$(pgrep -P $P -x cgate || echo $P)" "$HOST_PID"; wait $P "$HOST_PID" 2>/dev/null; rm -f "$SOCK"
SOCK=$SOCK1 HOST_PID=$HOST1 ABANDONED=$(date +%s)

echo "-- second run: deletion, setup only once, cache"
rm "$REPO/sub dir/ü 'x'.txt"
run --max 2m -- 'ls -A; cat ran /cache/f' >"$T/2.out" 2>"$T/2.err"; rc=$?
check "exit 0 (got $rc)" test $rc -eq 0
check "deleted file is gone there" bash -c "! grep -q 'sub dir' '$T/2.out'"
check "setup ran once, cache kept" test "$(grep -cx setup "$T/2.out") $(grep -cx c "$T/2.out")" = "1 1"
start=$(date +%s); run --max 2m -- true 2>"$T/2b.err"; echo "  (repeated run of 'true': $(( $(date +%s) - start ))s)"

(cd empty/dir && run --max 2m -- 'touch x && stat -c %u . && pwd && touch ../../link/deep/f') >"$T/2c.out" 2>"$T/2c.err"; rc=$?
check "empty working directory and cache below a linked folder are there and writable (got $rc)" bash -c "[[ $rc -eq 0 ]] && grep -qxF '$REPO/empty/dir' '$T/2c.out'"
check "nothing in the workspace belongs to root" test -z "$(remote "find $R/offload/$WS -user 0")"

cp .cgate.json "$T/config"
echo "-- env files: copied, then not any more"
echo "OPEN=1" >open.env
for e in true false true; do
  echo "{\"image\":\"busybox:1.36\",\"envFiles\":$e,\"before\":[\"ls -A > seen\"]}" >.cgate.json
  run --max 1m -- 'grep -x -e .env -e open.env seen | xargs' >"$T/env.out" 2>"$T/env.err"; rc=$?
  [[ $e == true ]] && want=".env open.env" || want=open.env
  check "envFiles $e: before the first step there is: $(cat "$T/env.out") (got $rc)" test "$rc $(cat "$T/env.out")" = "0 $want"
  there=$(remote "cd $R/offload/$WS/src && ls -A | grep -x -e .env -e open.env | xargs")
  check "the same on the worker's disk: $there" test "$there" = "$want"
done
rm open.env; cp "$T/config" .cgate.json

echo "-- services with a command"
S3='"s3":{"image":"quay.io/minio/minio:latest","cpus":0.5,"memory":"256m"'
cat >.cgate.json <<J
{"image":"busybox:1.36","services":{$S3,"command":["server","/data"]},
 "web":{"image":"busybox:1.36","cpus":0.2,"memory":"32m","readyCommand":"wget -qO- http://localhost:8080/x",
  "command":["sh","-c","echo \"it's \$0 \$1\" > /tmp/x; exec httpd -f -p 8080 -h /tmp","--privileged","a  b"]}}}
J
live='up=no; for i in $(seq 40); do wget -T 3 -qO- http://s3:9000/minio/health/live && up=yes && break; sleep 1; done; echo $up'
ON=p run --max 2m -- "$live; wget -qO- http://web:8080/x" >"$T/cmd.out" 2>"$T/cmd.err"; rc=$?
check "MinIO runs, arguments arrive unchanged (got $rc: $(xargs -0 <"$T/cmd.out"))" test "$(cat "$T/cmd.out")" = $'yes\n'"it's --privileged a  b"
echo "{\"image\":\"busybox:1.36\",\"services\":{$S3}}}" >.cgate.json
ON=p run --max 2m -- "${live/40/5}" >"$T/cmd2.out" 2>"$T/cmd2.err"; rc=$?
check "the same image without a command does not (got $rc)" test "$rc $(cat "$T/cmd2.out")" = "0 no"
cp "$T/config" .cgate.json

echo "-- connection lost while preparing and while starting"
echo "{$PG,\"before\":[\"sleep 8\"]}" >.cgate.json
echo "kill what='before step 1'" >"$T/drop"
for _ in 1 2 3; do  # again if the network failed before the step was reached
  ON=p run_once --max 1m -- true 2>"$T/2d.err" & P=$!
  note_volumes "$WS"; noted=$?
  wait $P; rc=$?
  [[ -e "$T/drop" && $rc -eq 80 ]] || break
done
check "drop during a before step: 80 (got $rc)" bash -c "[[ $rc -eq 80 && $noted -eq 0 && ! -e '$T/drop' ]]"
check "nothing left" test "$(jobs_there)" = "$before"
cp "$T/config" .cgate.json
echo "lost docker create " >"$T/drop"
run --max 1m -- 'echo x >> starts; cat starts; exit 3' >"$T/2e.out" 2>"$T/2e.err"; rc=$?
check "next run is not blocked; lost answer to the start: ran once, exit 3 (got $rc)" bash -c "[[ $rc -eq 3 && ! -e '$T/drop' && \$(cat '$T/2e.out') == x ]]"

echo "-- service and before step"
echo "{$PG,\"before\":[\"psql -qc 'create table t as select 42 as n'\"]}" >.cgate.json
for i in 1 2; do  # twice: every run gets a fresh service
  ON=p run --max 1m -- 'psql -Atc "select n from t"' >"$T/pg$i.out" 2>"$T/pg$i.err"; rc=$?
  check "postgres:16 reachable, table from before step (run $i, got $rc)" test "$rc $(cat "$T/pg$i.out")" = "0 42"
done
check "service and network gone" test "$(jobs_there)" = "$before"
cp "$T/config" .cgate.json

echo "-- connection drop"
run --max 2m -- 'i=0; while [ $i -lt 100 ]; do i=$((i+1)); echo "line $i"; echo "e $i" >&2; sleep 0.1; done; exit 5' >"$T/3.out" 2>"$T/3.err" &
P=$!
wait_running "$T/3.err"
for _ in 1 2 3; do sleep 2; pkill -9 -P "$(pgrep -P $P -x cgate || echo $P)" ssh && echo "  (ssh killed)"; done
wait $P; rc=$?
check "exit 5 after reconnects (got $rc)" test $rc -eq 5
check "every stdout line once, in order" diff -q "$T/3.out" <(seq -f 'line %g' 100)
check "every stderr line once, in order" diff -q <(grep '^e ' "$T/3.err") <(seq -f 'e %g' 100)

echo "-- kill, one job per worktree, local slots, split of CPU and memory"
echo "{$PG}" >.cgate.json
ON=p run --max 10m -- 'sleep 600' >"$T/4.out" 2>"$T/4.err" & P=$!
wait_running "$T/4.err"; note_volumes "$WS"
limits=$(remote "docker ps -q --filter label=cgate.workspace=$WS | xargs docker inspect -f '{{.Name}} {{.HostConfig.NanoCpus}} {{.HostConfig.Memory}}'" | sed -E 's/^.*-svc-db /db /; s/^.cgate-[^ ]* /job /' | sort | xargs)
check "service gets 0.5 CPU, 256 MB, the command the rest of 1.5 CPU, 512 MB ($limits)" test "$limits" = "db 500000000 268435456 job 1000000000 268435456"
ON=p run_once --max 1m -- true 2>"$T/4b.err"; rc=$?
check "second job of the worktree: 80 (got $rc)" bash -c "[[ $rc -eq 80 ]] && grep -q 'did not run' '$T/4b.err'"
iso cgate run --session e2e --max 1m -- 'exit 4'; rc=$?
check "local slot is free meanwhile (got $rc)" test $rc -eq 4
ctl killJob "$(lease_field e2e jobId)" >/dev/null
start=$(date +%s); wait $P; rc=$?
check "killed: 78 (got $rc, $(( $(date +%s) - start ))s)" test $rc -eq 78
check "container gone" test "$(jobs_there)" = "$before"

echo "-- Ctrl-C"
ON=p run --max 5m -- 'sleep 300' >"$T/5.out" 2>"$T/5.err" & P=$!
wait_running "$T/5.err"
kill -TERM "$(pgrep -P $P -x cgate || echo $P)"; wait $P; rc=$?
cp "$T/config" .cgate.json
check "SIGTERM: 143, container gone (got $rc)" test "$rc $(jobs_there)" = "143 $before"

echo "-- cgate offload stop: a running job, then what is left of an ended one"
ON=p run --max 5m -- 'sleep 300' >"$T/s1.out" 2>"$T/s1.err" & P=$!
wait_running "$T/s1.err"
iso cgate offload stop >"$T/s1.stop" 2>&1; rc=$?
wait $P; code=$?
check "job stopped (got $rc): $(cat "$T/s1.stop")" test "$rc $(jobs_there)" = "0 $before"
check "its cgate run ends with 78 and says why (got $code)" bash -c "[[ $code -eq 78 ]] && grep -q 'cgate offload stop' '$T/s1.err'"
iso cgate offload stop >"$T/s2.stop" 2>&1; rc=$?
check "nothing to stop is no error (got $rc)" bash -c "[[ $rc -eq 0 ]] && grep -q 'nothing to stop' '$T/s2.stop'"
echo "{$PG}" >.cgate.json
ON=p run --max 5m -- 'sleep 2; exit 3' >"$T/s3.out" 2>"$T/s3.err" & P=$!
wait_running "$T/s3.err"; note_volumes "$WS"
kill -9 "$(pgrep -P $P -x cgate || echo $P)" "$HOST_PID"; wait $P 2>/dev/null; HOST_PID=""; rm -f "$SOCK"
sleep 4; start_host --slots 1 --grace 10
cp "$T/config" .cgate.json
run --max 1m -- 'echo next' >"$T/s4.out" 2>"$T/s4.err" & P=$!
for _ in $(seq 100); do has "$T/s4.err" 'in use by job' && break; sleep 0.3; done
check "the next run says who has the workspace: $(grep -o 'in use by job.*' "$T/s4.err" | cut -c1-90)" has "$T/s4.err" 'in use by job [0-9a-f-]{36}, which ended at [0-9:]+ and is being cleaned up .*cgate offload stop'
J=$(grep -oE 'offload stop [0-9a-f-]{36}' "$T/s4.err" | head -1 | cut -d' ' -f3)
start=$(date +%s); iso cgate offload stop "$J" >"$T/s4.stop" 2>&1; rc=$?
wait $P; code=$?
check "freed at once, the waiting run starts (got $rc, $code, $(( $(date +%s) - start ))s): $(cat "$T/s4.stop")" test "$rc $code $(cat "$T/s4.out")" = "0 0 next"
check "nothing left" test "$(jobs_there)" = "$before"

echo "-- cgate frozen past the time limit (as if the Mac slept), the job ended by itself"
run --max 5s -- 'sleep 2; echo done; exit 6' >"$T/5b.out" 2>"$T/5b.err" & P=$!
wait_running "$T/5b.err"
C=$(pgrep -P $P -x cgate || echo $P); kill -STOP "$C"; sleep 25; kill -CONT "$C"; wait $P; rc=$?
check "its own result counts: 6, not 77 (got $rc)" test "$rc $(cat "$T/5b.out")" = "6 done"

echo "-- walltime, out of memory"
run --max 5s -- 'sleep 300' >"$T/6.out" 2>"$T/6.err"; rc=$?
check "walltime: 77 (got $rc)" bash -c "[[ $rc -eq 77 ]] && grep -q 'max runtime (5s) of' '$T/6.err' && grep -q 'higher --max' '$T/6.err'"
run --max 1m -- 'tail /dev/zero' >"$T/7.out" 2>"$T/7.err"; rc=$?
check "out of memory: 137 + message (got $rc)" bash -c "[[ $rc -eq 137 ]] && grep -q 'out of memory' '$T/7.err'"

echo "-- cgate killed: the app stops the container"
echo "{$PG}" >.cgate.json
ON=p run --max 5m -- 'sleep 300' >"$T/8.out" 2>"$T/8.err" & P=$!
wait_running "$T/8.err"; note_volumes "$WS"
kill -9 "$(pgrep -P $P -x cgate || echo $P)"; wait $P 2>/dev/null
for _ in $(seq 90); do [[ "$(jobs_there)" == "$before" ]] && break; sleep 1; done
check "container gone" test "$(jobs_there)" = "$before"

echo "-- cgate and app gone: the watchdog stops the job (max 5 s + grace 10 s + 30 s)"
ON=p run --max 5s -- 'sleep 300' >"$T/9.out" 2>"$T/9.err" & P=$!
wait_running "$T/9.err"; note_volumes "$WS"
kill -9 "$(pgrep -P $P -x cgate || echo $P)" "$HOST_PID"; wait $P 2>/dev/null; HOST_PID=""; rm -f "$SOCK"
start=$(date +%s) took=never
running() { remote "docker ps --filter label=cgate.workspace=$WS --format '{{.Names}}' | grep -v svc" | wc -l | tr -d ' '; }
check "still running without the Mac" test "$(running)" = 1
for _ in $(seq 75); do [[ "$(running)" == 0 ]] && { took=$(( $(date +%s) - start )); break; }; sleep 2; done
check "stopped by the watchdog (after ${took}s)" test "$took" != never
start_host --slots 1 --grace 10
cp "$T/config" .cgate.json
run --max 1m -- 'echo again' >"$T/10.out" 2>"$T/10.err"; rc=$?
check "next run removes the leftovers and works (got $rc)" test "$rc $(jobs_there)" = "0 $before"
echo "-- worker refuses"
sed -i '' 's/"value":0.5/"value":9999/' "$COMPUTEMANAGER_SUPPORT_DIR/offload.json"
run_once --max 1m -- true 2>"$T/11.err"; rc=$?
check "too little RAM: 80 (got $rc): $(cut -c1-70 "$T/11.err")" test $rc -eq 80

echo "-- the abandoned run: service removed 5 min after the watchdog stopped the job"
aux2() { remote "docker ps -aq --filter label=cgate.workspace=$WS2 --filter label=cgate.role=aux; docker network ls -q --filter label=cgate.workspace=$WS2" | wc -l | tr -d ' '; }
while [[ "$(aux2)" != 0 && $(( $(date +%s) - ABANDONED )) -lt 600 ]]; do sleep 5; done
check "service and network gone (after $(( $(date +%s) - ABANDONED ))s)" test "$(aux2)" = 0
check "its result was kept" test "$(remote "docker ps -aq --filter label=cgate.workspace=$WS2 | wc -l" | tr -d ' ')" = 1
sed -i '' 's/"value":9999/"value":0.5/' "$COMPUTEMANAGER_SUPPORT_DIR/offload.json"
(cd "$REPO2" && ON=p run --max 1m -- true) 2>"$T/12.err"; rc=$?
check "its next run removes the rest (got $rc)" test "$rc $(remote "docker ps -aq --filter label=cgate.workspace=$WS2 | wc -l" | tr -d ' ')" = "0 0"
n=$(sort -u "$T/volumes" | wc -l | tr -d ' ')
left=$(remote "for v in $(sort -u "$T/volumes" | xargs); do docker volume inspect -f '{{.Name}}' \$v 2>/dev/null; done; true")
check "all $n anonymous volumes gone: drop, kill, dead cgate, dead app, watchdog ($left)" bash -c "[[ $n -ge 5 && -z '$left' ]]"
for _ in $(seq 10); do w=$(remote "pgrep -fc '[c]gate-watchdog .*/$R/'"); [[ "$w" == 0 ]] && break; sleep 1; done
check "no watchdog left" test "$w" = 0

echo "-- cleanup: five workspaces, then low disk (only below ~/$R)"
stop_host; start_host --slots 1 --grace 10  # its own cleanup comes 5 min after the start, not in between
F=cme2e-fake-0000000
there() { remote "cd $R/offload && ls -d -- *-*" | sort | xargs; }
sorted() { printf '%s\n' "$@" | sort | xargs; }
remote "cd $R/offload && for i in 1 2 3 4 5 6; do mkdir -p $F\$i/src && printf 'cgate-workspace\nx\ny\n' >$F\$i/.cgate-workspace && touch -d \"\$i hours ago\" $F\$i/.cgate-workspace; done; echo job \$((\$(date +%s) + 3600)) >${F}6/active"
check "eight there" test "$(there)" = "$(sorted "$WS" "$WS2" ${F}1 ${F}2 ${F}3 ${F}4 ${F}5 ${F}6)"
run --max 1m -- true 2>"$T/13.err"; rc=$?
check "five left, the oldest is in use and stays (got $rc): $(there)" test "$rc $(there)" = "0 $(sorted "$WS" "$WS2" ${F}1 ${F}2 ${F}6)"
sed -i '' 's/"value":8}/"value":99999}/' "$COMPUTEMANAGER_SUPPORT_DIR/offload.json"
check "disk rule is set to 99999 GB" test "$(grep -c '"value":99999}' "$COMPUTEMANAGER_SUPPORT_DIR/offload.json")" = 2
run_once --max 1m -- true 2>"$T/14.err"; rc=$?
check "low disk: 80 (got $rc): $(cut -c1-90 "$T/14.err" | tail -1)" bash -c "[[ $rc -eq 80 ]] && grep -q 'disk free, needs 99999 GB' '$T/14.err'"
check "idle ones removed, its own and the one in use stay: $(there)" test "$(there)" = "$(sorted "$WS" ${F}6)"

clean_worker
finish
