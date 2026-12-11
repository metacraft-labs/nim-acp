## Reprobuild project file for nim-acp.
##
## **A leaf package.** ``nim-acp`` is a
## pure-Nim leaf library — the Agent Client Protocol (ACP) data model,
## JSON-RPC framing, typed client, and deterministic fake / native-stdio
## transports. Its ``src/`` tree imports only the Nim stdlib and its own
## submodules (``src/nim_acp/{types,jsonrpc,client,fake}.nim`` under the
## ``src/nim_acp.nim`` umbrella); nothing under ``src/`` or ``tests/``
## imports a workspace sibling. The legacy sibling search path and clone
## were unused: Nim's stdlib comes from the declared compiler distribution,
## and full native/JavaScript gates also run with that sibling unavailable.
## The ``uses:`` block therefore declares only the toolchain floor.
##
## A recipe that declares its toolchain floor and a typed test graph,
## modelled on the canonical ``runquota/repro.nim`` /
## ``codetracer-trace-format-nim/repro.nim`` /
## ``nim-stackable-hooks/repro.nim`` recipes:
##
## * Declares the toolchain floor via ``uses:`` so consumers that depend
##   on this repo (via ``uses: "nim_acp"``) pick up the same floor the
##   nimble file's ``requires "nim >= 2.0.0"`` implies.
## * Declares ``library nim_acp`` — the importable surface is the
##   ``src/`` tree the ``Justfile`` puts on ``--path`` (``--path:src``).
##   Consumers ``import nim_acp`` (the umbrella at ``src/nim_acp.nim``)
##   or the submodules under ``src/nim_acp/`` directly.
## * Emits, per test file under ``tests/``, a BUILD edge
##   (``buildNimUnittest.build``) that compiles ``build/test-bin/<stem>``
##   and an EXECUTE edge (``edge.testBinary.run``) that runs it — the
##   two-edge test template reprobuild's own ``repro.nim`` uses. The
##   BUILD halves collect into ``test-builds`` and the EXECUTE halves into
##   ``test`` so ``repro build test`` / ``repro test``
##   materialise the runnable closure.
##
## **``--path:src``.** The existing ``config.nims`` owns worktree-local
## compiler caches. The module search path (``--path:src``) is supplied by
## the repo's ``Justfile``, so every typed edge retains that same explicit
## module input. A bare ``nim c tests/test_acp.nim`` therefore fails with
## ``cannot open file: nim_acp``. So every BUILD edge below passes
## ``paths = @["src"]`` explicitly, which ``buildNimUnittest.build``
## forwards as ``--path:src`` (mirroring the ``nim.c`` typed-tool's
## ``paths`` flag). ``src`` is also declared as an ``extraInput`` so the
## engine's monitor tracks the transitively imported ``src/nim_acp/``
## modules and rebuilds when any of them change.
##
## **Per-test platform gating.** All five test files run on this Linux
## host; the corpus mirrors what the repo's own ``just test-native``
## would run:
##
##   * ``test_acp.nim`` — imports ``std/json``, ``unittest``, ``nim_acp``.
##     No OS gate; exercises the in-memory ``newFakeAcpTransport`` and the
##     typed client. Portable native test; runs everywhere. It is also
##     one of the two JS modules (below).
##   * ``test_inject_prompt.nim`` — opens with
##     ``when defined(js): {.error: "Inject-prompt tests are
##     native-only.".}``; imports ``std/[os, times, locks]`` and spawns a
##     POSIX ``/bin/sh`` child (``execShellCmd`` / ``getTempDir``), and
##     uses ``createThread``/``joinThread`` (the repo compiles it
##     ``--threads:on``). Native + threaded; runs on this Linux host.
##   * ``test_send_with_stream.nim`` — no ``when defined`` gate, but
##     drives a ``NativeStdioAcpTransport`` (defined ``when not
##     defined(js)`` in ``src/nim_acp/client.nim``) against a POSIX
##     ``/bin/sh`` child that ``printf``s a scripted JSON-RPC stream
##     (``read``/``printf``/``sleep``). Native/POSIX; runs on this Linux
##     host.
##
##   * ``test_session_load.nim`` — the original session-load native test;
##     its separate original JS recipe remains required too.
##   * ``test_nimcache_is_worktree_local.nim`` — probes this real checkout's
##     compiler config through the exact compiler recorded at build time.
##
## None of the five is Windows- or macOS-only, so all five keep a
## runnable edge on Linux. ``buildNimUnittest.build`` defaults
## ``threadsOn = true``, so every binary compiles ``--threads:on`` (the
## Justfile only spells it out for ``test_inject_prompt``; it is harmless
## for the other two).
##
## **JavaScript back-end.** ``just build`` / ``just test`` also run the JS
## matrix: ``build-js`` compiles ``test_acp`` and ``test_session_load`` for
## the browser (compile-only) and ``test-js`` compiles them for Node and runs
## them. The graph carries both: typed ``nim.js`` compile edges, and for the
## Node half a ``node`` execute edge that runs ``tools/nim-js-test-gate.cjs``
## on the emitted module, so a JS run is judged by the same rule (failure
## sentinels, exit status, an ``[OK]`` line) in both lanes. They collect into
## ``js-build`` / ``js-test-builds`` / ``js-test`` and also join
## ``test-builds`` / ``test``.
##
## **Tool provisioning.** ``defaultToolProvisioning "path"`` matches the
## canonical recipes: the nix dev shell puts ``nim`` + ``gcc`` on
## ``PATH``, so the weak-local PATH resolver is the right default.
## Without it ``repro build`` refuses to run with "typed tool
## provisioning is required for uses declarations". On Windows there is
## no dev shell, so nothing puts ``node`` on ``PATH`` for the JS test
## edges; ``repro-tool-provisioning.toml`` beside this file realizes it
## from its release archive there (a recipe cannot carry that override).

