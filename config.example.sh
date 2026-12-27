# config.sh - your machine's facts. This file is gitignored; copy from config.example.sh.
# Every value here overrides a plugin default. Machine paths belong here and nowhere else.

# --- serving engine (serve/strata.sh) ---
STRATA_TEMPLATE="Name Of The Template That Serves You"
XLM_CMD="node $HOME/.xlm-studio/xlm-studio-control.cjs"
RESTORE_PORT=1234
VRAM_GATE_MIB=13500
MEM_GATE_GIB=45
WATCHDOG_INTERVAL_S=10

# --- engine under test (measure/ares-host-after-long.sh and friends) ---
ARES_BIN="/path/to/ares/target/release/ares"
ARES_MODEL="/path/to/a-27B.gguf"
ARES_MODEL_ID="the-id-v1-models-answers-with"
ARES_PORT=8123
ARES_FLAGS="--kv q6 --step-profile 64"
# the long prompt for the #182 sequence, one of:
#   a text file of roughly 17k-39k tokens you keep yourself
#LONG_PROMPT="/path/to/long-prompt.txt"
#   or a token count, and tools/gen-prompt.py synthesizes a seeded one per run
LONG_PROMPT_GEN=25000
LONG_PROMPT_SEED=1
