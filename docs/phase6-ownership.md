# Pebble and LE SWARM ownership proposal

The public `main` tips reviewed were Pebble `9a288144e05c8db0611f3cb98670eb8da8ed2907` and LE SWARM `4a559aa3c89b3116a4bddce288b1f67a437f1405`. They shared 32 tracked Nim paths, 28 byte-for-byte. The four divergent files were `cli/autonomy_cli.nim`, `cli/swarm_cli.nim`, `core/swarm/storage.nim` and `tests/endpoint_tests.nim`. Those differences include invocation, storage namespace/migration and provider-specific endpoint tests. Comparing public tips avoids counting Phase VI edits as baseline duplication.

| Classification | Inventory and proposed owner |
| --- | --- |
| Pebble-specific | `cli/pebble.nim` and `core/{backend,directives,service,tasks,wire,worker}.nim`; directive parsing, FIFO, editor protocol, proposals, source anchors and human acceptance. Pebble owns persisted task state and a future editor client. |
| LE SWARM-specific | `cli/{leswarm,autonomy_cli,swarm_cli,swarm_canvas,swarm_dashboard,swarm_tui}.nim`; `core/swarm/{workflow,conversation,storage,ollama}.nim`; `core/swarm/autonomy/{runner,tools,exploration,graph,specialists,artifacts,cascade,memory,computation,context,providers}.nim`. LE SWARM owns objective sessions, sandbox policy, candidate lifecycle, scheduling and UI. The Pebble copies support its existing experimental command surface. |
| Legitimately shared infrastructure | The bounded HTTP client, compiler diagnostic representation and narrow Nim repair rules in `diagnostics`, `repairrules` and `knowledge`. Maintain copies with compatible contracts and independent tests in Phase VI. Consider extraction only after the directive proposal pipeline needs the same contracts and both repositories can release without a lockstep upgrade. |
| Legacy research | `core/swarm/{puzzle,search,benchmark,lab}.nim`; integer-list suites and published Phase II–V inputs/results. LE SWARM owns ongoing research. Preserve frozen historical scripts, artifacts and CLI documentation in Pebble until reproductions are available from Swarm or pinned historical tags. |
| Redundant after migration | Pebble's duplicate research CLI, TUI and associated suites become candidates for removal only after CLI replacement and historical reproducibility checks. The overlap review identified no source deletion authorized for Phase VI. |

## Migration sequence

1. Keep both buildable from a clean checkout. Document the de facto owners and standalone commands. New orchestration-specific features start in LE SWARM.
2. Inventory command invocations in published scripts and documents. Add a checked migration table from `pebble swarm ...` to `leswarm ...`, compare exit codes and scripted JSON fields, and fixture-test backward reads of legacy checkpoints. The two state namespaces must remain independently readable. Moving state should be explicit and copy-based.
3. Version portable diagnostic and proposal formats when they cross the directive boundary. Compare results from the same fixtures in both repositories. A shared library becomes an option only when the stable interface justifies the dependency.
4. Deprecate old entry points and package scripts in a tagged release before removing copies. Validate editor workflow, benchmark replay, state export and CLI behavior on independent clones before changing dependencies.
