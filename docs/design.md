# Compute Manager — Design

## 1. Context

| Item | Value |
|---|---|
| Product | macOS menu bar app: fan modes + compute gate for AI agents |
| Hardware | Apple Silicon; tested on an M2 Pro MacBook Pro |
| Users | Single user, local only. Draft: the same user's own workers on the LAN, reached over SSH (§12) |
| Agents in scope | Claude Code only (for now) |
| Core use case | User needs the machine (e.g. video call) → flip gate off, fans to Auto |
| Distribution | Local build, ad-hoc signed (`codesign -s -`), no notarization |

### Terms

| Term | Meaning |
|---|---|
| Gate | Global on/off switch + N concurrent slots for heavy agent runs |
| Slot | One permit for a concurrently running heavy run (default N=2) |
| Heavy run | Command executed via `cgate run` (agent wraps it; hook denies heavy unwrapped commands with a copyable suggestion) |
| Lease | Registry record of a heavy run holding a slot |
| Walltime / max | Declared max runtime of a run; exceeded → soft stop, +60 s → hard stop |
| Ticket | FIFO reservation for a rejected session: `{id, position, eta}` |
| Stop notice | Message delivered to an agent session (soft/hard stop, walltime, slot ready) |
| No more / Soft / Hard | Gate-off levels: slots := 0 / + ask agents to stop / + kill jobs |
| fand | Root LaunchDaemon that talks to the SMC |
| cgate | CLI used by hooks and agents to talk to the gate |
| SMC | System Management Controller (fan/temperature keys) |
| Main machine / worker | Draft (§12): the Mac that runs the app / another machine that only executes jobs sent to it |
| Offer | Draft (§12): one-time hook deny asking the agent whether a heavy run should go to a worker |

## 2. Requirements

Priority: M = must, S = should, C = could.

### FAN

| ID | Requirement | Pri |
|---|---|---|
| FAN-1 | Modes: Auto (Apple default), Performance (custom curve), Max (all fans max RPM) | M |
| FAN-2 | Performance curve: hottest P-core temp; ≤55 °C → min RPM, linear to max RPM at 85 °C; 3 °C hysteresis; 2 s tick | M |
| FAN-3 | Performance: `thermalState ≥ .serious` → force max RPM | M |
| FAN-4 | SAFETY: fans revert to Auto (`F*Md=0`; `Ftst=0` only if the key exists) on app quit, crash, or disconnect | M |
| FAN-5 | SAFETY: app heartbeat every 2 s; fand reverts to Auto after 10 s without heartbeat | M |
| FAN-6 | SAFETY: fand reverts to Auto on start and on SIGTERM; after reboot = Auto | M |
| FAN-7 | Re-apply manual mode after sleep/wake (SMC resets) | M |
| FAN-8 | Report per-fan actual/min/max RPM and key temps to app | M |
| FAN-9 | fand accepts requests only from console user's UID (peer creds) | M |
| FAN-10 | Curve parameters editable in settings | C |

### GATE

| ID | Requirement | Pri |
|---|---|---|
| GATE-1 | Global on/off + N slots (default 2) | M |
| GATE-2 | No blocking queue: no free slot → immediate busy response with queue position + ETA of next free slot | M |
| GATE-3 | ETA = min over running leases of `started_at + max_runtime` | M |
| GATE-4 | Every run has max runtime; default 15 min (configurable), hard cap 60 min | M |
| GATE-5 | Walltime exceeded → soft stop for that job (notice to its agent); +60 s grace → hard stop (kill); cgate prints `killed: exceeded declared max runtime` | M |
| GATE-6 | Lease held for process lifetime, released on exit; app reaps leases with dead pid | M |
| GATE-7 | Gate off with running jobs → user picks No more / Soft stop / Hard stop | M |
| GATE-8 | No more: slots := 0; running jobs finish; new runs denied with "Compute gate off — continue without heavy runs or stop and report" | M |
| GATE-9 | Soft stop: No more + stop notice to all agents with running jobs; NO signal to processes | M |
| GATE-10 | Hard stop: No more + notice + SIGTERM process group, SIGKILL after 5 s | M |
| GATE-11 | App not running → cgate allows everything, appends to fallback log | M |
| GATE-12 | FIFO tickets: rejected session gets `{id, position, eta}`; freed slot reserved 2 min for oldest ticket; unclaimed → expires, next ticket | M |
| GATE-13 | Gate logic hosted in user-level app, never in root daemon | M |

### AGENT

| ID | Requirement | Pri |
|---|---|---|
| AGENT-1 | `cgate run [--max <dur>] [--session <id>] [--ticket <id>] -- <cmd>` | M |
| AGENT-1a | `cgate wait --ticket <id>`: blocks until slot reserved for ticket (exit 0, "slot ready, held until HH:MM — claim with `cgate run --ticket <id>`") or ticket expires (exit 79) | M |
| AGENT-1b | Busy message tells agent to run `cgate wait --ticket <id>` in background; Claude Code's background-task completion re-invokes the agent | M |
| AGENT-2 | PreToolUse Bash hook never rewrites and never answers allow: a heavy unwrapped command is denied with a copyable `cgate run --max <est> -- '<cmd>'` suggestion; app unreachable → hook silent; busy/off are reported by `cgate run` itself | M |
| AGENT-3 | Already-wrapped commands pass through unchanged. Draft exception: a `cgate run` without `--on`, `--local` or `--ticket` can be denied once with an offer (OFF-20) | M |
| AGENT-4 | Auto pattern list (editable): pytest, xcodebuild, swift build/test, check.sh, pnpm/npm build/test, vitest, playwright, cargo build/test, docker build, make | M |
| AGENT-5 | PreToolUse `"*"` hook: pending notice for session (stop, walltime, "slot ready (ticket X, held until HH:MM)") → deny once with notice text | M |
| AGENT-5a | Skill tells agents to run heavy work in background (`run_in_background: true` + `cgate run ...`) so they keep making tool calls and see notices | M |
| AGENT-6 | Session id: from hook stdin `session_id`; explicit runs fall back to parent-pid lookup, else `unknown` | M |
| AGENT-7 | Hook latency ~ms; app unreachable → fail-open | M |
| AGENT-8 | Claude Code plugin (user scope): hooks.json + skill `compute-gate` + cgate on PATH | M |
| AGENT-9 | `cgate status` (gate state, slots, running jobs, ETA) | S |
| AGENT-10 | Secondary notice channel via Claude Code messaging socket (see hardware findings) | C |
| AGENT-11 | Optional CLAUDE.md snippet explaining etiquette | S |

