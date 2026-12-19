## bounded asynchronous HTTP responses across supported Nim releases.
import std/[asyncdispatch, asyncstreams, httpclient, httpcore, strutils]

type BoundedBody* = ref object
  stream: FutureStream[string]
  remaining: int

proc newBoundedClient*(limit: int): AsyncHttpClient =
  when compiles(newAsyncHttpClient(maxRedirects = 0, maxBodySize = limit)):
    result = newAsyncHttpClient(maxRedirects = 0, maxBodySize = limit)
  else:
    result = newAsyncHttpClient(maxRedirects = 0)

proc boundedBody*(response: AsyncResponse; limit: int): BoundedBody =
  let length = string(response.headers.getOrDefault("Content-Length"))
  if length.len > 0:
    let declared = parseBiggestInt(length)
    if declared < 0:
      raise newException(IOError, "invalid HTTP response size")
    if declared > limit:
      raise newException(IOError, "HTTP response exceeded the body limit")
  BoundedBody(stream: response.bodyStream, remaining: limit)

proc read*(body: BoundedBody): Future[(bool, string)] {.async.} =
  let (available, chunk) = await body.stream.read()
  if chunk.len > body.remaining:
    raise newException(IOError, "HTTP response exceeded the body limit")
  body.remaining -= chunk.len
  return (available, chunk)

proc readAll*(body: BoundedBody): Future[string] {.async.} =
  var content: string
  while true:
    let (available, chunk) = await body.read()
    if not available: return content
    content.add chunk
