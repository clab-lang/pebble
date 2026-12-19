import std/[asynchttpserver, asyncdispatch, asyncnet, httpcore, nativesockets, strutils, unittest]
import core/[backend, tasks]

const bodyLimit = 2 * 1024 * 1024
const answer = """{"choices":[{"message":{"content":"answer"}}]}"""

var redirected = 0
var authorized = false
proc handle(req: Request) {.async, gcsafe.} =
  case req.url.path
  of "/ok/chat/completions":
    authorized = req.headers.getOrDefault("Authorization") == "Bearer test-only"
    await req.respond(Http200, answer)
  of "/redirect/chat/completions":
    await req.respond(Http302, answer, newHttpHeaders({"Location": "/sink"}))
  of "/oversized-declared/chat/completions":
    await req.client.send("HTTP/1.1 200 OK\r\nContent-Length: " &
      $(bodyLimit + 1) & "\r\n\r\n")
    # a provider may advertise an oversized body without sending it.
  of "/oversized-chunked/chat/completions":
    await req.client.send("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n")
    try:
      let chunk = "1000\r\n" & repeat(' ', 4096) & "\r\n"
      for _ in 0 .. bodyLimit div 4096:
        await req.client.send(chunk)
      # leave the socket open to verify the cap is enforced before eof.
    except OSError:
      discard
  of "/oversized-close/chat/completions":
    await req.client.send("HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n")
    try:
      await req.client.send(answer & repeat(' ', bodyLimit))
    except OSError:
      discard
    req.client.close()
  of "/exact-limit/chat/completions":
    await req.respond(Http200, answer & repeat(' ', bodyLimit - answer.len))
  of "/bad-shape/chat/completions":
    await req.respond(Http200, "{}")
  of "/failure/chat/completions":
    await req.respond(Http503, answer)
  of "/truncated/chat/completions":
    await req.client.send("HTTP/1.1 200 OK\r\nContent-Length: 1000\r\n\r\n" & answer)
    req.client.close()
  of "/disconnect/chat/completions":
    req.client.close()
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
  test "loopback receives authorization and accepts the exact wire limit":
    let server = newAsyncHttpServer()
    let serving = server.serve(Port(0), handle, address = "127.0.0.1")
    let base = "http://127.0.0.1:" & $server.getPort.uint16
    defer: server.close()
    let task = Task(kind: tkAsk, instruction: "test")
    for path in ["/ok", "/exact-limit"]:
      let client = newModelBackend(BackendConfig(baseUrl: base & path, model: "test",
        apiKey: "test-only", maxOutputBytes: 100))
      defer: client.close()
      check waitFor(client.generate(task)) == "answer"
    check authorized
    discard serving

  test "redirect denial, provider failures and body limits return backend errors":
    let server = newAsyncHttpServer()
    let serving = server.serve(Port(0), handle, address = "127.0.0.1")
    let base = "http://127.0.0.1:" & $server.getPort.uint16
    defer: server.close()
    let task = Task(kind: tkAsk, instruction: "test")
    for (path, reason) in [("/redirect", "302"), ("/invalid", "invalid JSON"),
        ("/bad-shape", "no choices"), ("/failure", "503"),
        ("/truncated", "invalid response body"), ("/disconnect", "request failed"),
        ("/oversized-declared", "body limit"), ("/oversized-chunked", "body limit"),
        ("/oversized-close", "body limit")]:
      let client = newModelBackend(BackendConfig(baseUrl: base & path, model: "test",
        apiKey: "test-only", maxOutputBytes: 100))
      defer: client.close()
      let pending = client.generate(task)
      try:
        check waitFor(pending.withTimeout(3000))
        check false
      except BackendError as err:
        check reason in err.msg
    check redirected == 0
    discard serving