### UI

| ID | Requirement | Pri |
|---|---|---|
| UI-1 | Menu bar icon reflects gate on/off + fan mode | M |
| UI-2 | Fan mode picker with temps + RPM | M |
| UI-3 | Gate toggle + slots stepper | M |
| UI-4 | Running jobs: project, command, session short id, elapsed / max, per-job kill | M |
| UI-5 | Off-with-running-jobs prompt: No more / Soft stop / Hard stop | M |
| UI-6 | Settings: pattern list, default/max runtime | M |
| UI-7 | Launch at login (`SMAppService.mainApp`) | M |
| UI-8 | Minimal text, native, compact | M |
| UI-9 | "Meeting" preset, one click: gate No more + fans Auto | M |
| UI-10 | Banner when fand not installed/unreachable | S |

### INST

| ID | Requirement | Pri |
|---|---|---|
| INST-1 | `sudo ./install.sh`: install fand binary + LaunchDaemon plist in `/Library/LaunchDaemons`, load it | M |
| INST-2 | `uninstall.sh`: unload, remove daemon/plist/socket, fans → Auto | M |
| INST-3 | Bundle script builds `.app` from SwiftPM, ad-hoc signs | M |
| INST-4 | Plugin install via `claude plugin install`; cgate symlinked into PATH | M |
| INST-5 | `scripts/check.sh`: swift build + swift test (+ swiftformat/lint if cheap) | M |

## 3. Architecture

```
                    ┌──────────────────────────── user session ───────────────────────────┐
 Claude Code ──hook──▶ cgate hook ──┐                                                    │
 Claude Code ──Bash──▶ cgate run ───┤  gate.sock (~/Library/Application Support/         │
                                    │  ComputeManager/gate.sock, 0600)                   │
                                    ▼                                                    │
                       ┌────────────────────────────┐                                    │
                       │ ComputeManager.app (user)  │  MenuBarExtra UI                   │
                       │  ├─ GateCore (lib)         │  leases, slots, ETA, notices       │
                       │  └─ FanClient              │  heartbeat 2 s                     │
                       └─────────────┬──────────────┘                                    │
                                     │ /var/run/computemanager/fand.sock                  │
 ────────────────────────────────────┼─── root ──────────────────────────────────────────┘
                                     ▼
                       ┌────────────────────────────┐
                       │ fand (LaunchDaemon, root)  │  curve loop, watchdog → Auto
                       └─────────────┬──────────────┘
                                     ▼ IOKit AppleSMC (selector 2)
                                    SMC
```

| Component | Job | Can read | Cannot read |
|---|---|---|---|
| fand (root) | SMC read/write, curve loop, heartbeat watchdog, revert to Auto | SMC keys, thermal state, peer UID of socket client | Gate state, jobs, commands, user files |
| ComputeManager.app (user) | UI, hosts GateCore, fan client, heartbeat, settings | Gate/lease state, fand status, own settings | SMC directly, other users' data |
| GateCore (lib in app) | Slots, leases, ETA, tickets, stop notices, reaping, gate socket server | Lease records, pids (liveness) | SMC |
| cgate (user CLI) | `run`, `hook`, `status`; walltime enforcement; process-group kill | Hook stdin JSON, env, gate socket | fand socket |
| Plugin | hooks.json, skill, PATH install | — | — |
| Shared (lib) | IPC types, codecs, exit codes, durations | — | — |

## 4. IPC contracts (overview)

Transport: Unix domain sockets, newline-delimited JSON, one request → one response (plus `subscribe` streams). Every message has `v` (protocol version) and `op`.

### fand.sock (`/var/run/computemanager/fand.sock`, owner root, mode 0660 group-restricted or 0666 + UID check)

| op | Request | Response |
|---|---|---|
| `status` | — | fans[], temps, mode, thermalState |
| `setMode` | `mode: auto\|performance\|max` | ok / error |
| `heartbeat` | — | ok (resets 10 s watchdog) |
| `subscribe` | — | stream of `status` every 2 s |

Auth: `getpeereid` / `LOCAL_PEERCRED` UID == console user UID (`SCDynamicStoreCopyConsoleUser`), else reject.

### gate.sock (user, mode 0600)

| op | Caller | Purpose |
|---|---|---|
| `acquire` | cgate run | Request slot (optional `ticket`); returns `granted` + job_id, `busy` (ticket id, position, eta), or `off` (message) |
| `release` | cgate run | Free slot on exit (`exitCode`, `reason`) |
| `heartbeat` | cgate run | Keep lease alive; response may carry `kill: true` (hard stop, walltime +60 s, UI kill) |
| `wait` | cgate wait | Long-poll until ticket's slot reserved (`ready`, held_until) or `expired` |
| `hookCheck` | cgate hook | Pending notice for session? → deny text or none |
| `status` | cgate status, UI | Gate state + leases |
| `setGate` | UI | on/off + stop choice, slots |

### cgate exit codes + output

| Code | Meaning | Output (stderr, one line) |
|---|---|---|
| child's | Run completed | — |
| 75 | Busy (no slot) | `compute busy: ticket <id>, position <n>, next slot ~<eta>. Run in background: cgate wait --ticket <id>; do other work meanwhile` |
| 76 | Gate off | `Compute gate off — continue without heavy runs or stop and report` |
| 77 | Walltime kill | `killed: exceeded declared max runtime (<max>)` |
| 78 | Killed by user (hard stop / UI kill) | `killed by user: hard stop` |
| 79 | Ticket expired (`wait`/`run --ticket`) | `ticket <id> expired; retry cgate run` |
| 80 | Draft (§12): worker unavailable, command not started | `worker <name> unavailable: <reason>; nothing ran. Use --local or retry` |
| 81 | Draft (§12): contact lost, result unknown | `worker <name> lost: result unknown; the job is stopped there by <HH:MM> at the latest` |
| 0 (`wait`) | Slot ready | `slot ready (ticket <id>, held until HH:MM): cgate run --ticket <id> --max ... -- <cmd>` |
| 64 | Usage error | usage |

