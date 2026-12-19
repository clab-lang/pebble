## Workspace tools. Commands run only from operator-provided argv under Bubblewrap.
import std/[algorithm, asyncdispatch, json, monotimes, os, osproc, sha1, strutils, tempfiles, times]
import posix
import core/swarm/ollama

type
  Permission* = enum readOnly, editing, commands
  Tool* = enum listFiles = "list", readText = "read", searchText = "search",
    createText = "create", replaceText = "replace", rewriteText = "rewrite", spliceText = "splice", runCheck = "check"
  Workspace* = object
    root*: string
    permission*: Permission
    check*: seq[string]
    artifacts*: string
  ToolResult* = object
    ok*: bool
    output*, revision*, snapshot*: string
    exitCode*, milliseconds*: int

const maxText = 32_768
const maxOutput = 12_000
var noFollow {.importc: "O_NOFOLLOW", header: "<fcntl.h>".}: cint
var directoryFlag {.importc: "O_DIRECTORY", header: "<fcntl.h>".}: cint
proc openat(fd: cint; path: cstring; flags: cint; mode: Mode): cint {.importc, header: "<fcntl.h>".}
proc renameat(a: cint; src: cstring; b: cint; dst: cstring): cint {.importc, header: "<stdio.h>".}
proc unlinkat(fd: cint; path: cstring; flags: cint): cint {.importc, header: "<unistd.h>".}

proc allowed(part: string): bool =
  let lower = part.toLowerAscii
  part.len in 1..180 and part[0] != '.' and
    part.allCharsInSet({'a'..'z','A'..'Z','0'..'9','_','-','.'}) and
    not lower.contains("credential") and not lower.contains("secret") and
    not lower.endsWith(".pem") and not lower.endsWith(".key") and
    lower notin ["id_rsa", "id_ed25519", "nimcache", "node_modules"]

proc openChild(fd: cint; name: string; flags: cint): cint =
  result = openat(fd, name.cstring, flags or noFollow or O_CLOEXEC, Mode(0o600))
  if result < 0: raiseOSError(osLastError(), name)

proc rootFd(space: Workspace): cint =
  # Walk from / so replacing an ancestor with a symlink fails too.
  result = posix.open("/".cstring, O_RDONLY or directoryFlag or O_CLOEXEC)
  if result < 0: raiseOSError(osLastError())
  try:
    for part in space.root.split('/'):
      if part.len == 0: continue
      let next = openChild(result, part, O_RDONLY or directoryFlag)
      discard posix.close(result)
      result = next
  except CatchableError:
    discard posix.close(result)
    raise

proc workspace*(path: string; permission: Permission; check: seq[string];
    artifacts: string): Workspace =
  let root = absolutePath(path).normalizedPath
  if root == "/" or root == getHomeDir().normalizedPath:
    raise newException(ValueError, "Choose a specific project directory.")
  result = Workspace(root: root, permission: permission, check: check, artifacts: artifacts)
  let fd = result.rootFd()
  discard posix.close(fd)

proc parent(space: Workspace; path: string): tuple[fd: cint, name: string] =
  let parts = path.split('/')
  if path.len > 512: raise newException(ValueError, "Path exceeds 512 bytes.")
  for part in parts:
    if not allowed(part): raise newException(ValueError, "Disallowed workspace path.")
  result.fd = space.rootFd()
  try:
    for index in 0 ..< parts.high:
      let next = openChild(result.fd, parts[index], O_RDONLY or directoryFlag)
      discard posix.close(result.fd)
      result.fd = next
    result.name = parts[^1]
  except CatchableError:
    discard posix.close(result.fd)
    raise

proc readAt(fd: cint; name: string): string =
  let handle = openChild(fd, name, O_RDONLY or O_NONBLOCK)
  defer: discard posix.close(handle)
  var stat: Stat
  if fstat(handle, stat) != 0 or not S_ISREG(stat.st_mode) or
      stat.st_nlink != 1 or stat.st_size > maxText:
    raise newException(ValueError, "Expected a regular text file without additional hard links of at most 32 KiB.")
  result = newString(maxText + 1)
  let n = posix.read(handle, addr result[0], result.len)
  if n < 0: raiseOSError(osLastError())
  result.setLen(n)
  if n > maxText or '\0' in result: raise newException(ValueError, "File is binary or too large.")

proc inventory(fd: cint; prefix: string; depth: int; results: var seq[string];
    remaining: var int) =
  if depth > 6 or remaining <= 0: return
  var entries: seq[tuple[kind: PathComponent, path: string]]
  for entry in walkDir("/proc/self/fd/" & $fd, relative = true):
    dec remaining
    if allowed(entry.path): entries.add entry
    if remaining <= 0: break
  entries.sort(proc(a,b: tuple[kind: PathComponent, path: string]): int = cmp(a.path,b.path))
  for entry in entries:
    if results.len >= 256: break
    let path = prefix & entry.path
    if entry.kind == pcFile: results.add path
    elif entry.kind == pcDir:
      let child = openChild(fd, entry.path, O_RDONLY or directoryFlag)
      try: inventory(child, path & "/", depth + 1, results, remaining)
      finally: discard posix.close(child)

