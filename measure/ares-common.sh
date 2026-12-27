# measure/ares-common.sh - helper library shared by the ares plugins (ares-hip.sh,
# ares-hip45.sh, ares-hip5.sh). Not a plugin: it defines no measure_* hook, and nothing but a
# plugin should source it directly. Everything here assumes the sourcing plugin has cd'd to
# $RUN_DIR and appends summary lines to $HIP_SUMMARY, which each plugin names for its round.
#
# Tunables (config.sh, all defaulted here): ARES_HIP_REPO (git checkout), ARES_HIP_ROCM (ROCm
# directory), ARES_HIP_GFX (target arch, default gfx1201), ARES_HIP_TIMEOUT (seconds per cargo
# test), HIP_SERVE_PORT, HIP_MAX_TOKENS, HIP_LONG_TOKENS.

: "${ARES_HIP_REPO:=}"
: "${ARES_HIP_ROCM:=}"
: "${ARES_HIP_GFX:=gfx1201}"
: "${ARES_HIP_TIMEOUT:=1800}"
: "${ARES_BIN:=}"
: "${HIP_SERVE_PORT:=8000}"
: "${HIP_MAX_TOKENS:=800}"
: "${HIP_LONG_TOKENS:=8000}"
: "${ARES_HIP_BIN:=${ARES_BIN:-$ARES_HIP_REPO/target/release/ares}}"
HIP_BIN="$ARES_HIP_BIN"

hip_env(){
  export ROCM_PATH=$ARES_HIP_ROCM HIP_PATH=$ARES_HIP_ROCM
  export PATH="$ROCM_PATH/bin:$ROCM_PATH/lib/llvm/bin:$PATH"
  export LD_LIBRARY_PATH="$ROCM_PATH/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
  export ARES_HIP_ARCHS=$ARES_HIP_GFX ARES_TEST_CUDA=1
}

# ares_hip_check_shared: the facts every ares plugin needs before the engine is touched.
ares_hip_check_shared(){
  local bad=0
  { [ -n "${ARES_HIP_REPO:-}" ] && [ -f "$ARES_HIP_REPO/Cargo.toml" ]; } || { say "ares-common: ARES_HIP_REPO missing (config.sh)"; bad=1; }
  { [ -n "${ARES_HIP_ROCM:-}" ] && [ -f "$ARES_HIP_ROCM/.info/version" ]; } || { say "ares-common: ARES_HIP_ROCM missing (config.sh)"; bad=1; }
  [ -x "$HIP_BIN" ] || { say "ares-common: $HIP_BIN not built; cargo build --release -p ares-server"; bad=1; }
  return $bad
}

# hip_prepare_long_prompt: the 8k-ish synthetic filler both the server protocols feed as turn 2.
hip_prepare_long_prompt(){
  python3 "$RIG_DIR/tools/gen-prompt.py" --tokens "$HIP_LONG_TOKENS" --seed 7 --out "$RUN_DIR/long-prompt.txt"
}

hip_t(){ # hip_t <test> [extra cargo test filters...]   0 only if the whole run passed
  local name="$1"; shift
  local rc=0
  ( cd "$ARES_HIP_REPO" && timeout "$ARES_HIP_TIMEOUT" cargo test -p ares-cuda --no-fail-fast \
      --test "$name" -- --test-threads=1 "$@" ) 2>&1 | tee "$RUN_DIR/test-$name.txt"
  rc=${PIPESTATUS[0]}
  grep -E '^test result:' "$RUN_DIR/test-$name.txt" | head -1 | sed "s/^/$name: /" >> "$HIP_SUMMARY"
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
  grep -E '^test result:' "$RUN_DIR/test-$tag.txt" | head -1 | sed "s/^/$tag: /" >> "$HIP_SUMMARY"
  return $rc
}

# The guide's matrix-core question: a test that fails with the matrix cores and passes without
# them has a fault in the matrix products, so every failure is re-run in a plain build. The
# separate target dir keeps the two builds from fighting over one cache.
hip_t_plain(){ # hip_t_plain <test> or <test:filter filter...>   the plain-build re-run
  local spec="$1" name="$spec" filters=""
  case "$spec" in *:*) name=${spec%%:*}; filters=${spec#*:} ;; esac
  local rc=0
  say "ares-common: re-running $spec without the matrix cores"
  ( cd "$ARES_HIP_REPO" && ARES_HIP_PLAIN=1 CARGO_TARGET_DIR=target/plain timeout 3600 \
      cargo test -p ares-cuda --test "$name" -- --test-threads=1 $filters ) 2>&1 | tee "$RUN_DIR/plain-${spec//:/-}.txt"
  rc=${PIPESTATUS[0]}
  grep -E '^test result:' "$RUN_DIR/plain-${spec//:/-}.txt" | head -1 | sed "s/^/plain-$spec: /" >> "$HIP_SUMMARY"
  [ "$rc" = 0 ] && say "ares-common: $spec passes without the matrix cores: fault is in the matrix products"
}

