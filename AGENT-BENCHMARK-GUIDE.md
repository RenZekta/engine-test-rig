# Benchmarking a local inference engine on a GPU that also serves you

*The playbook engine-test-rig automates. Read it to understand why the rig behaves the way
it does - or to run a measurement by hand when the rig cannot be used.*

## 0. When to use this

All three:

1. You must load a large GPU model and measure it under controlled conditions.
2. The only free card is the one a serving engine owns - often the very endpoint answering
   you.
3. The measurement outlives one synchronous turn (loads, warmups, several long requests).

The short version of the whole doctrine: **the agent does not ride the swap. A detached
script rides it; the agent freezes, and a scheduled task wakes it after the machine is
restored.**

## 1. Facts to collect first

| Fact | Why |
| --- | --- |
| VRAM and free RAM the model under test needs | the gates that decide whether the serving engine is really down |
| The serving engine's control API (start/stop by template, health) | stop and restore must go through the app, or its state diverges from reality |
| Command-line patterns of the engine process and any supervisor | PIDs are recorded before the stop and only ever killed by number |
| The serving port; pick a different port for the measurement | the two engines must never fight for one port |
| Kernel per-process GPU counters: `/proc/<pid>/fdinfo/*` keys `drm-resident-vram:` / `drm-resident-gtt:`, and `/sys/class/drm/card*/device/gpu_busy_percent` | the only per-engine GPU truth, and not what an engine's own log calls them |
| Proxy environment variables | a sandbox may set `all_proxy`, and curl obeys it even for 127.0.0.1; outbound may need the direct route where a proxy resets hosts |

## 2. Golden rules

1. **Never keep an agent turn alive across the engine swap.** When the endpoint your model
   answers on stops, the turn dies and takes its tool-children with it. A subagent does not
   help: it shares the same endpoint.
2. **The worker must be detached from your process tree** (`setsid nohup`, plus a fuse delay
   so the agent finishes its turn before the swap starts killing it). `rig.sh launch` does
   exactly this.
3. **End your turn immediately after launching.** Arm a polling pickup rather than a
   one-shot timed at an estimate: an every-minute scheduled task (FREQ=MINUTELY, COUNT
   capped at the worst-case run) delivered to this session. While the serving engine is
   down the agent cannot answer, those occurrences are not delivered, and only the latest
   one after the engine returns actually fires - so the run's length costs no turns, and
   the wake lands within a minute of the restore no matter what the estimate said. The
   pickup prompt must be self-contained and end with: if the run is still measuring, emit
   one line and go back to sleep; if it finished, collect the results, verify the engine
   is up, and delete the poller task by id.
4. **The script must be able to fail safely.** Non-negotiables: restore on every exit path
   (EXIT trap); no `set -e` and no ERR traps (an ordinary `grep -q` miss fires them);
   explicit `if ! cmd` guards; a STATUS file per phase; kill your own leftovers *before* the
   serving engine reloads - an orphan measurement server holding VRAM makes it OOM.
5. **"Stop succeeded" is not "memory returned".** Verify: the port is free, the recorded
   engine PIDs are gone, the VRAM gate passes, the free-memory gate passes. The /proc view
   of a process un-mapping tens of GiB is racy in both directions: a sighting of a just-
   stopped PID is a teardown remnant until a second look disagrees.
6. **Watch the measurement window.** Something will try to bring the stopped engine back
   (an app auto-restart, a curious hand); the resulting RAM/VRAM war kills your server. If
   the watchdog sees it, stop it again through the control API, log it, keep measuring.
   Warn the machine's owner first: the engine may look like it was restarted or OOM'd by
   you - it was the watchdog.
7. **Leave the machine as you found it.** The run ends only when the serving engine is
   active, its port answers, and a model request succeeds. If restore fails twice, report
   it loudly - never end a turn with someone else's brain down.

## 3. Measurement protocol

