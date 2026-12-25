# measure/ares-host-after-long.sh - one-stop re-test of a long-context decode collapse on a
# candidate engine branch. Three cargo tests (driver and engine evidence), then the short->long
# ->short repro twice: once with the model's drafters, once with --drafters none. Optional
# final rounds replay a shorter long prompt against both the candidate binary and a saved
# binary of the baseline, so the per-step cost at depth can be split between the bug and
# ordinary attention. The protocol shape is the rig's standard benchmark sequence (S1->L1->S2,
# mem sampler, file-based request bodies; see AGENT-BENCHMARK-GUIDE.md section 3).
#
# Tunables (config.sh): ARES_REPO (work tree holding the branch) is required; ARES_BIN,
# ARES_MODEL, ARES_MODEL_ID, ARES_PORT, ARES_FLAGS are the ares server's generic knobs.
# QWEN35_0_8B is the small engine-model file the engine test needs.
# ARES_MAIN_BIN (a saved baseline binary) is
# optional: without it the baseline rounds are skipped. LONG_PROMPT_GEN (tokens) seeds the
# long prompt of the repro rounds, AGENT_PROMPT_GEN (tokens) the shorter prompt of the
# baseline rounds; LONG_PROMPT/AGENT_PROMPT files win if they exist. TEST_TIMEOUT_S bounds
# each cargo test.
# Artifacts (all in $RUN_DIR): tests-T*.log, server-<round>.log, mem-<round>.csv,
# resp/<round>/*.json, commits.txt, repro-summary.txt

: "${ARES_REPO:=}"
: "${ARES_BIN:=}"
: "${ARES_MAIN_BIN:=}"
: "${ARES_MODEL:=}"
: "${ARES_MODEL_ID:=}"
: "${ARES_PORT:=8123}"
: "${ARES_FLAGS:=--kv q6 --step-profile 64}"
: "${QWEN35_0_8B:=}"
: "${LONG_PROMPT:=}"
: "${LONG_PROMPT_GEN:=39000}"
: "${AGENT_PROMPT:=}"
: "${AGENT_PROMPT_GEN:=17500}"
: "${LONG_PROMPT_SEED:=1}"
: "${SHORT_MAX_TOKENS:=200}"
: "${LONG_MAX_TOKENS:=150}"
: "${REQUEST_TIMEOUT_S:=900}"
: "${TEST_TIMEOUT_S:=1200}"
# Which rounds to run: "all", or a space-separated list like "T2 drafts nodrafts". A long run
# can resume the rounds a previous attempt lost without paying for the ones it already has.
: "${RUN_ROUNDS:=all}"

want_round(){ # want_round NAME
  [ "$RUN_ROUNDS" = all ] && return 0
  case " $RUN_ROUNDS " in *" $1 "*) return 0 ;; esac
  return 1
}

measure_check_config(){
  local bad=0
  { [ -n "${ARES_REPO:-}" ] && [ -d "$ARES_REPO" ]; } || { say "host-after-long: ARES_REPO unset or not a directory (config.sh)"; bad=1; }
  { [ -n "${ARES_BIN:-}" ] && [ -x "$ARES_BIN" ]; }   || { say "host-after-long: ARES_BIN unset or not executable (config.sh)"; bad=1; }
  { [ -n "${ARES_MODEL:-}" ] && [ -f "$ARES_MODEL" ]; } || { say "host-after-long: ARES_MODEL unset or missing (config.sh)"; bad=1; }
  [ -n "${ARES_MODEL_ID:-}" ] || { say "host-after-long: ARES_MODEL_ID unset"; bad=1; }
  { [ -n "${QWEN35_0_8B:-}" ] && [ -f "$QWEN35_0_8B" ]; } || { say "host-after-long: QWEN35_0_8B unset or missing (config.sh)"; bad=1; }
  command -v cargo >/dev/null 2>&1 || { say "host-after-long: cargo not on PATH"; bad=1; }
  if [ -n "${ARES_MAIN_BIN:-}" ] && [ ! -x "$ARES_MAIN_BIN" ]; then
    say "host-after-long: ARES_MAIN_BIN set but not executable"; bad=1
  fi
  return $bad
}

