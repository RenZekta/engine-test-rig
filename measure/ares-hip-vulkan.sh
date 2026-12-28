# measure/ares-hip-vulkan.sh - round 9 (ares #514): the maintainer's HIP against Vulkan
# comparison on the same card with the same work, the question being whether HIP can become
# the default backend for Radeon cards from RDNA 2 on. His script hip-vulkan.sh is saved at
# the checkout root and run from there, because it names tools/agent-load.py relative to the
# checkout; the artifact prefix passed to it is absolute ($RUN_DIR), so every .json, .log
# and .txt lands in the run directory and nothing outside it is written.
#
# Each leg starts four servers in turn - HIP, Vulkan, Vulkan, HIP - and gives each the same
# three pieces of work (one warm reply, one ~35K-token prompt, four agents at once). The two
# runs of one device are the chance check, so the plugin adds nothing: the alternation and
# the shapes are the protocol. 35b is the leg that must run; a 27b leg with a dense model
# that fits the card is his second command, and its failure is kept as an artifact rather
# than failed for the whole round - the protocol says to leave it out and say which.

# shellcheck disable=SC1091
. "$RIG_DIR/measure/ares-common.sh"

: "${QWEN4_35B:=}"
: "${QWEN38_27B:=}"

measure_check_config(){
  local bad=0
  [ -f "${QWEN4_35B:-/nonexistent}" ] || { say "ares-hip-vulkan: QWEN4_35B missing (config.sh)"; bad=1; }
  ares_hip_check_shared || bad=1
  [ -f "$ARES_HIP_REPO/hip-vulkan.sh" ] || { say "ares-hip-vulkan: hip-vulkan.sh missing at the checkout root"; bad=1; }
  [ -f "$ARES_HIP_REPO/tools/agent-load.py" ] || { say "ares-hip-vulkan: tools/agent-load.py missing"; bad=1; }
  return $bad
}

measure_prepare(){
  hip_env
  export HSA_DISABLE_COREDUMP_ON_EXCEPTION=1
  ( cd "$ARES_HIP_REPO" && cargo build --release -p ares-server ) >> "$RUN_DIR/prepare-build.log" 2>&1
  local rc=$?
  [ "$rc" = 0 ] || { say "ares-hip-vulkan: release build failed (see prepare-build.log)"; return 1; }
}

measure_run(){
  hip_env
  export HSA_DISABLE_COREDUMP_ON_EXCEPTION=1
  # hip-vulkan.sh's own readiness curl names 127.0.0.1 without --noproxy; a leftover
  # all_proxy would make every probe go out and back and the loop spin forever
  unset http_proxy https_proxy all_proxy HTTP_PROXY HTTPS_PROXY ALL_PROXY
  # absolute before the cd: a relative summary would land in the checkout, which is not
  # this plugin's to write into
  HIP_SUMMARY=$RUN_DIR/hip-vulkan-summary.txt
  : > "$HIP_SUMMARY"
  cd "$ARES_HIP_REPO" || return 1

  say "ares-hip-vulkan: 35b leg (ROCm0 Vulkan0 Vulkan0 ROCm0)"
  bash hip-vulkan.sh "$RUN_DIR/35b" --model "$QWEN4_35B" --context 131072 --ram 20G --drafters mtp \
    > "$RUN_DIR/35b.console.log" 2>&1
  local rc=$?
  echo "35b leg rc=$rc" >> "$HIP_SUMMARY"
  if [ "$rc" != 0 ]; then
    say "ares-hip-vulkan: the 35b leg ended rc=$rc; it is the one that matters, stopping"
    return $rc
  fi

  if [ -f "${QWEN38_27B:-/nonexistent}" ]; then
    say "ares-hip-vulkan: 27b leg"
    bash hip-vulkan.sh "$RUN_DIR/27b" --model "$QWEN38_27B" --context 65536 --drafters none \
      > "$RUN_DIR/27b.console.log" 2>&1
    rc=$?
    echo "27b leg rc=$rc" >> "$HIP_SUMMARY"
    [ "$rc" = 0 ] || say "ares-hip-vulkan: 27b leg ended rc=$rc; partial artifacts kept, report which leg"
  else
    say "ares-hip-vulkan: no dense model configured for the second leg, running 35b only"
    echo "27b leg skipped: QWEN38_27B unset" >> "$HIP_SUMMARY"
  fi
  return 0
}
