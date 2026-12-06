# serve/none.sh - the card is already free: stop/restore are no-ops, the watchdog does nothing.
# Use for machines where no engine owns the GPU (or after you have stopped it yourself).

serve_stop(){ say "serve/none: nothing to stop"; SERVE_BASELINE_PIDS=""; return 0; }
serve_verify_down(){
  say "serve/none: vram free $(vram_free_mib) MiB; mem available $(mem_avail_gib) GiB (gates not enforced)"
  return 0
}
serve_watchdog_once(){ return 0; }
serve_restore(){ return 0; }
