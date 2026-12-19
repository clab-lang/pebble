# Package
version       = "0.1.0"
author        = "Pebble contributors"
description   = "A local-first asynchronous AI coding harness"
license       = "Apache-2.0"
srcDir        = "."
requires "nim >= 2.0.0"

task test, "Run Pebble unit tests":
  exec "nim c -r --path:. tests/tests.nim"
  exec "nim c -r --path:. tests/endpoint_tests.nim"
  exec "nim c -r --path:. tests/swarm_tests.nim"
  exec "nim c -r --path:. tests/autonomy_tests.nim"
  exec "nim c -r --path:. tests/phase4_tests.nim"
  exec "nim c -r --path:. tests/phase5_tests.nim"

task buildCli, "Build the local Pebble executable":
  exec "nim c -d:release -d:ssl --path:. -o:pebble cli/pebble.nim"
