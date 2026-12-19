# Pebble Phase VI verification

## Baseline and CI

Published main was `9a288144e05c8db0611f3cb98670eb8da8ed2907`. Work is on `phase-vi/stabilization`. The original combined workspace was preserved. The public [CI run](https://github.com/clab-lang/pebble/actions/runs/50445393879) failed at compilation. No push or merge was performed.

| Check | Result |
| --- | --- |
| Ubuntu 24.04.4, official Nim 2.2.4, GCC 13.3.0 | `nimble test` and `nimble buildCli` passed |
| Standard test invocation | 67 passed, 8 opt-in isolation tests skipped |
| Host with `PEBBLE_TEST_ISOLATION=1` | 67 passed, 0 skipped |
| Gitleaks 8.30.1 history and working directory | Both exit 0 |
| Provider regressions | Exact limit, oversized declared, chunked and close-delimited responses, redirect rejection, malformed JSON, invalid shape, truncation and provider failure passed |

The Ubuntu userspace used a cached Nimble package index after network downloads failed. The commands ran locally. GitHub-hosted Actions have yet to run on the changes. Local Nim 2.4.2 was an unmodified system package according to `pacman -Qkk nim`.

Nim 2.2.4 lacks the HTTP client's `maxBodySize` parameter. The bounded stream reader preserves the 2 MiB cap and rejects redirects. The release build revealed a second incompatibility with the server's `readTimeout`, introduced in Nim 2.3.1. The attributed Nim 2.4.2 server implementation preserves the request deadline on older Nim. The service retains its 1 MiB request body limit. The Nim MIT notice is included.

## Benchmark

The bundled Swarm compatibility commands were tested with a frozen Pebble binary, the installed local Qwen2.5-Coder 1.5B model, Ollama 0.40.22, 18 seconds and 2048 output tokens per trial. One trial per profile was run on the delimiter and original Nim task-list fixtures.

| Profile | Delimiter | Original task list |
| --- | --- | --- |
| Direct | Failed | Failed |
| Compiler feedback | Failed | Failed |
| Deterministic | Passed | Inapplicable |
| Scout | Failed | Failed |

The deterministic delimiter repair required zero model calls. The small sample does not establish general model quality. See the companion LE SWARM repository's `benchmarks/phase6/results/pebble` for exact records and configuration. The same repository contains the broader frozen matrix and the reusable driver. The original task-list independent assertions match its public checks.

The historical 14-call, 1,388-token failure and 72-token successful repair were recorded in the Phase IV report. They involve different paths and do not isolate a causal effect. The exact original raw pair was not recovered during this review.

## Ownership and remaining work

[Shared-code ownership](docs/phase6-ownership.md) proposes a compatibility migration. [Roadmap](ROADMAP.md) defines Phase VII–XII checks for durable tasks, editor integration, compiler-assisted directives, streaming, small-model efficiency and packaging.

The public task API remains in memory, and editor acceptance and cancellation routes remain open. The VSCodium extension is still pending. Deprecated SHA-1 imports need a compatibility review. Phase VII remains unstarted.
