# measure/ares-hip7.sh - round 4 (ares #514): the two-speed question, decided with the card's
# clocks pinned and sampled. Round 3 showed plain HIP decode steps alternating about 12 and
# 21 ms inside a single server, and the switch had no owner - the expert store's wait and
# the card's response both doubled while kernel-launch time stayed flat. The maintainer's
# protocol attributes it: one pass at the default (auto) power-management level so the
# state change can be seen, then the performance level forced high and HIP, HIP_AHEAD and
# an equal-VRAM Vulkan run each three times - if the short steps survive the pin, the card
# (not the switch) set the speed, and the HIP-vs-Vulkan comparison gets its fair footing.
# Every half second of the measurement, the active clock states land in clocks.log.
#
# Requires passwordless `sudo -n tee` on the sysfs performance-level file - a sudoers line
# scoped to that one path. The config validator proves the write works long before the
# serving engine is touched; the level returns to auto from measure_done, which runs on the
# failure path too, so a stopped ladder never leaves the card pinned.
#
# Tunables (config.sh): QWEN4_35B (model file), HIP7_PINNED_PASSES (passes per config once
# pinned, default 3). Artifacts in $RUN_DIR: 35b-hip-auto.r1, 35b-hip.rN, 35b-hip-ahead.rN,
# 35b-vulkan.rN with their .log/.server.log and turn files, clocks.log, hip7-summary.txt.

# shellcheck disable=SC1091
. "$RIG_DIR/measure/ares-common.sh"

: "${QWEN4_35B:=}"
: "${HIP7_PINNED_PASSES:=3}"

# The card exposing pp_dpm_sclk also owns the performance level; no other discovery exists.
ares_gpu_perf_dir(){ dirname "$(ls /sys/class/drm/card*/device/pp_dpm_sclk 2>/dev/null | head -1)"; }

# ares_gpu_perf <level>: high pins the clocks, auto hands them back to the driver. tee echoes
# the level back, so the logged line shows what the file holds, not just that the write ended.
ares_gpu_perf(){
  printf '%s\n' "$1" | sudo -n tee "$(ares_gpu_perf_dir)/power_dpm_force_performance_level" 2>&1 \
      | tail -1 >> "$LOG"
}

# gpu_clocks_sample: one timestamped line per half second naming every active clock state;
# it runs until measure_done kills it by this PID.
gpu_clocks_sample(){
  local d
  d=$(ares_gpu_perf_dir)
  while :; do
    printf '%s %s\n' "$(date -u +%FT%T.%3N)" \
      "$(grep -h -F '*' "$d"/pp_dpm_sclk "$d"/pp_dpm_mclk "$d"/pp_dpm_pcie 2>/dev/null | tr '\n' ' ')"
    sleep 0.5
  done
}

measure_check_config(){
  local bad=0 f cur
  [ -f "${QWEN4_35B:-/nonexistent}" ] || { say "ares-hip7: QWEN4_35B missing (config.sh)"; bad=1; }
  ares_hip_check_shared || bad=1
  f=$(ares_gpu_perf_dir)/power_dpm_force_performance_level
  cur=$(cat "$f" 2>/dev/null)
  if [ -z "$cur" ] || ! printf '%s\n' "$cur" | sudo -n tee "$f" >/dev/null 2>&1; then
    say "ares-hip7: cannot write $f without a password; a sudoers line scoped to 'tee $f' is required"
    bad=1
  fi
  return $bad
}

measure_prepare(){
  hip_env
  export HSA_DISABLE_COREDUMP_ON_EXCEPTION=1
  ( cd "$ARES_HIP_REPO" && cargo build --release -p ares-server ) >> "$RUN_DIR/prepare-build.log" 2>&1
  local rc=$?
  [ "$rc" = 0 ] || { say "ares-hip7: release build failed (see prepare-build.log)"; return 1; }
  hip_prepare_long_prompt || return 1
}

