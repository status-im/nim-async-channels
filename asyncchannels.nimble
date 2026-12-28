# Package

version = "0.1.0"
author = "Jacek Sieka"
description = "Thread-safe MPMC channel for Chronos"
license = "MIT"

# Bug log affecting these minimums:
# https://github.com/nim-lang/Nim/issues/26014
# https://github.com/nim-lang/Nim/pull/25318
requires "nim >= 2.2.14", "chronos >= 4.6.0", "results >= 0.5.1", "nimcrypto"

proc test(env, path: string) =
  exec "nim c " & env & " -r " & path

task test, "Runs the test suite":
  let tests =
    when (NimMajor, NimMinor) >= (2, 2):
      ["tests/test_asyncchannels.nim", "examples/sha256sum.nim"]
    else:
      ["tests/test_asyncchannels.nim"]
  for f in tests:
    for mm in ["--mm:orc", "--mm:refc"]:
      for opt in ["", "-d:release -d:useGcAssert -d:useSysAssert"]:
        test mm & " " & opt, f
