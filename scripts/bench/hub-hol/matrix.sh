#!/bin/sh
# Run every configuration once per round, rotating the order each round so drift hits all of them.
# A configuration is N:none, N:big or N:rex:SECONDS. HOL_CONFIGS, HOL_ROUNDS (default 5) and
# HOL_SECONDS (measured seconds per run, default 25) narrow the run. Output goes to $HOL_DIR/data.
HERE=$(cd "$(dirname "$0")" && pwd)
D=${HOL_DIR:-${TMPDIR:-/tmp}/deck-hub-hol}; mkdir -p "$D/data"
CONFIGS=${HOL_CONFIGS:-"1:none 3:none 6:none 1:rex:0.5 3:rex:0.5 6:rex:0.5 1:rex:2 3:rex:2 6:rex:2 1:rex:5 3:rex:5 6:rex:5 1:big 3:big 6:big"}
COUNT=$(echo $CONFIGS | wc -w)
for round in $(seq 1 "${HOL_ROUNDS:-5}"); do
  # Rotate by three configurations per round.
  skip=$(( (round - 1) * 3 % COUNT )); first=""; last=""; i=0
  for c in $CONFIGS; do if [ $i -lt $skip ]; then last="$last $c"; else first="$first $c"; fi; i=$((i + 1)); done
  for c in $first $last; do
    n=$(echo $c | cut -d: -f1); s=$(echo $c | cut -d: -f2); d=$(echo $c | cut -d: -f3)
    [ -n "$d" ] && echo "$d" > "$D/fake-sleep"
    tag="r${round}-n${n}-${s}${d}"
    node "$HERE/load.mjs" "$n" "$s" "${HOL_SECONDS:-25}" "$tag" > /dev/null 2>> "$D/data/matrix.err" || echo "FAIL $tag" >> "$D/data/matrix.err"
    echo "$(date +%T) $tag $(uptime | sed -E 's/.*load averages?: //')" >> "$D/data/matrix.log"
  done
done
echo DONE >> "$D/data/matrix.log"
