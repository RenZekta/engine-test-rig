# engine-test-rig

Measure a GPU inference engine **alone on a card that a serving engine owns** - and put that
serving engine back no matter what happens. Built for benchmarking Ares on a GPU that also
serves the benchmarking agent itself, but the core knows nothing about any engine:

```
rig.sh                 core: status machine, run dir, watchdog loop, restore-on-every-exit
serve/strata.sh        serving engine: XLM Studio's Strata template (stop/verify/watchdog/restore)
serve/none.sh          no serving engine
measure/ares-common.sh       shared helper library (not a plugin)
measure/ares-hip.sh          Ares hip-testing.md steps 1-3 battery on a ROCm card
measure/ares-hip45.sh        Ares HIP-vs-Vulkan server pairs (hip-testing.md steps 4-5)
measure/ares-hip5.sh         Ares fixed-tree batteries + doubled speed pairs
measure/ares-host-after-long.sh  Ares long-context slowdown re-test, candidate vs baseline
measure/none.sh        smoke test
measure/template.sh    copy me for a new engine under test
AGENT-BENCHMARK-GUIDE.md  the doctrine this rig automates
```

## Why this shape

When the agent driving the measurement *rides* on the serving engine (the endpoint answering the
agent is the template being stopped), any turn that survives the swap dies mid-tool-call and takes
its children with it. So: **the agent does not ride the swap - the rig rides it, detached; the
agent ends its turn and a scheduled task - or, behind a queueing reverse proxy, the rig job's own
completion notice - wakes it when the machine is restored.** All of this
lives here so the doctrine is code, not folklore. The long version of every rule is
`AGENT-BENCHMARK-GUIDE.md`.

## Quickstart

```bash
cp config.example.sh config.sh          # your paths/ports/gates - gitignored
./rig.sh run --serve strata --measure ares-hip            # foreground (only if nothing rides you)
./rig.sh launch --serve strata --measure ares-hip5 --tag hip5      # detached, 15-second fuse
./rig.sh status      # every run's STATUS file, newest first
./rig.sh tail        # newest run's log
./rig.sh clean       # keep the 5 newest run dirs (default), rm the rest
```

The Ares repro's long prompt is a config choice: `LONG_PROMPT` points at a text file of
~17k-39k tokens you keep, or `LONG_PROMPT_GEN=25000` has `tools/gen-prompt.py` synthesize
a seeded, reproducible prompt into the run dir (synthetic text measures the decode
machinery just as well; language quality is not what is under test).

**Everything a run writes goes into `runs/<stamp>-<tag>/`**: `STATUS`, `orchestrator.log`, and
whichever artifacts the measure plugin drops into `$RUN_DIR`. Cleanup is `rm -rf` of one dir;
the repo itself never gets shit on.

STATUS states: `RUNNING -> MEASURING -> DONE`, or `FAILED_PREPARE / FAILED_SERVE_STOP /
FAILED_GPU_NOT_FREE / FAILED_MEASURE(rc=N) / FAILED_SERVE_RESTORE`. Anything but
`FAILED_SERVE_RESTORE` means the trap still restored your engine; check `status`/`tail` and
start the template by hand if it says otherwise.

## The agent protocol (when your brain runs on the serving engine)

The agent ends its turn; something must deliver the next one once the engine is back.

**The polling pickup - universal, the reference path.** Works wherever the engine is
restarted by the rig, including setups where a stopped engine hard-fails requests rather
than holding them:

1. **Arm the pickup before starting the run** - the window between start and arming is
   exactly where the wakeup gets lost. A scheduled task on `FREQ=MINUTELY` (COUNT-capped to
   the worst case) delivered to this session. While the serving engine is down these
   occurrences queue instead of firing, and the first one after the restore wakes you, so
   no estimate is needed. Its prompt must be self-contained: which run dir, what DONE/FAILED
   mean, verify the engine is up and report; if still measuring, say one line and end the
   turn; on completion, collect the run dir and delete the poller task.
2. `./rig.sh launch ...` - it arms a 15-second fuse and returns. **End your turn now.**
3. On pickup: read `STATUS` + `tail`; on `DONE`, collect the run dir; if the fuse left the
   engine down (`FAILED_SERVE_RESTORE`), bring it up yourself and say so loudly.
   **Never end a turn with the serving engine down.**

**The job wakeup - only when the serving engine sits behind a reverse proxy that keeps
answering the port while the engine is down** (see `serve_hold`/`serve_release` in
`serve/strata.sh`). Its solid core: a `rig.sh run` finishes only after the trap has
restored the engine and released the queue, so a harness background job exits with the
machine already back - the completion notification lands on an already-served endpoint
and nothing waits through the load. Requests issued *during* the blackout (user mail, an
in-flight turn) do lean on patience: the proxy holds them instead of failing them, while
the client's own idle clock (DeepSeek Harness: five minutes without a byte, then five
retries - about half an hour of load per delivery, and provider retry settings can lift
the cap) gives up on a long enough load. Minutes-long loads fit well inside that budget;
a wakeup past it dies unrenewed - the self-renewing poller is what no patience needs.

1. Arm a one-shot safety pickup (fires after the worst-case run length; self-contained:
   read STATUS, report, delete itself). Insurance, not the wakeup.
2. Start `rig.sh run --serve ... --measure ...` as a background job and end your turn.
3. On the job completion: the pickup duties are the same step 3 above; delete the safety task.

If the safety pickup reports that the job had already finished when it fired, the job
wakeup did not deliver on that machine - say which path woke the agent, and fall back to
the polling pickup there.

## Contracts

**serve plugin** (sourced by core; implement all four):
`serve_stop` (request stop via the engine's control API; record baseline PIDs),
`serve_verify_down` (bounded waits until VRAM/RAM gates pass - "stop success" != memory returned),
`serve_watchdog_once` (called every `WATCHDOG_INTERVAL_S`; must distinguish a real revive from
a teardown remnant - compare against the baseline PIDs and re-check 3 s later),
`serve_restore` (idempotent start-with-retries; treat "already running" as success; verify port),
and optionally `serve_check_config` (run before the engine is touched; fail fast on a bad config).

**measure plugin**: `measure_run` (required) plus optional `measure_check_config` (validated
before the engine is stopped), `measure_prepare` (CPU-only work done *before* the engine goes
down - builds, fetches) and `measure_done` (summaries). Write only into `$RUN_DIR`. Core
gives you `say`, `mark`, `vram_free_mib`, `mem_avail_gib`.

## The rules, one line each

- No `set -e` / ERR traps - a `grep -q` miss must not trigger catastrophe handling.
- Kill only processes you started, by PID; `pkill -f` patterns match your own helpers and
  the wrong processes.
- "Stop succeeded" then immediately `pgrep`-ing for absence is a race: the /proc view of a
  process un-mapping 40 GiB is racy in both directions; the watchdog in `serve/strata.sh`
  shows the check that survives it.
- Proxy env: unset up front - outbound wants the direct route, localhost wants no proxy, and
  curl obeys `all_proxy` even for 127.0.0.1.
- Measure on your own port, never the serving engine's.
- Restore on every exit path (`trap`), including build-phase failures (idempotent start handles it).
