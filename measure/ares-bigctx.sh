# measure/ares-bigctx.sh - one big-context prefill measurement: bring Qwen4-35B up under
# HIP with a 200k-token context, fill that context with synthetic text, and take one short
# answer back. Almost the whole wall time is prefill; that is the point. The hip6 ladder
# needs half an hour, and a workflow check only needs a measurement in the minutes, so the
# rig gets a real load of a bounded duration here.
#
# Tunables (config.sh): QWEN4_35B (model file, shared with the other ares plugins),
# BIGCTX_CTX (context size, default 204800), BIGCTX_TOKENS (filler size), BIGCTX_RAM.
# Artifacts in $RUN_DIR: bigctx-prompt.txt, bigctx.server.log, bigctx.* request/answer
# files, bigctx-summary.txt.

# shellcheck disable=SC1091
. "$RIG_DIR/measure/ares-common.sh"

: "${QWEN4_35B:=}"
: "${BIGCTX_CTX:=204800}"
: "${BIGCTX_TOKENS:=200000}"
: "${BIGCTX_RAM:=20G}"

HIP_SUMMARY="$RUN_DIR/bigctx-summary.txt"
# Generation is a formality: the answer proves the fill landed, the clock measures prefill.
HIP_MAX_TOKENS=64
HIP_ASK_TAG="ares-bigctx"

measure_check_config(){
  local bad=0
  [ -f "${QWEN4_35B:-/nonexistent}" ] || { say "ares-bigctx: QWEN4_35B missing (config.sh)"; bad=1; }
  [ "${BIGCTX_TOKENS:-0}" -le "${BIGCTX_CTX:-0}" ] || { say "ares-bigctx: BIGCTX_TOKENS exceeds BIGCTX_CTX"; bad=1; }
  ares_hip_check_shared || bad=1
  return $bad
}

measure_prepare(){
  hip_env
  export HSA_DISABLE_COREDUMP_ON_EXCEPTION=1
  # CPU-only: the release binary for the checked-out tree, and the big synthetic fill.
  ( cd "$ARES_HIP_REPO" && cargo build --release -p ares-server ) >> "$RUN_DIR/prepare-build.log" 2>&1
  local rc=$?
  [ "$rc" = 0 ] || { say "ares-bigctx: release build failed (see prepare-build.log)"; return 1; }
  python3 "$RIG_DIR/tools/gen-prompt.py" --tokens "$BIGCTX_TOKENS" --seed 11 --out "$RUN_DIR/bigctx-prompt.txt"
}

measure_run(){
  ares_up 300 "$RUN_DIR/bigctx.server.log" \
      --model "$QWEN4_35B" --devices ROCm0 --drafters mtp \
      --context "$BIGCTX_CTX" --ram "$BIGCTX_RAM" || return 1
  python3 -c "
import json
blob = open('$RUN_DIR/bigctx-prompt.txt', encoding='utf-8').read()
json.dump([{'role':'user','content':blob + '\nAnswer with exactly: OK'}],
          open('$RUN_DIR/bigctx.messages.json','w'))"
  # The whole fill is prefilled in one request; the timeout must cover the slowest prefill
  # rate KV spilled into RAM can show on this box.
  ask bigctx "$RUN_DIR/bigctx.messages.json" 900 || { ares_down; return 1; }
  python3 -c "
import json
a = json.load(open('$RUN_DIR/bigctx.answer.json'))
u = a.get('usage', {})
print('bigctx prompt_tokens=%s completion_tokens=%s' % (u.get('prompt_tokens'), u.get('completion_tokens')))" >> "$HIP_SUMMARY" 2>&1
  grep -iE 'prompt eval|prefill' "$RUN_DIR/bigctx.server.log" | tail -5 >> "$HIP_SUMMARY" 2>&1
  ares_down
  return 0
}

measure_done(){
  say "ares-bigctx: prompt_tokens and prefill lines in bigctx-summary.txt, engine detail in bigctx.server.log"
}