# ares_up <ready-seconds> <logfile> [flags...]   sets SRV and MODEL_ID; a fresh server on
# HIP_SERVE_PORT, temperature 0, step profiles on. ares_down stops it and lets VRAM settle.
ares_up(){
  local ready_s="$1" logf="$2"; shift 2
  say "ares-common: starting: ares $*"
  "$HIP_BIN" "$@" --port "$HIP_SERVE_PORT" --temperature 0 --step-profile 64 >"$logf" 2>&1 &
  SRV=$!
  local i body
  for i in $(seq 1 "$((ready_s/5))"); do
    kill -0 "$SRV" 2>/dev/null || { say "ares-common: server died; last log: $(tail -3 "$logf" | tr '\n' ' ')"; return 1; }
    body=$(curl -s --noproxy '*' -m 5 "http://127.0.0.1:$HIP_SERVE_PORT/v1/models" 2>/dev/null)
    MODEL_ID=$(printf '%s' "$body" | python3 -c 'import json,sys;print(json.load(sys.stdin)["data"][0]["id"])' 2>/dev/null)
    [ -n "$MODEL_ID" ] && { say "ares-common: ready (model $MODEL_ID, pid $SRV)"; return 0; }
    sleep 5
  done
  say "ares-common: never answered /v1/models within ${ready_s}s"
  kill -TERM "$SRV" 2>/dev/null; wait "$SRV" 2>/dev/null
  return 1
}

ares_down(){ kill -TERM "$SRV" 2>/dev/null; wait "$SRV" 2>/dev/null; sleep 3; }

# ask <body-tag> <messages-json-file> <timeout-s>: one chat turn, kept verbatim; logs the heads
# of content and reasoning (thinking models spend the budget there) and the cache reuse. Returns
# nonzero on any http other than 200 so a caller can stop a protocol on the first failed turn.
ask(){
  local tag="$1" msgs="$2" tmo="$3"
  python3 -c "
import json
m=json.load(open('$msgs'))
print(json.dumps({'model':'$MODEL_ID','messages':m,'max_tokens':$HIP_MAX_TOKENS,'stream':False,'temperature':0}))" > "$RUN_DIR/$tag.request.json"
  local code t0 t1
  t0=$(date +%s)
  code=$(curl -s --noproxy '*' -m "$tmo" -o "$RUN_DIR/$tag.answer.json" -w '%{http_code}' \
    "http://127.0.0.1:$HIP_SERVE_PORT/v1/chat/completions" -H 'Content-Type: application/json' \
    --data-binary "@$RUN_DIR/$tag.request.json")
  t1=$(date +%s)
  say "${HIP_ASK_TAG:-ares}: $tag http=$code wall=$((t1-t0))s \
cache_n=$(grep -oE '"cache_n"[: ]*[0-9]+' "$RUN_DIR/$tag.answer.json" | head -1) \
$(python3 -c "
import json
m=json.load(open('$RUN_DIR/$tag.answer.json'))['choices'][0]['message']
print('content:', repr(m['content'][:70]), '| reasoning:', repr(m.get('reasoning_content','')[:70]))" 2>/dev/null || echo no-json)"
  grep -oE '"cache_n"[: ]*[0-9]+' "$RUN_DIR/$tag.answer.json" | head -1 | sed "s/^/$tag /" >> "$HIP_SUMMARY"
  [ "$code" = 200 ]
}

# turns <prefix> <long-timeout-s>: the three-request conversation - short question, 8k-token
# text, follow-up - the same shape through every server so pairs are comparable. Returns
# nonzero if any turn failed.
turns(){
  local p="$1" tmo="$2" rc=0
  printf '[{"role":"user","content":"Explain how a heat pump works."}]' > "$RUN_DIR/$p.t1.messages.json"
  ask "$p.t1" "$RUN_DIR/$p.t1.messages.json" "$tmo" || rc=1
  python3 -c "
import json
ans=json.load(open('$RUN_DIR/$p.t1.answer.json'))['choices'][0]['message']['content']
blob=open('$RUN_DIR/long-prompt.txt',encoding='utf-8').read()
msgs=[{'role':'user','content':'Explain how a heat pump works.'},
      {'role':'assistant','content':ans},
      {'role':'user','content':blob}]
json.dump(msgs, open('$RUN_DIR/$p.t2.messages.json','w'))"
  ask "$p.t2" "$RUN_DIR/$p.t2.messages.json" "$tmo"
  python3 -c "
import json
m=json.load(open('$RUN_DIR/$p.t2.messages.json')); ans=json.load(open('$RUN_DIR/$p.t2.answer.json'))['choices'][0]['message']['content']
m.append({'role':'assistant','content':ans}); m.append({'role':'user','content':'Summarize your last answer in one sentence.'})
json.dump(m, open('$RUN_DIR/$p.t3.messages.json','w'))"
  ask "$p.t3" "$RUN_DIR/$p.t3.messages.json" "$tmo" || rc=1
  return $rc
}

# avail_note: a line of the run log costs nothing and distinguishes an engine that slows down
# from one that runs out of memory outright.
avail_note(){ awk '/MemAvailable/{printf "%.1f", $2/1048576}' /proc/meminfo; }

# empty_answers <prefix>: an http 200 with neither content nor reasoning means the generation
# produced nothing; the maintainer's protocol calls that a wrong answer, so every serving
# plugin treats it as a stop too.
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
