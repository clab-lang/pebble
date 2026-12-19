# Phase IV compiler intelligence and evaluation

## Use it

```sh
nimble buildCli
PEBBLE_TEST_ISOLATION=1 nimble test
./pebble swarm objective help
bash scripts/objective-acceptance.sh --mode=overdrive --model=qwen2.5-coder:7b
bash scripts/objective-acceptance.sh --mode=overdrive --decompose --unit-compile
```

Compiler-aware repair runs in Overdrive using the existing authorized verifier.
Set `--context-bytes=N` to cap the serialized user-context packet at 2,048–12,000
bytes. System instructions and tool schemas are separate. The default packet
cap is 6,500 bytes. Model output limits are separate from context limits.

Use `--decompose` on a collaborative objective with an authorized check to
request a small dependency graph. Units have declared inputs, exclusive output
files and acceptance criteria. A unit becomes materialized when the host can
read all its declared outputs. `--unit-compile` explicitly grants a sandboxed
`nim check` for Nim unit outputs. A compile check is syntax and type evidence.
The original authorized verifier still determines objective completion.

Load an operator-supplied specialist manifest with
`--agents=examples/nim-specialist.json`. Its example uses an existing local
Qwen coder tag. The registry validates language, provider, installed tag,
context requirement and failure threshold. Explicit model overrides take
precedence. Check outcomes and model usage are kept by language and model in the
objective checkpoint. Routing uses observed successful repairs when available
and can choose an alternate installed model on repeated failure.

## Repair pipeline

The tool runner retains full compiler logs in private objective state. The
context compiler selects the primary diagnostic, location, related declaration,
nearby source lines, expression, types and suggestions. Cascading diagnostics
are counted. Nim guidance comes from generic language notes and allowlisted
signature discovery in the installed standard-library sources. The packet
contains source provenance and is assembled afresh each turn. The repairer
uses an exact replacement or a revision-checked line span. After a stalled
turn, the structured schema can require an edit instead of another search.

The host can propose two narrow Nim edits from compiler evidence. One inserts
a missing procedure body delimiter when the compiler identifies its position.
The other extracts array entries from a bare `parseJson` expression when the
compiler reports a `JsonNode` versus `seq[JsonNode]` mismatch. The same
authorized verifier reruns after each candidate. These rules cannot mark an
objective verified from predicted success.

Repeated diagnostic fingerprints, identical batches and revision-checked
changes inform replanning. On a complete check, the verified source snapshot
remains available. An independent reviewer receives a bounded subset of
changed source. Findings count when evidence is quoted from observed source.
An incomplete review is recorded separately from passing compiler or test
evidence.

The Agents view shows the current strategy, declared dependencies, check counts
and context peak. The trace view shows retrieval, compiler repairs and routing
decisions. Orbital signals draw from actual events. The demo retains the
existing monospace grayscale renderer and reduced-motion controls.

## Evaluate

```sh
python3 scripts/phase4-eval.py --partition development --profile overdrive \
  --model qwen2.5-coder:1.5b-instruct-q4_K_M --output /tmp/pebble-phase4-dev
python3 scripts/phase4-eval.py --partition evaluation --profile overdrive \
  --model qwen2.5-coder:1.5b-instruct-q4_K_M --output /tmp/pebble-phase4-eval
python3 scripts/phase4-optimize.py --model qwen2.5-coder:1.5b-instruct-q4_K_M \
  --task delimiter --evaluate --output /tmp/pebble-phase4-selection
```

The driver supports standalone single-shot generation, Scout, single-agent
persistence, Swarm, Overdrive and dependency decomposition. It freezes the
binary, records the suite digest, model digest, seed and configured budgets,
and can repeat a trial. The held acceptance command runs only after generation,
in separate state, using the isolated `objective verify` entry point. The
model receives public compiler output during execution. The checked-in suite
is a reproducible visible fixture and should not be used to claim sealed-test
generalization. The optimizer uses a bounded development-only grid and writes
its selection before optionally evaluating it.

## Scope

Candidate generation remains sequential. There is no automatic rollback of an
entire project to its best snapshot, cross-project learning database, evaluation
of a custom fine-tuned Nim model, or peak-memory instrumentation. Unit compile
checks validate declared Nim outputs. Arbitrary per-unit test commands and
dynamic graph expansion are pending.
