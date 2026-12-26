# measure/ares-hip6.sh - the expert-serving ladder for Qwen4-35B on the fixed pricing tree
# (hip-testing follow-up, round 3): seven configs, each answering who serves the experts that
# do not fit in VRAM - the default (pricing now measured, so RAM reads should happen on the
# card itself), READ_IN_RAM=never (force the old CPU path), HIP_AHEAD (no host waits where a
# layer does not need them), AHEAD+GRAPHS (those layers recorded as HIP graphs), a tighter
# VRAM budget, and two low-RAM configs where most spilled experts live on the SSD. A Vulkan
# run with HIP's VRAM budget closes the comparison the desktop-reserve difference opened.
#
# The maintainer's protocol stops at the first failed or empty answer, so every ladder pair
# below returns nonzero on a server that will not come up, a turn that is not http 200, or an
# answer with nothing in it; the run then ends for the report rather than plowing on.
#
# Tunables (config.sh): QWEN4_35B, HIP6_PAIR_PASSES (passes per config, default 2).
# Artifacts in $RUN_DIR: <config>.r<N>.log and *.server.log, answers, hip6-summary.txt

# shellcheck disable=SC1091
. "$RIG_DIR/measure/ares-common.sh"

: "${QWEN4_35B:=}"
: "${HIP6_PAIR_PASSES:=2}"

measure_check_config(){
  local bad=0
  [ -f "${QWEN4_35B:-/nonexistent}" ] || { say "ares-hip6: QWEN4_35B missing (config.sh)"; bad=1; }
  ares_hip_check_shared || bad=1
  return $bad
}

measure_prepare(){
  hip_env
  export HSA_DISABLE_COREDUMP_ON_EXCEPTION=1
  # CPU-only: the release binary for the checked-out tree, and the 8k filler for turn 2.
  ( cd "$ARES_HIP_REPO" && cargo build --release -p ares-server ) >> "$RUN_DIR/prepare-build.log" 2>&1
  local rc=$?
  [ "$rc" = 0 ] || { say "ares-hip6: release build failed (see prepare-build.log)"; return 1; }
  hip_prepare_long_prompt || return 1
}

avail_note(){ awk '/MemAvailable/{printf "%.1f", $2/1048576}' /proc/meminfo; }

# empty_answers <prefix>: an http 200 with neither content nor reasoning means the generation
# produced nothing; the protocol calls that a wrong answer, so treat it as a stop too.
empty_answers(){
  local p="$1"
  python3 - "$p.t1" "$p.t2" "$p.t3" <<'EOF'
import json, sys
rc = 0
for tag in sys.argv[1:]:
    try:
        m = json.load(open(f"{tag}.answer.json"))["choices"][0]["message"]
        if not ((m.get("content") or "") + (m.get("reasoning_content") or "")).strip():
            print(f"{tag}: empty answer"); rc = 1
    except Exception as e:
        print(f"{tag}: unreadable answer ({e})"); rc = 1
sys.exit(rc)
EOF
}

# ladder_pair <tag> [extra ares flags...]: HIP6_PAIR_PASSES fresh servers of one config,
# three requests each, stop nonzero at the first failure (the caller ends the run).
ladder_pair(){
  local tag="$1"; shift
  local i
  for i in $(seq 1 "$HIP6_PAIR_PASSES"); do
    say "ares-hip6: $tag pass $i (MemAvailable $(avail_note) GiB)"
    if ! ares_up 3600 "$RUN_DIR/$tag.r$i.log" --log-file "$RUN_DIR/$tag.r$i.server.log" \
         --model "$QWEN4_35B" --devices ROCm0 --drafters mtp --context 32768 "$@"; then
      say "ares-hip6: $tag pass $i did not come up; stopping the ladder"
      return 1
    fi
    if ! turns "$tag.r$i" 3600; then
      ares_down
      say "ares-hip6: a turn failed in $tag pass $i; stopping the ladder"
      return 1
    fi
    if ! empty_answers "$tag.r$i"; then
      ares_down
      say "ares-hip6: an empty answer in $tag pass $i; stopping the ladder"
      return 1
    fi
    ares_down
  done
  return 0
}

measure_run(){
  hip_env
  export HSA_DISABLE_COREDUMP_ON_EXCEPTION=1
  cd "$RUN_DIR" || return 1
  HIP_SUMMARY=hip6-summary.txt
  HIP_ASK_TAG=ares-hip6
  : > "$HIP_SUMMARY"

  # The ladder in the maintainer's order; env switches are set per line and cleared right
  # after, so no config silently inherits the previous one's hypothesis.
  ladder_pair 35b-hip --ram 20G || return 1

  export ARES_TEST_READ_IN_RAM=never
  ladder_pair 35b-hip-never --ram 20G || return 1
  unset ARES_TEST_READ_IN_RAM

  export ARES_TEST_HIP_AHEAD=1
  ladder_pair 35b-hip-ahead --ram 20G || return 1
  export ARES_TEST_HIP_GRAPHS=1
  ladder_pair 35b-hip-graphs --ram 20G || return 1
  unset ARES_TEST_HIP_AHEAD ARES_TEST_HIP_GRAPHS

  ladder_pair 35b-hip-15g --ram 20G --vram 15G || return 1
  ladder_pair 35b-hip-small --ram 4G || return 1

  export ARES_TEST_READ_IN_RAM=never
  ladder_pair 35b-hip-small-never --ram 4G || return 1
  unset ARES_TEST_READ_IN_RAM

  # One Vulkan run on HIP's VRAM budget, so the desktop reserve is no longer the confound.
  if ares_up 3600 "$RUN_DIR/35b-vulkan-14g.log" --log-file "$RUN_DIR/35b-vulkan-14g.server.log" \
       --model "$QWEN4_35B" --devices Vulkan0 --drafters mtp --context 32768 --ram 20G --vram 14G; then
    turns 35b-vulkan-14g 3600 || say "ares-hip6: the Vulkan run had a failed turn; report the heads"
    ares_down
  else
    say "ares-hip6: the Vulkan run did not come up; the HIP ladder stands on its own"
  fi

  say "ares-hip6: done; expert-serving breakdowns and step profiles are in *.server.log"
  return 0
}

measure_done(){
  say "ares-hip6: heads of every answer in the log lines tagged ares-hip6; timing in *.log"
}
