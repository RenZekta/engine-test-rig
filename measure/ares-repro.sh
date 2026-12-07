# measure/ares-repro.sh - run the Ares server alone on a port and replay the prometheion/ares#182
# sequence: short chat -> long prompt -> fresh short chat, with --step-profile. The question it
# answers: does decode collapse on FRESH short sequences after one long context?
#
# Tunables (config.sh): ARES_BIN, ARES_MODEL, ARES_MODEL_ID are required (validated in
# measure_check_config); the long prompt comes from LONG_PROMPT (a file) or LONG_PROMPT_GEN
# (tokens; a seeded synthetic prompt is generated into the run dir). ARES_PORT, ARES_FLAGS,
# SHORT_MAX_TOKENS, LONG_MAX_TOKENS, REQUEST_TIMEOUT_S have generic defaults.
# Artifacts (all in $RUN_DIR): repro-server.log, mem.csv, resp/<tag>/{request,body}.json,
# repro-summary.txt

: "${ARES_BIN:=}"
: "${ARES_MODEL:=}"
: "${ARES_MODEL_ID:=}"
: "${ARES_PORT:=8123}"
: "${ARES_FLAGS:=--kv q6 --step-profile 64}"
: "${LONG_PROMPT:=}"
: "${SHORT_MAX_TOKENS:=200}"
: "${LONG_MAX_TOKENS:=150}"
: "${REQUEST_TIMEOUT_S:=900}"
# Either LONG_PROMPT (a text file the operator keeps, ~17k-39k tokens) or
# LONG_PROMPT_GEN (<tokens>: synthesize a seeded prompt at run time with
# tools/gen-prompt.py - synthetic text is enough for decode machinery).
: "${LONG_PROMPT_GEN:=}"
: "${LONG_PROMPT_SEED:=1}"

measure_check_config(){
  local bad=0
  { [ -n "${ARES_BIN:-}" ]   && [ -x "$ARES_BIN" ]; }  || { say "ares-repro: ARES_BIN unset or not executable (config.sh)"; bad=1; }
  { [ -n "${ARES_MODEL:-}" ] && [ -f "$ARES_MODEL" ]; } || { say "ares-repro: ARES_MODEL unset or missing (config.sh)"; bad=1; }
  [ -n "${ARES_MODEL_ID:-}" ] || { say "ares-repro: ARES_MODEL_ID unset (the id /v1/models answers with)"; bad=1; }
  if [ -n "${LONG_PROMPT:-}" ] && [ -f "$LONG_PROMPT" ]; then
    :
  elif [ -n "${LONG_PROMPT_GEN:-}" ]; then
    [ "${LONG_PROMPT_GEN}" -gt 1000 ] 2>/dev/null || { say "ares-repro: LONG_PROMPT_GEN must be a token count above 1000"; bad=1; }
  else
    say "ares-repro: set LONG_PROMPT (a text file) or LONG_PROMPT_GEN (tokens to synthesize) in config.sh"; bad=1
  fi
  return $bad
}

measure_prepare(){
  if [ -z "${LONG_PROMPT:-}" ] || [ ! -f "${LONG_PROMPT:-/nonexistent}" ]; then
    LONG_PROMPT="$RUN_DIR/long-prompt.txt"
    say "ares-repro: synthesizing a $LONG_PROMPT_GEN-token prompt (seed $LONG_PROMPT_SEED)"
    python3 "$RIG_DIR/tools/gen-prompt.py" --tokens "$LONG_PROMPT_GEN" --seed "$LONG_PROMPT_SEED" --out "$LONG_PROMPT" || return 1
  fi
  export LONG_PROMPT
  return 0
}

ares_run(){ # ares_run <logfile> [extra flags...]   sets SRV
  local logf="$1"; shift
  "$ARES_BIN" --model "$ARES_MODEL" --port "$ARES_PORT" --temperature 1 --top-k 20 --top-p 0.95 $ARES_FLAGS "$@" >"$logf" 2>&1 &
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

short_body(){ printf '{"model":"%s","messages":[{"role":"user","content":"%s"}],"max_tokens":%s%s,"stream":false}' \
  "$ARES_MODEL_ID" "$1" "$2" "${3:-}"; }
long_body(){ python3 -c "
import json
blob=open('$LONG_PROMPT',encoding='utf-8').read()
print(json.dumps({'model':'$ARES_MODEL_ID','messages':[{'role':'user','content':blob}],'max_tokens':$1,'stream':False}))"; }

sampler(){ # sampler <pid> <outfile>  - per-process VRAM and GTT from the kernel's fdinfo
  # entries for the render fd, plus the card's busy percent; keys are `drm-resident-*`,
  # not the names the engine's own log uses.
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

measure_run(){
  mkdir -p "$RUN_DIR/resp"
  local SAMP
  ares_run "$RUN_DIR/repro-server.log" || return 1
  sampler "$SRV" "$RUN_DIR/mem.csv" & SAMP=$!
  req S1_short_fresh      "$(short_body "Hello, say hi back in one short sentence. variant one" "$SHORT_MAX_TOKENS")"
  req L1_long             "$(long_body "$LONG_MAX_TOKENS")"
  req S2_short_after_long "$(short_body "Hello, say hi back in one short sentence. variant two" "$SHORT_MAX_TOKENS")"
  kill -TERM "$SRV" 2>/dev/null; wait "$SRV" 2>/dev/null
  kill "$SAMP" 2>/dev/null; sleep 5
  return 0
}

measure_done(){
  grep -E "prompt eval time|eval time" "$RUN_DIR/repro-server.log" >> "$RUN_DIR/repro-summary.txt" 2>/dev/null
  grep "step profile of"                 "$RUN_DIR/repro-server.log" >> "$RUN_DIR/repro-summary.txt" 2>/dev/null
  say "ares: see $RUN_DIR/repro-summary.txt (compare S1 vs S2 eval time; degraded = high 'host recording', low 'commands', 'waiting a step' near 0)"
}
