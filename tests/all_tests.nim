## Runs the whole test suite: the unbounded and bounded channel tests.
##
## Each suite is imported as a module; its `unittest2` suites are registered
## on import and run when the program exits. Compile and run this file
## instead of the individual `test_*.nim` files to run everything at once:
##
##     nim c --mm:orc -r tests/all_tests.nim

import ./[test_bounded, test_unbounded]
