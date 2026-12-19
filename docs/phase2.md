# Pebble Swarm Phase II

## Result

Deterministic enumeration solved **23 of 24** tasks on the separately generated evaluation fixture, compared with **0 of 24** for Qwen2.5 494M single-pass and **7 of 24** for the installed Qwen2.5-Coder 1.5B reference. The model-guided mode matched enumeration's accuracy. It used **785 generated tokens** and checked **8,473 more branches**. On this suite, the deterministic search accounts for the improvement. The language-model guidance added zero task wins. The existing default remains in place.

| Evaluation configuration | Full tasks / 24 | Cases / 192 | Generated tokens | Search nodes |
|---|---:|---:|---:|---:|
| 494M single-pass | 0 | 16 | 608 | 0 |
| 494M Worker repair | 0 | 16 | 1,230 | 0 |
| 494M Worker + Inspector repair | 0 | 16 | 1,227 | 0 |
| 494M best-of-N | 0 | 16 | 1,346 | 0 |
| Deterministic enumeration | **23** | **189** | **0** | 33,556 |
| Deterministic beam | 22 | 186 | 0 | 14,527 |
| 494M-guided enumeration | **23** | **189** | 785 | 42,029 |
| Adaptive beam with conditional guidance | 22 | 186 | 0 | 14,527 |
| 1.5B Coder single-pass reference | 7 | 72 | 275 | 0 |

Enumeration's paired wins and losses were 23–0 against 494M single-pass (two-sided exact McNemar *p* = 2.38 × 10⁻⁷) and 16–0 against the 1.5B reference (*p* = 3.05 × 10⁻⁵). Each comparison uses full-task success. The synthetic tasks share an operation algebra and several task families, so these paired statistics describe the fixture. Arbitrary programming, other model families, and 70B comparisons require separate evidence.

One diagnostic illustrates the limit of example-based synthesis. For “maximum absolute value among odd integers,” the shorter program `odd → max` fit all four public cases; `odd → abs → max` is needed when a negative odd value has the largest magnitude. The chosen pipeline passed five of eight holdout cases. A discriminating public case would expose the ambiguity without using holdout answers.

## Phase I audit

The first control replay reproduced 0/6 full solves across the 494M modes. In a second run with request/response tracing, single-pass passed 9/24 holdout cases, Worker repair passed 9/24, independent two-agent passed 9/24, and two-agent repair passed 7/24. The traced run used 203, 457, 280, and 423 generated tokens respectively. Some outputs changed across repeated runs despite the same nominal seed. Ollama runtime and cache state were shared, so trace results describe the observed run.

| Failure | Observed evidence |
|---|---|
| Semantic mapping | The “first distinct odds” candidates commonly used `unique` and `take:2` without an odd filter. Public example `[2,5,5,7,1,3]` became `[2,5]` instead of `[5,7]`. |
| Ordering and redundant steps | For “three largest distinct,” the first reply used `unique → take:3 → sort → sort_desc → reverse → take:2`. Taking items before sorting loses large elements. The same candidate survived repair because competing candidates also scored zero. |
| Weak repair conditioning | The original prompts framed repair around a “last failure,” then sent the first tied best candidate's diagnostic plus an optional second diagnostic. Inspectors sometimes replaced a partial composition with `reverse → take:2` rather than fixing the missing filter or ordering. That exact format-example pipeline appeared eight times across the trace. This is consistent with copying the example or falling back to a familiar program. |
| Repeated behavior | Sixteen of the 66 attempts were observational repeats within their own run when independently grouped by outputs on the two public examples. Exact step comparison misses alternative programs with the same behavior on those inputs. |
| Candidate selection plateau | All 66 candidates scored zero on the public checks. All 24 runs kept their first candidate under the documented tie rule. More calls could only help if a later candidate improved public score. The 7/24 versus 9/24 result came from distinct initial samples; subsequent repair did not improve them. |
| Parse and stop budgets | All 66 raw replies parsed to the recorded programs, all ended with Ollama's `stop` reason, and none hit its generation cap. Raising the cap from 64 to 128 produced no full solution in the controlled lab. |
| Verifier and scheduler | An independent Python oracle reproduced every public attempt score and every selected candidate's holdout score. The scheduler dispatched the intended roles and the first-on-tie rule behaved as implemented. There was no observed provider error or stale checkpoint in the trace. |
| Template and context | The installed model reports a Qwen ChatML-style template. Its system and user turns were present in the traced requests. There was no observed 4K capacity issue. A 1K context reduced measured residency and yielded no full solves. Individual chat-template choices remain an experimental variable. |

