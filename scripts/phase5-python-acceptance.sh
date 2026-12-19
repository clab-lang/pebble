#!/usr/bin/env bash
# Operator-owned cross-language check. No acceptance source is placed in the workspace.
set -eu
repo=$(cd -- "$(dirname -- "$0")/.." && pwd)
binary=${PEBBLE_OBJECTIVE_BIN:-"$repo/pebble"}
trial=$(mktemp -d)
mkdir "$trial/project"
export XDG_STATE_HOME="$trial/state"
printf 'Trial directory %s\n' "$trial"
set +e
"$binary" swarm objective run "$trial/project" 'Build a Python standard-library command-line task list with persistent JSON storage. Support add TEXT, list, complete ID and delete ID. The first ID is 1. Store tasks in tasks.json relative to the current directory. list must print IDs, task text and DONE for completed items. Include main.py, test_tasks.py with automated tests and README.md with usage.' --edit --seconds=300 --tokens=24000 "$@" --check -- /usr/bin/sh -ec '
test -s README.md
cp main.py test_tasks.py /tmp/
cd /tmp
python3 -m unittest test_tasks
rm -f tasks.json
python3 main.py add cedar
python3 main.py add birch
python3 main.py list | grep cedar
python3 main.py complete 1
python3 main.py list | grep cedar | grep DONE
python3 main.py delete 1
if python3 main.py list | grep -q cedar; then exit 1; fi
python3 main.py list | grep birch
python3 -c "import json; assert json.load(open(\"tasks.json\"))"
' > "$trial/stdout" 2> "$trial/trace"
status=$?
set -e
cat "$trial/stdout"
printf 'Event trace %s\n' "$trial/trace"
exit "$status"
