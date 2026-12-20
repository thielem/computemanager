#!/usr/bin/env bash
# Scenario C (opt-in): offload to a real worker. Takes ~3 min, needs SSH access and Docker there.
#   E2E_WORKER=ubuntu1 scripts/e2e/offload.sh
# Headless gate host on its own socket, own offload.json, throw-away repository. On the worker it
# touches only ~/offload/cme2e-* and containers/images with the cgate label; jobs are tiny.
[[ -n "${E2E_WORKER:-}" ]] || { echo "set E2E_WORKER=<ssh host>"; exit 64; }
source "$(dirname "$0")/lib.sh"
build || exit 1
T=$E2E_TMP W=$E2E_WORKER
REPO="$(cd "$T" && pwd -P)/cme2e"
export COMPUTEMANAGER_SUPPORT_DIR="$T/support" COMPUTEMANAGER_ARTIFACTS_DIR="$T/artifacts"
mkdir -p "$COMPUTEMANAGER_SUPPORT_DIR" "$REPO/sub dir"
cat >"$COMPUTEMANAGER_SUPPORT_DIR/offload.json" <<J
{"workers":[{"name":"w","sshHost":"$W","cpus":1,"memoryGB":0.25,"availability":{"ramGB":{"on":true,"value":0.5}}}]}
J
git -C "$REPO" init -q
printf 'FROM busybox:1.36\n' >"$REPO/Dockerfile.ci"
cat >"$REPO/.cgate.json" <<'J'
{"dockerfile":"Dockerfile.ci","env":{"GREETING":"it's $HOME"},"artifacts":["nope","out"],
 "setup":[{"run":"echo setup >> ran","inputs":["lock"]}],"caches":{"c":"/cache"}}
J
echo 1 >"$REPO/lock"; echo data >"$REPO/sub dir/ü 'x'.txt"; printf '.env*\n*.key\n' >"$REPO/.gitignore"
echo "SECRET=s3cret" >"$REPO/.env"; echo no >"$REPO/a.key"
cd "$REPO" || exit 1

remote() { ssh -T -o BatchMode=yes "$W" "$@"; }
# Containers and networks of our workspace.
jobs_there() { remote "docker ps -aq --filter label=cgate.workspace=$WS; docker network ls -q --filter label=cgate.workspace=$WS" | wc -l | tr -d ' '; }
run() { iso cgate run --on w --session e2e "$@"; }
wait_running() { for _ in $(seq 150); do has "$1" 'cgate: running on w' && return 0; sleep 0.2; done; return 1; }
WS="cme2e-$(printf %s "$REPO" | shasum -a 256 | cut -c1-8)"
before=$(jobs_there)
start_host --slots 1 --grace 10

echo "-- first run: output, exit code, sync"
run --max 2m -- 'cat "sub dir/"*; ls -A; stat -c "%a %u" .env; echo "$GREETING"; id -u; pwd; echo err >&2; mkdir -p out; echo art > out/f; echo c > /cache/f; exit 7' >"$T/1.out" 2>"$T/1.err"; rc=$?
check "exit code 7 (got $rc)" test $rc -eq 7
check "file with odd name arrived" has "$T/1.out" '^data$'
check "ignored file stays here, env file is copied" bash -c "grep -qx .env '$T/1.out' && ! grep -q a.key '$T/1.out'"
check "env file mode 600: $(grep ^600 "$T/1.out")" has "$T/1.out" '^600 [1-9]'
check "plain env value unchanged" grep -qxF "it's \$HOME" "$T/1.out"
check "not root, same path" bash -c "! grep -qx 0 '$T/1.out' && grep -qxF '$REPO' '$T/1.out'"
check "stderr separate" bash -c "grep -qx err '$T/1.err' && ! grep -qx err '$T/1.out'"
check "artifact fetched, worktree untouched" bash -c "[[ \$(cat '$T'/artifacts/*/out/f) == art && ! -e '$REPO/out' ]]"
check "missing artifact is reported" has "$T/1.err" "some were missing"
check "nothing left but the workspace" test "$(jobs_there)" = "$before"
check "modes of root and workspace" test "$(remote "stat -c %a offload offload/$WS" | xargs)" = "700 700"
check "no secret in output or host log" bash -c "! grep -rq s3cret '$T/1.out' '$T/1.err' '$HOSTLOG'"

echo "-- second run: deletion, setup only once, cache"
rm "$REPO/sub dir/ü 'x'.txt"
run --max 2m -- 'ls -A; cat ran /cache/f' >"$T/2.out" 2>"$T/2.err"; rc=$?
check "exit 0 (got $rc)" test $rc -eq 0
check "deleted file is gone there" bash -c "! grep -q 'sub dir' '$T/2.out'"
check "setup ran once, cache kept" test "$(grep -cx setup "$T/2.out") $(grep -cx c "$T/2.out")" = "1 1"
start=$(date +%s); run --max 2m -- true 2>"$T/2b.err"; echo "  (repeated run of 'true': $(( $(date +%s) - start ))s)"