The evidence explains why the two-agent persistent result should not be read as proof that inspectors actively worsened a selected candidate. The selector kept the first candidate and follow-up calls failed to dislodge it. Repair added context and generated tokens without providing a useful progress signal on those tasks.

## Inference experiments

The manifest varied temperature, top-p, top-k, seed, context size, token cap, stop string, prompt brevity, few-shot examples, output constraints, model quantization, coding specialization and role schedule. Individual-factor variants were compared with the same Q4_K_M control. Compact plus few-shot is compared with compact alone. The sampling bundle and free-text pseudocode are multi-factor diagnostics. A follow-up validation replay compared retrieved demonstrations from a small, separately verified library with the fixed example and compact prompt. Retrieved examples passed 8/64 cases using 109 generated tokens. The fixed example passed 9/64 using 104 tokens, and the compact prompt passed 5/64 using 333 tokens. Each variant solved zero full tasks. Retrieval used only objective terms and the expected output type. The configured stop string was an unused sentinel in the tested prompts, so the result does not estimate a stop phrase's effect when it actually fires. A model tag's catalog digest and parameters, per-attempt token and timing counts, post-run residency and process lifetime peak RSS are recorded where available.

| Model or variant | Development solves / 6 | Validation solves / 8 | Development cases / 24 | Validation cases / 64 | Max sampled model VRAM |
|---|---:|---:|---:|---:|---:|
| Q4_K_M control | 0 | 0 | 8 | 5 | 484 MB |
| Q5_K_M | 0 | 0 | 6 | 8 | 506 MB |
| Q6_K | 1 | 0 | 9 | 9 | 592 MB |
| Q8_0 | 1 | 0 | 9 | 8 | 617 MB |
| FP16 | 1 | 0 | 10 | 9 | 1,080 MB |
| 494M Coder Q4_K_M | 0 | 0 | 8 | 7 | 484 MB |
| Q4_K_M compact few-shot | 0 | 0 | 9 | 7 | 484 MB |

FP16 had the highest development case total and won the registry's development selection. It solved zero complete validation tasks, so the registry recorded it as experimental. Q8_0 obtained the same development task count with 73 generated tokens versus 204 for the Q4 control, illustrating why token speed alone is an incomplete efficiency measure. The FP16 tag is 16-bit weights; no FP32 trial was run.

On development, exact schema constraints passed 8/24 cases. JSON-only mode passed 4/24, free JSON passed 0/24, and pipe-delimited pseudocode passed 1/24. These are parser-plus-semantic outcomes. The separate code probes pin strict 494M under Bubblewrap with per-process limits, a read-only toolchain, empty temporary storage, and no host workspace or network mount. Unrestricted Python on the six original list tasks solved 0/6 at caps of 64, 128, and 256. At 64, all six ended at the generation limit with invalid Python. At 256, all six parsed and ran through the isolated evaluator, with zero holdout passes. Changing the requested return type to “JSON-compatible data” yielded zero valid Python replies at 128 and 256; replies sometimes echoed the task as JSON. Two repair fixtures and five additional structured data, arithmetic, logic, planning and tool-routing fixtures tested the code path separately. Nim repair passed 1/8 held-out cases with one compile failure. Python repair passed 0/8; Python on the five additional fixtures passed 0/15. Those were diagnostics, independent of the final list/aggregation comparison.

## Orchestration and terminal

Pebble compiles pipeline tokens to checked operations with bounded arguments. The verifier distinguishes list outputs from scalar reductions. Sorting, reversing, filtering, mapping, uniqueness, slicing and reductions share one deterministic implementation. Public counterexamples carry structured expected and actual values. Tests, holdout cases and scores stay outside model prompts and model-guided branch selection.

