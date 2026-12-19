# Pebble Swarm architecture

[Phase II search, inference laboratory, terminal and evaluation](phase2.md)

Pebble's editor workflow and Swarm share the Nim project and CLI. Swarm is a separate execution path inside Pebble with an embeddable orchestration module. The existing local editor API still presents and accepts user-reviewed proposals. The research objective is to test where orchestration improves an approximately 500M-parameter model and eventually compare it with a standalone 70B model on selected tasks.

## Language and hardware

| Option | Performance and concurrency | Maintenance and interoperability |
|---|---|---|
| Nim | Native binary and asynchronous I/O through the standard library. Ollama handles GPU inference. | Already used by Pebble and installed on the host. Keep one build and test toolchain. A versioned process interface can support plugins in other languages. |
| Python | Inference I/O is practical with asyncio. CPU-bound search can move into native code or isolated processes. | Broad ML ecosystem and fast prototyping. A second runtime would duplicate packaging for the initial CLI. |
| Rust | Strong ownership guarantees, native compute and mature async libraries. | A viable choice for a new performance-critical service. Porting the working Pebble modules would add development and integration time. |

Keep Nim for the initial core. The observed host runs CachyOS with a Ryzen 7 8700F, Navi 44 and Ellesmere GPUs. Ollama 0.40.22 already offers Qwen2.5 Instruct at 494.03M parameters, quantized Q4_K_M. A 500M Coder tag was absent from the available catalog at initialization. The two logical roles can call the same resident Ollama model with fresh prompts. They use a 4,096-token inference context and serialize requests. Ollama decides device placement and residency with a five-minute keep-alive request. Quantization is selected through the installed model tag.

## Module boundaries

