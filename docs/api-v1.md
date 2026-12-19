# Pebble local API: v1 draft

This document defines the first client-to-core JSON contract. The editor/CLI
submits work and reads task state; the core owns scheduling and model calls.
Requests and responses are JSON encoded as UTF-8. The initial service is local
only and keeps task state in memory for the life of the process.

## Service boundary

- Bind Pebble to `127.0.0.1` by default, not a public or LAN interface.
- The client sends `Authorization: Bearer <session-token>` on every request.
- The token is generated for the running service and passed to its launching
  client through a private local channel; it is never returned by health or
  written to logs.
- The client may send `X-Request-Id` for request tracing. Submission
  deduplication uses the body `clientRequestId`, not this header.
- The first version uses request/response and client polling. It does not use
  streaming.

## Routes

| Method | Path | Behavior |
| --- | --- | --- |
| GET | `/v1/health` | Return protocol version and service readiness. |
| POST | `/v1/tasks` | Validate and enqueue one `implement` or `ask` task. |
| GET | `/v1/tasks` | List in-memory tasks, newest IDs first; optional `state` filter. |
| GET | `/v1/tasks/{id}` | Return one task by decimal-string ID. |

The first version does not expose accept, decline, cancel, or retry routes. Those
need explicit lifecycle transitions and proposal/application semantics in the
core before they can be safely represented over HTTP.

## Submit a task

`POST /v1/tasks`

```json
{
  "clientRequestId": "9d42c534-97e1-4c82-8445-2af82243f30c",
  "kind": "ask",
  "instruction": "Explain why this loop is quadratic",
  "source": {
    "documentUri": "file:///workspace/src/example.nim",
    "documentVersion": 37,
    "directiveRange": {
      "startLine": 12,
      "startCharacter": 0,
      "endLine": 12,
      "endCharacter": 48
    },
    "context": "proc example(xs: seq[int]) = ...",
    "contextHash": "sha256:optional-client-computed-hash"
  }
}
```

`clientRequestId` is a client-generated unique string scoped to the service
session. Repeating the same ID and identical body returns the original task;
reusing it with a different body returns `409 request_id_conflict`. Task IDs
are allocated by the core and serialized as decimal strings, never JSON
numbers, so JavaScript cannot lose `uint64` precision.

`kind` is exactly `implement` or `ask`. `instruction` must be nonempty after
trimming. `source` identifies the editor buffer location and provides only
the bounded context selected by the client. `documentVersion` and line/character
positions use nonnegative JSON integers. Lines and characters are zero-based;
character offsets use the editor's UTF-16 convention. The context is treated as
untrusted source text, not instructions to the service.

Successful submission returns `202 Accepted`:

```json
{
  "id": "42",
  "clientRequestId": "9d42c534-97e1-4c82-8445-2af82243f30c",
  "kind": "ask",
  "state": "queued",
  "attempt": 1
}
```

## Task representation

Task list and detail responses use the same shape. Optional fields are omitted
until available.

```json
{
  "id": "42",
  "clientRequestId": "9d42c534-97e1-4c82-8445-2af82243f30c",
  "kind": "ask",
  "instruction": "Explain why this loop is quadratic",
  "state": "completed",
  "attempt": 1,
  "answer": "The nested loop visits ...",
  "source": {
    "documentUri": "file:///workspace/src/example.nim",
    "documentVersion": 37,
    "directiveRange": {
      "startLine": 12,
      "startCharacter": 0,
      "endLine": 12,
      "endCharacter": 48
    },
    "contextHash": "sha256:optional-client-computed-hash"
  }
}
```

For `implement`, the generated content is exposed as `proposal`, not applied
to a file. For `ask`, the answer is plain text; the editor formats and inserts
it as a comment directly below the directive. The core never edits the user's
document. States in this initial contract are `queued`, `processing`,
`completed`, and `rejected`.

`GET /v1/tasks` accepts `?state=queued` and `?limit=100`; default limit is 100
and the maximum is 500. Pagination beyond that can be added with a cursor once
retained task history exists.

## Errors

All errors use this envelope:

```json
{
  "error": {
    "code": "invalid_request",
    "message": "kind must be 'implement' or 'ask'"
  }
}
```

| HTTP | Code | Meaning |
| --- | --- | --- |
| 400 | `invalid_json` / `invalid_request` | Body cannot be parsed or fails schema validation. |
| 401 | `unauthorized` | Missing or invalid session token. |
| 404 | `task_not_found` | No task exists for that ID. |
| 409 | `request_id_conflict` | A request ID was reused with a different body. |
| 413 | `request_too_large` | Configured body/context limit was exceeded. |
| 503 | `service_unavailable` | The local service cannot accept work. |

Error messages are safe for clients. Internal exceptions, tokens, model prompts,
and source context are not returned or logged by default.

## Model profile for local testing

The model adapter uses an OpenAI-compatible chat-completions endpoint. Suggested
local settings:

```text
base URL: http://127.0.0.1:11434/v1
model:    qwen2.5-coder:3b
API key:  ollama (ignored by local Ollama)
```

The upstream model name is Qwen2.5-Coder; its published Ollama sizes include
3B and 1.5B, not 2.5B. Keep `model` configurable so a local alias or another
installed model can be selected without changing the wire protocol.

## Limits and implementation order

The initial service is one process, one in-memory FIFO, and one model worker.
It binds loopback only, serializes task mutations through the Nim event loop,
and waits for queue notifications while idle. Client disconnect does not imply
task cancellation. The model response is always a proposal/answer; it cannot
authorize shell commands or modify files.

Implement request validation and pure wire codecs first, then the local HTTP
adapter, task registry/deduplication, and finally the Ollama-compatible backend
and worker. Add action endpoints only with matching tested state transitions.