Hook mode: heavy unwrapped Bash → `permissionDecision: deny` with the `cgate run` suggestion; pending notice → deny once with notice text; never `allow`, never `updatedInput`; app unreachable → no output, exit 0 (fail-open).

## 5. Data model

### Lease (job) record

| Field | Type | Notes |
|---|---|---|
| job_id | UUID | |
| session_id | String | `unknown` if absent |
| cwd | String | project = last path component |
| command | String | |
| pid / pgid | Int32 | pgid = cgate's child group |
| started_at | Date | |
| max_runtime | Duration | ≤ 60 min |
| auto_wrapped | Bool | unused (hook no longer wraps); kept for protocol compat |
| messaging_socket | String? | from env if present |
| state | running / stopRequested / killing / done | stopRequested = soft stop or walltime |
| stop_requested_at | Date? | walltime: kill at +60 s |

### Gate state

| Field | Type |
|---|---|
| slots | Int (default 2) |
| level | GateLevel (on/noMore/softStop/hardStop); not on ⇒ effective slots 0 |
| leases | [Lease] |
| tickets | FIFO [{id, session_id, issued_at}] (position/eta derived) |
| held | [{ticket_id, until}] (one hold per free slot) |
| pending_notices | [session_id: text] |
| settings | patterns[], default_max (15 m), hard_cap (60 m), niceness (nil = off; 0–19, sent in `granted`, cgate execs the child via `nice -n`) |

Persisted: settings + level/slots in `gate.json` (GateStore). Draft: offload settings separately in `offload.json` (§12.7). Leases in memory; cgate re-registers on app restart via heartbeat failure → `acquire` retry (no kill).

### Fan state (fand)

| Field | Type |
|---|---|
| mode | auto / performance / max |
| fans | [{id, actual, min, max, target, manual}] |
| temps | {pcore_max, ecore_max, gpu_max} °C |
| thermal_state | nominal / fair / serious / critical |
| last_heartbeat | Date |
| curve | {t_low 55, t_high 85, hyst 3, tick 2 s} |

## 6. Key flows

| Flow | Steps |
|---|---|
| Heavy command | Hook reads stdin → pattern match → not already `cgate` → deny with `cgate run --max <est> -- '<cmd>'` suggestion → agent re-issues wrapped (background). |
| Fan safety | Fans always revert to Auto on app quit/crash/disconnect/10 s no heartbeat |
| Run granted | cgate `acquire` → granted → spawn child in new pgid → heartbeat 2 s → exit → `release` → exit with child code |
| Run busy | `acquire` → busy → ticket issued → print ticket, position, ETA, `cgate wait` hint → exit 75 |
| Ticket due | Slot frees → each free slot is held 2 min for the next queued ticket → `cgate wait` exits 0 (background task completes → agent re-invoked) + "slot ready" notice for `"*"` hook → agent `cgate run --ticket <id>`; unclaimed → expire, next ticket |
| Walltime | At max → notice to job's session ("exceeded max runtime, stop it") → +60 s → SIGTERM pg, +5 s SIGKILL → exit 77 |
| Gate off: No more | slots := 0; running continue; new `acquire` → off (76) |
| Gate off: Soft | No more + stop notice queued per session with running jobs; no signals |
| Gate off: Hard | No more + notice; SIGTERM pg, SIGKILL after 5 s → exit 78 |
| Meeting preset | Gate No more + fand `setMode auto` |
| Notice delivery | Next tool call → `"*"` hook `hookCheck` → deny once with notice text → notice cleared. Caveat: agent sees it only between tool calls; a foreground `cgate run` blocks it until exit → skill mandates background runs |
| App down | cgate connect fails → allow, append to `~/Library/Logs/ComputeManager/cgate-fallback.log` |
| Fan mode set | UI → `setMode` → fand: (`Ftst=1` if key exists), `F*Md=1` (ui8), `F*Tg` (flt) per tick |
| Fan safety | No heartbeat 10 s / SIGTERM / start / app quit → `F*Md=0` (+ `Ftst=0` if key exists) |
| Wake | fand observes wake → re-apply current mode |

## 7. Tech stack

| Choice | Reason |
|---|---|
| Swift 6, SwiftPM only | One language, no Xcode project churn, CLI-buildable |
| SwiftUI `MenuBarExtra` | Native, minimal code |
| IOKit AppleSMC (selector 2) | Only path to fan control; refs: agoodkind/macos-smc-fan, exelban/stats SMC.swift, 2dubu/macfanctl |
| Temps: SMC `Tp*`/`Te*`/`Tg*` (Stats M2 list) or IOHIDEventSystem PMU tdie | Proven on Apple Silicon |
| `ProcessInfo.thermalState` | Extra throttle signal |
| LaunchDaemon (root) | SMC writes need root; minimal surface |
| Unix sockets + NDJSON | Simple, peer creds, no deps, debuggable with `nc -U` |
| `SMAppService.mainApp` | Launch at login |
| Bundle script + `codesign -s -` | No notarization needed for local use |
| swift-testing / XCTest | Built-in |
| Python (if ever) | uv only |

## 8. Repo layout

```
Package.swift
Sources/
  Shared/            IPC types, codecs, exit codes, durations
  GateCore/          state machine, leases, ETA, tickets, socket server
  ComputeManager/    SwiftUI MenuBarExtra app
  fand/              SMC, curve, watchdog, socket server
  cgate/             run / hook / status
Tests/
  SharedTests/  GateCoreTests/  fandTests/  cgateTests/  ComputeManagerTests/
Resources/          Info.plist, AppIcon.icns
.claude-plugin/marketplace.json
plugin/compute-gate/
  .claude-plugin/plugin.json
  hooks/hooks.json
  skills/compute-gate/SKILL.md
packaging/launchd/   com.moritzthiele.cgate.fand.plist
scripts/
  check.sh  swiftw  build-lock.sh  bundle.sh
  install.sh  uninstall.sh  install-cgate.sh
docs/                design.md, CONTRIBUTING.md, RELEASING.md, claude-md-snippet.md
```