import repro_project_dsl
import repro_dsl_stdlib/foreign_env

# ``ct_test_nim_unittest`` supplies the ``buildNimUnittest.build(...)``
# typed tool used by every test BUILD edge below, and the
# ``edge.testBinary.run(...)`` UFCS dispatch for the EXECUTE edges. It
# re-exports ``repro_project_dsl`` so the import order is unimportant.
import ct_test_nim_unittest

type
  AcpTestSpec = object
    ## One entry per test file. ``source`` is the repo-relative ``.nim``
    ## path; ``binary`` is the ``build/test-bin/<stem>`` output.
    source: string
    binary: string
    mm: string
      ## ``--mm:`` for this binary; empty means the toolchain default
      ## (orc).  The threaded queue test is built under both refc and orc
      ## because CodeTracer's ``ct`` links nim-acp ``--mm:refc`` and a
      ## per-thread-heap defect is invisible under orc.

const portableTestSpecs: seq[AcpTestSpec] = @[
  # All five original native recipes have compile and execute graph edges.
  # ``test_acp`` has no OS gate; ``test_inject_prompt`` is native-only
  # (``when defined(js): {.error.}``) and threaded; ``test_send_with_stream``
  # drives the native-only POSIX stdio transport. None is Win/macOS-only.
  AcpTestSpec(source: "tests/test_acp.nim",
    binary: "build/test-bin/test_acp"),
  AcpTestSpec(source: "tests/test_session_load.nim",
    binary: "build/test-bin/test_session_load"),
  AcpTestSpec(source: "tests/test_nimcache_is_worktree_local.nim",
    binary: "build/test-bin/test_nimcache_is_worktree_local"),
  AcpTestSpec(source: "tests/test_inject_prompt.nim",
    binary: "build/test-bin/test_inject_prompt_refc", mm: "refc"),
  AcpTestSpec(source: "tests/test_inject_prompt.nim",
    binary: "build/test-bin/test_inject_prompt_orc", mm: "orc"),
  AcpTestSpec(source: "tests/test_send_with_stream.nim",
    binary: "build/test-bin/test_send_with_stream"),
]

# The JS matrix: ``build-js`` compiles these for the browser target and
# ``test-js`` compiles them for Node and runs them. Keep in step with the
# ``Justfile``'s ``build-js`` / ``test-js`` recipes.
const acpJsStems: seq[string] = @["test_acp", "test_session_load"]

# The JS pass/fail rule, shared with the ``Justfile``'s ``test-js`` recipe.
const JsTestGate = "tools/nim-js-test-gate.cjs"

