# Pebble Phase VI baseline

## Source and architecture

The published main branch was `9a288144e05c8db0611f3cb98670eb8da8ed2907` at clone time. Work is on `phase-vi/stabilization`. The original development workspace remains untouched. It had an unborn Git branch and uncommitted files, so it cannot be compared by commit ancestry.

The CLI in `cli/pebble.nim` exposes directive processing and the local service. `core/directives.nim` parses directives, `tasks.nim` manages the in-memory queue, `worker.nim` schedules model requests, `backend.nim` calls a compatible endpoint, and `wire.nim` and `service.nim` implement the loopback API. Source proposals remain untrusted. The HTTP API supports submission and polling with request deduplication and bearer authentication. Durable task recovery, editor acceptance and the VSCodium extension remain open.

The published tree also includes `cli/*swarm*`, `cli/autonomy_cli.nim`, and `core/swarm/` for integer-list synthesis, local inference, workspace objectives, verification, diagnostics, candidate exploration, memory and terminal views. These remain available for compatibility. The independent LE SWARM repository owns future orchestration work. See [ownership](docs/phase6-ownership.md).

## Toolchain and verification

The package declares Nim >= 2.0.0. CI uses Nim 2.2.4 on ubuntu-latest, a C compiler and OpenSSL for the release build. Workspace checks require Linux and Bubblewrap. Local Nim 2.4.2 is installed by the system package manager with no altered package files according to `pacman -Qkk nim`. The published CI run [50445393879](https://github.com/clab-lang/pebble/actions/runs/50445393879) failed at test compilation.

The unsupported `maxBodySize` argument was introduced after Nim 2.2.4. The release build also used `readTimeout`, added in Nim 2.3.1. The compatibility client bounds response bytes while consuming the stream, rejects oversized declared bodies and disables redirects. On older Nim the service uses the attributed Nim 2.4.2 HTTP server implementation to retain its read deadline and request body cap. Endpoint regression tests cover exact and oversized bodies, chunked and close-delimited responses, redirects, malformed and truncated responses, and failed providers.

The unmodified CI commands `nimble test` and `nimble buildCli` passed in an Ubuntu 24.04.4 userspace with the official Nim 2.2.4 distribution and GCC 13.3.0. The environment used a cached Nimble package index because outbound GitHub downloads failed inside the isolated userspace. The ordinary CI run skips opt-in isolation tests. Separate host isolation results are recorded in the Phase VI verification report.

## Documentation and maintenance

The README describes the local directive workflow and accurately identifies in-memory API state. The API document explicitly lists unsupported lifecycle routes. The roadmap now assigns measurable milestones to the directive and editor workflow. The published repo has no editor extension. The old workspace additionally contained private engineering and roadmap files and `docs/current-status.md`. Public source also includes release, license, endpoint-security and CI changes absent from that uncommitted workspace.

The public workflow grants only contents read access. Apache-2.0 and Nim MIT notices are present. Generated state, environment files and private keys are ignored. Deprecated `std/sha1` imports remain in the research modules and emit warnings on Nim 2.4.2. Replacing them requires an explicit dependency and checkpoint hash compatibility review.