# hip7_pass <tag> <pass> [extra ares flags...]: one fresh HIP server, the three-request
# protocol, nonzero at the first failure (the maintainer's protocol stops at a wrong answer).
hip7_pass(){
  local tag="$1" i="$2"; shift 2
  local f
  f=$(ares_gpu_perf_dir)/power_dpm_force_performance_level
  say "ares-hip7: $tag pass $i (level $(cat "$f"), MemAvailable $(avail_note) GiB)"
  if ! ares_up 3600 "$RUN_DIR/$tag.r$i.log" --log-file "$RUN_DIR/$tag.r$i.server.log" \
       --model "$QWEN4_35B" --devices ROCm0 --drafters mtp --context 32768 "$@"; then
    say "ares-hip7: $tag pass $i did not come up; stopping"
    return 1
  fi
  if ! turns "$tag.r$i" 3600; then
    ares_down
    say "ares-hip7: a turn failed in $tag pass $i; stopping"
    return 1
  fi
  if ! empty_answers "$tag.r$i"; then
    ares_down
    say "ares-hip7: an empty answer in $tag pass $i; stopping"
    return 1
  fi
  ares_down
  return 0
}

# hip7_vulkan <pass>: one fresh Vulkan server on the same VRAM budget as round 3's equal
# comparison, same three requests, same stop rule.
hip7_vulkan(){
  local i="$1"
  say "ares-hip7: 35b-vulkan pass $i (MemAvailable $(avail_note) GiB)"
  if ! ares_up 3600 "$RUN_DIR/35b-vulkan.r$i.log" --log-file "$RUN_DIR/35b-vulkan.r$i.server.log" \
       --model "$QWEN4_35B" --devices Vulkan0 --drafters mtp --context 32768 --ram 20G --vram 14G; then
    say "ares-hip7: 35b-vulkan pass $i did not come up; stopping"
    return 1
  fi
  if ! turns "35b-vulkan.r$i" 3600; then
    ares_down
    say "ares-hip7: a turn failed in 35b-vulkan pass $i; stopping"
    return 1
  fi
  if ! empty_answers "35b-vulkan.r$i"; then
    ares_down
    say "ares-hip7: an empty answer in 35b-vulkan pass $i; stopping"
    return 1
  fi
  ares_down
  return 0
}

measure_run(){
  hip_env
  export HSA_DISABLE_COREDUMP_ON_EXCEPTION=1
  cd "$RUN_DIR" || return 1
  HIP_SUMMARY=hip7-summary.txt
  HIP_ASK_TAG=ares-hip7
  : > "$HIP_SUMMARY"

  gpu_clocks_sample > "$RUN_DIR/clocks.log" &
  CLOCK_PID=$!

  # The auto pass exists to be disturbed: it may show both step speeds in one server, and
  # clocks.log holds the card's side of every one of those seconds.
  ares_gpu_perf auto
  hip7_pass 35b-hip-auto 1 --ram 20G || return 1

  ares_gpu_perf high
  local i
  for i in $(seq 1 "$HIP7_PINNED_PASSES"); do
    hip7_pass 35b-hip "$i" --ram 20G || return 1
    export ARES_TEST_HIP_AHEAD=1
    hip7_pass 35b-hip-ahead "$i" --ram 20G || { unset ARES_TEST_HIP_AHEAD; return 1; }
    unset ARES_TEST_HIP_AHEAD
    hip7_vulkan "$i" || return 1
  done
  return 0
}

measure_done(){
  # Runs on the failure path too: a stopped ladder never leaves the card pinned, and the
  # sampler dies with the run whether the protocol finished or not.
  ares_gpu_perf auto
  if [ -n "${CLOCK_PID:-}" ]; then kill "$CLOCK_PID" 2>/dev/null; CLOCK_PID=""; fi
  say "ares-hip7: performance level back to auto; clocks sampled in clocks.log"
}
