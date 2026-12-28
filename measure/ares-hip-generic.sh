# measure/ares-hip-generic.sh - round 11 (ares #514): the generic RDNA 4 path, the last leg
# before HIP becomes the default there. Everything measured so far was built with
# ARES_HIP_ARCHS=gfx1201; a build without it carries only gfx12-generic kernels, and that
# code has never run on a card. One build, the four kernel tests in their order (stop at the
# first failure; its output is the finding), then hip-vulkan.sh with ROCm0 only on the 35B.
# The question is whether `four` lands near the 25 turns a minute the gfx1201 build made.
#
# hip_env exports the machine's arch by default, so the plugin unsets it after sourcing the
# library; forgetting that would measure the tuned build again. The kernel tests touch the
# GPU and therefore run under measure, not prepare, where the serving engine still answers.

# shellcheck disable=SC1091
. "$RIG_DIR/measure/ares-common.sh"

: "${QWEN4_35B:=}"

measure_check_config(){
  local bad=0
  [ -f "${QWEN4_35B:-/nonexistent}" ] || { say "ares-hip-generic: QWEN4_35B missing (config.sh)"; bad=1; }
  ares_hip_check_shared || bad=1
  [ -f "$ARES_HIP_REPO/hip-vulkan.sh" ] || { say "ares-hip-generic: hip-vulkan.sh missing at the checkout root"; bad=1; }
  [ -f "$ARES_HIP_REPO/tools/agent-load.py" ] || { say "ares-hip-generic: tools/agent-load.py missing"; bad=1; }
  return $bad
}

measure_prepare(){
  hip_env
  unset ARES_HIP_ARCHS
  export HSA_DISABLE_COREDUMP_ON_EXCEPTION=1
  ( cd "$ARES_HIP_REPO" && cargo build --release -p ares-server ) >> "$RUN_DIR/prepare-build.log" 2>&1
  local rc=$?
  [ "$rc" = 0 ] || { say "ares-hip-generic: generic release build failed (see prepare-build.log)"; return 1; }
}

measure_run(){
  hip_env
  unset ARES_HIP_ARCHS
  export HSA_DISABLE_COREDUMP_ON_EXCEPTION=1
  unset http_proxy https_proxy all_proxy HTTP_PROXY HTTPS_PROXY ALL_PROXY
  HIP_SUMMARY=$RUN_DIR/hip-generic-summary.txt
  : > "$HIP_SUMMARY"
  cd "$ARES_HIP_REPO" || return 1

  # the order is his; hip_t records each result line into the summary and tees the output
  local t
  for t in mmvq prefill attention expert_rows; do
    if ! hip_t "$t"; then
      say "ares-hip-generic: test $t failed on the generic build; stopping, its output is the finding"
      echo "stopped at: $t" >> "$HIP_SUMMARY"
      return 1
    fi
  done

  DEVS=ROCm0 bash hip-vulkan.sh "$RUN_DIR/35b-generic" --model "$QWEN4_35B" \
    --context 131072 --ram 20G --drafters mtp > "$RUN_DIR/35b-generic.console.log" 2>&1
  local rc=$?
  echo "35b-generic rc=$rc DEVS=ROCm0 generic build" >> "$HIP_SUMMARY"
  [ "$rc" = 0 ] || say "ares-hip-generic: 35b-generic ended rc=$rc; partial artifacts kept"
  return $rc
}
