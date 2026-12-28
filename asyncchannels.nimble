# Package

version = "0.2.0"
author = "Jacek Sieka"
description = "Thread-safe MPMC channel for Chronos"
license = "MIT"

# Bug log affecting these minimums:
# https://github.com/nim-lang/Nim/issues/26014
# https://github.com/nim-lang/Nim/pull/25318
requires "nim >= 2.2.14", "chronos >= 4.6.0", "results >= 0.5.1", "nimcrypto"

let platform = getEnv("PLATFORM", "")

proc test(env, path: string) =
  exec "nim c " & env & " -r " & path

const testFiles =
  ["tests/all_tests.nim", "examples/sha256sum.nim"]

task test, "Runs the test suite":
  for f in testFiles:
    for mm in ["--mm:orc", "--mm:arc", "--mm:refc"]:
      for opt in ["", "-d:release -d:useGcAssert -d:useSysAssert"]:
        test mm & " " & opt, f

task test_asan, "Run all tests with ASAN/UBSAN":
  if platform != "x86":
    # https://clang.llvm.org/docs/AddressSanitizer.html
    putEnv("ASAN_OPTIONS", "detect_leaks=0:detect_stack_use_after_return=1")
    # https://clang.llvm.org/docs/UndefinedBehaviorSanitizer.html
    putEnv("UBSAN_OPTIONS", "print_stacktrace=1")
    let asanArgs =
      " --mm:orc -d:useMalloc --cc:clang --debugger:native --threads:on" &
      " --passC:-fsanitize=address,undefined" &
      " --passL:-fsanitize=address,undefined" &
      " --passC:-fno-sanitize-recover=undefined" &
      " --passC:-fno-sanitize-merge" &
      " --passC:-fno-omit-frame-pointer"
    for f in testFiles:
      test asanArgs, f