proc specification*(): JsonNode =
  %*[
    {"tool":"list","fields":{},"permission":"readOnly","description":"Bounded recursive file inventory"},
    {"tool":"read","fields":{"path":"relative path"},"permission":"readOnly","description":"Read a text file"},
    {"tool":"search","fields":{"query":"literal text"},"permission":"readOnly","description":"Find literal matches in workspace text"},
    {"tool":"create","fields":{"path":"relative path","text":"file contents"},"permission":"editing","description":"Create a new file in an existing directory"},
    {"tool":"replace","fields":{"path":"relative path","old":"unique exact text","text":"replacement text"},"permission":"editing","description":"Apply a unique exact replacement"},
    {"tool":"rewrite","fields":{"path":"relative path","revision":"digest from read","text":"full new text"},"permission":"editing","description":"Replace an entire file only at an observed revision"},
    {"tool":"splice","fields":{"path":"relative path","revision":"digest from read","line":"one-based first line","count":"number of lines to replace, 1–8","text":"replacement lines"},"permission":"editing","description":"Replace a bounded span at a known revision"},
    {"tool":"check","fields":{},"permission":"commands","description":"Run the operator-configured verification command"}
  ]

proc field(args: JsonNode; key: string; limit: int): string =
  let value = args{key}
  if value.isNil or value.kind != JString or value.getStr.len > limit or '\0' in value.getStr:
    raise newException(ValueError, "Invalid field " & key)
  value.getStr

proc snapshotInto*(space: Workspace; snapshot: string) =
  ## The host supplies a fresh, private directory. Never copy symlinks or hardlinks.
  if symlinkExists(snapshot) or not dirExists(snapshot):
    raise newException(ValueError, "Expected a private snapshot directory.")
  for _ in walkDir(snapshot): raise newException(ValueError, "Snapshot directory is not empty.")
  let handle = space.rootFd()
  defer: discard posix.close(handle)
  var entries: seq[string]
  var remaining = 1024
  inventory(handle, "", 0, entries, remaining)
  if remaining <= 0 or entries.len >= 256:
    raise newException(ValueError, "Workspace exceeds the bounded verification snapshot.")
  for path in entries:
    let location = space.parent(path)
    defer: discard posix.close(location.fd)
    let contents = try: readAt(location.fd, location.name)
      except CatchableError: continue
    createDir((snapshot / path).parentDir)
    writeFile(snapshot / path, contents)
proc verify(space: Workspace; deadline: MonoTime): Future[ToolResult] {.async.} =
  if space.permission != commands or space.check.len == 0:
    raise newException(ValueError, "No verification command was authorized.")
  let bwrap = findExe("bwrap")
  if bwrap.len == 0: raise newException(IOError, "Bubblewrap is required for command execution.")
  if not space.check[0].startsWith("/usr/bin/"):
    raise newException(ValueError, "Verification executable must be under /usr/bin/.")
  let snapshot = createTempDir("check-", "", space.artifacts.parentDir)
  defer: removeDir(snapshot)
  space.snapshotInto(snapshot)
  let output = createTempDir("check-", "", space.artifacts)
  var args = @["--unshare-all", "--die-with-parent", "--new-session", "--clearenv",
    "--ro-bind", "/usr", "/usr", "--symlink", "usr/bin", "/bin",
    "--symlink", "usr/lib", "/lib", "--symlink", "usr/lib64", "/lib64",
    "--proc", "/proc", "--dev", "/dev", "--tmpfs", "/tmp",
    "--setenv", "HOME", "/tmp", "--setenv", "PATH", "/usr/bin",
    "--ro-bind", snapshot, "/workspace",
    "--bind", output, "/out", "--chdir", "/workspace"]
  if dirExists("/etc/nim"): args.add @["--ro-bind", "/etc/nim", "/etc/nim"]
  let log = space.artifacts.parentDir / ("command-output-" & output.extractFilename & ".log")
  args.add @["--bind", log, "/command-output", "--", "/usr/bin/prlimit",
    "--fsize=4194304", "--cpu=90", "--as=4294967296", "--",
    "/usr/bin/sh", "-c", "exec \"$@\" >/command-output 2>&1 </dev/null", "verify"]
  args.add space.check
  writeFile(log, "")
  let process = startProcess(bwrap, args = args, options = {poStdErrToStdOut})
  try:
    while process.peekExitCode() == -1:
      checkStop(deadline)
      await sleepAsync(40)
    result.exitCode = process.peekExitCode()
    result.ok = result.exitCode == 0
    let file = open(log)
    defer: file.close()
    result.output = newString(maxOutput)
    result.output.setLen(file.readBuffer(addr result.output[0], maxOutput))
    result.output.add "\nArtifacts: " & output.extractFilename
    if result.ok:
      let verifiedSource = space.artifacts.parentDir / ("verified-" & output.extractFilename)
      copyDir(snapshot, verifiedSource)
      result.snapshot = verifiedSource.extractFilename
      result.output.add "\nVerified source snapshot: " & verifiedSource.extractFilename
  finally:
    if process.running: process.kill()
    discard process.waitForExit()
    process.close()