## 9. Security

| Measure | Detail |
|---|---|
| Least privilege | Only fand is root; gate logic is user-level |
| Narrow root API | fand ops: status/setMode/heartbeat/subscribe; no raw SMC key writes over IPC |
| Peer auth | `getpeereid`/`LOCAL_PEERCRED` UID == console user; reject otherwise |
| Socket perms | fand.sock in `/var/run/computemanager/` (root-owned dir 0755, socket restrictive); gate.sock 0600 in user dir |
| Fail-safe fans | Watchdog 10 s, revert on start/SIGTERM/quit; reboot = Auto |
| SMC key allowlist | fand writes only `F{n}Md`, `F{n}Tg`, and `Ftst` only if present |
| Target clamp | `F{n}Tg` clamped to `[F{n}Mn, F{n}Mx]` |
| Input validation | Max line length, schema-checked JSON, version field |
| Fail-open gate | Gate never blocks the user's own work when app is down |
| Process kills | Only pgids of cgate-spawned children, only on hard stop / walltime+60 s / UI kill. Draft: on workers only containers labelled with a cgate job id |
| Workers (draft) | See §12.9 |
| Install | Root files owned root:wheel, 0755/0644; uninstall removes all |

## 10. Hardware findings (M2 Pro MacBook Pro, macOS 27)

| Topic | Finding |
|---|---|
| `Ftst` | Key does not exist on this SMC. fand treats it as optional: write/restore only if present |
| Manual mode | `F{n}Md=1` (ui8), then `F{n}Tg` (flt) works directly; 4'300 → 6'500 RPM in ~2 s |
| Restore | `F{n}Md=0` returns fans to Apple control |
| Fans | 2 fans; `F{n}Mn` 2317, `F{n}Mx` 6800 RPM |
| SMC struct | `SMCParamStruct` needs explicit padding to be 80 bytes. See `Sources/fand/AppleSMC.swift` |
| Messaging socket | `/tmp/cc-socks/<claude-pid>.sock` (= `$CLAUDE_CODE_MESSAGING_SOCKET`). NDJSON: first `{"type":"auth","token":"$CLAUDE_CODE_MESSAGING_TOKEN"}`, then `{"type":"user","message":{"role":"user","content":"..."}}`. Reaches idle sessions too → AGENT-10 viable |
| Process tree | Background Bash: `sleep` → `zsh` (own process-group leader) → `claude`. cgate still spawns its child in a new pgid and kills only that |

## 11. Open decisions

None open. Offload decisions: §12.12.

### Resolved

| # | Decision | Resolution |
|---|---|---|
| O6 | Fan writes don't work on macOS 27 | Fan control is a must; if writes fail on macOS 27 we dig deeper. No read-only fallback |
| O7 | Plugin name | `compute-gate` |

## 12. Offload to workers (M1 built, M2 and M3 planned)

Heavy runs can go to another machine when the Mac is busy. The gate notices, the agent decides, `cgate` does the transport.

### 12.1 Scope

| Item | Value |
|---|---|
| Topology | One main machine (the Mac running the app) + a list of workers. First worker: `ubuntu1` |
| Worker role | Executes jobs only. Never offloads, never initiates, knows nothing about the gate |
| On the worker | SSH, rsync, Docker, standard Linux tools. Nothing gets installed |
| Not in v1 | Equal machine groups, worker → Mac, jobs that need a Docker daemon (`docker build`, compose, testcontainers), git metadata or submodules on the worker, copying source changes back |

Measured on 2026-12-20:

| | Mac mini | ubuntu1 |
|---|---|---|
| CPU | 10 cores, arm64 | 8 cores, x86_64 |
| RAM | — | 7.6 GiB, 3.7 GiB available |
| Disk | — | 12.4 GiB free (87 % used) |
| Docker | colima, 6 CPUs | 29.8, cgroup v2 |

### 12.2 Requirements

| ID | Requirement | Pri |
|---|---|---|
| OFF-1 | Configurable list of workers: name, SSH host, on/off, slots, limits, availability rules | M |
| OFF-2 | Offload can be switched off as a whole; then behaviour is exactly as without §12 | M |
| OFF-3 | Worker leases never use local slots and don't count in local ticket ETAs | M |
| OFF-10 | Availability rules per worker, each editable and switchable; ALL enabled ones must pass (§12.3) | M |
| OFF-11 | Worker slots always apply. Unreachable worker or stale metrics = unavailable | M |
| OFF-12 | Offer rules, each editable and switchable. A rule holds one or more conditions: ALL conditions of a rule must be true, ANY enabled rule is enough (§12.3) | M |
| OFF-13 | CPU = measured utilisation averaged over 30 s, not load average | M |
| OFF-14 | The hook reads cached values only; it never opens an SSH connection | M |
| OFF-15 | Default offer rule: Mac CPU above 50 % AND worker CPU lower than Mac CPU. All other rules start switched off | M |
| OFF-20 | Offer via hook deny; the agent answers with `--on <worker>` or `--local` (§12.4) | M |
| OFF-21 | Never offer for the never-offload patterns or for local-only projects | M |
| OFF-22 | Never fall back to the Mac silently: worker unavailable → exit 80, the agent decides | M |
| OFF-23 | Gate off at any level, including "No more" and Meeting, also blocks new jobs on workers | M |
| OFF-30 | One-way sync into a cgate-owned directory per worktree, including ignored env files (§12.5) | M |
| OFF-31 | One run at a time per worktree and worker | M |
| OFF-32 | Clean up old workspaces, only ones cgate created | M |
| OFF-40 | Docker only, with CPU, RAM and process limits; no Docker socket in the container (§12.6) | M |
| OFF-41 | Output streams live; `cgate run` returns the container's exit code | M |
| OFF-42 | A run survives an SSH drop | M |
| OFF-43 | Soft stop, hard stop, per-job kill and walltime work as for local jobs; the worker enforces the time limit itself if the Mac disappears | M |
| OFF-50 | Per-project config: image, setup, caches, services, artifacts (§12.5) | M |
| OFF-51 | Saved per-project answer "not worthwhile" | M |
| OFF-52 | Artifacts are fetched only if configured, and never overwrite the worktree | S |
| OFF-60 | All rules and workers editable in Settings (§12.8) | M |
| OFF-61 | Menu: worker name on the job row, worker status | S |

