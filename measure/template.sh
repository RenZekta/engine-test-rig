# measure/<your-engine>.sh - template for a measurement plugin.
#
# The core (rig.sh) sources this file after serve/<name>.sh and then calls, in order:
#
#   measure_prepare    optional, runs BEFORE the serving engine is stopped. Use it for
#                      CPU-only work (git fetch, cargo build, downloads): a failure here
#                      means the serving engine was never touched. May be omitted.
#   measure_run        REQUIRED. The measurement itself. The GPU is free and the
#                      keep-down watchdog is running. Every artifact you write goes into
#                      $RUN_DIR - the core owns the directory, you own what's inside.
#                      Return non-zero to fail the run; the core still restores the engine.
#   measure_done       optional, runs after measure_run, before restore. Summaries, greps,
#                      excerpt files.
#
# Free helpers from the core: say (log line), mark (STATUS + log), vram_free_mib,
# mem_avail_gib. Environment: RUN_DIR, SERVE, MEASURE, and your own tunables from config.sh.
#
# The core rules (see README.md):
# - No `set -e`, no ERR traps: a plain `grep -q` miss must not trigger error handling.
# - Kill only processes you started, by their PID. Never pkill by pattern.
# - Local HTTP: curl --noproxy '*' (proxy vars are already unset by the core).
# - The sampler for GPU usage reads /proc/PID/fdinfo/* keys `drm-resident-vram:`/`drm-resident-gtt:`
#   and /sys/class/drm/card*/device/gpu_busy_percent.

: "${MY_PORT:=8123}"          # never fight the serving engine's port

measure_run(){
  say "measure/template: not implemented - edit this file"
  return 1
}