| Module | Responsibility |
|---|---|
| `core/swarm/puzzle.nim` | Parse bounded tasks and programs. Evaluate allowlisted integer-list operations and produce example scores. |
| `core/swarm/workflow.nim` | Schedule attempts, construct role-specific messages, enforce budgets, and select candidates using example scores. `Generator`, `SessionSink` and `AttemptSink` are embedding points. |
| `core/swarm/ollama.nim` | Read installed model metadata, stream native chat replies, collect token/timing telemetry and close requests on cancellation or timeout. [Ollama chat API](https://docs.ollama.com/api/chat) |
| `core/swarm/storage.nim` | Keep versioned session JSON in a private local directory. Use exclusive writers and atomic checkpoints. |
| `core/swarm/benchmark.nim` | Compare strategies using the same fixture set and evaluate holdouts out of band. Sample model VRAM after each run. [Ollama running-model API](https://docs.ollama.com/api/ps) |
| `cli/swarm_cli.nim` | Provide terminal discovery, profile import/export, progress, status, resume and benchmark output. |

Worker and Inspector have separate system messages and model assignments. A role starts each call with a fresh message list. Independent mode provides the task and examples to each role. Repair mode adds the best previous candidate and a compact verifier failure. The scheduler assigns seeds and roles directly. Custom role prompts can be supplied through a profile with the same two role slots.

## State, budgets and workspace boundary

A new session starts ready to resume. An active session records `running` and reserves an attempt and its generated-token allowance before sending the request. A final Ollama usage record reconciles the reservation with reported usage. If usage is missing after interruption, the ledger retains the full reservation. A subsequent resume marks any outstanding reservation `interrupted` and proceeds within the remaining budget.

Each attempt produces a verifier score, invalid output, duplicate, interruption or provider failure. The highest example score wins. Equal scores keep the earlier candidate. A lower score records a regression. Duplicate candidates and repeated diagnostics trigger a different repair prompt. Verification requires all public examples to pass. The two-role modes wait for two completed generations when the attempt budget allows. A paused run can resume, a verified run has passed its public checks, and an exhausted run has reached a budget. A provider failure pauses the run. The deadline is elapsed wall time from the first attempt and includes time between invocations. Active inference uses a monotonic clock.

Checkpoints live under `.pebble-swarm/run-…/` in the invocation directory. A temporary file is flushed and atomically renamed, and a process lock guards each session. Resume compares the selected model digests with the installed catalog. Strict mode rejects missing or oversized parameter metadata and accepts tags reported at 500M parameters or below. Ollama's catalog is the source of these metadata claims. [Ollama model catalog API](https://docs.ollama.com/api/tags)

Pebble sends task messages to loopback Ollama. The adapter checks for local weights and rejects cloud tags and remote metadata. Ollama controls its own service-level networking. `OLLAMA_NO_CLOUD=1` is the server setting for local-only service operation. Candidate programs are bounded data evaluated by Pebble's built-in operations. They have no shell, filesystem, network or plugin execution capabilities. Task text is kept in the user message as untrusted data. The session stores task examples and diagnostics locally, so treat the workspace state directory as project data. [Ollama local configuration](https://docs.ollama.com/faq#how-do-i-disable-ollamas-cloud-features)

## Testing and benchmark methodology

`nimble test` runs the existing scheduler and directive tests plus deterministic Swarm tests. The Swarm tests substitute scripted inference to check operation order, budget reservations, duplicate detection, rollback to a better candidate, checkpoint round trips, exclusive writers and model-size checks. The live release check builds the CLI, generates and verifies a candidate using Ollama, pauses and resumes a real checkpoint, and runs the fixed suite.

The suite has six tasks with two public examples and four held-out cases each. The committed holdouts are visible to maintainers and withheld from agent prompts, candidate selection and checkpointing. For a statistically independent result, create a sealed test suite before tuning prompts. A task counts as solved if its final selected candidate passes all four holdout cases. Partial case scores include empty and edge inputs and can be high even when the pipeline misses the objective. Public verification and held-out evaluation are reported separately.

| Mode | Candidate schedule |
|---|---|
| `single` | One Worker response. |
| `persistent` | Worker generates and then repairs with verifier evidence. |
| `swarm` | Worker and Inspector independently propose candidates. |
| `swarm-persistent` | Worker and Inspector alternate, passing verifier feedback through the scheduler. |

The default run sets a common ceiling of 90 seconds and 256 generated tokens per task, with four attempts and 64 generated tokens per call. Single and independent swarm make one and two calls respectively. These are common ceilings with different realized compute. The report records the fixture fingerprint, ordered attempts, model digest, seeds, generated and prompt tokens, charged tokens, wall time, regressions, repairs, duplicate candidates, failures and post-run Ollama VRAM samples. VRAM samples represent model residency at observation time. Wall times include the request and verification, including model loading when it occurs. Mode order rotates across tasks. The same model can remain warm across modes.

For a matched token-cap comparison, run each mode with `--tokens=N --per-call=N` for the standalone call and `--tokens=N --per-call=K` for multi-call strategies. Record the realized tokens and repeat runs across seeds. For matched-time studies, choose a common `--seconds` and sufficiently large remaining budgets, then report early termination and realized latency. Larger local baselines use `--mode=single --model=INSTALLED_TAG`. Strict mode applies to the small-model runs. No 70B result is available on this host.

## Phased roadmap

| Phase | Deliverable and exit criterion |
|---|---|
| 1. Local vertical slice | Generate an integer-list candidate through Ollama, verify it in Nim, checkpoint and resume, then compare four strategies on a fixed suite. |
| 2. Reasoning experiments | Add deterministic search as a control and test fresh critique, decomposition and tournaments against equal-budget baselines. Include one-role and per-role ablations and a sealed evaluation set. |
| 3. Scheduling and model adapters | Add explicit task dependencies, bounded parallel dispatch and provider capabilities when a second provider is exercised. Compare serial, concurrent and batched inference at 4K context on this host. Measure completion rate, latency, model load and peak VRAM before changing defaults. |
| 4. Context and plugin capabilities | Design versioned manifests and a host-dispatched schema for tools, providers, role presets, verifiers, memory, context processors, workflows and media generators. Start with deterministic context selection, calculator, read-only Git inspection and procedural pixel art. Treat plugin and generator outputs as untrusted. |
| 5. Reviewed coding workflows | Add narrowly scoped compiler and test verification against disposable snapshots under OS-enforced path, process and network restrictions. Surface results in Pebble's review flow. Keep source changes behind explicit user approval. |
| 6. Reproducible comparison | Expand task families, pre-register budgets and baseline models, reproduce runs across seeds, and publish task-level evidence when authorized. |
