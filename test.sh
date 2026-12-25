#!/bin/bash
# Runs the tests of one package, for example: ./test.sh engine --filter GateTests
# The flag works around Command Line Tools that sometimes do not find the test macros.
set -euo pipefail
cd "$(dirname "$0")/${1:?daemon, engine or menubar}"; shift
flags=()
plugins=/Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing
[ -d "$plugins" ] && flags=(-Xswiftc -plugin-path -Xswiftc "$plugins")
exec swift test --build-path .build/t ${flags[@]+"${flags[@]}"} "$@"