Enumeration and beam explore a tree of operation prefixes. A branch is rejected when its list is already shorter than a required public output and no operation can increase its length. Identical outputs across all public inputs share an equivalence class. Guided search asks a model for likely operations, then uses those hints only to order branches. Adaptive mode starts with a short deterministic beam pass, switches to guidance on an unverified plateau, and feeds a public counterexample to that call. Search, inference and verification have separate telemetry. Checkpoints retain candidates, attempt accounting and completed search passes. Resuming an interrupted pass keeps its spent node count and restarts the bounded frontier. A resumed process reconstructs the frontier within the remaining budget.

The LE SWARM terminal renders a monochrome Braille orbital view from dispatch, checkpoint, and search events, with Ollama and available Linux telemetry. The command bar accepts objectives with verification examples or a JSON task. Use the Agent and Candidate views to inspect the last prompt and programs, Timeline to review real dispatches, Lab to load a benchmark comparison, Models to choose an installed strict tag, and History to see local checkpoints. Start or resume with `r`, pause at the next boundary with `p`, cancel with `c`, and exit with `q`. The Tools panel lists built-in capabilities. Custom Worker and Inspector prompts come from imported profiles. A third-party specialist loader and evolutionary mutation were outside this increment.

## Reproduction

Build with `nimble buildCli` and run `nimble test`. The experimental Ollama tags are Qwen2.5 0.5B Instruct Q4_K_M, Q5_K_M, Q6_K, Q8_0 and FP16, and Qwen2.5-Coder 0.5B Instruct Q4_K_M. Select the 1.5B reference with `--model=TAG` without `--strict-500m`. [Ollama base-model variants](https://ollama.com/library/qwen2.5/tags), [Ollama Coder variants](https://ollama.com/library/qwen2.5-coder/tags)

```sh
./pebble swarm benchmark benchmarks/list-pipelines.json --strict-500m --trace
./pebble swarm lab benchmarks/list-pipelines.json benchmarks/phase2/trials.json > development.json
python3 -c 'import json; p=json.load(open("benchmarks/phase2/trials.json")); p["partition"]="validation"; print(json.dumps(p))' > validation-trials.json
./pebble swarm lab benchmarks/phase2/validation.json validation-trials.json > validation.json
./pebble swarm registry development.json validation.json > registry.json
./pebble swarm lab benchmarks/phase2/validation.json benchmarks/phase2/retrieval-trials.json --trace
./pebble swarm tui benchmarks/example-task.json --mode=guided
python3 benchmarks/phase2/code_probe.py benchmarks/phase2/repair.json --language nim --cap=128
python3 benchmarks/phase2/code_probe.py benchmarks/list-pipelines.json --prompt=list --cap=256
```

Before tuning, the evaluation fixture was generated, fingerprinted and kept out of development and validation. The primary strategy and analysis were selected from those two sets before running the evaluation. To replay the now-reported fixture, generate it with the released seed. Use a fresh partition and clean holdout for new promotion decisions.

```sh
python3 benchmarks/phase2/make_suites.py evaluation --seed 272609681843149231 > evaluation.json
./pebble swarm benchmark evaluation.json --strict-500m \
  --mode=single --mode=persistent --mode=swarm-persistent --mode=best-of \
  --mode=enumerate --mode=beam --mode=guided --mode=adaptive \
  --seconds=2 --tokens=64 --per-call=64
./pebble swarm benchmark evaluation.json --mode=single \
  --model=qwen2.5-coder:1.5b-instruct-q4_K_M --seconds=2 --tokens=64 --per-call=64
```

The final evaluation used common ceilings of two seconds and 64 generated tokens per task, plus a 20,000-node cap and depth five. It did not force each mode to consume its full budgets. Two separate validation runs emphasized either a one-second clock with 256 allowed tokens or a 64-token cap with 30 seconds. Enumeration solved 7/8 tasks in both, guided solved 7/8, and 494M single-pass solved 0/8. Ollama latency includes warm/cold effects, GPU residency is sampled rather than peak, and the benchmark records generated tokens separately from locally evaluated search nodes. The task suite is deliberately bounded to programs the algebra can represent; unrestricted coding metrics from the separate diagnostic should not be conflated with its success rates.