proc call*(space: Workspace; request: JsonNode; deadline: MonoTime;
    cancellationCleanup = false): Future[ToolResult] {.async.} =
  let started = getMonoTime()
  if not cancellationCleanup or request{"tool"}.getStr != "rewrite":
    checkStop(deadline)
  try:
    let tool = parseEnum[Tool](request.field("tool", 16))
    case tool
    of listFiles, searchText:
      let fd = space.rootFd()
      defer: discard posix.close(fd)
      var entries: seq[string]
      var remaining = 1024
      inventory(fd, "", 0, entries, remaining)
      let query = if tool == searchText: request.field("query", 256) else: ""
      for path in entries:
        if tool == listFiles: result.output.add path & "\n"
        elif query.len > 0:
          try:
            let location = space.parent(path)
            defer: discard posix.close(location.fd)
            let lines = readAt(location.fd, location.name).splitLines()
            for index, line in lines:
              if query in line: result.output.add path & ":" & $(index + 1) & " " & line[0 ..< min(240, line.len)] & "\n"
              if result.output.len >= maxOutput: break
          except CatchableError: discard
        if result.output.len >= maxOutput: break
      result.ok = true
    of readText, createText, replaceText, rewriteText, spliceText:
      if tool != readText and space.permission == readOnly:
        raise newException(ValueError, "Workspace edits were not authorized.")
      let location = space.parent(request.field("path", 512))
      defer: discard posix.close(location.fd)
      if tool == readText:
        let current = readAt(location.fd, location.name)
        result.output = "Revision " & $secureHash(current) & "\n" & current
      else:
        let text = request.field("text", maxText)
        var content = text
        var name = location.name
        var baseline: string
        if tool in {replaceText, rewriteText, spliceText}:
          let current = readAt(location.fd, name)
          baseline = current
          if tool in {rewriteText, spliceText}:
            if request.field("revision", 40) != $secureHash(current):
              raise newException(ValueError, "Revision changed. Read the file before editing it.")
            if tool == spliceText:
              let line = request{"line"}.getInt
              let count = request{"count"}.getInt
              let source = current.split('\n')
              if line notin 1..source.len or count notin 1..8 or
                  count > source.len - line + 1 or text.split('\n').len > 16 or text.len > 4096:
                raise newException(ValueError, "Splice must replace 1–8 existing lines with at most 16 lines.")
              content = (source[0 ..< line - 1] & text.split('\n') & source[line - 1 + count .. ^1]).join("\n")
          else:
            let old = request.field("old", maxText)
            let first = current.find(old)
            if old.len == 0 or first < 0 or current.find(old, first + 1) >= 0:
              raise newException(ValueError, "Expected one exact match in the current file.")
            content = current[0 ..< first] & text & current[first + old.len .. ^1]
          if content.len > maxText or current == content:
            raise newException(ValueError, "Replacement is oversized or makes no change.")
          # The journal lives outside the project, in the private run directory.
          let snapshot = space.artifacts.parentDir / ("backup-" & $started.ticks & ".txt")
          writeFile(snapshot, current)
          name = ".leswarm-" & $started.ticks
        let fd = openChild(location.fd, name, O_WRONLY or O_CREAT or O_EXCL)
        var installed = false
        try:
          if content.len > 0 and posix.write(fd, unsafeAddr content[0], content.len) != content.len:
            raiseOSError(osLastError(), name)
          if fsync(fd) != 0: raiseOSError(osLastError(), name)
          if tool in {replaceText, rewriteText, spliceText}:
            if readAt(location.fd, location.name) != baseline:
              raise newException(ValueError, "File changed while staging the replacement.")
            if renameat(location.fd, name.cstring, location.fd, location.name.cstring) != 0:
              raiseOSError(osLastError(), name)
          installed = true
        finally:
          discard posix.close(fd)
          if not installed: discard unlinkat(location.fd, name.cstring, 0)
        result.output = "Saved " & location.name
        result.revision = $secureHash(content)
      result.ok = true
    of runCheck:
      result = await space.verify(min(deadline, started + initDuration(seconds = 120)))
  except Stopped: raise
  except CatchableError as error:
    result = ToolResult(ok: false, exitCode: -1, output: error.msg)
  if result.output.len > maxOutput and request{"tool"}.getStr != "read":
    result.output.setLen(maxOutput)
  result.milliseconds = (getMonoTime() - started).inMilliseconds.int
