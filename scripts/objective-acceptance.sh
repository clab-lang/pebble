#!/usr/bin/env bash
# Operator-authored acceptance checks. The application implementation is generated during the run.
set -eu
repo=$(cd -- "$(dirname -- "$0")/.." && pwd)
binary=${PEBBLE_OBJECTIVE_BIN:-"$repo/pebble"}
trial=$(mktemp -d)
mkdir "$trial/project"
export XDG_STATE_HOME="$trial/state"
printf 'Trial directory %s\n' "$trial"
set +e
"$binary" swarm objective run "$trial/project"   'Build a Nim command-line application that manages a persistent JSON-backed task list. Support adding, listing, completing and deleting tasks. Include automated tests and usage documentation. Use root files main.nim, test_tasks.nim and README.md. CLI contract: add TEXT, list, complete ID, delete ID. The first ID is 1. Store data in tasks.json relative to the working directory. list prints IDs, text and the word DONE for completed items. The independent verifier compiles both Nim sources and exercises the CLI via separate invocations.'   --edit --seconds=600 --tokens=24000 "$@" --check -- /usr/bin/sh -ec '
test -s README.md
nim c --nimcache:/tmp/appcache --out:/out/tasks main.nim
nim c --nimcache:/tmp/testcache --out:/out/tests test_tasks.nim
cd /tmp
/out/tests
rm -f tasks.json
/out/tasks add cedar
/out/tasks add birch
/out/tasks list | grep cedar
/out/tasks complete 1
/out/tasks list | grep cedar | grep DONE
/out/tasks delete 1
if /out/tasks list | grep -q cedar; then exit 1; fi
/out/tasks list | grep birch
test -s tasks.json
' > "$trial/stdout" 2> "$trial/trace"
status=$?
set -e
cat "$trial/stdout"
printf 'Event trace %s\n' "$trial/trace"
exit "$status"
