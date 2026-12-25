# measure/ares-hip45.sh - steps 4-5 of hip-testing.md on a free card: the small dense model and
# the 35B mixture, each once through HIP and once through Vulkan, plus three runs of each test
# whose first run failed (the guide asks for three outputs of a suspect test) and the step-3
# re-run of the host-waiting expert tests in the plain build. GPU-riskiest work (the host-wait
# kernels, which fault the card on gfx1201) goes last.
#
# Tunables (config.sh): QWEN35_0_8B, QWEN4_35B (first part of a split gguf). Artifacts in
# $RUN_DIR: re-<test><N>.txt, plain-experts-waited.txt, small-{hip,vulkan}.log and answers,
# 35b-{hip,vulkan}.log and answers, hip45-summary.txt

# shellcheck disable=SC1091
. "$RIG_DIR/measure/ares-hip.sh"

: "${QWEN35_0_8B:=}"
: "${QWEN4_35B:=}"
: "${ARES_HIP45_PORT:=8000}"
: "${HIP45_LONG_TOKENS:=8000}"
: "${HIP45_MAX_TOKENS:=800}"
: "${HIP45_SKIP_TESTS:=}"

measure_check_config(){
  local bad=0
  [ -f "${QWEN35_0_8B:-/nonexistent}" ] || { say "ares-hip45: QWEN35_0_8B missing (config.sh)"; bad=1; }
  [ -f "${QWEN4_35B:-/nonexistent}" ]   || { say "ares-hip45: QWEN4_35B missing (config.sh)"; bad=1; }
  # the repo/binary facts validator, shared with the hip batteries
  ARES_HIP_REPO=${ARES_HIP_REPO:-$ARES_REPO} ares_check_shared || bad=1
  return $bad
}
ares_check_shared(){ [ -x "$HIP_BIN" ] || { say "ares-hip45: $HIP_BIN not executable"; return 1; }; return 0; }

measure_prepare(){
  hip_env
  python3 "$RIG_DIR/tools/gen-prompt.py" --tokens "$HIP45_LONG_TOKENS" --seed 7 --out "$RUN_DIR/long-prompt.txt" || return 1
}

ares_up(){ # ares_up <ready-seconds> <logfile> [flags...]   sets SRV and MODEL_ID
  local ready_s="$1" logf="$2"; shift 2
  say "ares-hip45: starting: ares $*"
  "$HIP_BIN" "$@" --port "$ARES_HIP45_PORT" --temperature 0 --step-profile 64 >"$logf" 2>&1 &
  SRV=$!
  local i body
  for i in $(seq 1 "$((ready_s/5))"); do
    kill -0 "$SRV" 2>/dev/null || { say "ares-hip45: server died; last log: $(tail -3 "$logf" | tr '\n' ' ')"; return 1; }
    body=$(curl -s --noproxy '*' -m 5 "http://127.0.0.1:$ARES_HIP45_PORT/v1/models" 2>/dev/null)
    MODEL_ID=$(printf '%s' "$body" | python3 -c 'import json,sys;print(json.load(sys.stdin)["data"][0]["id"])' 2>/dev/null)
    [ -n "$MODEL_ID" ] && { say "ares-hip45: ready (model $MODEL_ID, pid $SRV)"; return 0; }
    sleep 5
  done
  say "ares-hip45: never answered /v1/models within ${ready_s}s"
  kill -TERM "$SRV" 2>/dev/null; wait "$SRV" 2>/dev/null
  return 1
}

ares_down(){ kill -TERM "$SRV" 2>/dev/null; wait "$SRV" 2>/dev/null; sleep 3; }

ask(){ # ask <body-tag> <messages-json-file> <timeout-s>
  local tag="$1" msgs="$2" tmo="$3"
  python3 -c "
import json
m=json.load(open('$msgs'))
print(json.dumps({'model':'$MODEL_ID','messages':m,'max_tokens':$HIP45_MAX_TOKENS,'stream':False,'temperature':0}))" > "$RUN_DIR/$tag.request.json"
  local code t0 t1
  t0=$(date +%s)
  code=$(curl -s --noproxy '*' -m "$tmo" -o "$RUN_DIR/$tag.answer.json" -w '%{http_code}' \
    "http://127.0.0.1:$ARES_HIP45_PORT/v1/chat/completions" -H 'Content-Type: application/json' \
    --data-binary "@$RUN_DIR/$tag.request.json")
  t1=$(date +%s)
  say "ares-hip45: $tag http=$code wall=$((t1-t0))s \
cache_n=$(grep -oE '\"cache_n\"[: ]*[0-9]+' "$RUN_DIR/$tag.answer.json" | head -1) \
$(python3 -c "
import json
m=json.load(open('$RUN_DIR/$tag.answer.json'))['choices'][0]['message']
print('content:', repr(m['content'][:70]), '| reasoning:', repr(m.get('reasoning_content','')[:70]))" 2>/dev/null || echo no-json)"
  grep -oE '"cache_n"[: ]*[0-9]+' "$RUN_DIR/$tag.answer.json" | head -1 | sed "s/^/$tag /" >> "$RUN_DIR/hip45-summary.txt"
}

turns(){ # turns <prefix> <long-timeout-s>  short question, long prompt, follow-up in one conversation
  local p="$1" tmo="$2"
  printf '[{"role":"user","content":"Explain how a heat pump works."}]' > "$RUN_DIR/$p.t1.messages.json"
  ask "$p.t1" "$RUN_DIR/$p.t1.messages.json" "$tmo"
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
  ask "$p.t3" "$RUN_DIR/$p.t3.messages.json" "$tmo"
}

measure_run(){
  hip_env
  cd "$RUN_DIR" || return 1
  : > hip45-summary.txt

  # Three runs each of the two first-round failures; the guide wants three of a suspect.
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

  # Last and alone: these fault the card on gfx1201; whatever else ran already ran.
  if [ -z "${HIP45_SKIP_TESTS:-}" ]; then
  say "ares-hip45: host-waiting expert kernels, plain build (may fault the card)"
  ( cd "$ARES_HIP_REPO" && ARES_HIP_PLAIN=1 CARGO_TARGET_DIR=target/plain timeout 3600 \
      cargo test -p ares-cuda --test experts -- --test-threads=1 waited claimed in_ram ) 2>&1 \
    | tee "$RUN_DIR/plain-experts-waited.txt"
  grep -E '^test result:' "$RUN_DIR/plain-experts-waited.txt" | head -1 | sed 's/^/plain-experts-waited: /' >> "$RUN_DIR/hip45-summary.txt"
  fi

  say "ares-hip45: done; compare small-hip.t1.answer.json vs small-vulkan.t1.answer.json and the 35B pair"
  return 0
}

measure_done(){
  say "ares-hip45: hip45-summary.txt holds per-turn cache_n lines; answers are the *.answer.json files in the run dir"
}