package nim_acp:
  devEnv:
    when not defined(windows):
      useFlakeDevShell()

  defaultToolProvisioning "path"

  uses:
    # Toolchain floor — the PATH-resolvable binaries the build needs.
    # ``nim`` compiles every test binary (the ``buildNimUnittest.build``
    # edges below); ``gcc`` is the C back-end ``nim c`` shells out to.
    # Mirrors the nimble file's ``requires "nim >= 2.0.0"`` (the nix dev
    # shell supplies Nim 2.2.x).
    "nim >=2.0"
    # ``node`` runs the JS test edges. ``just`` is declared so the
    # ``Justfile`` runs inside this environment on every host: on Windows
    # nothing else puts it on the PATH.
    "just >=1"
    "node >=20"
    when defined(windows):
      # The original stdio fixtures run their real child scripts with Bash.
      "bash >=4"
      # External commands executed by the unchanged Bash fixtures.
      "cat"
      "sleep"
    when defined(macosx):
      "clang >=14"
    else:
      "gcc >=12"

  # Library declaration — the ``src/`` tree the ``Justfile`` puts on
  # ``--path`` is importable when this package is consumed via
  # ``uses: "nim_acp"``. The umbrella is ``src/nim_acp.nim``; consumers
  # may also import the submodules under ``src/nim_acp/`` directly.
  library nim_acp

  build:
    # Reprobuild's two-edge test template: one
    # compile-only BUILD edge + one EXECUTE edge per test file. BUILD
    # halves collect into ``test-builds`` (compile-only verification);
    # EXECUTE halves collect into ``test`` so ``repro test`` /
    # ``repro build test`` materialise the runnable closure (each execute
    # edge transitively depends on its build edge).
    var testBuildActions: seq[BuildActionDef] = @[]
    var testExecuteActions: seq[BuildActionDef] = @[]

    proc emitTestPair(source, binary, mm: string;
                      buildActions, executeActions: var seq[BuildActionDef]) =
      var lastSlash = -1
      for i in 0 ..< binary.len:
        if binary[i] == '/' or binary[i] == '\\':
          lastSlash = i
      let stem =
        if lastSlash >= 0: binary[lastSlash + 1 .. ^1]
        else: binary
      # ``paths = @["src"]`` supplies the ``--path:src`` the repo's
      # ``Justfile`` passes; the existing ``config.nims`` is a declared input.
      # ``src`` is
      # an ``extraInput`` so the monitor tracks the transitively imported
      # ``src/nim_acp/`` modules.
      let edge = buildNimUnittest.build(
        source = source,
        binary = binary,
        paths = @["src"],
        mm = mm,
        actionId = "nim_acp.test_build." & stem,
        extraInputs = @["src", "nim_acp.nimble", "config.nims"])
      # Bind Nim's real platform C backend to the compile action.
      when defined(macosx):
        appendRegisteredActionToolIdentityRefs(edge.action.id, ["clang"])
      else:
        appendRegisteredActionToolIdentityRefs(edge.action.id, ["gcc"])
      buildActions.add(edge.action)
      # ``registerImplicitName = false`` because the BUILD edge already
      # owns the binary basename as the implicit target name; the explicit
      # ``actionId`` is the execute edge's selector (mirrors reprobuild's
      # ``repro.nim`` two-edge shape).
      let executeEdge = edge.testBinary.run(
        actionId = "nim_acp.test_execute." & stem,
        registerImplicitName = false)
      when defined(windows):
        if stem in ["test_inject_prompt", "test_send_with_stream"]:
          appendRegisteredActionToolIdentityRefs(executeEdge.id, ["bash"])
        if stem == "test_inject_prompt":
          appendRegisteredActionToolIdentityRefs(executeEdge.id, ["cat"])
        if stem == "test_send_with_stream":
          appendRegisteredActionToolIdentityRefs(executeEdge.id, ["sleep"])
      if stem == "test_nimcache_is_worktree_local":
        # This original test invokes the compiler recorded by its build.
        # Keep that runtime producer in the execute action's declared tools.
        appendRegisteredActionToolIdentityRefs(executeEdge.id, ["nim"])
      executeActions.add(executeEdge)

    for spec in portableTestSpecs:
      emitTestPair(spec.source, spec.binary, spec.mm,
        testBuildActions, testExecuteActions)

    # --- JavaScript back-end -------------------------------------------------
    # ``build-js``: ``nim js`` for the browser target (no ``-d:nodejs``),
    # compile-only, exactly as the recipe does; nothing runs the output.
    var jsBuildActions: seq[BuildActionDef] = @[]
    for stem in acpJsStems:
      jsBuildActions.add(nim.js(
        source = "tests/" & stem & ".nim",
        # ``.browser.js``: the implicit target name is the output basename,
        # and the ``test-js`` edges below emit ``<stem>.js``.
        output = "build/js/" & stem & ".browser.js",
        paths = @["src"],
        actionId = "nim_acp.js_build." & stem,
        extraInputs = @["src", "nim_acp.nimble", "config.nims"]))

    # ``test-js``: ``nim js -r`` implies ``-d:nodejs`` (it makes a failing
    # ``unittest`` exit non-zero under Node), so the compile edge adds it
    # itself. The execute edge runs the emitted module through
    # ``tools/nim-js-test-gate.cjs``, the same pass/fail rule the direct
    # ``just test-js`` recipe applies: no failure sentinel, Node exits 0, and
    # at least one ``[OK]`` line. Node's exit status alone would pass a module
    # that registered no test at all.
    var jsTestBuildActions: seq[BuildActionDef] = @[]
    var jsTestExecuteActions: seq[BuildActionDef] = @[]
    for stem in acpJsStems:
      let jsOut = "build/js-test/" & stem & ".js"
      let jsTestBuildEdge = nim.js(
        source = "tests/" & stem & ".nim",
        output = jsOut,
        defines = @["nodejs"],
        paths = @["src"],
        actionId = "nim_acp.js_test_build." & stem,
        extraInputs = @["src", "nim_acp.nimble", "config.nims"])
      let jsTestExecuteEdge = node(
        args = @[JsTestGate, jsOut],
        actionId = "nim_acp.js_test_execute." & stem,
        after = @[jsTestBuildEdge],
        extraInputs = @[JsTestGate, jsOut])
      jsTestBuildActions.add(jsTestBuildEdge)
      jsTestExecuteActions.add(jsTestExecuteEdge)

    discard collect("js-build", jsBuildActions)
    discard collect("js-test-builds", jsTestBuildActions)
    discard collect("js-test", jsTestExecuteActions)
    # ``just build`` / ``just test`` span both back-ends, so the JS halves also
    # join the collections a bare ``repro build`` and ``repro test`` run.
    testBuildActions.add(jsBuildActions)
    testBuildActions.add(jsTestBuildActions)
    testExecuteActions.add(jsTestExecuteActions)

    discard collect("test", testExecuteActions)
    discard collect("test-builds", testBuildActions)
