# Phase III workspace objectives

## Tutorial

Build with `nimble buildCli`. Start Ollama and check the installed models with
`./pebble swarm models`.

Launch `./pebble swarm tui` for Scout conversation. The workspace objective modes are
`/mode swarm` and `/mode overdrive`. Use `/workspace PATH` to choose a project,
then enter an objective. Workspace objectives start with read access. Choosing
`/permissions edit` after setting a workspace authorizes text creation and
structured replacement in that directory. Changing the workspace resets the
grant. `/tasks` shows events and `/agents` shows the current assignment.
`/strategy enumerate` selects a legacy verified list strategy. All previous
legacy strategy names remain available through `/strategy`.

In the TUI, grant an exact verifier after selecting the workspace and enabling
edits. For example, enter
`/authorize-check ["/usr/bin/nim","c","-r","--nimcache:/tmp/cache","--out:/out/tests","tests.nim"]`.
Alternatively, supply the command on the CLI. The command runs against a
filtered, read-only source snapshot and uses `/tmp` for scratch and `/out` for
artifacts.

```sh
./pebble swarm objective help
./pebble swarm objective tools
./pebble swarm objective run ./my-project 'Review test coverage' --mode=swarm
./pebble swarm objective run ./my-project 'Implement the missing feature and run the tests' \
  --mode=overdrive --edit --check -- /usr/bin/nim c -r \
  --nimcache:/tmp/nimcache --out:/out/tests tests.nim
./pebble swarm objective status OBJECTIVE_ID
./pebble swarm objective resume OBJECTIVE_ID
```

Ctrl+C stops active execution. Resume carries forward the run's authorization,
agent definitions, objective and remaining budget. Objective state is stored
under the LE SWARM state directory in `objectives/`. Reopen a TUI objective
through Sessions or `/resume ID`. An exhausted or blocked run is terminal.
Start a fresh objective to supply a different command or resource budget.

## Architecture

The deterministic stage graph starts with Architect, sends a bounded plan
to Engineer, and uses a native check before Reviewer. Overdrive returns failed
checks or negative reviews to Repairer, with the latest check output kept
separately from subsequent tool reads. Scout in the objective CLI uses one
role. `--single-agent` makes repair rounds reuse the Engineer's model role and
omits independent review for comparison runs. The TUI's default Scout mode
continues to use the ordinary streaming conversation path.

Each model request is independently reconstructed from task text, planned
criteria, the current inventory, recent tools and verifier observations. The
model proposes typed JSON actions. The host validates paths, permission grants,
argument types, expected text, time and token limits. A native check with exit
zero is the source of verified status. A report without a passing check is
labeled delivered or blocked. Exact duplicate action batches are skipped
within an execution. File edits are journaled and the source of a passing
check is retained as a separate snapshot.

The native adapter uses the installed Ollama catalog. Typical role preferences
include Qwen3.5 4B and Qwen2.5-Coder 7B. Missing tags fall back to an installed
local text model. Roles can share a model with independent requests. A routing heuristic considers
resident models, available RAM and the free memory of one GPU at a time. The
bounded scheduler is serial so it does not assume GPUs pool memory or that
models and contexts fit concurrently.

An opt-in `--endpoint=http://127.0.0.1:8080/v1` uses model discovery and a JSON
chat-completions protocol on a loopback compatible server. This adapter uses
non-streaming structured completions and observes cancellation locally. It was
not validated against specific llama.cpp or NIM releases. Native Ollama chat
continues to stream. Remote endpoints are outside this implementation.

## Tool and isolation contract

`objective tools` prints the tool identifiers and field types. The initial
registry supports list, literal search, read, create, exact replace, revision-checked rewrite and an
operator-configured check. Checks are dispatched by the scheduler. A model
cannot choose the executable or argv. Create uses exclusive creation. Replace
requires a unique exact match and saves the prior contents in the run state.
Absolute paths, traversal, symbolic links, hidden path components, several
credential-like filenames and multiply linked files are skipped or rejected.
A regular visible text file can still contain secrets. Grant access to a
specific workspace whose contents may be sent to the selected local server.

File operations use descriptor-relative resolution. Bubblewrap runs checks in
separate namespaces with a cleared environment, a read-only toolchain and a
read-only snapshot of eligible workspace text. A private output folder is
writable. This setup depends on the OS kernel, Bubblewrap, and installed system
toolchain. It has per-process resource limits and a capped captured output.
There is no aggregate artifact quota or defense against a concurrent local
editor racing an exact replacement. Use a disposable or isolated checkout
when running unattended edits or checks. The process boundary is not a hostile
multi-tenant sandbox.

## Evaluation

Run the operator-authored acceptance driver against a new empty workspace:

```sh
bash scripts/objective-acceptance.sh --mode=overdrive
bash scripts/objective-acceptance.sh --mode=scout --single-agent
bash scripts/objective-acceptance.sh --mode=overdrive --single-agent
bash scripts/objective-acceptance.sh --mode=swarm
```

Each run saves the trace and displays the path to its state and artifacts.
For a serial four-way run with JSON metrics, use
`bash scripts/objective-comparison.sh INSTALLED_MODEL_TAG`.
Use the same explicit model with `--model=TAG` for role-count comparisons.
The objective state records elapsed time, Ollama load duration, prompt tokens,
charged output tokens, model calls, tool calls and repair rounds. Run multiple
trials for a comparative completion-rate estimate. Peak memory and automatic
human-intervention counts are pending.
