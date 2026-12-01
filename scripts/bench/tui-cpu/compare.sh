#!/bin/sh
# Compare builds that each serve their own scratch hub: each round runs every mode on every side, alternating which
# side goes first. TUI_CPU_SIDES lists name=BIN=DIR=PORT entries. Start each side's hub and proxies with start.sh,
# TUI_CPU_DIR=DIR, TUI_CPU_PORT=PORT and TUI_CPU_HUB_BIN=BIN; the side's TUI then runs BIN against them.
# TUI_CPU_MODES, TUI_CPU_ROUNDS, TUI_CPU_SECONDS, TUI_CPU_WARMUP, TUI_CPU_CLIENTS and TUI_CPU_MAX_LOAD work as in
# matrix.sh. Each side's runs go to its own DIR/data/matrix, so `TUI_CPU_DIR=DIR python3 analyze.py` summarizes one side.
HERE=$(cd "$(dirname "$0")" && pwd)
MODES=${TUI_CPU_MODES:-"idle busy"}; MAX=${TUI_CPU_MAX_LOAD:-4}; clients=${TUI_CPU_CLIENTS:-1}
[ -n "$TUI_CPU_SIDES" ] || { echo "set TUI_CPU_SIDES to name=BIN=DIR=PORT entries" >&2; exit 2; }
step=0; FIRST=${TUI_CPU_FIRST_ROUND:-1}
for round in $(seq "$FIRST" $((FIRST + ${TUI_CPU_ROUNDS:-5} - 1))); do
  for mode in $MODES; do
    sides=$TUI_CPU_SIDES; [ $((step % 2)) = 1 ] && sides=$(echo $TUI_CPU_SIDES | tr ' ' '\n' | sed -n '1!G;h;$p'); step=$((step + 1))
    for side in $sides; do
      name=${side%%=*}; rest=${side#*=}; bin=${rest%%=*}; rest=${rest#*=}; dir=${rest%=*}; port=${rest##*=}
      [ "$clients" = 1 ] || name="$name.n$clients"
      mkdir -p "$dir/data/matrix"
      for _ in $(seq 1 24); do
        load=$(uptime | sed -E 's/.*load averages?: ([0-9.]+).*/\1/')
        awk "BEGIN{exit !($load < $MAX)}" && break
        sleep 5
      done
      TUI_CPU_DIR="$dir" TUI_CPU_PORT="$port" DECK_BIN="$bin" python3 "$HERE/cpu.py" "$dir/data/matrix/r$round-$name-$mode.json" "$mode" "$clients" "${TUI_CPU_SECONDS:-60}" "${TUI_CPU_WARMUP:-8}" > /dev/null 2>> "$dir/data/matrix.err" || echo "FAIL r$round-$name-$mode" >> "$dir/data/matrix.err"
      echo "$(date +%T) r$round $name $mode $(uptime | sed -E 's/.*load averages?: //')" >> "$dir/data/matrix.log"
      sleep 3
    done
  done
done
