#!/bin/sh
# Writes src/lib/zone/zones.txt: every zone of the system's zone.tab with its current rule
# (the TZif file's last line), and UTC. Then src/lib/zone/links.txt: the older names tzdata
# keeps as links (`US/Pacific America/Los_Angeles`, from tzdata.zi), each to a zone above;
# Etc/UTC, Etc/GMT and their links to UTC, the same clock.
# Run again when tzdata changes the rules.
dir=${1:-/usr/share/zoneinfo}
out="$(dirname "$0")/../src/lib/zone"
{
  echo "UTC UTC0"
  for zone in $(awk '!/^#/ { print $3 }' "$dir/zone.tab" | sort); do
    echo "$zone $(tail -n 1 "$dir/$zone")"
  done
} > "$out/zones.txt"
awk 'NR == FNR { known[$1] = 1; next }
  FNR == 1 { print "Etc/GMT UTC"; print "Etc/UTC UTC" }
  $1 == "L" {
    target = ($2 == "Etc/UTC" || $2 == "Etc/GMT") ? "UTC" : $2
    if (known[target] && !known[$3]) print $3, target
  }' "$out/zones.txt" "$dir/tzdata.zi" | sort > "$out/links.txt"
