# Pebble

A local-first coding harness for queuing source directives, reviewing model proposals, and evaluating bounded agent workflows.

Pebble queues local model requests from source-code directives and returns proposals for review. Its Swarm research commands test whether fresh contexts, targeted repair and deterministic verification help small models solve bounded tasks.

## Build and test on Linux

Use Nim 2.x, Nimble and a C compiler. The Swarm commands use a local Ollama server and an already installed model.

```sh
nimble test
nimble buildCli
./pebble help
./pebble swarm models
```

The FIFO CLI accepts `@ask` and `@implement` comments. `./pebble serve` exposes the [local editor API](docs/api-v1.md).

## Quick start

~~~sh
printf "# @ask Explain this function\n" | ./pebble run --fake
~~~

The fake backend exercises the queue without a model. For real inference, start a compatible local server. Configure PEBBLE_MODEL_BASE_URL and PEBBLE_MODEL, and optionally PEBBLE_MODEL_API_KEY.

## Generate, verify and resume

Start an interactive task runner with `./pebble swarm`, or run the example from the repo root.

```sh
./pebble swarm run benchmarks/example-task.json --strict-500m --pause-after=1
./pebble swarm resume SESSION_ID
./pebble swarm status SESSION_ID
```

Use the `run-…` identifier printed by the first command. A task JSON file contains an `id`, an `objective`, and example input/expected-output pairs. The agents propose integer-list pipelines. Pebble evaluates every example, records the best candidate and prints the result. Ctrl-C pauses the session and closes the inference connection.

The default model is `qwen2.5:0.5b-instruct-q4_K_M`. Pass `--model=TAG` to select an installed Ollama model. Export the default role profile with `./pebble swarm profile > profile.json` and import a profile with `--profile=profile.json`. See `./pebble swarm help` for execution budgets.

## Run the benchmark

```sh
./pebble swarm benchmark benchmarks/list-pipelines.json --strict-500m > benchmark-494m.json
```

The JSON records each attempt and scores the selected candidate on holdout cases. [Architecture, execution states, roadmap and benchmark methods](docs/swarm.md)


## Workspace objectives

Phase III adds read-only planning, opt-in workspace edits, checkpointed
repair, and sandboxed checks declared by the operator. See the
[workspace tutorial and architecture](docs/autonomy.md) and
[agent manifest guide](docs/objective-plugins.md).

### Compiler-aware workspace objectives

[Phase IV compiler diagnostics, dependency graphs, specialist manifests and evaluation](docs/phase4.md)

### Intelligence Cascade

[Phase V execution profiles, transactional compiler repairs, isolated candidate exploration and evidence memory](docs/phase5.md)

## Command reference

- pebble help displays top-level usage.
- pebble run [--fake] [source-file] processes directives from a file or stdin.
- pebble serve [--port=N] starts the authenticated loopback API.
- pebble swarm help lists research commands and budgets.

## Troubleshooting and limitations

Check that the model server is running and the model tag is installed. Workspace verification requires Linux and Bubblewrap with user namespaces enabled. Generated proposals are untrusted and require review. Task queues in the HTTP service are in memory; swarm sessions use local checkpoints. Benchmark results depend on the model and hardware.

## Roadmap

See the phase documents for implemented research capabilities and limitations. Future work includes broader provider validation and repeatable evaluation on additional hardware.

See [benchmark methodology and results](docs/benchmark-results.md) for a bounded local run and its failures.
