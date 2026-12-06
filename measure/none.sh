# measure/none.sh - smoke test for the rig itself: exercises stop/verify/watchdog/restore
# with a short sleep and no engine. Run:  rig.sh run --serve none --measure none

measure_run(){
  say "measure/none: pretending to measure for ${NONE_SLEEP_S:-8} s"
  sleep "${NONE_SLEEP_S:-8}"
  return 0
}
