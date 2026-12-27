# measure/ares-hip-side.sh - round 8 (ares #514): the maintainer's four-server matrix on
# branch hip/launch-gaps (#572). The two-second raw trace settled the slow sections: the
# model step stays in hardware queue 1 while a second stream of the engine waits for it, and
# HIP moves that stream between queues 2, 3 and 4; while it waits in 3, about five of six
# launches cost some 22 us extra. The branch drops the stream wait by default;
# ARES_TEST_HIP_SIDE_STREAMS=1 brings the old behavior back. Four fresh servers, each with
# the usual three requests, in his order: ahead (8a), ahead+side-streams = the old way (8b),
# ahead again as a drift check (8c), plain split with neither switch (8d).
#
# Artifacts are exactly what he asked for: the four server logs under the names from his
# s() (8a-ahead.log, ...), written by the server's own --log-file; ares_up's stdout goes to
# $tag.stdout.log so the server's file stays clean for shipping. hip-side-summary.txt records
# the environment each server actually ran with. No profile parsing here: the profile line
# format gains a HIP-request suffix with this build, so the section rollup is done offline
# against the real lines instead of guessed in the plugin.

# shellcheck disable=SC1091
. "$RIG_DIR/measure/ares-common.sh"

: "${QWEN4_35B:=}"

measure_check_config(){
  local bad=0
  [ -f "${QWEN4_35B:-/nonexistent}" ] || { say "ares-hip-side: QWEN4_35B missing (config.sh)"; bad=1; }
  ares_hip_check_shared || bad=1
  return $bad
}

measure_prepare(){
  hip_env
  export HSA_DISABLE_COREDUMP_ON_EXCEPTION=1
  ( cd "$ARES_HIP_REPO" && cargo build --release -p ares-server ) >> "$RUN_DIR/prepare-build.log" 2>&1
  local rc=$?
  [ "$rc" = 0 ] || { say "ares-hip-side: release build failed (see prepare-build.log)"; return 1; }
  hip_prepare_long_prompt || return 1
}

measure_run(){
  hip_env
  export HSA_DISABLE_COREDUMP_ON_EXCEPTION=1
  cd "$RUN_DIR" || return 1
  HIP_SUMMARY=hip-side-summary.txt
  : > "$HIP_SUMMARY"
  local spec tag mode
  # 8b is deliberately second: if the old way still reproduces, the fast/slow pair brackets
  # any machine drift instead of only trailing it.
  for spec in '8a-ahead:ahead' '8b-side-streams:ahead+side' '8c-ahead:ahead' '8d-split:none'; do
    tag=${spec%%:*}; mode=${spec##*:}
    # the switches are per-server; an unset between servers is what makes 8d the control
    unset ARES_TEST_HIP_AHEAD ARES_TEST_HIP_SIDE_STREAMS
    case $mode in
      ahead)     export ARES_TEST_HIP_AHEAD=1 ;;
      'ahead+side') export ARES_TEST_HIP_AHEAD=1 ARES_TEST_HIP_SIDE_STREAMS=1 ;;
    esac
    echo "server $tag mode=$mode ARES_TEST_HIP_AHEAD=${ARES_TEST_HIP_AHEAD:-unset} ARES_TEST_HIP_SIDE_STREAMS=${ARES_TEST_HIP_SIDE_STREAMS:-unset}" >> "$HIP_SUMMARY"
    if ! ares_up 3600 "$RUN_DIR/$tag.stdout.log" --log-file "$RUN_DIR/$tag.log" \
         --model "$QWEN4_35B" --devices ROCm0 --drafters mtp --context 32768 --ram 20G; then
      say "ares-hip-side: $tag server did not come up"
      return 1
    fi
    if ! turns "$tag" 3600 || ! empty_answers "$tag"; then
      ares_down
      say "ares-hip-side: $tag had a failed or empty turn"
      return 1
    fi
    ares_down
    sleep 5
  done
  return 0
}