measure_prepare(){
  if [ -z "${LONG_PROMPT:-}" ] || [ ! -f "${LONG_PROMPT:-/nonexistent}" ]; then
    LONG_PROMPT="$RUN_DIR/long-prompt.txt"
    say "host-after-long: synthesizing a $LONG_PROMPT_GEN-token prompt (seed $LONG_PROMPT_SEED)"
    python3 "$RIG_DIR/tools/gen-prompt.py" --tokens "$LONG_PROMPT_GEN" --seed "$LONG_PROMPT_SEED" --out "$LONG_PROMPT" || return 1
  fi
  if [ -z "${AGENT_PROMPT:-}" ] || [ ! -f "${AGENT_PROMPT:-/nonexistent}" ]; then
    AGENT_PROMPT="$RUN_DIR/agent-prompt.txt"
    say "host-after-long: synthesizing a $AGENT_PROMPT_GEN-token prompt (seed $LONG_PROMPT_SEED)"
    python3 "$RIG_DIR/tools/gen-prompt.py" --tokens "$AGENT_PROMPT_GEN" --seed "$LONG_PROMPT_SEED" --out "$AGENT_PROMPT" || return 1
  fi
  export LONG_PROMPT AGENT_PROMPT
  {
    echo "candidate binary: $ARES_BIN"
    echo "candidate commit: $(git -C "$ARES_REPO" rev-parse --short HEAD)"
    echo "candidate branch: $(git -C "$ARES_REPO" rev-parse --abbrev-ref HEAD)"
    if [ -n "${ARES_MAIN_BIN:-}" ]; then
      echo "baseline binary: $ARES_MAIN_BIN md5 $(md5sum "$ARES_MAIN_BIN" | cut -d' ' -f1)"
    fi
  } > "$RUN_DIR/commits.txt" || return 1
  return 0
}

# ---- server plumbing --------------------------------------------------------------------

ares_run(){ # ares_run <binary> <logfile> [extra flags...]   sets SRV
  local bin="$1" logf="$2"; shift 2
  "$bin" --model "$ARES_MODEL" --port "$ARES_PORT" --temperature 1 --top-k 20 --top-p 0.95 $ARES_FLAGS "$@" >"$logf" 2>&1 &
  SRV=$!
  local i PROBE
  for i in $(seq 1 180); do
    kill -0 "$SRV" 2>/dev/null || { say "ares: died early; last log: $(tail -3 "$logf" | tr '\n' ' ')"; return 1; }
    PROBE=$(curl -s --noproxy '*' -m 8 "http://127.0.0.1:$ARES_PORT/v1/models" 2>/dev/null)
    printf '%s' "$PROBE" | grep -q "$ARES_MODEL_ID" && { say "ares: ready on :$ARES_PORT (pid $SRV)"; return 0; }
    sleep 2
  done
  say "ares: never answered /v1/models"; return 1
}

req(){ local tag="$1" body="$2" t0 t1 code
  mkdir -p "$RUN_DIR/resp/$tag"
  # The body goes to the server from a file: a single argv entry is capped at 128 KiB, and a
  # long-prompt request body is routinely bigger than that.
  printf '%s' "$body" > "$RUN_DIR/resp/$tag/request.json"
  t0=$(date +%s.%N)
  code=$(curl -s --noproxy '*' -m "$REQUEST_TIMEOUT_S" -o "$RUN_DIR/resp/$tag/body.json" -w '%{http_code}' \
    "http://127.0.0.1:$ARES_PORT/v1/chat/completions" -H 'Content-Type: application/json' --data-binary "@$RUN_DIR/resp/$tag/request.json")
  t1=$(date +%s.%N)
  say "ares: REQ $tag http=$code wall=$(awk -v a=$t0 -v b=$t1 'BEGIN{printf "%.1fs",b-a}') \
$(python3 -c "import json;d=json.load(open('$RUN_DIR/resp/$tag/body.json'));u=d.get('usage',{});print('gen',u.get('completion_tokens'),'prompt',u.get('prompt_tokens'))" 2>/dev/null || echo no-json)"
}

short_body(){ printf '{"model":"%s","messages":[{"role":"user","content":"%s"}],"max_tokens":%s,"stream":false}' \
  "$ARES_MODEL_ID" "$1" "$2"; }

