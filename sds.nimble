# Package
version = "0.4.0"
author = "Logos Messaging Team"
description = "E2E Scalable Data Sync API"
license = "MIT"
srcDir = "sds"

# A dependent builds libsds from the installed package
# (nim c <pkg>/library/libsds.nim), so ship library/ too.
# Naming any directory turns off the default srcDir install, hence sds/ here.
installDirs = @["library", "sds"]

# Dependencies
requires "nim >= 2.2.6"
# nim-ffi needs chronos >= 4.6.0 (closeThreadDispatcher), which nimble.lock pins.
# A bound here breaks the dependents that cannot take 4.6.0 yet.
requires "chronos"
requires "protobuf_serialization >= 0.5.0"
requires "chronicles"
requires "stew"
requires "stint"
requires "metrics"
requires "results"
# v0.4.0-rc.0
requires "https://github.com/logos-messaging/nim-ffi#7dd42d2fad705e9334157c04cb16140109c8091c"

task libsds, "Build the shared library and its headers into build/":
  selfExec "c library/libsds.nim"

task clean, "Remove build artifacts":
  if dirExists "build":
    rmDir "build"
