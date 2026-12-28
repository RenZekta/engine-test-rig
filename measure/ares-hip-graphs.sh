# measure/ares-hip-graphs.sh - round 10 (ares #514): the maintainer's graph switch against
# the one metric Vulkan still wins on. On the dense 27B a one-row step costs 29.6 ms
# through HIP against 25.0 through Vulkan with ~1250 launches each, and
# ARES_TEST_HIP_GRAPHS=1 records a step once as a HIP graph instead of launching each
# kernel; the switch made the 0.8B 7 to 10 % faster on this card. One server
# (DEVS=ROCm0) through his hip-vulkan.sh with the same 27b work as round 9, so the line to
# read is "one reply, no other prompt waits" against 34.2 tokens/s measured without the
# switch. Artifacts under the 27b-graphs prefix land in the run directory; nothing outside
# it is written.

# shellcheck disable=SC1091
. "$RIG_DIR/measure/ares-common.sh"

: "${QWEN38_27B:=}"

measure_check_config(){
  local bad=0
  [ -f "${QWEN38_27B:-/nonexistent}" ] || { say "ares-hip-graphs: QWEN38_27B missing (config.sh)"; bad=1; }
  ares_hip_check_shared || bad=1
  [ -f "$ARES_HIP_REPO/hip-vulkan.sh" ] || { say "ares-hip-graphs: hip-vulkan.sh missing at the checkout root"; bad=1; }
  [ -f "$ARES_HIP_REPO/tools/agent-load.py" ] || { say "ares-hip-graphs: tools/agent-load.py missing"; bad=1; }
  return $bad
}

measure_prepare(){
  hip_env
  export HSA_DISABLE_COREDUMP_ON_EXCEPTION=1
  ( cd "$ARES_HIP_REPO" && cargo build --release -p ares-server ) >> "$RUN_DIR/prepare-build.log" 2>&1
  local rc=$?
  [ "$rc" = 0 ] || { say "ares-hip-graphs: release build failed (see prepare-build.log)"; return 1; }
}

measure_run(){
  hip_env
  export HSA_DISABLE_COREDUMP_ON_EXCEPTION=1
  # hip-vulkan.sh's own readiness curl names 127.0.0.1 without --noproxy
  unset http_proxy https_proxy all_proxy HTTP_PROXY HTTPS_PROXY ALL_PROXY
  HIP_SUMMARY=$RUN_DIR/hip-graphs-summary.txt
  : > "$HIP_SUMMARY"
  cd "$ARES_HIP_REPO" || return 1
  say "ares-hip-graphs: 27b through ROCm0 with graphs on"
  ARES_TEST_HIP_GRAPHS=1 DEVS=ROCm0 bash hip-vulkan.sh "$RUN_DIR/27b-graphs" \
    --model "$QWEN38_27B" --context 65536 --drafters none > "$RUN_DIR/27b-graphs.console.log" 2>&1
  local rc=$?
  echo "27b-graphs rc=$rc ARES_TEST_HIP_GRAPHS=1 DEVS=ROCm0" >> "$HIP_SUMMARY"
  [ "$rc" = 0 ] || say "ares-hip-graphs: leg ended rc=$rc; partial artifacts kept"
  return $rc
}
