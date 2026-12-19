# Agent definitions

Version 1 accepts a data-only agent manifest through the objective CLI. The
example in `examples/objective-agents.json` provides additional role guidance.

```sh
./pebble swarm objective run ./my-project 'Inspect test coverage and report gaps' \
  --mode=swarm --agents=examples/objective-agents.json
```

The root object has `version: 1`, `kind: "agent-definitions"`, and a `roles`
object. Supported keys are `architect`, `engineer`, `reviewer`, and `repairer`.
Each role accepts optional `model` and `prompt` strings. Use an exact installed
model tag. The CLI validates the manifest before running and saves the role
definitions with the objective. `--model` takes precedence over manifest model
assignments. The manifest supplies data without granting tool permissions.

External executable plugins and JSON-RPC transport are pending. Future plugin
contracts should negotiate version and capabilities, identify requested
permissions, and dispatch through the same host-controlled tool boundary.
