#!/usr/bin/env bash
# Compiles one Nim unittest module for Node and runs it through the JS test
# gate. Usage: tools/nim-js-test-gate.sh [nim flags...] <test.nim>
#
# `-d:nodejs` is what `nim js -r` adds on its own: it makes a failing
# `unittest` exit non-zero under Node. The pass/fail rule (failure sentinels,
# exit status, at least one `[OK]`) lives in `nim-js-test-gate.cjs`, which the
# Reprobuild graph's JS execute edges run as well.
set -euo pipefail

here="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
out_dir="$(mktemp -d)"
trap 'rm -rf -- "$out_dir"' EXIT

nim js -d:nodejs -o:"$out_dir/test.js" "$@"
node "$here/nim-js-test-gate.cjs" "$out_dir/test.js"
