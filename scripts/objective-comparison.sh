#!/usr/bin/env bash
# Run each configuration serially against the same operator-authored checks.
set -eu
if [ "$#" -ne 1 ]; then
  printf 'Usage: bash scripts/objective-comparison.sh INSTALLED_MODEL_TAG\n' >&2
  exit 2
fi
repo=$(cd -- "$(dirname -- "$0")/.." && pwd)
model=$1
scratch=$(mktemp -d)
trap 'rm -f -- "$scratch/pebble" "$scratch/trial.log"; rmdir -- "$scratch"' EXIT
cp -- "$repo/pebble" "$scratch/pebble"
export PEBBLE_OBJECTIVE_BIN="$scratch/pebble"
for mode in scout single-persistent swarm overdrive; do
  options=()
  case "$mode" in
    scout) options=(--mode=scout --single-agent) ;;
    single-persistent) options=(--mode=overdrive --single-agent) ;;
    swarm) options=(--mode=swarm) ;;
    overdrive) options=(--mode=overdrive) ;;
  esac
  log="$scratch/trial.log"
  bash "$repo/scripts/objective-acceptance.sh" "${options[@]}" "--model=$model" > "$log" 2>&1 || true
  trial=$(awk '/^Trial directory / {print $3; exit}' "$log")
  if [ -z "$trial" ]; then cat "$log" >&2; exit 1; fi
  id=$(awk '/^Objective objective-/ {print $2; exit}' "$trial/trace")
  printf '%s %s\n' "$mode" "$trial" >&2
  XDG_STATE_HOME="$trial/state" "$PEBBLE_OBJECTIVE_BIN" swarm objective status "$id" --json
done
