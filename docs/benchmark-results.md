# Benchmark methodology and results

One local run of the bundled list-pipelines suite. Each mode evaluated six tasks against public examples and held-out cases. A task counts as solved only when all holdout cases pass.

Run from the repository root:

    ./pebble swarm benchmark benchmarks/list-pipelines.json --strict-500m --attempts=1 --seconds=10 --tokens=512

CPU: AMD Ryzen 7 8700F 8-Core Processor. Ollama 0.40.22. Worker and inspector: qwen2.5:0.5b-instruct-q4_K_M. The model tag specifies Q4_K_M quantization. Seed 42, per-call limit 64 tokens, sequential inference. Peak Pebble process RSS 4876 KiB. GPU model and inference sampling settings were not recorded in this run.

| Mode | Solved tasks | Holdout cases | Generated tokens | Wall time ms |
| --- | ---: | ---: | ---: | ---: |
| single | 0/6 | 9/24 | 195 | 2541 |
| persistent | 0/6 | 9/24 | 217 | 2022 |
| swarm | 0/6 | 9/24 | 195 | 1825 |
| swarm-persistent | 0/6 | 8/24 | 195 | 1731 |

All modes failed to solve a complete task under this budget. These results do not establish a benefit from orchestration. Wall time is the sum of recorded task times. Compiler repair and scheduling overhead were not measured by this suite.
