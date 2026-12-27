# serve/strata.sh - the serving engine is a Strata template under XLM Studio's control.
# Stop/restore go through XLM's control API (the app keeps the template's lifecycle state);
# process-level cleanup is by recorded PID only - a `pkill -f` helper carries its own
# pattern in its argv, and a respawned child is not the process you stopped.
#
# Tunables (set them in config.sh):
#   STRATA_TEMPLATE        template name (required; this is the engine the rig gives up)
#   XLM_CMD                the xlm-studio skill CLI command (required)
#   SERVE_PID_PAT         cmdline pattern of the engine process(es) to watch
#   SERVE_SUPERVISOR_PAT  cmdline pattern of its python supervisor (if any)
#   RESTORE_PORT          the port the engine is served on once restored (XLM Studio's reverse
#                         proxy keeps it listening while the engine is down)
#   WAIT_MINUTES          longest the XLM model queue stays paused if the rig never releases it
#   VRAM_GATE_MIB, MEM_GATE_GIB   what "actually down" means
#   STOP_VERIFY_TRIES, RESTORE_TRIES
# Contract implemented: serve_stop, serve_verify_down, serve_watchdog_once, serve_restore,
# serve_hold, serve_release.

: "${STRATA_TEMPLATE:=}"
: "${XLM_CMD:=}"
: "${SERVE_PID_PAT:=terminal/engine/strata --serve}"
: "${SERVE_SUPERVISOR_PAT:=serve/server.py --engine strata}"
: "${RESTORE_PORT:=1234}"
: "${VRAM_GATE_MIB:=13500}"
: "${MEM_GATE_GIB:=45}"
: "${STOP_VERIFY_TRIES:=20}"
: "${RESTORE_TRIES:=5}"
: "${WAIT_MINUTES:=180}"

xlm(){ # xlm <tool> <json-args>   (output lands in the run log)
  $XLM_CMD "$1" "$2" >> "$LOG" 2>&1
}
xlm_out(){ $XLM_CMD "$1" "$2" 2>>"$LOG"; }
port_free(){ ! ss -ltn 2>/dev/null | grep -q ":$RESTORE_PORT "; }
engine_pids(){ pgrep -f "$SERVE_PID_PAT" 2>/dev/null || true; }

serve_check_config(){
  local bad=0
  [ -n "${STRATA_TEMPLATE:-}" ] || { say "strata: STRATA_TEMPLATE unset (config.sh)"; bad=1; }
  if [ -z "${XLM_CMD:-}" ] || ! command -v ${XLM_CMD%% *} >/dev/null 2>&1; then
    say "strata: XLM_CMD unset or not runnable (config.sh)"; bad=1
  fi
  return $bad
}

# Stops requests from loading models (the pickup task's included) until serve_release.
serve_hold(){
  xlm wait "{\"action\":\"start\",\"template\":\"$STRATA_TEMPLATE\",\"soleRun\":true,\"minutes\":$WAIT_MINUTES}" || true
}

serve_release(){ xlm wait '{"action":"release"}' || true; }

serve_stop(){
  SERVE_BASELINE_PIDS=$(engine_pids | tr '\n' ' ')
  say "serve: engine pids before stop: ${SERVE_BASELINE_PIDS:-none}"
  xlm template-action "{\"template\":\"$STRATA_TEMPLATE\",\"action\":\"stop\"}"
  local i
  for i in $(seq 1 "$STOP_VERIFY_TRIES"); do
    [ -z "$(engine_pids)" ] && break
    sleep 3
  done
  if [ -n "$(engine_pids)" ]; then
    say "serve: engine survived XLM stop; killing recorded pids, then any strays"
    local p pids="$SERVE_BASELINE_PIDS $(pgrep -f "$SERVE_SUPERVISOR_PAT" 2>/dev/null || true)"
    for p in $pids; do kill -TERM "$p" 2>/dev/null; done
    sleep 8
    for p in $pids; do kill "$p" 2>/dev/null; done
    pids="$pids $(engine_pids)"
    for p in $pids; do kill "$p" 2>/dev/null; done
    sleep 2
  fi
  return 0
}

serve_verify_down(){
  local ok i
  ok=0
  for i in $(seq 1 40); do [ "$(vram_free_mib)" -ge "$VRAM_GATE_MIB" ] && { ok=1; break; }; sleep 3; done
  if [ "$ok" != 1 ]; then say "serve: VRAM never freed (free: $(vram_free_mib) MiB, gate: $VRAM_GATE_MIB)"; return 1; fi
  ok=0
  # awk not [ -ge: a helper override printing "58.6" makes integer comparison error and fails
  # a gate whose reading plainly passes.
  for i in $(seq 1 30); do awk -v a="$(mem_avail_gib)" -v g="$MEM_GATE_GIB" 'BEGIN{exit !(a+0>=g+0)}' && { ok=1; break; }; sleep 4; done
  if [ "$ok" != 1 ]; then say "serve: RAM never freed (avail: $(mem_avail_gib) GiB, gate: $MEM_GATE_GIB)"; return 1; fi
  say "serve: down; vram free $(vram_free_mib) MiB; mem available $(mem_avail_gib) GiB; port $RESTORE_PORT free: $(port_free && echo yes || echo no)"
  return 0
}

serve_watchdog_once(){
  # A sighting of the BASELINE pids is a teardown remnant (a process un-mapping tens of GiB
  # can stay visible in /proc for seconds after its GPU context is gone) - ignore it.
  # Only a NEW pid, still alive 3 s later, is a real revive.
  local p live new real live2
  live=$(engine_pids)
  [ -z "$live" ] && return 0
  new=""
  for p in $live; do
    case " ${SERVE_BASELINE_PIDS:-} " in *" $p "*) : ;; *) new="$new $p" ;; esac
  done
  [ -z "$new" ] && return 0
  sleep 3
  live2=$(engine_pids)
  real=""
  for p in $new; do printf '%s\n' "$live2" | grep -qw "$p" && real="$real $p"; done
  if [ -z "$real" ]; then say "serve: pids$new vanished in 3 s - teardown remnant, no action"; return 0; fi
  say "serve: WATCHDOG: engine REALLY came back (new pids:$real); stopping via XLM, then by pid"
  xlm template-action "{\"template\":\"$STRATA_TEMPLATE\",\"action\":\"stop\"}"
  for p in $real; do kill -TERM "$p" 2>/dev/null; done
  sleep 5
  for p in $real; do kill "$p" 2>/dev/null; done
  sleep 3
  return 0
}

serve_restore(){
  local j i ok OUT
  ok=0
  for j in $(seq 1 "$RESTORE_TRIES"); do
    OUT=$(xlm_out template-action "{\"template\":\"$STRATA_TEMPLATE\",\"action\":\"start\"}")
    echo "$OUT" >> "$LOG"
    if printf '%s' "$OUT" | grep -q '"ready":true'; then ok=1; break; fi
    if printf '%s' "$OUT" | grep -qi "already running"; then ok=1; break; fi
    sleep 10
  done
  if [ "$ok" = 1 ]; then
    for i in $(seq 1 60); do
      xlm_out info-templates '{}' 2>/dev/null | grep -q "\"name\":\"$STRATA_TEMPLATE\"[^}]*\"active\":true" && ok=1
      sleep 5
      [ "$ok" = 1 ] && port_free || break
    done
  fi
  if [ "$ok" = 1 ]; then say "serve: engine back and serving on :$RESTORE_PORT"; return 0; fi
  say "serve: FAILED to bring the engine back - a human (or agent) must start template '$STRATA_TEMPLATE'"
  return 1
}
