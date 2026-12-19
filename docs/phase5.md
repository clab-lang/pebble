# Phase V Intelligence Cascade

## Running an objective

```sh
nimble buildCli
PEBBLE_TEST_ISOLATION=1 nimble test
./pebble swarm objective compute "calc 25 * 4"
./pebble swarm objective rules
bash scripts/objective-acceptance.sh --cascade --plain-artifacts --single-agent --model=qwen2.5-coder:7b --seconds=360
bash scripts/phase5-python-acceptance.sh --cascade --plain-artifacts --single-agent --model=qwen2.5-coder:7b
```

The CLI defaults to 60 seconds for Scout, 300 for Swarm and 1,200 for
Overdrive. Specify `--seconds`, `--tokens`, `--prompt-tokens`, `--calls`,
`--tool-calls`, or `--repairs` for research runs. Model call and tool limits
bound execution at dispatch boundaries. The prompt token limit uses reported
provider usage, so the last request can cross the prompt limit. Internal
context reads use the existing bounded workspace tools and are separate from
the counted model-facing calls. An objective stopped by a budget can be
resumed with explicit `--add-seconds`, `--add-tokens`, `--add-calls`,
`--add-tools`, `--add-prompt-tokens` and `--add-repairs` increments.

The cascade attaches compiler output and local references before inference.
The ledger records which tier handled verification, retrieval, a model
proposal or a retry. Operator-approved deterministic repairs can finish a
narrow objective without a model when the full authorized verifier passes.
Use `--require-review` to retain independent review in collaborative mode.
The verifier snapshot and review status are recorded separately. Passing an
operator-supplied compile-only check is limited to compilation evidence.

`--plain-artifacts` uses line-delimited file blocks during initial generation
and may request plain source for a focused repair after a stalled proposal.
The host translates complete blocks into the existing validated workspace
tool requests. Use `--no-rules` and `--no-knowledge` for component ablations.
Existing JSON tool calling remains available without the plain-artifact flag.

In LE SWARM, select a workspace and mode, then enable `/cascade` before starting
an objective. The Agents view displays the active tier, budgets, review status
and recent ledger entries. The trace shows real compiler and rollback events.

## Compiler candidates and recovery

The versioned registry exposes matching diagnostic classes, preconditions,
source context, transformations and check requirements. Each proposal
passes through a revision-checked splice. The same authorized verifier reruns
after the edit. A candidate without diagnostic progress is rolled back using
the exact written revision. A parse error can expose an earlier type error in
the same file. That transition counts as progress, and completion still needs
a passing authorized verifier.

A passing full check retains a private verified source snapshot. If the review
times out, the report retains the passing check and records interruption.
There is no automatic whole-project restore on interruption.

## Independent candidates

Pass `--candidate=TAG` two to four times instead of `--model` to evaluate
independent sequential branches. This requires an explicit check grant.
The orchestrator copies an eligible text snapshot into an empty private
directory for each branch, divides the objective limits among candidates
and alternates artifact protocols. It selects the first verified candidate
using the unchanged authorized check. The result points to a private
workspace and session. The source workspace remains untouched. Integration
into the original workspace is a separate operator action.

## Model evidence and memory

`scripts/phase5-tournament.py` runs local models on reproducible fixtures and
records tags, quantization, digests, bytes and measured usage. Only installed
local tags are accepted.

```sh
python3 scripts/phase5-tournament.py qwen2.5-coder:1.5b-instruct-q4_K_M qwen2.5-coder:7b --output /tmp/pebble-capabilities
./pebble swarm objective memory record OBJECTIVE_ID
./pebble swarm objective memory list
./pebble swarm objective memory export > routing.json
./pebble swarm objective run WORKSPACE "OBJECTIVE" --routing=routing.json
```

Memory is opt-in and stores metadata from checks that passed. It excludes
objective text, tests, prompts and patches. The policy exporter skips models
whose current digest differs from the recorded digest. The resulting
versioned policy has per-category preferred and fallback tags. Explicit
model assignments take priority. Use a separate XDG state directory for
evaluation and keep evaluation outcomes out of training memory. The memory
command also supports explicit clearing.

## Current limits

Execution is sequential. Dynamic graph expansion, parallel branches,
automatic workspace integration and complete project rollback remain
pending. Memory evidence from opted-in successes is useful for preferences
but does not estimate a model's general success rate. The tournament records
a focused set of skills and does not establish comprehensive model rankings.

## Staged file generation

Use `--outputs=module.nim,main.nim,test_module.nim,README.md` to supply a
file order directly, or use `--output-plan=PATH` to specify units with explicit
dependencies and one output file per unit. Both options require Overdrive
and an authorized final check. Use `--unit-compile` to run an additional
sandboxed Nim type check before dependent units begin. The original final
check still governs acceptance.

A staged request names only its current output and supplies bounded
dependency source and compiler evidence. The host assigns the output path.
If an existing source revision fits in the context budget, the generator can
provide a revision-checked whole-file replacement. Otherwise the existing
structured editing tools remain available. The host stores fresh revision
identifiers after native unit repairs.

For an explicit plan, use the same unit keys as the generated graph. For
example:

```json
[
  {"id":"library","criterion":"Implement the reusable API.",
   "inputs":[],"dependencies":[],"outputs":["library.nim"]},
  {"id":"checks","criterion":"Test the observed API.",
   "inputs":["library.nim"],"dependencies":["library"],"outputs":["test_library.nim"]}
]
```
