alias t := test
alias fmt := format

paths := "--path:src"

# The injection queue is shared across threads, and its soundness depends on
# the memory manager: refc gives every thread a private heap, and orc allocates
# from the calling thread's region.
# The toolchain's default is orc, but consumers build refc too (CodeTracer's
# `ct` binary does), so the threaded test runs under both, named explicitly.
# Each mm gets its own binary and nimcache: config.nims keys the nimcache by
# module, not by mm, so the two builds would otherwise share one directory.
inject-refc := "--mm:refc --threads:on -o:tests/test_inject_prompt_refc --nimcache:.nimcache/tests/test_inject_prompt_refc_d"
inject-orc := "--mm:orc --threads:on -o:tests/test_inject_prompt_orc --nimcache:.nimcache/tests/test_inject_prompt_orc_d"

# `build` and `test` go through the Reprobuild graph (`repro.nim`), which
# carries every leg the direct recipes below run: each native test binary
# (both memory managers of `test_inject_prompt`), the browser-target `nim js`
# compiles, and the Node runs judged by `tools/nim-js-test-gate.cjs`.
# A bare `repro build` builds the test binaries and JS modules; `repro test`
# also runs them. The direct recipes stay for running one back-end by hand.
build:
    repro build


build-native:
    nim c {{paths}} tests/test_acp.nim
    nim c {{paths}} tests/test_session_load.nim
    nim c {{paths}} tests/test_send_with_stream.nim
    nim c {{inject-refc}} {{paths}} tests/test_inject_prompt.nim
    nim c {{inject-orc}} {{paths}} tests/test_inject_prompt.nim
    nim c {{paths}} tests/test_nimcache_is_worktree_local.nim

build-js:
    nim js {{paths}} tests/test_acp.nim
    nim js {{paths}} tests/test_session_load.nim

test:
    repro test

test-native:
    nim c -r {{paths}} tests/test_acp.nim
    nim c -r {{paths}} tests/test_session_load.nim
    nim c -r {{paths}} tests/test_send_with_stream.nim
    nim c -r {{inject-refc}} {{paths}} tests/test_inject_prompt.nim
    nim c -r {{inject-orc}} {{paths}} tests/test_inject_prompt.nim
    nim c -r {{paths}} tests/test_nimcache_is_worktree_local.nim

test-js:
    bash tools/nim-js-test-gate.sh {{paths}} tests/test_acp.nim
    bash tools/nim-js-test-gate.sh {{paths}} tests/test_session_load.nim

lint: lint-nim lint-nix

lint-nim:
    nim check {{paths}} tests/test_acp.nim
    nim check {{paths}} tests/test_session_load.nim
    nim check {{paths}} tests/test_send_with_stream.nim
    nim check --mm:refc --threads:on {{paths}} tests/test_inject_prompt.nim
    nim check --mm:orc --threads:on {{paths}} tests/test_inject_prompt.nim
    nim check {{paths}} tests/test_nimcache_is_worktree_local.nim

lint-nix:
    nixfmt --check flake.nix

format: format-nim format-nix

format-nim:
    nimpretty src/nim_acp.nim src/nim_acp/*.nim tests/*.nim

format-nix:
    nixfmt flake.nix

bump-version version:
    sed -i "s/^version       = .*/version       = \"{{version}}\"/" nim_acp.nimble
    printf "%s\n" "{{version}}" > VERSION

# Entering the dev shell from another git repository must write nothing there.
# Runs `nix develop`, so it is not part of the in-shell test recipes.
test-dev-shell:
    bash tests/test_dev_shell_writes_nothing_elsewhere.sh
    bash tests/test_dev_shell_linked_worktree.sh

# Compile each workflow-selected engine's real reader against the shipping lock.
# Needs an adjacent Reprobuild Git checkout containing the selected revisions
# (or --reprobuild <dir> with a source tree of that revision) and python3.
test-ci-engine-lock:
    python3 tests/test_ci_engine_reads_committed_lock.py
