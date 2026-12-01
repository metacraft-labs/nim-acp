#!/usr/bin/env node
// Runs one compiled `nim js -d:nodejs` unittest module under Node and decides
// whether it passed.
//
// Usage: node tools/nim-js-test-gate.cjs <compiled-test.js>
//
// Node's exit status alone is not enough evidence for a JS unittest run: a
// module whose tests were never registered (a `when` that compiled them out,
// a suite in a branch the JS target skips) prints nothing and exits 0. So the
// run passes only when all three hold:
//
//   * no failure sentinel appears in its output (`[FAILED]`, `[ABORTED]`,
//     `AssertionDefect`, `Check failed`, `Test failed`, `FAILED:`);
//   * Node exits 0;
//   * at least one `[OK]` line appears, i.e. at least one test ran and passed.
//
// The rule is applied in this one place. `tools/nim-js-test-gate.sh` (the
// direct `just test-js` recipe) compiles a module and hands it here, and the
// Reprobuild graph's JS execute edges run this script, so both lanes judge a
// JS run the same way. Nim's `unittest` output format:
// https://nim-lang.org/docs/unittest.html
"use strict";

const { spawnSync } = require("node:child_process");

const failureSentinel =
  /\[(FAILED|ABORTED)\]|AssertionDefect|Check failed|Test failed|FAILED:/;
const passSentinel = /\[OK\]/;

function main(argv) {
  if (argv.length !== 1) {
    process.stderr.write(
      "usage: node tools/nim-js-test-gate.cjs <compiled-test.js>\n");
    return 2;
  }
  const run = spawnSync(process.execPath, [argv[0]], {
    encoding: "utf8",
    stdio: ["inherit", "pipe", "pipe"],
    maxBuffer: 256 * 1024 * 1024,
  });
  const stdout = run.stdout || "";
  const stderr = run.stderr || "";
  process.stdout.write(stdout);
  process.stderr.write(stderr);
  if (run.error) {
    process.stderr.write(
      `nim_js_test_gate_failed: cannot run node: ${run.error.message}\n`);
    return 1;
  }
  const log = stdout + "\n" + stderr;
  if (failureSentinel.test(log)) {
    process.stderr.write(
      "nim_js_test_gate_failed: failing unittest sentinel found\n");
    return 1;
  }
  if (run.status !== 0) {
    const why = run.status === null ? `signal ${run.signal}` : `${run.status}`;
    process.stderr.write(`nim_js_test_gate_failed: node exited with ${why}\n`);
    return run.status === null ? 1 : run.status;
  }
  if (!passSentinel.test(log)) {
    process.stderr.write(
      "nim_js_test_gate_failed: no passing unittest sentinel found\n");
    return 1;
  }
  process.stdout.write("nim_js_test_gate_ok\n");
  return 0;
}

process.exitCode = main(process.argv.slice(2));
