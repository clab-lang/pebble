## A private local session directory with atomic checkpoints and a single writer.
import std/[json, os, posix, strutils, tempfiles]
import core/swarm/workflow

const stateRoot* = ".pebble-swarm"

proc flock(fd, operation: cint): cint {.importc, header: "<sys/file.h>".}
var lockExclusive {.importc: "LOCK_EX", header: "<sys/file.h>".}: cint
var lockNonblocking {.importc: "LOCK_NB", header: "<sys/file.h>".}: cint
var noFollow {.importc: "O_NOFOLLOW", header: "<fcntl.h>".}: cint

proc createSessionDir*(): string =
  if symlinkExists(stateRoot):
    raise newException(IOError, "session directory must not be a symlink")
  if not dirExists(stateRoot):
    if posix.mkdir(stateRoot.cstring, Mode(0o700)) != 0 and not dirExists(stateRoot):
      raiseOSError(osLastError(), stateRoot)
  createTempDir("run-", "", stateRoot)

proc sessionDir*(id: string): string =
  if id.len notin 5..64 or not id.startsWith("run-") or
      not id.allCharsInSet({'a'..'z', 'A'..'Z', '0'..'9', '-'}):
    raise newException(ValueError, "expected a session id such as run-aBc123")
  result = stateRoot / id
  if symlinkExists(stateRoot) or symlinkExists(result) or not dirExists(result):
    raise newException(IOError, "session directory does not exist: " & id)

proc acquire*(directory: string): cint =
  let path = directory / "lock"
  result = posix.open(path.cstring, O_CREAT or O_WRONLY or O_CLOEXEC or noFollow,
    Mode(0o600))
  if result < 0: raiseOSError(osLastError(), path)
  if flock(result, lockExclusive or lockNonblocking) != 0:
    let error = osLastError()
    discard posix.close(result)
    if error.int32 == EWOULDBLOCK: raise newException(IOError, "session is already running")
    raiseOSError(error, path)

proc release*(lock: cint) = discard posix.close(lock)

type Document* = enum checkpointFile = "checkpoint.json", conversationFile = "conversation.json",
  preferencesFile = "preferences.json", objectiveFile = "objective.json", executionMemoryFile = "execution-memory.json"

proc saveDocument*(directory: string; document: Document; data: JsonNode) =
  let (file, temporary) = createTempFile("checkpoint-", ".tmp", directory)
  try:
    try:
      file.write($data)
      file.flushFile()
      if fsync(file.getFileHandle) != 0: raiseOSError(osLastError(), temporary)
    finally:
      file.close()
    moveFile(temporary, directory / $document)
    let fd = posix.open(directory.cstring, O_RDONLY or O_CLOEXEC or noFollow)
    if fd < 0: raiseOSError(osLastError(), directory)
    try:
      if fsync(fd) != 0: raiseOSError(osLastError(), directory)
    finally:
      discard posix.close(fd)
  finally:
    if fileExists(temporary): removeFile(temporary)

proc loadDocument*(directory: string; document: Document): JsonNode =
  let path = directory / $document
  if symlinkExists(path) or getFileSize(path) > 512 * 1024:
    raise newException(IOError, "invalid session checkpoint")
  parseFile(path)

proc save*(directory: string; session: Session) =
  directory.saveDocument(checkpointFile, session.encode)

proc load*(directory: string): Session =
  decode(directory.loadDocument(checkpointFile))
