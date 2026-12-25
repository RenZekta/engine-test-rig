# measure/ares-hip.sh - the hip-testing.md battery for an AMD card on ares dev/0.2:
# self-check without a model, then the kernel tests against the processor, then the failed
# tests again without matrix cores. Steps 4/5 of the guide need an interactive read of the
# answers, so this plugin runs 1, 2 and 3 and leaves 4-6 to a human on the transcript it
# collects. The shared helpers (env, cargo test wrappers, validators) live in ares-common.sh.
#
# Artifacts (all in $RUN_DIR): step1-selfcheck.{txt,json,md,log}, test-<name>.txt,
# plain-<name>.txt, hip-summary.txt

# shellcheck disable=SC1091
. "$RIG_DIR/measure/ares-common.sh"

measure_check_config(){ ares_hip_check_shared; }

# CPU-only: the test binaries need compiling, and cargo wants the card untouched to run them.
measure_prepare(){
  hip_env
  ( cd "$ARES_HIP_REPO" && cargo test -p ares-cuda --no-run ) >> "$RUN_DIR/prepare.log" 2>&1
  local rc=$?
  if [ "$rc" != 0 ]; then say "ares-hip: test build failed (see prepare.log)"; return 1; fi
  if ! ( cd "$ARES_HIP_REPO" && "$HIP_BIN" --list-devices ) > "$RUN_DIR/devices.txt" 2>&1; then
    say "ares-hip: ares --list-devices failed (see devices.txt)"
  fi
  grep -E 'ROCm0|Vulkan0' "$RUN_DIR/devices.txt" 2>/dev/null
  return 0
}

measure_run(){
  hip_env
  cd "$RUN_DIR" || return 1
  HIP_SUMMARY=hip-summary.txt

  # Step 1: self-check, kernels through HIP, no model. It writes its own json/md/log here.
  say "ares-hip: step 1 self-check quick on ROCm0"
  timeout 3600 "$HIP_BIN" --self-check quick --devices ROCm0 > step1-selfcheck.txt 2>&1
  rc=$?
  { grep -E '"result"|"step"' step1-selfcheck-*.json 2>/dev/null; echo "step1 exit=$rc"; } >> "$HIP_SUMMARY"

  # Step 2: the battery, in guide order; each leans on the ones before.
  local failures=""
  for name in gpu mmvq mmvq_two layout prefill layers attention far_blocks sampler \
              expert_rows q4 dflash lora tower; do
    say "ares-hip: step 2 $name"
    hip_t "$name" || failures="$failures $name"
  done
  # The experts battery first without the host-waiting kernels...
  say "ares-hip: step 2 experts (host-waiting ones skipped)"
  hip_t experts --skip waited --skip claimed --skip in_ram || failures="$failures experts"
  # ...then those three alone and last: they may hang for minutes, and a hang holds the card.
  say "ares-hip: step 2 experts host-waiting (may hang)"
  hip_t experts waited claimed in_ram || failures="$failures experts-waited"

  # Step 3: anything that failed goes against the plain build.
  local name
  for name in $failures; do hip_t_plain "$name"; done

  say "ares-hip: failures:$failures"
  [ -z "$failures" ] || return 1
  return 0
}

measure_done(){
  grep -E '^test result:' "$RUN_DIR"/test-*.txt | sed 's/.*test-\(.*\)\.txt:/\1: /' >> "$RUN_DIR/hip-summary.txt" 2>/dev/null
  say "ares-hip: summary in $RUN_DIR/hip-summary.txt; steps 4/5 (HIP-vs-Vulkan server pairs) are measure/ares-hip45.sh"
}
