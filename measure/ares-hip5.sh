# measure/ares-hip5.sh - the follow-up round on a free card, in the order hip-testing.md's
# maintainer asked for after the first RX 9070 XT report: gpu/attention/experts batteries on
# the fixed tree, then
# the speed pairs (35B HIP vs Vulkan, small HIP plain vs GRAPHS), each pair twice. The speed
# beside Vulkan decides whether HIP becomes the default on RDNA 4, so the two passes are not
# a luxury. Experts run last of the batteries and log MemAvailable around themselves: their
# host-waiting faults pinned ~10 GiB of host RAM each on the pre-fix tree, a fault must not
# be repeated, so if one returns the remaining GPU work depends on the free RAM.
#
# Tunables (config.sh): QWEN35_0_8B, QWEN4_35B, HIP5_PAIR_PASSES. Artifacts in $RUN_DIR:
# test-<name>.txt, <pair>.r<N>.log and *.answer.json, hip5-summary.txt

# shellcheck disable=SC1091
. "$RIG_DIR/measure/ares-hip45.sh"

: "${HIP5_PAIR_PASSES:=2}"

measure_check_config(){
  local bad=0
  [ -f "${QWEN35_0_8B:-/nonexistent}" ] || { say "ares-hip5: QWEN35_0_8B missing (config.sh)"; bad=1; }
  [ -f "${QWEN4_35B:-/nonexistent}" ]   || { say "ares-hip5: QWEN4_35B missing (config.sh)"; bad=1; }
  [ -x "${HIP_BIN:-/nonexistent}" ]     || { say "ares-hip5: HIP_BIN not executable (source the ROCm env first)"; bad=1; }
  return $bad
}

measure_prepare(){
  hip_env
  export HSA_DISABLE_COREDUMP_ON_EXCEPTION=1
  python3 "$RIG_DIR/tools/gen-prompt.py" --tokens "$HIP45_LONG_TOKENS" --seed 7 --out "$RUN_DIR/long-prompt.txt" || return 1
}

# avail_note: MemAvailable right now, for the leak watch around the fault-capable battery.
# The name must never be mem_avail_gib: the core's gate compares that integer with -ge, and a
# fractional printout here would make the comparison fail and abort every run (it did, once).
avail_note(){ awk '/MemAvailable/{printf "%.1f", $2/1048576}' /proc/meminfo; }

# t5 <name>: the fixer's own t() - no-fail-fast, one thread, output kept verbatim.
t5(){
  local name="$1"
  say "ares-hip5: battery $name (MemAvailable $(avail_note) GiB)"
  ( cd "$ARES_HIP_REPO" && timeout 1800 cargo test -p ares-cuda --no-fail-fast --test "$name" \
      -- --test-threads=1 ) 2>&1 | tee "$RUN_DIR/test-$name.txt"
  grep -E '^test result:' "$RUN_DIR/test-$name.txt" | sed "s/^/$name: /" >> "$RUN_DIR/hip5-summary.txt"
}

# speed_pair <tag> <ready-seconds> <turn-timeout> [ares flags...]: the fixer's "each server
# started afresh, the same three requests, the pair twice" - one pass through here.
speed_pair(){
  local tag="$1" ready="$2" tmo="$3"; shift 3
  local i
  for i in $(seq 1 "$HIP5_PAIR_PASSES"); do
    if ares_up "$ready" "$RUN_DIR/$tag.r$i.log" --log-file "$RUN_DIR/$tag.r$i.server.log" "$@"; then
      turns "$tag.r$i" "$tmo"
      ares_down
    else
      say "ares-hip5: $tag pass $i did not come up; pass skipped"
    fi
  done
}

measure_run(){
  hip_env
  export HSA_DISABLE_COREDUMP_ON_EXCEPTION=1
  cd "$RUN_DIR" || return 1
  : > hip5-summary.txt
  # ask() appends its cache_n lines to the round-45 name; point it at this round's summary.
  ln -sf hip5-summary.txt hip45-summary.txt

  # Batteries, experts last: its host-waiting kernels faulted the card in the first round.
  t5 gpu
  t5 attention
  t5 experts
  if grep -q 'MEMORY_FAULT\|HSA_STATUS_ERROR_MEMORY' "$RUN_DIR/test-experts.txt"; then
    local avail
    avail=$(avail_note)
    say "ares-hip5: experts faulted again (MemAvailable now $avail GiB); not repeating it"
    # The 35B pair budgets 20 GiB of host RAM for experts; below this the leak would leave
    # the measurement measuring paging, so stop and let the report carry the fault instead.
    awk -v a="$avail" 'BEGIN { exit (a < 30) ? 0 : 1 }' && return 1
  fi

  speed_pair small-hip     300  900  --model "$QWEN35_0_8B" --devices ROCm0  --drafters none
  export ARES_TEST_HIP_GRAPHS=1
  speed_pair small-graphs  300  900  --model "$QWEN35_0_8B" --devices ROCm0  --drafters none
  unset ARES_TEST_HIP_GRAPHS

  speed_pair 35b-hip       3600 3600 --model "$QWEN4_35B" --devices ROCm0   --drafters mtp --context 32768 --ram 20G
  speed_pair 35b-vulkan    3600 3600 --model "$QWEN4_35B" --devices Vulkan0 --drafters mtp --context 32768 --ram 20G

  say "ares-hip5: done; $HIP5_PAIR_PASSES passes of each pair in the r1/r2 logs"
  return 0
}

measure_done(){
  say "ares-hip5: answer texts in *.answer.json, timing lines in *.log / *.server.log"
}
