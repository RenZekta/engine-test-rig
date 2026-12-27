# measure/ares-hip9.sh - round 6 (ares #514): does the COMPUTE power profile remove the slow
# sections? The kernel trace said the slow state pays a ~14 us floor for every launch that
# follows a short pause, which smells like a wake-up price inside the card, not a clock
# change; the maintainer's probe is the driver's compute power profile: manual performance
# level plus profile 5 (COMPUTE), then the plain AHEAD server without a profiler, alternating
# profile-on and profile-off cycles so a drift of the machine cannot masquerade as the effect.
#
# sysfs writes go through sudo tee to exactly the two files the sudoers drop-in allows
# (power_dpm_force_performance_level, pp_power_profile_mode); the maintainer's sequence is
# manual+5 to arm, auto to disarm. measure_done disarms on every exit path, including a
# failed cycle - the card must not be left pinned for the next occupant.
#
# Tunables (config.sh): QWEN4_35B (model file), HIP9_CYCLES (server cycles, default 6; odd
# cycles run under the profile, even ones at baseline). Artifacts: 35b-prof.rN turns and
# logs, hip9-summary.txt with the sysfs read-back per cycle.

# shellcheck disable=SC1091
. "$RIG_DIR/measure/ares-common.sh"

: "${QWEN4_35B:=}"
: "${HIP9_CYCLES:=6}"

# the drm card owning the GPU the engine will run on; same file the r4 clock sampler read
hip9_card(){ dirname "$(ls /sys/class/drm/card*/device/pp_dpm_sclk 2>/dev/null | head -1)"; }

measure_check_config(){
  local bad=0 c
  [ -f "${QWEN4_35B:-/nonexistent}" ] || { say "ares-hip9: QWEN4_35B missing (config.sh)"; bad=1; }
  ares_hip_check_shared || bad=1
  c=$(hip9_card)
  [ -n "$c" ] && [ -w "$c/pp_power_profile_mode" -o -e "$c/pp_power_profile_mode" ] \
    || { say "ares-hip9: no pp_power_profile_mode under any drm card"; bad=1; }
  [ -n "$c" ] && grep -q 'COMPUTE' "$c/pp_power_profile_mode" 2>/dev/null \
    || { say "ares-hip9: the driver lists no COMPUTE profile"; bad=1; }
  sudo -n -l 2>/dev/null | grep -q 'pp_power_profile_mode' \
    || { say "ares-hip9: sudo tee to pp_power_profile_mode is not passwordless"; bad=1; }
  return $bad
}

measure_prepare(){
  hip_env
  export HSA_DISABLE_COREDUMP_ON_EXCEPTION=1
  ( cd "$ARES_HIP_REPO" && cargo build --release -p ares-server ) >> "$RUN_DIR/prepare-build.log" 2>&1
  local rc=$?
  [ "$rc" = 0 ] || { say "ares-hip9: release build failed (see prepare-build.log)"; return 1; }
  hip_prepare_long_prompt || return 1
}

# hip9_profile on|off: the maintainer's arm/disarm sequence; every write is verified by
# reading the file back, and the read-back lands in the summary because a silently ignored
# write is the failure mode this round must not produce.
hip9_profile(){
  local want="$1" c; c=$(hip9_card)
  if [ "$want" = on ]; then
    echo manual | sudo -n tee "$c/power_dpm_force_performance_level" >/dev/null
    echo 5 | sudo -n tee "$c/pp_power_profile_mode" >/dev/null
  else
    echo auto | sudo -n tee "$c/power_dpm_force_performance_level" >/dev/null
  fi
  local prof
  prof=$(grep '*' "$c/pp_power_profile_mode" 2>/dev/null | grep -o '[A-Z_]*\*' | head -1)
  say "ares-hip9: power=$(cat "$c/power_dpm_force_performance_level") profile=${prof:-none}"
}

measure_run(){
  hip_env
  export HSA_DISABLE_COREDUMP_ON_EXCEPTION=1
  export ARES_TEST_HIP_AHEAD=1
  cd "$RUN_DIR" || return 1
  HIP_SUMMARY=hip9-summary.txt
  : > "$HIP_SUMMARY"
  local i tag=35b-prof c; c=$(hip9_card)
  for i in $(seq 1 "$HIP9_CYCLES"); do
    if [ $((i % 2)) = 1 ]; then hip9_profile on; else hip9_profile off; fi
    { echo "cycle $i state=$([ $((i % 2)) = 1 ] && echo profile || echo baseline)"
      grep '*' "$c/pp_power_profile_mode" 2>/dev/null
      cat "$c/power_dpm_force_performance_level" 2>/dev/null; } >> "$HIP_SUMMARY"
    if ! ares_up 3600 "$RUN_DIR/$tag.r$i.log" --log-file "$RUN_DIR/$tag.r$i.server.log" \
         --model "$QWEN4_35B" --devices ROCm0 --drafters mtp --context 32768 --ram 20G; then
      say "ares-hip9: cycle $i server did not come up"
      return 1
    fi
    if ! turns "$tag.r$i" 3600 || ! empty_answers "$tag.r$i"; then
      ares_down
      say "ares-hip9: cycle $i had a failed or empty turn"
      return 1
    fi
    ares_down
    sleep 5
  done
  return 0
}

# measure_done: the invariant - the card goes back to auto whatever happened above.
measure_done(){
  local c; c=$(hip9_card)
  [ -n "$c" ] || return 0
  echo auto | sudo -n tee "$c/power_dpm_force_performance_level" >/dev/null 2>&1
  say "ares-hip9: power_dpm_force_performance_level back to auto" >> "${HIP_SUMMARY:-/dev/stderr}" 2>/dev/null
}
