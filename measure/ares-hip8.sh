# measure/ares-hip8.sh - round 5 (ares #514): a rocprofv3 kernel trace of one AHEAD server,
# to tell slow seconds by longer kernels (card or memory state) from slow seconds by wider
# gaps between kernels (how work reaches the card). The maintainer's protocol: no
# performance-level pin, no clock sampler, one server, the three standard requests, then
# the kernel rows rolled up per second by the script from his comment. Whether the flip
# shows up under the profiler at all is itself an answer; the summary records if the
# profiler wrote no kernel rows.
#
# Teardown detail the other plugins do not have: the traced process is the ares server, and
# rocprofv3 sits between it and the PID we recorded. rocprofv3 finalizes the CSVs only when
# its child ends, so the SIGINT goes to the child first and the wrapper is only reaped
# afterwards - TERM-ing the wrapper first would wait forever and never free the card.
# The profiler CSVs land under prof/ in $RUN_DIR, the layout the rollup expects.
#
# Tunables (config.sh): QWEN4_35B (model file), HIP8_RAM (expert store budget, default 20G).
# Artifacts in $RUN_DIR: 35b-trace.* turns and .server.log, prof/** kernel CSV, trace.py,
# trace.txt, hip8-summary.txt.

# shellcheck disable=SC1091
. "$RIG_DIR/measure/ares-common.sh"

: "${QWEN4_35B:=}"
: "${HIP8_RAM:=20G}"

measure_check_config(){
  local bad=0
  [ -f "${QWEN4_35B:-/nonexistent}" ] || { say "ares-hip8: QWEN4_35B missing (config.sh)"; bad=1; }
  ares_hip_check_shared || bad=1
  hip_env
  command -v rocprofv3 >/dev/null 2>&1 || { say "ares-hip8: rocprofv3 not in the ROCm SDK bin"; bad=1; }
  return $bad
}

measure_prepare(){
  hip_env
  export HSA_DISABLE_COREDUMP_ON_EXCEPTION=1
  ( cd "$ARES_HIP_REPO" && cargo build --release -p ares-server ) >> "$RUN_DIR/prepare-build.log" 2>&1
  local rc=$?
  [ "$rc" = 0 ] || { say "ares-hip8: release build failed (see prepare-build.log)"; return 1; }
  hip_prepare_long_prompt || return 1
}

measure_run(){
  hip_env
  export HSA_DISABLE_COREDUMP_ON_EXCEPTION=1
  export ARES_TEST_HIP_AHEAD=1
  cd "$RUN_DIR" || return 1
  HIP_SUMMARY=hip8-summary.txt
  HIP_ASK_TAG=ares-hip8
  : > "$HIP_SUMMARY"

  # The maintainer's command line, with the profiler as the thing ares_up starts.
  cat > "$RUN_DIR/hip8-wrap.sh" <<EOF
#!/bin/sh
exec rocprofv3 --kernel-trace --output-format csv -d prof -o 35b-trace -- "$HIP_BIN" "\$@"
EOF
  chmod +x "$RUN_DIR/hip8-wrap.sh"
  if ! ares_up 3600 "$RUN_DIR/35b-trace.log" --log-file "$RUN_DIR/35b-trace.server.log" \
       --model "$QWEN4_35B" --devices ROCm0 --drafters mtp --context 32768 --ram "$HIP8_RAM"; then
    say "ares-hip8: the traced server did not come up"
    return 1
  fi
  if ! turns 35b-trace 3600; then
    hip8_stop
    say "ares-hip8: a turn failed; the profiler still gets torn down"
    return 1
  fi
  if ! empty_answers 35b-trace; then
    hip8_stop
    say "ares-hip8: an empty answer; the profiler still gets torn down"
    return 1
  fi
  hip8_stop

  # The rollup: kernel CSVs from every directory the profiler wrote, merged under one header
  # so the maintainer's script sees exactly the rows it would read from a single file.
  local csavs="$RUN_DIR/all-kernel-trace.csv" n=0 f
  : > "$csavs"
  for f in "$RUN_DIR"/prof/*/*kernel_trace.csv; do
    [ -e "$f" ] || continue
    if [ "$n" = 0 ]; then cat "$f" > "$csavs"; else tail -n +2 "$f" >> "$csavs"; fi
    n=$((n + 1))
  done
  say "ares-hip8: $n kernel trace file(s), $(wc -l < "$csavs") lines"
  if [ "$n" = 0 ]; then
    say "ares-hip8: the profiler wrote no kernel rows; that is a result, keep the server log"
    return 1
  fi

  # The maintainer's rollup, verbatim.
  cat > "$RUN_DIR/trace.py" <<'PY'
import csv, collections, statistics, sys
rows = sorted((int(r["Start_Timestamp"]), int(r["End_Timestamp"]), r["Kernel_Name"]) for r in csv.DictReader(open(sys.argv[1])))
t0, ends = rows[0][0], 0
busy, gap, by = collections.Counter(), collections.Counter(), collections.defaultdict(list)
for a, b, name in rows:
    s = (a - t0) // 10**9
    busy[s] += max(0, b - max(a, ends)); gap[s] += max(0, a - ends) if ends else 0
    ends = max(ends, b); by[s, name].append(b - a)
for s in sorted(busy):
    print(f"second {s}: busy {busy[s]/1e6:.0f} ms, gaps {gap[s]/1e6:.0f} ms")
    top = sorted(((sum(v), len(v), statistics.median(v), n) for (q, n), v in by.items() if q == s), reverse=True)
    for total, n, median, name in top[:25]:
        print(f"  {total/1e6:8.1f} ms {n:6d} x {median/1e3:8.1f} us  {name[:90]}")
PY
  python3 "$RUN_DIR/trace.py" "$csavs" > "$RUN_DIR/trace.txt" 2> "$RUN_DIR/trace.err"
  local rc=$?
  say "ares-hip8: rollup rc=$rc, trace.txt $(wc -l < "$RUN_DIR/trace.txt") lines"
  [ "$rc" = 0 ] || say "ares-hip8: rollup failed: $(tail -2 "$RUN_DIR/trace.err")"
  return 0
}

# hip8_stop: the traced descendants first (ares exits on its own signal and the profiler
# then finalizes the CSVs), the wrapper only after they are gone. PIDs recorded this run,
# walked off the wrapper's PID; nothing else dies.
hip8_stop(){
  local tree="$SRV" c i p
  for i in $(seq 1 5); do
    c=$(pgrep -P "$(printf '%s' "$tree" | tr ' ' ',')" 2>/dev/null | tr '\n' ' ')
    c=${c# }
    [ -z "$c" ] && break
    tree="$tree $c"
  done
  for p in $(printf '%s\n' $tree | tac); do
    [ "$p" = "$SRV" ] && continue
    kill -INT "$p" 2>/dev/null
  done
  for i in $(seq 1 24); do
    pgrep -P "$SRV" >/dev/null 2>&1 || break
    sleep 5
  done
  for p in $(printf '%s\n' $tree | tac); do
    [ "$p" = "$SRV" ] && continue
    kill -TERM "$p" 2>/dev/null
  done
  sleep 3
  ares_down
}