long_body(){ python3 -c "
import json
blob=open('$1',encoding='utf-8').read()
print(json.dumps({'model':'$ARES_MODEL_ID','messages':[{'role':'user','content':blob}],'max_tokens':$2,'stream':False}))"; }

sampler(){ # sampler <pid> <outfile>  - per-process VRAM and GTT from the kernel's fdinfo
  local pid="$1" out="$2" vram gtt busy
  echo "time,vram_MiB,gtt_MiB,gpu_busy" > "$out"
  while kill -0 "$pid" 2>/dev/null; do
    vram=$(grep -h "drm-resident-vram:" /proc/$pid/fdinfo/* 2>/dev/null | awk '{s+=$2} END{print s+0}')
    gtt=$(grep -h "drm-resident-gtt:" /proc/$pid/fdinfo/* 2>/dev/null | awk '{s+=$2} END{print s+0}')
    busy=$(cat /sys/class/drm/card*/device/gpu_busy_percent 2>/dev/null | head -1 || true)
    echo "$(date +%T),$((vram/1024)),$((gtt/1024)),${busy:-NA}" >> "$out"
    sleep 2
  done
}

server_round(){ # server_round <tag> <binary> [extra flags...]  - one S1->L1->S2 round
  local tag="$1" bin="$2"; shift 2
  local SAMP
  ares_run "$bin" "$RUN_DIR/server-$tag.log" "$@" || return 1
  sampler "$SRV" "$RUN_DIR/mem-$tag.csv" & SAMP=$!
  req "$tag-S1" "$(short_body "Hello, say hi back in one short sentence. variant one" "$SHORT_MAX_TOKENS")"
  req "$tag-L1" "$(long_body "$LONG_PROMPT" "$LONG_MAX_TOKENS")"
  req "$tag-S2" "$(short_body "Hello, say hi back in one short sentence. variant two" "$SHORT_MAX_TOKENS")"
  kill -TERM "$SRV" 2>/dev/null; wait "$SRV" 2>/dev/null
  kill "$SAMP" 2>/dev/null; sleep 8
  return 0
}

long_round(){ # long_round <tag> <binary> <prompt-file>  - one long request only, for depth costs
  local tag="$1" bin="$2" prompt="$3"
  local SAMP
  ares_run "$bin" "$RUN_DIR/server-$tag.log" || return 1
  sampler "$SRV" "$RUN_DIR/mem-$tag.csv" & SAMP=$!
  req "$tag-L1" "$(long_body "$prompt" "$LONG_MAX_TOKENS")"
  kill -TERM "$SRV" 2>/dev/null; wait "$SRV" 2>/dev/null
  kill "$SAMP" 2>/dev/null; sleep 8
  return 0
}

cargotest(){ # cargotest <logname> [VAR=value ...] -- <args to cargo>
  local log="$1"; shift
  local envs=()
  while [ "${1:-}" != "--" ]; do envs+=("$1"); shift; done
  shift  # the separator itself
  local rc=0
  env "${envs[@]}" timeout "$TEST_TIMEOUT_S" cargo test --manifest-path "$ARES_REPO/Cargo.toml" "$@" >> "$RUN_DIR/$log" 2>&1
  rc=$?
  say "test $log: rc=$rc $(grep -E 'test result:' "$RUN_DIR/$log" | tail -1)"
  return $rc
}

# ---- the run ------------------------------------------------------------------------------

measure_run(){
  mkdir -p "$RUN_DIR/resp"
  local fails=0

  # Driver evidence: submission cost with pages imported vs driver-allocated memory.
  want_round T2 && { cargotest tests-T2-submissions.log ARES_TEST_VULKAN=1 -- --release -p ares-vulkan --test gpu -- --test-threads=1 --nocapture a_submission_costs_the_host || fails=$((fails+1)); }
  want_round T3 && { cargotest tests-T3-directio.log    ARES_TEST_VULKAN=1 -- --release -p ares-vulkan --test gpu -- --test-threads=1 --nocapture direct_io_on_memory_pinned || fails=$((fails+1)); }
  # Engine evidence: host recording time before and after a long sequence, on the 0.8B.
  want_round T4 && { cargotest tests-T4-engine.log      ARES_TEST_VULKAN=1 ARES_TEST_QWEN35_0_8B="$QWEN35_0_8B" -- --release -p ares-model --test qwen35_device_runtime -- --test-threads=1 --nocapture host_recording_after_a_long_sequence || fails=$((fails+1)); }

  want_round drafts      && { server_round drafts       "$ARES_BIN"                 || fails=$((fails+1)); }
  want_round nodrafts    && { server_round nodrafts     "$ARES_BIN" --drafters none || fails=$((fails+1)); }
  want_round depth-branch  && { long_round depth-branch  "$ARES_BIN" "$AGENT_PROMPT" || fails=$((fails+1)); }
  if want_round depth-baseline && [ -n "${ARES_MAIN_BIN:-}" ]; then
    long_round depth-baseline "$ARES_MAIN_BIN" "$AGENT_PROMPT" || fails=$((fails+1))
  fi

  return $fails
}

measure_done(){
  local tag
  : > "$RUN_DIR/repro-summary.txt"
  cat "$RUN_DIR/commits.txt" >> "$RUN_DIR/repro-summary.txt"
  echo "" >> "$RUN_DIR/repro-summary.txt"
  for tag in T2-submissions T3-directio T4-engine; do
    [ -f "$RUN_DIR/tests-$tag.log" ] || continue
    echo "### tests-$tag.log: $(grep -E 'test result:' "$RUN_DIR/tests-$tag.log" | tail -1)" >> "$RUN_DIR/repro-summary.txt"
    grep -E "RES:|cost|ms|ms per|error 14|EFAULT" "$RUN_DIR/tests-$tag.log" | grep -viE "warning|Compiling|Finished|Running" | tail -12 >> "$RUN_DIR/repro-summary.txt"
    echo "" >> "$RUN_DIR/repro-summary.txt"
  done
  for tag in drafts nodrafts depth-branch depth-baseline; do
    [ -f "$RUN_DIR/server-$tag.log" ] || continue
    echo "### round $tag" >> "$RUN_DIR/repro-summary.txt"
    grep -E "prompt eval time|eval time|step profile|submits a step|submitting|recording|commands|waiting|between" "$RUN_DIR/server-$tag.log" >> "$RUN_DIR/repro-summary.txt"
    echo "" >> "$RUN_DIR/repro-summary.txt"
  done
  say "host-after-long: see $RUN_DIR/repro-summary.txt"
}