Server under test on its own port, with the production flags, plus per-step profiling where
the engine has it. The request protocol (in reduced form implemented by
`measure/ares-host-after-long.sh`):

1. a fresh short request - the healthy baseline;
2. one stress sequence - a very long prompt (17k+ tokens);
3. a fresh short request - the persistence check: does degradation reach sequences that were
   never touched?
4. the same set with speculation disabled, after a full restart - the independence controls:
   is the effect speculative-decoding- or grammar-related at all?

Per request, log the status code, wall time and token usage. Client-side numbers show
symptoms; the engine's own log (eval timings, step profiles) is the truth. Sample card
state every couple of seconds while measuring: per-process VRAM/GTT from the kernel fdinfo
entries, plus busy percent. For the long prompt use an operator file or `tools/gen-prompt.py`
- seeded synthetic text, kept free of long verbatim repeats so an n-gram drafter cannot
time a warm context as a cold one.

Reading step profiles (applies to any engine that separates host bookkeeping from device
submission): healthy means host recording is small and device commands dominate; degraded
means host recording of the step rises while the real device commands stay flat or fall,
waiting-on-device stays near zero, and GPU busy percent is low. That signature is host-side
record building or submission, not the GPU.

## 4. Recovery runbook

- STATUS stuck mid-phase with no new log lines: the worker was reaped with its agent's turn
  (it was not detached properly) or is blocked in a bounded wait. Find its PIDs, read the
  log tail.
- Serving engine down: start it through the app's control API (the call blocks until
  health). If it says "already running" while the port is dead, wait for the load to finish
  and re-check before stop-and-retry.
- Stray measurement server: kill the PIDs the run recorded - nothing else, never by pattern.
- Serving port held by something unexpected: identify the holder first; the serving app's
  own proxies are legitimate, do not kill what you did not start.

## 5. Pitfall catalog

Every one of these is a real failure mode the doctrine exists because of.

| What happens | Root cause | Fix |
| --- | --- | --- |
| Script SIGTERMs its own freshly-loaded server between "listening" and the first request | ERR trap fired by an ordinary `grep -q` miss; trap "restored" early | No ERR traps; explicit guards; traps only for EXIT |
| Restore reports "already running" / "port in use" | Socket and process teardown lag after the app said stop succeeded | Verify the stop (PIDs, port, VRAM, RAM) before starting anything; restore with a port gate and retries |
| Serving engine OOMs on reload | An orphaned measurement server still holds its memory while the engine reloads | Kill your own leftovers inside restore, before the engine start |
| Engine loaded fine, every probe failed, run marked FAILED | Proxy env hijacks curl-to-localhost (node and python are unaffected) | Drop proxy vars, `curl --noproxy '*'` |
| The driving agent or a subagent dies mid-task | Its turn rode the swap it orchestrated | Detached script, fuse delay, scheduled pickup |
| GPU sampler logs only zeros | Guessed kernel counter names instead of reading them | Keys are `drm-resident-vram:` / `drm-resident-gtt:` |
| `pkill` kills the wrapper that ran it | `pkill -f` matches its own command line (and any helper carrying the pattern) | Kill tracked PIDs only |
| Two runs overwrite each other's artifacts | Copied scripts kept one flat artifact name set | One generated run directory per run |

## 6. One-shot launch (what `rig.sh launch` does)

```bash
setsid nohup bash -c 'sleep 15; exec <rig> run ...' > launch.out 2>&1 < /dev/null & disown
```

Then: arm the polling pickup (rule 3), and **end the turn**. Tell the machine's owner how
long their engine will be down before starting; a warm-cache load is tens of seconds, a
cold one about a minute, and the poller - not the estimate - decides when you come back.

## 7. Known-good run shape

STATUS walks `RUNNING -> MEASURING -> DONE`; the log shows the serving engine back on its
port; every measurement request returned 200; the run dir holds the engine log, the usage
trace and the response JSONs. Anything else: read STATUS, read `rig.sh tail`, then look at
the recovery runbook in section 4.
