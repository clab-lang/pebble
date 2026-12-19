import std/[asynchttpserver, asyncdispatch, httpcore, json, nativesockets, unittest]
import core/[backend, tasks]

var redirected = 0
var authorized = false
proc handle(req: Request) {.async, gcsafe.} =
  case req.url.path
  of "/ok/chat/completions":
    authorized = req.headers.getOrDefault("Authorization") == "Bearer test-only"
    await req.respond(Http200, """{"choices":[{"message":{"content":"answer"}}]}""")
  of "/redirect/chat/completions":
    await req.respond(Http302, "", newHttpHeaders({"Location": "/sink"}))
  of "/sink":
    inc redirected
    await req.respond(Http200, "{}")
  else:
    await req.respond(Http200, "invalid JSON")

suite "model endpoint boundary":
  test "reject unsafe endpoints":
    for url in ["http://example.org/v1", "file:///tmp/model", "http://user@127.0.0.1/v1",
                "https://example.org/v1?token=x", "https://example.org/v1#fragment"]:
      expect ValueError:
        discard newModelBackend(BackendConfig(baseUrl: url, model: "test"))
  test "local response, invalid response, and redirect":
    let server = newAsyncHttpServer()
    let serving = server.serve(Port(0), handle, address = "127.0.0.1")
    let base = "http://127.0.0.1:" & $server.getPort.uint16
    defer: server.close()
    let task = Task(kind: tkAsk, instruction: "test")
    let ok = newModelBackend(BackendConfig(baseUrl: base & "/ok", model: "test",
      apiKey: "test-only", maxOutputBytes: 100))
    check waitFor(ok.generate(task)) == "answer"
    check authorized
    ok.close()
    for path in ["/redirect", "/invalid"]:
      let client = newModelBackend(BackendConfig(baseUrl: base & path, model: "test",
        apiKey: "test-only", maxOutputBytes: 100))
      expect BackendError:
        discard waitFor(client.generate(task))
      client.close()
    check redirected == 0
    discard serving
