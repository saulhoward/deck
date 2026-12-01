#!/bin/sh
# Compare hubs side by side: each round runs every configuration on every side, rotating the configurations and
# alternating which side goes first, so drift and load hit all of them. HOL_SIDES lists name=DIR=PORT entries, one
# scratch hub per side, each started by start-hub.sh with that HOL_DIR and HOL_PORT and filled by setup.mjs.
# HOL_CONFIGS, HOL_ROUNDS (5) and HOL_SECONDS (25) work as in matrix.sh. Before each run it waits up to 2 minutes for
# the 1-minute load average to drop below HOL_MAX_LOAD (4). Each side's runs go to its own DIR/data, so
# `HOL_DIR=DIR node analyze.mjs` summarizes one side.
HERE=$(cd "$(dirname "$0")" && pwd)
CONFIGS=${HOL_CONFIGS:-"1:none 3:none 6:none 1:rex:0.5 3:rex:0.5 6:rex:0.5 1:rex:2 3:rex:2 6:rex:2 1:rex:5 3:rex:5 6:rex:5"}
COUNT=$(echo $CONFIGS | wc -w); MAX=${HOL_MAX_LOAD:-4}
[ -n "$HOL_SIDES" ] || { echo "set HOL_SIDES to name=DIR=PORT entries" >&2; exit 2; }
step=0
for round in $(seq 1 "${HOL_ROUNDS:-5}"); do
  skip=$(( (round - 1) * 3 % COUNT )); first=""; last=""; i=0
  for c in $CONFIGS; do if [ $i -lt $skip ]; then last="$last $c"; else first="$first $c"; fi; i=$((i + 1)); done
  for c in $first $last; do
    n=$(echo $c | cut -d: -f1); s=$(echo $c | cut -d: -f2); d=$(echo $c | cut -d: -f3)
    sides=$HOL_SIDES; [ $((step % 2)) = 1 ] && sides=$(echo $HOL_SIDES | tr ' ' '\n' | sed -n '1!G;h;$p'); step=$((step + 1))
    for side in $sides; do
      name=${side%%=*}; rest=${side#*=}; dir=${rest%=*}; port=${rest##*=}
      for _ in $(seq 1 24); do
        load=$(uptime | sed -E 's/.*load averages?: ([0-9.]+).*/\1/')
        awk "BEGIN{exit !($load < $MAX)}" && break
        sleep 5
      done
      [ -n "$d" ] && echo "$d" > "$dir/fake-sleep"
      tag="r${round}-n${n}-${s}${d}"
      HOL_DIR="$dir" HOL_PORT="$port" node "$HERE/load.mjs" "$n" "$s" "${HOL_SECONDS:-25}" "$tag" > /dev/null 2>> "$dir/data/matrix.err" || echo "FAIL $tag" >> "$dir/data/matrix.err"
      echo "$(date +%T) $name $tag $(uptime | sed -E 's/.*load averages?: //')" >> "$dir/data/matrix.log"
    done
  done
done
for side in $HOL_SIDES; do rest=${side#*=}; echo DONE >> "${rest%=*}/data/matrix.log"; done