### 12.3 Rules and metrics

Availability (per worker, all enabled rules must pass):

| Rule | Default | On | Note |
|---|---|---|---|
| CPU below | 70 % | yes | From M2 (needs metrics) |
| Free RAM at least | 1 GB | yes | `MemAvailable`; value for the M1 pilot. It may be below the job's 4 GB limit: if the worker runs short, the job (or something else there) can be killed for memory |
| Free disk at least | 8 GB | yes | Filesystems of `~/offload` and the Docker root. 10 GB would probably fail after the first image is built |
| Slots | 1 | always | |

Offer (all conditions of a rule must be true, any enabled rule is enough; the worker must also be available):

| Rule | Conditions | On |
|---|---|---|
| Mac busy, worker lower (default) | Mac CPU above 50 % AND worker CPU lower than Mac CPU | yes |
| Mac busy | Mac CPU above 50 % | no |
| Worker lower | Worker CPU lower than Mac CPU | no |
| No free local slot | Gate on and all slots leased or held, or tickets queued | no |

| Condition | Editable value |
|---|---|
| `macCpuAbove` | Percent, default 50 |
| `workerCpuLower` | Minimum difference in points, default 0 = strictly lower |
| `noFreeSlot` | — |

Users can switch, edit, add and delete rules, and combine conditions. A rule without conditions is invalid and never matches. Conditions about a worker are checked per worker.

With the defaults, a worker above 70 % CPU is never offered, even if the Mac is busier: the availability rule excludes it first.

Several available workers → offer the one with the lowest CPU.

| Metric | How |
|---|---|
| Mac CPU | App samples `host_statistics` (`HOST_CPU_LOAD_INFO`) ticks every 2 s; busy = everything except idle |
| Worker | App keeps one SSH session per enabled worker running a small shell loop: every 5 s `/proc/stat`, `MemAvailable`, `df`. The loop ends when the connection closes |
| Worker CPU | busy = total − idle − iowait, as a share of all cores |
| Average | Tick difference over the last 30 s. Fewer than 10 s of data = unknown = rule not met |
| Stale | No sample for 20 s → unavailable. Reconnect with back-off, 5 s to 60 s. After Mac wake: start over |

### 12.4 Asking the agent

| Case | Hook result |
|---|---|
| Heavy command without cgate, no offer | Deny with the `cgate run` line, as today |
| Heavy command without cgate, offer applies | The same single deny, with both lines: `--on <worker>` and `--local`. No extra round trip |
| `cgate run` without `--on` / `--local` / `--ticket`, offer applies | Deny once with both lines |
| `--on`, `--local` or `--ticket` present | Answered: pass through |
| Several `cgate run` in one line | One offer for the line; the flag goes on each of them |

Offer text: worker and reason with numbers, both command lines, and: file changes are not copied back; put redirections outside the quotes (`cgate run … -- '<cmd>' > /tmp/x.log 2>&1`), otherwise the log stays in the container.

| Topic | Rule |
|---|---|
| No repeats | Key = session, agent, worktree, command. After an offer, the same key is not asked again for 30 min, also if the agent ignored it. If the answer was `--on`, a later run may be offered again |
| Which project | The worktree of the hook's `cwd`; if the line starts with `cd <dir> &&`, the worktree of `<dir>`. cgate uses the same rule |
| No project config yet | Asked once: set it up (`cgate offload init`), `cgate offload never`, or `--local` = ask again in 7 days |
| Never offered | Patterns `xcodebuild`, `xcrun`, `swift`, `docker` (editable); local-only projects; repos with `Package.swift` or `*.xcodeproj` at the root unless they have a config; directories outside a git repo |
| Hidden Mac tools | A script that calls `swift` internally is not recognised; its project must be marked local-only |
| Project lookup | App reads the config outside the gate lock and caches it for 60 s. Slower than 100 ms → no offer, normal hook result |

Interaction with slots and tickets:

