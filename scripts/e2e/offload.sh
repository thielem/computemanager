#!/usr/bin/env bash
# Scenario C (opt-in): offload to a real worker. Takes ~8 min, needs SSH access and Docker there.
#   E2E_WORKER=ubuntu1 scripts/e2e/offload.sh
# Headless gate host on its own socket, own offload.json, throw-away repository. On the worker it
# touches only ~/offload/cme2e-* and containers/images with the cgate label; jobs are tiny.
[[ -n "${E2E_WORKER:-}" ]] || { echo "set E2E_WORKER=<ssh host>"; exit 64; }
source "$(dirname "$0")/lib.sh"
build || exit 1
T=$E2E_TMP W=$E2E_WORKER
REPO="$(cd "$T" && pwd -P)/cme2e"
export COMPUTEMANAGER_SUPPORT_DIR="$T/support" COMPUTEMANAGER_ARTIFACTS_DIR="$T/artifacts"
mkdir -p "$COMPUTEMANAGER_SUPPORT_DIR" "$REPO/sub dir" "$REPO/empty/dir"
cat >"$COMPUTEMANAGER_SUPPORT_DIR/offload.json" <<J
{"workers":[{"name":"w","sshHost":"$W","cpus":1,"memoryGB":0.25,"availability":{"ramGB":{"on":true,"value":0.5}}},
 {"name":"p","sshHost":"$W","cpus":1.5,"memoryGB":0.5,"availability":{"ramGB":{"on":true,"value":0.5}}}]}
J
# Breaks one connection when $T/drop holds a text that is in the script being sent:
# `lost <text>` = the script runs, its answer is lost; `kill <text>` = ssh is killed after 3 s.
cat >"$T/ssh" <<J
#!/bin/bash
for last; do :; done
case "\$last" in "bash --norc"*) ;; *) exec /usr/bin/ssh "\$@";; esac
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
WS="cme2e-$(printf %s "$REPO" | shasum -a 256 | cut -c1-8)"
before=$(jobs_there)
start_host --slots 1 --grace 10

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
check "modes of root and workspace" test "$(remote "stat -c %a offload offload/$WS" | xargs)" = "700 700"
check "no secret in output or host log" bash -c "! grep -rq s3cret '$T/1.out' '$T/1.err' '$HOSTLOG'"

echo "-- in the background, own app and worktree: cgate and app die, nobody comes back (checked at the end)"
REPO2="$(dirname "$REPO")/second/cme2e"; mkdir -p "$(dirname "$REPO2")"; cp -R "$REPO" "$REPO2"
echo "{$PG}" >"$REPO2/.cgate.json"
WS2="cme2e-$(printf %s "$REPO2" | shasum -a 256 | cut -c1-8)"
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
check "nothing in the workspace belongs to root" test -z "$(remote "find offload/$WS -user 0")"

echo "-- connection lost while preparing and while starting"
cp .cgate.json "$T/config"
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
for _ in $(seq 10); do w=$(remote 'pgrep -fc "[c]gate-watchdog"'); [[ "$w" == 0 ]] && break; sleep 1; done
check "no watchdog left" test "$w" = 0

CACHE="cme2e-$(printf %s "$REPO/.git" | shasum -a 256 | cut -c1-8)"
[[ "$WS $WS2 $CACHE" =~ ^cme2e-[0-9a-f]{8}\ cme2e-[0-9a-f]{8}\ cme2e-[0-9a-f]{8}$ ]] && remote "rm -rf -- \"\${HOME:?}/offload/$WS\" \"\${HOME:?}/offload/$WS2\" \"\${HOME:?}/offload/.cache/$CACHE\"; docker images -q --filter label=cgate=1 --filter 'reference=cgate:cme2e-*' | sort -u | xargs -r docker rmi -f >/dev/null"
finish
