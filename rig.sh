#!/usr/bin/env bash
# engine-test-rig - stop a serving engine, measure another one alone on the GPU, restore the
# serving engine on every exit path. This is the core: it knows nothing about any engine.
# Engines live in plugins:
#   serve/<name>.sh    - the engine that occupies the card (and usually the agent's brain)
#   measure/<name>.sh  - the engine under test and its measurement protocol
# Every generated file goes into runs/<stamp>-<tag>/ - cleanup is one `rm -rf` (or `rig.sh clean`).
#
# Usage:
#   rig.sh run     [--serve NAME] [--measure NAME] [--tag TAG] [--run-dir DIR]   (foreground)
#   rig.sh launch  [same args as run]    detached, with the 15-second fuse (see README)
#   rig.sh status  [N]                   STATUS files of the last N runs
#   rig.sh tail    [N]                   tail the last run's log
#   rig.sh clean   [KEEP]                delete old run dirs, keep the newest KEEP (default 5)
set -u
RIG_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

# Outbound (git/HF) needs the DIRECT route if a sandbox SOCKS resets hosts; localhost calls must
# not inherit it either. Both are solved by dropping proxy vars here, in one place.
unset all_proxy ALL_PROXY http_proxy https_proxy HTTP_PROXY HTTPS_PROXY ftp_proxy FTP_PROXY no_proxy NO_PROXY

SERVE=strata
MEASURE=none
TAG=default
RUN_DIR=""
LAUNCH=0

