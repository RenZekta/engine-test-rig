# measure/ares-hip45.sh - steps 4-5 of hip-testing.md on a free card: the small dense model and
# the 35B mixture, each once through HIP and once through Vulkan, plus three runs of each test
# whose first run failed (the guide asks for three outputs of a suspect test) and the step-3
# re-run of the host-waiting expert tests in the plain build. GPU-riskiest work (the host-wait
# kernels, which fault the card on gfx1201) goes last.
#
# Tunables (config.sh): QWEN35_0_8B, QWEN4_35B (first part of a split gguf), HIP45_SKIP_TESTS.
# Artifacts in $RUN_DIR: re-<test><N>.txt, plain-experts-waited.txt, small-{hip,vulkan}.log and
# answers, 35b-{hip,vulkan}.log and answers, hip45-summary.txt

# shellcheck disable=SC1091
. "$RIG_DIR/measure/ares-common.sh"

: "${QWEN35_0_8B:=}"
: "${QWEN4_35B:=}"
: "${HIP45_SKIP_TESTS:=}"

measure_check_config(){
  local bad=0
  [ -f "${QWEN35_0_8B:-/nonexistent}" ] || { say "ares-hip45: QWEN35_0_8B missing (config.sh)"; bad=1; }
  [ -f "${QWEN4_35B:-/nonexistent}" ]   || { say "ares-hip45: QWEN4_35B missing (config.sh)"; bad=1; }
  ares_hip_check_shared || bad=1
  return $bad
}

measure_prepare(){
  hip_env
  hip_prepare_long_prompt || return 1
}

measure_run(){
  hip_env
  cd "$RUN_DIR" || return 1
  HIP_SUMMARY=hip45-summary.txt
  HIP_ASK_TAG=ares-hip45
  : > "$HIP_SUMMARY"

  # Three runs each of the two first-round failures; the guide wants three outputs of a suspect.
  local i
  if [ -z "${HIP45_SKIP_TESTS:-}" ]; then
  for i in 1 2 3; do
    hip_t_to "re-gpu$i"        gpu        || say "ares-hip45: re-gpu$i failed"
    hip_t_to "re-attention$i"  attention  || say "ares-hip45: re-attention$i failed"
  done
  fi

  # Step 4: small dense model, HIP then Vulkan, same three turns through each.
  ares_up 300 "$RUN_DIR/small-hip.log"    --model "$QWEN35_0_8B" --devices ROCm0  --drafters none && { turns small-hip 900; ares_down; }
  ares_up 300 "$RUN_DIR/small-vulkan.log" --model "$QWEN35_0_8B" --devices Vulkan0 --drafters none && { turns small-vulkan 900; ares_down; }

  # Step 5: the mixture, HIP then Vulkan. mtp first; a --drafters none pass follows so the
  # drafter itself is never the untested variable.
  local m35=""
  for draft in mtp none; do
    ares_up 3600 "$RUN_DIR/35b-hip-$draft.log"    --model "$QWEN4_35B" --devices ROCm0  --drafters $draft --context 32768 --ram 20G && { turns "35b-hip-$draft" 3600; ares_down; m35=$draft; break; }
    say "ares-hip45: 35B HIP with --drafters $draft did not come up"
  done
  [ -n "$m35" ] && ares_up 3600 "$RUN_DIR/35b-vulkan-$m35.log" --model "$QWEN4_35B" --devices Vulkan0 --drafters $m35 --context 32768 --ram 20G && turns "35b-vulkan-$m35" 3600

  # Last and alone: these fault the card on gfx1201; whatever else ran already ran. The cargo
  # line is spelled out because hip_t_plain's artifact name is per-spec, and this one is cited
  # to upstream as plain-experts-waited.txt.
  if [ -z "${HIP45_SKIP_TESTS:-}" ]; then
  say "ares-hip45: host-waiting expert kernels, plain build (may fault the card)"
  ( cd "$ARES_HIP_REPO" && ARES_HIP_PLAIN=1 CARGO_TARGET_DIR=target/plain timeout 3600 \
      cargo test -p ares-cuda --test experts -- --test-threads=1 waited claimed in_ram ) 2>&1 \
    | tee "$RUN_DIR/plain-experts-waited.txt"
  grep -E '^test result:' "$RUN_DIR/plain-experts-waited.txt" | head -1 | sed 's/^/plain-experts-waited: /' >> "$HIP_SUMMARY"
  fi

  say "ares-hip45: done; compare small-hip.t1.answer.json vs small-vulkan.t1.answer.json and the 35B pair"
  return 0
}

measure_done(){
  say "ares-hip45: $HIP_SUMMARY holds per-turn cache_n lines; answers are the *.answer.json files in the run dir"
}
