#!/bin/sh
# Run every binary in every mode once per round, rotating the order each round so drift hits all of them.
# TUI_CPU_BINS is a list of name=path pairs (default "head=zig-out/bin/deck"). TUI_CPU_MODES (default "idle busy"),
# TUI_CPU_ROUNDS (5), TUI_CPU_SECONDS (60 measured seconds per run), TUI_CPU_WARMUP (8) and TUI_CPU_MAX_LOAD (4)
# narrow the run. TUI_CPU_FIRST_ROUND (1) numbers the rounds, so extra rounds add runs instead of replacing them.
# TUI_CPU_CLIENTS (1) sets how many TUIs each run starts. A count above 1 adds .nCOUNT to the run's name.
# Before each run it waits up to 2 minutes for the 1-minute load average to drop below TUI_CPU_MAX_LOAD.
HERE=$(cd "$(dirname "$0")" && pwd); REPO=$(cd "$HERE/../../.." && pwd)
D=${TUI_CPU_DIR:-${TMPDIR:-/tmp}/deck-tui-cpu}; mkdir -p "$D/data/matrix"
BINS=${TUI_CPU_BINS:-"head=$REPO/zig-out/bin/deck"}; MODES=${TUI_CPU_MODES:-"idle busy"}; MAX=${TUI_CPU_MAX_LOAD:-4}
CONFIGS=""; for b in $BINS; do for m in $MODES; do CONFIGS="$CONFIGS $b@$m"; done; done
COUNT=$(echo $CONFIGS | wc -w)
FIRST=${TUI_CPU_FIRST_ROUND:-1}
for round in $(seq "$FIRST" $((FIRST + ${TUI_CPU_ROUNDS:-5} - 1))); do
  # Rotate by one configuration per round.
  skip=$(( (round - 1) % COUNT )); first=""; last=""; i=0
  for c in $CONFIGS; do if [ $i -lt $skip ]; then last="$last $c"; else first="$first $c"; fi; i=$((i + 1)); done
  for c in $first $last; do
    name=${c%%=*}; rest=${c#*=}; bin=${rest%@*}; mode=${c##*@}; clients=${TUI_CPU_CLIENTS:-1}
    [ "$clients" = 1 ] || name="$name.n$clients"
    for _ in $(seq 1 24); do
      load=$(uptime | sed -E 's/.*load averages?: ([0-9.]+).*/\1/')
      awk "BEGIN{exit !($load < $MAX)}" && break
      sleep 5
    done
    DECK_BIN="$bin" python3 "$HERE/cpu.py" "$D/data/matrix/r$round-$name-$mode.json" "$mode" "$clients" "${TUI_CPU_SECONDS:-60}" "${TUI_CPU_WARMUP:-8}" > /dev/null 2>> "$D/data/matrix.err" || echo "FAIL r$round-$name-$mode" >> "$D/data/matrix.err"
    echo "$(date +%T) r$round $name $mode $(uptime | sed -E 's/.*load averages?: //')" >> "$D/data/matrix.log"
    sleep 3
  done
done
echo DONE >> "$D/data/matrix.log"
