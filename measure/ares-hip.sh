# measure/ares-hip.sh - the hip-testing.md battery for an AMD card on ares dev/0.2:
# self-check without a model, then the kernel tests against the processor, then the failed
# tests again without matrix cores, then a small dense model once through HIP and once through
# Vulkan. Steps 4/5 of the guide need an interactive read of the answers, so this plugin runs
# 1, 2 and 3 and leaves 4-6 to a human on the transcript it collects.
#
# Tunables (config.sh): ARES_HIP_REPO (git checkout) and ARES_HIP_ROCM (ROCm directory) are
# required; ARES_HIP_GFX names the target (default gfx1201, an RX 9070). Artifacts (all in
# $RUN_DIR): step1-selfcheck.{txt,json,md,log}, test-<name>.txt, plain-<name>.txt, hip-summary.txt

: "${ARES_HIP_REPO:=}"
: "${ARES_HIP_ROCM:=}"
: "${ARES_HIP_GFX:=gfx1201}"
: "${ARES_HIP_TIMEOUT:=1800}"

: "${ARES_BIN:=}"
: "${ARES_HIP_BIN:=${ARES_BIN:-$ARES_HIP_REPO/target/release/ares}}"
HIP_BIN="$ARES_HIP_BIN"

hip_env(){
  export ROCM_PATH=$ARES_HIP_ROCM HIP_PATH=$ARES_HIP_ROCM
  export PATH="$ROCM_PATH/bin:$ROCM_PATH/lib/llvm/bin:$PATH"
  export LD_LIBRARY_PATH="$ROCM_PATH/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
  export ARES_HIP_ARCHS=$ARES_HIP_GFX ARES_TEST_CUDA=1
}

measure_check_config(){
  local bad=0
  { [ -n "${ARES_HIP_REPO:-}" ] && [ -f "$ARES_HIP_REPO/Cargo.toml" ]; } || { say "ares-hip: ARES_HIP_REPO missing (config.sh)"; bad=1; }
  { [ -n "${ARES_HIP_ROCM:-}" ] && [ -f "$ARES_HIP_ROCM/.info/version" ]; } || { say "ares-hip: ARES_HIP_ROCM missing (config.sh)"; bad=1; }
  [ -x "$HIP_BIN" ] || { say "ares-hip: $HIP_BIN not built; cargo build --release -p ares-server"; bad=1; }
  return $bad
}

# CPU-only: the test binaries need compiling, and cargo wants the card untouched to run them.
measure_prepare(){
  hip_env
  ( cd "$ARES_HIP_REPO" && cargo test -p ares-cuda --no-run ) >> "$RUN_DIR/prepare.log" 2>&1
  local rc=$?
  if [ "$rc" != 0 ]; then say "ares-hip: test build failed (see prepare.log)"; return 1; fi
  if ! ( cd "$ARES_HIP_REPO" && ./target/release/ares --list-devices ) > "$RUN_DIR/devices.txt" 2>&1; then
    say "ares-hip: ares --list-devices failed (see devices.txt)"
  fi
  grep -E 'ROCm0|Vulkan0' "$RUN_DIR/devices.txt" 2>/dev/null
  return 0
}

hip_t(){ # hip_t <test> [extra cargo test filters...]   0 only if the whole run passed
  local name="$1"; shift
  local rc=0
  ( cd "$ARES_HIP_REPO" && timeout "$ARES_HIP_TIMEOUT" cargo test -p ares-cuda --no-fail-fast \
      --test "$name" -- --test-threads=1 "$@" ) 2>&1 | tee "$RUN_DIR/test-$name.txt"
  rc=${PIPESTATUS[0]}
  grep -E '^test result:' "$RUN_DIR/test-$name.txt" | head -1 | sed "s/^/$name: /" >> "$RUN_DIR/hip-summary.txt"
  return $rc
}

# A second cargo invocation with filters reuses the target name, so a filtered re-run needs its
# own artifact name; hip_t's file is what the summary greps, so keep the naming explicit here.
hip_t_to(){ # hip_t_to <file-tag> <test> [filters...]
  local tag="$1" name="$2"; shift 2
  local rc=0
  ( cd "$ARES_HIP_REPO" && timeout "$ARES_HIP_TIMEOUT" cargo test -p ares-cuda --no-fail-fast \
      --test "$name" -- --test-threads=1 "$@" ) 2>&1 | tee "$RUN_DIR/test-$tag.txt"
  rc=${PIPESTATUS[0]}
  grep -E '^test result:' "$RUN_DIR/test-$tag.txt" | head -1 | sed "s/^/$tag: /" >> "$RUN_DIR/hip-summary.txt"
  return $rc
}

# Step 3 of the guide: a test that fails with the matrix cores and passes without them has a
# fault in the matrix products, so every failure is re-run in a plain build. The separate
# target dir keeps the two builds from fighting over one cache.
hip_t_plain(){ # hip_t_plain <test> or <test:filter filter...>   the step 3 re-run
  local spec="$1" name="$spec" filters=""
  case "$spec" in *:*) name=${spec%%:*}; filters=${spec#*:} ;; esac
  local rc=0
  say "ares-hip: re-running $spec without the matrix cores"
  ( cd "$ARES_HIP_REPO" && ARES_HIP_PLAIN=1 CARGO_TARGET_DIR=target/plain timeout 3600 \
      cargo test -p ares-cuda --test "$name" -- --test-threads=1 $filters ) 2>&1 | tee "$RUN_DIR/plain-${spec//:/-}.txt"
  rc=${PIPESTATUS[0]}
  grep -E '^test result:' "$RUN_DIR/plain-${spec//:/-}.txt" | head -1 | sed "s/^/plain-$spec: /" >> "$RUN_DIR/hip-summary.txt"
  [ "$rc" = 0 ] && say "ares-hip: $spec passes without the matrix cores: fault is in the matrix products"
}

measure_run(){
  hip_env
  cd "$RUN_DIR" || return 1

  # Step 1: self-check, kernels through HIP, no model. It writes its own json/md/log here.
  say "ares-hip: step 1 self-check quick on ROCm0"
  timeout 3600 "$HIP_BIN" --self-check quick --devices ROCm0 > step1-selfcheck.txt 2>&1
  rc=$?
  { grep -E '"result"|"step"' step1-selfcheck-*.json 2>/dev/null; echo "step1 exit=$rc"; } >> hip-summary.txt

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
  say "ares-hip: summary in $RUN_DIR/hip-summary.txt; step 4/5 (model runs, HIP vs Vulkan) need a human reading the answers - transcripts are on disk"
}