echo "-- connection drop"
run --max 2m -- 'i=0; while [ $i -lt 100 ]; do i=$((i+1)); echo "line $i"; echo "e $i" >&2; sleep 0.1; done; exit 5' >"$T/3.out" 2>"$T/3.err" &
P=$!
wait_running "$T/3.err"
for _ in 1 2 3; do sleep 2; pkill -9 -P "$(pgrep -P $P -x cgate || echo $P)" ssh && echo "  (ssh killed)"; done
wait $P; rc=$?
check "exit 5 after reconnects (got $rc)" test $rc -eq 5
check "every stdout line once, in order" diff -q "$T/3.out" <(seq -f 'line %g' 100)
check "every stderr line once, in order" diff -q <(grep '^e ' "$T/3.err") <(seq -f 'e %g' 100)

echo "-- kill, one job per worktree, local slots"
run --max 5m -- 'sleep 300' >"$T/4.out" 2>"$T/4.err" & P=$!
wait_running "$T/4.err"
run --max 1m -- true 2>"$T/4b.err"; rc=$?
check "second job of the worktree: 80 (got $rc)" bash -c "[[ $rc -eq 80 ]] && grep -q 'did not run' '$T/4b.err'"
iso cgate run --session e2e --max 1m -- 'exit 4'; rc=$?
check "local slot is free meanwhile (got $rc)" test $rc -eq 4
ctl killJob "$(lease_field e2e jobId)" >/dev/null
start=$(date +%s); wait $P; rc=$?
check "killed: 78 (got $rc, $(( $(date +%s) - start ))s)" test $rc -eq 78
check "container gone" test "$(jobs_there)" = "$before"

echo "-- Ctrl-C"
run --max 5m -- 'sleep 300' >"$T/5.out" 2>"$T/5.err" & P=$!
wait_running "$T/5.err"
kill -TERM "$(pgrep -P $P -x cgate || echo $P)"; wait $P; rc=$?
check "SIGTERM: 143, container gone (got $rc)" test "$rc $(jobs_there)" = "143 $before"

echo "-- walltime, out of memory"
run --max 5s -- 'sleep 300' >"$T/6.out" 2>"$T/6.err"; rc=$?
check "walltime: 77 (got $rc)" bash -c "[[ $rc -eq 77 ]] && grep -q 'max runtime (5s) of' '$T/6.err'"
run --max 1m -- 'tail /dev/zero' >"$T/7.out" 2>"$T/7.err"; rc=$?
check "out of memory: 137 + message (got $rc)" bash -c "[[ $rc -eq 137 ]] && grep -q 'out of memory' '$T/7.err'"

echo "-- cgate killed: the app stops the container"
run --max 5m -- 'sleep 300' >"$T/8.out" 2>"$T/8.err" & P=$!
wait_running "$T/8.err"
kill -9 "$(pgrep -P $P -x cgate || echo $P)"; wait $P 2>/dev/null
for _ in $(seq 30); do [[ "$(jobs_there)" == "$before" ]] && break; sleep 1; done
check "container gone" test "$(jobs_there)" = "$before"

echo "-- cgate and app gone: the watchdog stops the job (max 5 s + grace 10 s + 30 s)"
run --max 5s -- 'sleep 300' >"$T/9.out" 2>"$T/9.err" & P=$!
wait_running "$T/9.err"
kill -9 "$(pgrep -P $P -x cgate || echo $P)" "$HOST_PID"; wait $P 2>/dev/null; HOST_PID=""; rm -f "$SOCK"
start=$(date +%s) took=never
running() { remote 'docker ps -q --filter label=cgate=1 --filter label=cgate.workspace='"$WS" | wc -l | tr -d ' '; }
check "still running without the Mac" test "$(running)" = 1
for _ in $(seq 45); do [[ "$(running)" == 0 ]] && { took=$(( $(date +%s) - start )); break; }; sleep 2; done
check "stopped by the watchdog (after ${took}s)" test "$took" != never
start_host --slots 1 --grace 10
run --max 1m -- 'echo again' >"$T/10.out" 2>"$T/10.err"; rc=$?
check "next run removes the leftovers and works (got $rc)" test "$rc $(jobs_there)" = "0 $before"
sleep 3
check "no watchdog left" test "$(remote 'pgrep -fc "[c]gate-watchdog"')" = 0

echo "-- worker refuses"
sed -i '' 's/"value":0.5/"value":9999/' "$COMPUTEMANAGER_SUPPORT_DIR/offload.json"
run --max 1m -- true 2>"$T/11.err"; rc=$?
check "too little RAM: 80 (got $rc): $(cut -c1-70 "$T/11.err")" test $rc -eq 80

CACHE="cme2e-$(printf %s "$REPO/.git" | shasum -a 256 | cut -c1-8)"
[[ "$WS $CACHE" =~ ^cme2e-[0-9a-f]{8}\ cme2e-[0-9a-f]{8}$ ]] && remote "rm -rf -- \"\${HOME:?}/offload/$WS\" \"\${HOME:?}/offload/.cache/$CACHE\"; docker images -q --filter label=cgate=1 --filter 'reference=cgate:cme2e-*' | sort -u | xargs -r docker rmi -f >/dev/null"
finish
