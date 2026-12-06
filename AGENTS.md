# Instructions for agents working on engine-test-rig

Text, code and comments should read as if a single careful engineer wrote them, not as a
transcript of a chat session. The plugin contracts, the run-directory layout and the safety
doctrine are in README.md; this file is how to change the code without breaking them.

## Comments

A comment should tell a future reader something the code does not say - a constraint imposed by
an external system (XLM's control API, the kernel's /proc view during process exit, Mesa's
fdinfo keys), or the reason behind a choice that is not the obvious one. Do not reference the
conversation that produced a change. When describing a failure mode, describe the invariant,
not the fix: "a process un-mapping 40 GiB stays in /proc for seconds after its GPU context is
gone, so a pattern match after stop is a remnant until a second look disagrees" is useful
forever; "fixed a false revive alarm on 2026-12-06" is not.

```
# GOOD (explains a non-obvious constraint)
# curl obeys all_proxy even for 127.0.0.1; the core drops proxy vars once, here for outbound.

# BAD (narrates the change)
# Previously proxy vars leaked into localhost curl and probes failed; now we unset them.
```

## Personal data and machine paths

Never put personal information in tracked files: no usernames, no absolute paths from any one
machine, no machine-derived data files (logs, prompts, captures). Machine facts live in
`config.sh` and nowhere else - plugins declare variables with generic defaults, or with no
default and a `*_check_config` validator that runs before the serving engine is touched. A
fixture for measurement must be synthetic or scrubbed. This rule applies to README, comments,
commit messages and example configs alike.

## Code style (bash)

- No `set -e`, no `ERR` traps: a `grep -q` miss inside them reads as an error and fires the
  trap mid-run, potentially restoring the engine while a measurement is still in flight;
  every guard is an explicit `if ! cmd; then ...; return 1; fi`.
- Kill only processes this script started or explicitly recorded, by PID. `pkill -f` matches
  its own argv and matches processes that merely resemble the target.
- Plugins write only into `$RUN_DIR`; nothing else in the tree is generated output.
- Local HTTP uses `curl --noproxy '*'`; the core already drops proxy env vars.
- Plain ASCII in code, comments, docs. Match the conventions around you; extend the core
  helpers (`say`, `mark`, `run_hook`, `vram_free_mib`) rather than adding parallel ones.

## The invariant

The serving engine comes back on every exit path - build failure, failed measurement, signal.
The trap does this; do not let a change bypass it. Changes to `rig.sh`'s stop/verify/measure/
restore sequence or to a serve plugin must be checked against all failure paths, because in the
usual setup the serving engine answers the agent that made the change.

## Checking changes

```
bash -n rig.sh serve/*.sh measure/*.sh
./rig.sh run --serve none --measure none      # STATUS must end DONE
```

The failure path: drop a one-line plugin `measure_run(){ return 1; }` into `measure/`, run the
rig against it, expect exit 1, `STATUS=FAILED_MEASURE(rc=1)`, and a restore attempt in the log;
then delete the test plugin. Never run `serve/strata.sh` against a live engine to test - it
stops the thing that may be hosting you; only a present human may decide otherwise.

## Commits

Short imperative subject (`watchdog: re-check new pids 3 s before acting`). Keep history
readable: one behavior per commit. Do not push anywhere without being asked.