usage(){ sed -n '2,12p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }

case "${1:-}" in
  run)    ;;
  launch) LAUNCH=1 ;;
  status)
    n=${2:-5}
    for d in $(ls -1dt "$RIG_DIR/runs"/*/ 2>/dev/null | head -"$n"); do
      printf '%s -> %s\n' "$(basename "$d")" "$(cat "$d/STATUS" 2>/dev/null || echo '<no status>')"
    done
    exit 0 ;;
  tail)
    last=$(ls -1dt "$RIG_DIR/runs"/*/ 2>/dev/null | head -1)
    [ -n "$last" ] || { echo "no runs yet"; exit 1; }
    tail -n "${2:-40}" "$last/orchestrator.log" 2>/dev/null
    exit 0 ;;
  clean)
    keep=${2:-5}
    i=0
    for d in $(ls -1dt "$RIG_DIR/runs"/*/ 2>/dev/null); do
      i=$((i+1)); [ "$i" -le "$keep" ] && continue
      rm -rf "$d" && echo "removed $d"
    done
    exit 0 ;;
  *) usage ;;
esac
shift
while [ $# -gt 0 ]; do
  case "$1" in
    --serve)   SERVE="$2"; shift 2 ;;
    --measure) MEASURE="$2"; shift 2 ;;
    --tag)     TAG="$2"; shift 2 ;;
    --run-dir) RUN_DIR="$2"; shift 2 ;;
    *) echo "unknown arg: $1" >&2; usage ;;
  esac
done

if [ "$LAUNCH" = 1 ]; then
  # The 15-second fuse is load-bearing: the swap stops the engine, and a caller whose LLM
  # endpoint is that engine must have ended its turn by then - a turn does not survive its
  # own brain going down.
  cd "$RIG_DIR"
  # Held while this turn is still running, so nothing else can take the card before the swap.
  if [ -f config.sh ]; then
    ( LOG="$RIG_DIR/hold.out"; . ./config.sh; . "./serve/$SERVE.sh"; if declare -F serve_hold >/dev/null; then serve_hold; fi )
  fi
  ARGS=$(printf '%q ' run --serve "$SERVE" --measure "$MEASURE" --tag "$TAG")
  setsid nohup bash -c "sleep 15; exec '$RIG_DIR/rig.sh' $ARGS" > "$RIG_DIR/launch.out" 2>&1 < /dev/null & disown
  echo "armed: rig will swap in 15 s, detached. End your turn now and schedule a pickup"
  echo "for ~ the measured duration + 5 min; read runs/<stamp>-$TAG/STATUS when back."
  exit 0
fi

if [ ! -f "$RIG_DIR/config.sh" ]; then
  echo "no config.sh - copying config.example.sh; edit it (paths, ports, gates) and rerun" >&2
  cp "$RIG_DIR/config.example.sh" "$RIG_DIR/config.sh"
  exit 1
fi
# shellcheck disable=SC1091
. "$RIG_DIR/config.sh"
: "${WATCHDOG_INTERVAL_S:=10}"

[ -n "$RUN_DIR" ] || RUN_DIR="$RIG_DIR/runs/$(date +%Y%m%d-%H%M%S)-$TAG"
mkdir -p "$RUN_DIR" || { echo "cannot create $RUN_DIR" >&2; exit 1; }
STATUS="$RUN_DIR/STATUS"; LOG="$RUN_DIR/orchestrator.log"
export RUN_DIR SERVE MEASURE
say(){ echo "[$(date '+%F %T')] $*" >> "$LOG"; }
mark(){ echo "$*" > "$STATUS"; say "STATUS: $*"; }
vram_free_mib(){ python3 -c '
import glob
used=sum(int(open(p).read()) for p in glob.glob("/sys/class/drm/card*/device/mem_info_vram_used"))
tot=sum(int(open(p).read()) for p in glob.glob("/sys/class/drm/card*/device/mem_info_vram_total"))
print((tot-used)//(1024*1024))' 2>/dev/null || echo 0; }
mem_avail_gib(){ awk '/MemAvailable/{print int($2/1048576)}' /proc/meminfo; }
run_hook(){ # run_hook NAME  - call NAME if the sourced plugins defined it
  if declare -F "$1" >/dev/null; then "$1"; return $?; fi
  return 0
}

if [ ! -f "$RIG_DIR/serve/$SERVE.sh" ] || [ ! -f "$RIG_DIR/measure/$MEASURE.sh" ]; then
  echo "missing plugin: serve/$SERVE.sh or measure/$MEASURE.sh" >&2
  echo "available: $(ls "$RIG_DIR/serve" "$RIG_DIR/measure" | tr '\n' ' ')" >&2
  exit 1
fi
# shellcheck disable=SC1090
. "$RIG_DIR/serve/$SERVE.sh"
# shellcheck disable=SC1090
. "$RIG_DIR/measure/$MEASURE.sh"

STOPPED=0
HELD=0
WATCH=""
PENDING_FAIL=""
restore_only(){
  [ -n "${WATCH:-}" ] && kill "$WATCH" 2>/dev/null
  if [ "$STOPPED" = 1 ]; then
    STOPPED=0
    say "restoring the serving engine"
    if serve_restore; then mark "${PENDING_FAIL:-DONE}"; else mark FAILED_SERVE_RESTORE; fi
  fi
  # After the restore, so the serving engine is first in line again.
  if [ "$HELD" = 1 ]; then HELD=0; run_hook serve_release; fi
}
trap 'restore_only' EXIT
trap 'exit 9' HUP INT TERM

say "=== engine-test-rig: serve=$SERVE measure=$MEASURE run=$RUN_DIR ==="
mark RUNNING

# Both plugins may define *_check_config; validate machine facts now, long before the
# serving engine is stopped - a typo in config.sh must not cost anyone their GPU.
run_hook serve_check_config  || { mark FAILED_CONFIG; exit 1; }
run_hook measure_check_config || { mark FAILED_CONFIG; exit 1; }

HELD=1
run_hook serve_hold

# optional prep hook - builds, fetches: anything CPU-only the measure plugin wants done while
# the serving engine is still up and answering. A failure here exits before the engine is touched.
run_hook measure_prepare || { PENDING_FAIL=FAILED_PREPARE; exit 1; }

# once the stop request goes out, assume we own the engine's fate from here on - the trap
# will try to restore it whatever happens next.
serve_stop || { PENDING_FAIL=FAILED_SERVE_STOP; STOPPED=1; exit 1; }
STOPPED=1
run_hook serve_verify_down || { PENDING_FAIL=FAILED_GPU_NOT_FREE; exit 1; }

# keep-down watchdog: something (auto-restart, a curious hand) will try to revive the engine
# mid-measurement; the plugin's own logic decides whether a sighting is a real revive.
( while :; do serve_watchdog_once; sleep "$WATCHDOG_INTERVAL_S"; done ) & WATCH=$!
mark MEASURING

rc=0
measure_run || rc=$?
run_hook measure_done

if [ -n "${WATCH:-}" ]; then kill "$WATCH" 2>/dev/null; WATCH=""; fi
if [ "$rc" != 0 ]; then
  say "measure_run failed with rc=$rc; restoring the serving engine anyway"
  PENDING_FAIL="FAILED_MEASURE(rc=$rc)"
  exit "$rc"
fi
# clean exit: the trap restores the engine and marks DONE.