| Case | Behaviour |
|---|---|
| `--local` | Normal local run: slot, ticket or `--wait` as today |
| `--on`, worker full or rules fail | Exit 80. With `--wait`: check again every 5 s until it starts or the gate goes off; no FIFO on workers in v1 |
| `--on` with `--ticket` | Usage error (64): tickets are for local slots |
| Local ticket exists, agent chooses `--on` | The ticket stays (it may be meant for another command) and expires if unclaimed |
| Busy (75) while a worker is available | Message also names `--on <worker>` (S) |
| `--on` without an offer | Allowed. Availability rules apply, offer rules don't |
| Worker changes between offer and start | `acquire` checks the rules again, then cgate checks Docker, RAM and disk over SSH. Failure → 80, nothing ran |
| Gate off, any level | Also applies to workers: new runs 76, soft and hard stop reach worker jobs |
| App not running | `--on` → 80 (slots and rules can't be checked). Running jobs continue and re-register as today |

### 12.5 Workspace, sync and project config

```
~/offload/                        0700, with marker file .cgate-root
  <project>-<hash>/               hash = first 8 hex of SHA-256(worktree path)
    .cgate-workspace              marker: worktree path, created, last used
    manifest                      file list of the last sync
    active                        job id and deadline while a run prepares or runs
    src/                          the synced worktree
    home/                         HOME of the containers (/home/cgate)
    stamps/                       setup steps already done
  .cache/<project id>/<name>/        caches shared by the project's worktrees
```

| Topic | Rule |
|---|---|
| What is copied | Tracked files + untracked non-ignored files + ignored env files (`.env*`, `*.env`; patterns editable), except inside `node_modules` and `.venv`. With `"envFiles": false` in the project config: without the ignored env files |
| Dangling links | Not copied: macOS rsync can't send them |
| Linked env files | An env file that is a symlink to a file is copied as a file |
| Env files | Copied on the user's decision: workers are the user's own machines on the same LAN. Mode 0600. Never logged, never part of an image build. Deleted with the workspace |
| `"envFiles": false` | Per project, default `true`. Env files that git ignores are no longer copied. Those an earlier run copied into this workspace are in its manifest, so the next sync deletes them, before any step or the command starts; if one can't be deleted, the run ends with 80. Applies to all `envPatterns`. An env file that git tracks, or that is untracked and not ignored, is still copied like any other file (mode 0600); if it is a symlink, as a link and not as the content behind it. Not covered: workspaces of other worktrees until their next run or cleanup, and what a job itself wrote elsewhere, e.g. into a cache |
| Other ignored files | Not copied, e.g. service-account JSON keys. Add a pattern if a job needs them |
| Deletions | `rsync --delete` has no effect with an explicit file list, so cgate deletes what is in the old manifest but not in the new one. A folder of the worktree that a job has closed (e.g. mode 000) is opened for that, never one behind a link. If a file can't be deleted, the sync fails (80) and the old manifest stays. Files created on the worker (`.venv`, `node_modules`) survive |
| rsync version | macOS ships openrsync (compatible with 2.6.9). `--files-from` and `--from0` work against rsync 3.2 on the worker (verified). Both treat list entries starting with `#` or `;` as comments, so every entry gets a `./` prefix |
| Incomplete transfers | The worker stores the file list first and checks its length; a list cut off on the way changes nothing |
| Directories | Mount points and the working directory are created as the SSH user before the container exists; a symlink in such a path is followed only if it stays inside `src/` or `home/` |
| `.git` | Not copied. In a linked worktree it is only a pointer to a Mac path |
| Paths | `src/` is mounted at the same absolute path as on the Mac, so absolute paths into the worktree keep working |
| One run per worktree | The app refuses a second lease for the same workspace (80); before syncing, cgate also checks `active` and for a running container of that workspace. The refusal names what is known about the job there: its id, since when it is preparing or running, or when it ended and that it is being cleaned up, and the command to stop it. Details that aren't known are left out. With a lease they come from the app, else from `active` and the container, which 0.2.0 writes the same way |
| Cleanup | Before each run and daily: remove workspaces unused for 7 days; then the least recently used until at most 5 are left, including the one the run is about to use; then more of them while disk space is low. finara alone has about 60 worktrees, at roughly 0.4 to 0.6 GB each |
| Low disk | Less free than the worker's availability rule "Free disk at least" (default 8 GB) on the filesystem of `~/offload`. No separate setting: below this value the worker refuses the run anyway, so idle copies go exactly when they would block it. Rule switched off = no cleanup for disk space. Docker's own filesystem, if it is another one, doesn't count: deleting workspaces frees nothing there. If nothing idle is left and it is still too little, the run is refused as before (80) |
| Never removed for count or space | Workspaces in use, the one about to be used, and those with the container of an ended job: its cgate may still be fetching artifacts. Such a container goes after the run, with `cgate offload stop`, with the next run of the worktree, or after 24 h. This also holds for the 7 days and `cleanup --all`. So there can be more than 5. Cleanup and claim take turns (lock file `~/offload/.lock`, at most 10 s and 30 s of waiting; without the lock a cleanup removes nothing, and a claim says that the worker is cleaning up and counts as busy). 0.2.0 doesn't know the lock: while it is still in use, its cleanup can remove an idle workspace in the moment a run claims it. The run then counts the workspace as busy, and `--wait` tries again; a workspace that the new version is removing is put back if 0.2.0 has claimed it |
| Cleanup safety | Only direct children of `~/offload` with a valid marker, no symlinks, no running container. `~/offload` exists without `.cgate-root` → refuse to use it |
| Anonymous volumes | Removed together with their containers on every path: end of the run, kill, SSH drop, app, watchdog, next run, 24 h cleanup |
| Docker cleanup | Only containers, networks and images with the cgate label. Never `docker system prune` |

Project config, first match wins:

1. `.cgate.json` in the worktree (shared through git)
2. `~/Library/Application Support/ComputeManager/projects/<id>.json`, where id comes from the git common dir, so one file covers all worktrees

The second place is needed: a committed file only exists on branches that already contain it. The pilot uses it, so finara itself doesn't change.

| Field | Meaning |
|---|---|
| `offload` | `false` = local-only |
| `image` or `dockerfile` | `dockerfile` is relative to the folder of the config file it is in, for both places, and may not leave that folder (links are resolved). The Dockerfile is built on the worker without a build context, so no project files or secrets get into layers |
| `setup` | `[{run, inputs[]}]`: runs in its own container when the image, the step, `env` or one of the input files changed, e.g. lockfiles |
| `before` | Commands before every run, e.g. migrations |
| `env` | Plain values. Secrets belong in env files |
| `caches` | `{name: container path}`, absolute or relative to the worktree |
| `services` | `{name: {image, env, cpus, memory, readyCommand, command}}`, reachable by name on a private network, fresh for every run. `command`: array of strings, the arguments after the image, e.g. `["server", "/data"]` for `minio/minio`. It replaces the image's default command; the entrypoint stays. No shell, so no variables or globs. Docker reads no options after the image, so none can be added this way. Empty = absent |
| `artifacts` | Paths to fetch after the run |
| `envFiles` | `false` = don't copy env files that git ignores, and delete earlier copies (see above). Default `true` |

No free-form Docker options, host mounts or published ports. Unknown fields are an error, so a config with `command` or `envFiles` needs a cgate that knows them (0.2.0 refuses it with 80).

### 12.6 Remote run

| Step | What happens |
|---|---|
| 1 Acquire | `acquire` with `worker` → rules and slot checked → worker lease |
| 2 Prepare | Check the worker, sync, build the image if needed, start services, run `setup` and `before`. Own limit of 20 min; the job's `--max` starts with step 3 |
| 3 Start | Detached container, name and label carry the job id, no restart policy. The watchdog, a detached process started before the first container, stops it at max + grace + 30 s, so the app's own stop comes first |
| 4 Follow | `docker logs -f` over SSH, stdout and stderr kept separate. Heartbeats to the app as today |
| 5 Finish | Exit code from `docker inspect`; fetch artifacts; remove container, services and network; `release` |

| Topic | Rule |
|---|---|
| Container | `--cpus` 6 and 4 GB RAM by default (per worker), no extra swap, process limit 2048, all capabilities dropped, `no-new-privileges`, runs as the SSH user's uid, own network |
| Time limit | The 77 message of a worker run names a higher `--max` as the remedy |
| RAM limit | Covers the whole job: services get their declared `memory`, the rest goes to the job container |
| CPU limit | Also covers the whole job, split the same way |
| Niceness | Not applied on workers; the CPU limit does that job |
| Output while preparing | One line per step with its duration: sync, image, services, setup, before, start. What a step prints is shown only if it fails: the last 40 lines, at most 8 KB. With `--wait`, not for every failed connection. The job's own output is never changed |
| Out of memory | Reported as such, with the container's exit code (137) |
| Command | One argument = shell line via bash if the image has it, else `sh`; several = argv. The image's entrypoint is not used. The Mac's environment is not passed on |
| Services | Same limits and restrictions, but with the capabilities official images need to switch from root to their own user (CHOWN, DAC_OVERRIDE, FOWNER, SETGID, SETUID) |
| Remote scripts | Sent over stdin as one bash function: no values in the `ssh` command line, and a connection cut while sending runs nothing. Config `env` values are arguments of `docker` on the worker and visible to its users, so secrets belong in env files |
| SSH drop | While preparing: exit 80, nothing ran; what is left is removed at once, or by the app if the worker stays away. While starting: cgate asks again until it knows; if the command turns out never to have started → 80. While running: it reconnects and continues the log after the last timestamp it saw. Not reachable until max + grace + 90 s → a last try for 60 s, then exit 81 |
| Soft stop | Notice only, as today |
| Hard stop, kill, walltime, Ctrl-C | `docker stop -t 5`, retried while the worker is unreachable; exit codes 77 / 78 / 128+n as today. They are used only if the stop really ended the container (it leaves a mark on the worker); a job that ended by itself keeps its exit code. Stop not confirmed within about 3 min → exit 81 (Ctrl-C: 128+n). A second Ctrl-C leaves at once |
| `cgate offload stop [<job id>]` | Without an id: the job of the current worktree and what earlier ones left there. With a complete id: that job, from anywhere (`cgate offload status` lists the ids of jobs with a lease). No patterns, no "all". A lease is asked to stop like with ✕ in the app, without a notice to the session; a live `cgate run` then has 20 s to end itself. After that everything with this job id is removed on the worker (container, services, network, `active`), so it also works when the job has ended, cgate is dead or frozen, or the app isn't running. Nothing there → says so, exit 0. Worker doesn't answer → exit 81, unknown. Other failures → 1 |
| What a stopped `cgate run` does | Exit 78 with a message, also while preparing and with `--wait` (no new try). If only the worker knows of the stop, it learns it from the marks `stopped-<job>` and `.gone-<job>` (which then contains `stop`). A job that ended by itself before keeps its exit code; if its artifacts are still being fetched, a stop ends the fetch |
| Stop and the next run | Everything goes by job id, fixed at the start. cgate asks the app for leases before and after it looks at the worker; a job whose lease is new and began after the command is left out, with a message. If the app answers with an error, only a given id is stopped. Scripts of a stopped run refuse to write once the workspace has another owner, and nobody deletes the `active` of another job or one that is about to expire |
| Late scripts | A script goes on after its connection is lost. Teardown therefore leaves a mark `~/offload/.gone-<job>` (kept for an hour) first; a script that finds it creates nothing more and removes what it made |
| Lost runs | If cgate can't confirm that a run is gone from the worker, it releases the lease as `lost` and the app keeps removing it for about 20 min; the watchdog is the backstop |
| cgate dies | App reaps the lease and stops the container over SSH |
| Mac off, asleep or offline | The job continues to at most max + grace + 30 s, then the watchdog stops it. After waking up cgate still fetches the result. Leftovers are removed on the next contact |
| Artifacts | Into `~/Library/Caches/ComputeManager/artifacts/<job>/`; cgate prints the path; deleted after 7 days. Parent directories are resolved on the worker after the container has ended; what lies outside the worktree is skipped, links too |

### 12.7 Data model and protocol

The app reads `offload.json` for every worker request, so edits apply at once. M1 uses `enabled`, `workers` and `envPatterns`; unknown fields are ignored. It lies next to `gate.json`, because an older `cgate` writes back the whole `GateSettings` and would drop fields it doesn't know.

| Record | Fields |
|---|---|
| OffloadSettings | enabled, offerRules[] (OR), neverPatterns[], envPatterns[], workers[] |
| OfferRule | id, name, on, conditions[] (AND) |
| Condition | kind: `macCpuAbove` {percent}, `workerCpuLower` {points}, `noFreeSlot`. Unknown kind → the rule never matches and is kept on save |
| Worker | id, name, sshHost, enabled, slots, cpus, memoryGB, availability {cpu, ram, disk: each {on, value}} |
| ProjectAnswer | never, reason (askAgainAt from M2). Own file `projects/<id>.answer.json`, written by `cgate offload never` |
| In memory | metrics per worker, recent offers |

| Protocol change | Old app + new cgate | New app + old cgate |
|---|---|---|
| `acquire`: optional `worker`, `workspace`, `phase` (reattach) | Not sent: cgate asks `offloadStatus` first. An old app would take it as a local run and use up the session's slot or ticket | Never sent |
| New kinds `workerGranted` (worker, grace) and `workerUnavailable` (reason, retry) | — | Only sent for requests with `worker` |
| `release`: new reason `lost` | Not sent (see above) | Never sent |
| `heartbeat`: optional `phase` (preparing / running) | Ignored | Missing = running |
| `Lease`, `GateStatus`: optional worker fields | Missing = local | Ignored |
| New ops `offloadStatus`, `setOffload` (M3) | `unknownOp` → "app too old" | Never sent |
| Offer | — | Reuses `deny`, so no new hook kind is needed |

GateCore changes: every use of `leases` for slots, holds and ETAs counts local leases only; `startedAt` moves once, when `phase` changes to running.

CLI: `cgate run [--on <worker> | --local] …`, `cgate offload status | init | never [<reason>] | reset | stop [<job id>] | cleanup`.

Known limits of M1:

| Limit | Effect |
|---|---|
| The CPU rule needs metrics (M2) | `--on` checks RAM and disk only |
| `cgate run` killed with SIGKILL or frozen during the copy | Its rsync can go on for a moment, or when the process thaws. After `cgate offload stop` it may still write files of the same worktree into `src/`. cgate asks for the ownership of the workspace before each rsync, not during it |
| `~/.ssh/config` includes a file on an external volume | macOS asks once to let Compute Manager access removable volumes. Until that is allowed, ssh started by the app hangs until its 120 s timeout, so the app's cleanup on the worker doesn't work. Runs started through cgate aren't affected (seen on the Mac mini, 2026-12-20) |
| 0 local slots with the gate on | Workers still take jobs; only the gate levels block them |
| cgate and the app both die, and the job ends early | Its workspace counts as in use for about 5 more minutes |
| A stop that arrives in the moment between creating and starting the container (fix in M2) | It finds nothing to stop, and cgate doesn't ask again. The time limit or `cgate offload stop` still ends the job |
| A folder with files made by a job is replaced by a file of the same name in the worktree | Sync fails (80); `cgate offload cleanup --all` helps |

### 12.8 Settings UI

Settings gets two tabs: General (today's content) and Offload.

```
Offload                                            [on]
Offer a worker when any of these rules applies    [+] [-]
  [x] Mac busy, worker lower
        Mac CPU above                                50 %
        and worker CPU lower than Mac by more than   0 points
        [+ condition]
  [ ] Mac busy
        Mac CPU above                                50 %
  [ ] Worker lower
        Worker CPU lower than Mac by more than       0 points
  [ ] No free slot on this Mac

Workers                                           [+] [-]
  ubuntu1      unavailable: 0.8 GB RAM free, needs 1 GB
    Enabled [x]   SSH host [ubuntu1]   [Test connection]
    Available only if all of these apply
      [x] CPU below                                70 %
      [x] Free RAM at least                        1 GB
      [x] Free disk at least                       8 GB
    Slots 1    CPU limit 6    RAM limit 4 GB

Never offload   xcodebuild, xcrun, swift, docker
Env files       .env*, *.env
Projects        finara: set up · computemanager: local only  [Reset]
```

An unavailable worker shows the failing rule, as above. An available one shows its values, e.g. "available · CPU 12 % · 4.6 GB · 20 GB free".

### 12.9 Security

| Topic | Measure |
|---|---|
| SSH | User's existing config and key; `BatchMode`, strict host key check, no agent forwarding. The app stores no credentials |
| Worker access | The SSH user is in the `docker` group, which equals root on the worker. Job containers get no socket and no host mounts outside `~/offload` |
| Quoting | Commands and paths go to the remote shell through one tested quoting function, which works on UTF-8 bytes like the path and mount checks: Swift sees `'` + U+0301 as one character, not as a quote. Worker names and hosts are validated and can't start with `-` |
| Env files | Readable by the job and by root on the worker. Copies stay until cleanup, at most 7 days after the last use while the worker is reachable |
| Network | Containers may reach the internet and LAN (dependency installs). No published ports |
| Logs | Worker name, job id, phase, exit code. No env values or file contents, commands at most 60 characters |

### 12.10 Pilot: finara

| Finding | Consequence |
|---|---|
| `scripts/check.sh` = pytest, `pnpm check`, `pnpm test:unit` | Candidate for one job container |
| Tests need PostgreSQL 16 with migrations, no SQLite fallback | Service `postgres:16`, migrations in `before`, `FINARA_DATABASE_URL` in `env` |
| Needs `.venv` with Python 3.13, plus Node 22 and pnpm 10 | Own Dockerfile; the existing images are separate and contain no test dependencies |
| `check.sh` calls git only if `FINARA_DATABASE_URL` is unset | Works without `.git` |
| No env file needed for these checks | `.keys.env` is ignored by git and matches the pattern, so it is copied where it exists |
| ubuntu1 had 3.7 to 5 GiB RAM available, the job may use 4 GB | Runs with the 1 GB rule; out of memory is possible when other jobs run there |
| `--e2e` needs browsers, API and web server | Not in the pilot |
| RAM use of `check.sh` is unknown | Measure first in M1; 4 GB including PostgreSQL is an assumption |

Success: the same commit gives the same result on both machines, and run times are recorded for a first and a repeated run.

### 12.11 Tests and milestones

| Area | Tests |
|---|---|
| Rules | Each rule on/off and each condition at its limit; AND inside a rule, OR between rules; difference 0 means strictly lower; empty rule and unknown condition never match; a fresh install has exactly the one default rule on; stale and missing metrics; injected clock |
| Hook | Every row of §12.4, no repeat within 30 min, chains, leading `cd`, latency with a slow project lookup |
| Gate | Worker leases don't affect local slots, holds or ETAs; gate levels; reattach; reap stops the container |
| Protocol | Old and new JSON in both directions |
| Sync | File list, deletions, symlinks, odd file names, env modes, `envFiles`; cleanup by age, count and disk space never touches unmarked directories or those in use |
| Remote | Fake `ssh`/`rsync` in unit tests. Opt-in e2e against ubuntu1: exit codes, SSH drop, kill, walltime, watchdog with cgate killed, out of memory. It uses its own HOME directory on the worker, so its cleanup never sees real workspaces |

| Milestone | Content |
|---|---|
| M1 | Manual `--on`: config file, sync, remote run, stop and watchdog, cleanup, worker slots, finara pilot. Workers configured in `offload.json`; RAM and disk checked once before the start |
| M2 | Metrics, availability and offer rules, hook offer, saved answers, skill text |
| M3 | Settings tab, menu status |

M1 stops for the user's review after the finara pilot. Disk on ubuntu1 was freed before M1 (22 GB free).

### 12.12 Decisions

None open. Resolved by the user:

| # | Question | Decision |
|---|---|---|
| O8 | Does "No more" / Meeting also block workers? | Yes, for new jobs |
| O9 | When to offer by default | One rule: Mac CPU above 50 % and worker CPU lower. Other rules available, off |
| O10 | Limit per job on ubuntu1 | 6 CPUs and 4 GB RAM including services, one slot |
| O12 | Availability limits | Worker CPU below 70 %; at least 1 GB free RAM for the pilot |
| O11 | How long do workspaces with copied env files stay? | 7 days after last use, at most 5 per worker (3 until 0.2.0), fewer when disk space is low; not copied at all with `envFiles: false` |
