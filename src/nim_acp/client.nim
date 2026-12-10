import std/json
import std/tables
import nim_acp/[jsonrpc, types]

const ownedChildTransport = defined(posix) and not defined(wasm32)
  ## The stdio transport owns its agent through `owned_posix_child` on a
  ## POSIX host. Not under WebAssembly (`--cpu:wasm32`, Emscripten): its
  ## libc is POSIX, but it has no process to spawn and no threads to give
  ## the child's reader, so that transport is not built there.

when not defined(js):
  import std/[atomics, locks, options, os, osproc, streams, strutils, times,
    typetraits]
  when ownedChildTransport:
    import std/posix
    import ./owned_posix_child

type
  PendingInjection* = object
    ## A user message that was queued (via :proc:`injectUserMessage`)
    ## while a turn was already in flight, or between turns.  Drained
    ## at the next turn boundary by :proc:`takeQueuedInjections`.
    ## On native builds the queue never stores this type: it keeps a
    ## byte copy in shared memory, and take and peek build each
    ## ``PendingInjection`` on the calling thread's heap.
    text*: string
    receivedAt*: float       # epochTime() when injected (native);
                             # 0.0 on JS where epochTime is unavailable
                             # in the same form.

when defined(js):
  type
    InjectionQueue = object
      ## Per-session FIFO queues of pending injections.  JS has no
      ## shared-memory threads, so a plain value table is enough: an
      ## all-zero ``Table`` is a valid empty table, so no initialisation
      ## step exists that could race.
      pending: Table[string, seq[PendingInjection]]
else:
  # Every byte the native queue holds lives in manually managed shared
  # memory (``malloc``, see ``sharedMalloc``), and nothing in it is GC-managed: no
  # ``string``, ``seq``, ``Table`` or ``ref``.  Text crosses into and out
  # of the queue only as a byte copy, made on the calling thread.  This
  # is what makes the queue sound under every memory manager its
  # consumers build with:
  #
  # * Under ``--mm:refc`` every thread owns a private heap.  A buffer
  #   allocated on one thread's heap may not be freed, resized or even
  #   read on another, and the owning thread's heap pages are unmapped
  #   when it exits (``deallocOsPages`` in ``threadProcWrapStackFrame``,
  #   ``lib/system/threadimpl.nim``).  The previous queue kept a
  #   ``Table[string, seq[PendingInjection]]`` here, whose buckets, keys
  #   and strings sat on whichever thread's heap allocated them; under
  #   refc it hung ``test_concurrent_inject_take_thread_safe`` and
  #   crashed ``test_injections_outlive_the_producer_thread``.
  #   CodeTracer's ``ct`` binary builds ``--mm:refc`` and links this
  #   module.
  # * Under ``--mm:orc`` reference counts are not atomic, so the same
  #   rule keeps ``ref`` out of shared memory.  The blocks also come from
  #   the C allocator rather than ``allocShared``; see ``sharedMalloc``.
  #
  # Sessions are a singly linked list rather than a hash table: a
  # transport carries a handful of live sessions at a time, and a
  # drained session is unlinked, so a linear scan stays short.
  type
    SharedInjection = object
      ## One queued entry.  Allocated as a single block of
      ## ``sizeof(SharedInjection) + len`` bytes; ``text`` is the
      ## ``len`` bytes of the injected string, with no terminator.
      next: ptr SharedInjection
      receivedAt: float
      len: int
      text: UncheckedArray[char]
    SharedSession = object
      ## The FIFO of one session id, from ``head`` (oldest) to ``tail``.
      ## Allocated as one block like :type:`SharedInjection`, with the
      ## session id's ``idLen`` bytes in ``id``.  A session exists only
      ## while it has at least one entry.
      next: ptr SharedSession
      head, tail: ptr SharedInjection
      idLen: int
      id: UncheckedArray[char]
    InjectionQueueState = object
      ## The shared part of an :type:`InjectionQueue`.  It lives in
      ## shared memory (``sharedCalloc``), NOT behind a ``ref``: a
      ## ``ref`` that two threads copy and destroy concurrently loses
      ## count updates under ORC and is freed while still in use, which
      ## is exactly how the earlier ``ref``-based queue crashed under
      ## ``test_concurrent_inject_take_thread_safe``; under refc it would
      ## also belong to one thread's heap.  A ``ptr`` has no reference
      ## count, so reaching the queue from any number of threads touches
      ## no shared counter.
      lock: Lock
      sessions {.guard: lock.}: ptr SharedSession
        ## Every session with queued entries.  Nodes are linked and
        ## unlinked only under ``lock``; their bytes are written before
        ## they are linked and read or freed only after they are
        ## unlinked (or, by peek, under ``lock``).
    InjectionQueue = object
      ## Owner of one transport's :type:`InjectionQueueState`.  The
      ## state is created on first injection and published with a
      ## compare-and-swap, so concurrent first use from several threads
      ## yields exactly one queue.  It is freed by ``=destroy`` when the
      ## owning transport is destroyed.  Not copyable: two owners would
      ## free the state twice.
      state: Atomic[ptr InjectionQueueState]

  # Shared memory must never hold a GC-managed value; see above.  These
  # fail to compile if someone adds a ``string``, ``seq`` or ``ref``
  # field to one of the shared records.
  static:
    doAssert supportsCopyMem(SharedInjection)
    doAssert supportsCopyMem(SharedSession)
    doAssert supportsCopyMem(InjectionQueueState)

  # The C allocator, not ``allocShared``.  Under ``--mm:orc`` and ``arc``
  # ``allocShared`` is the calling thread's own allocator, and a block freed
  # from another thread is handed back to its owner's region.  On Nim
  # releases that keep that region in thread-local storage, the region is
  # gone once the allocating thread has exited, and the free then reads
  # freed memory: ``test_inject_prompt_orc`` died with SIGSEGV in
  # ``addToSharedFreeList`` (called from ``freeSession``) on Windows with
  # Nim 2.2.8.  The queue promises that an injecting thread may exit before
  # its entry is taken, so the blocks must not belong to any thread.
  # ``malloc`` and ``free`` are thread-safe and owner-less on every
  # platform and memory manager.
  proc cMalloc(size: csize_t): pointer {.importc: "malloc",
      header: "<stdlib.h>".}
  proc cCalloc(count, size: csize_t): pointer {.importc: "calloc",
      header: "<stdlib.h>".}
  proc cFree(p: pointer) {.importc: "free", header: "<stdlib.h>".}

  proc sharedMalloc(size: int): pointer =
    result = cMalloc(csize_t(size))
    if result == nil:
      raise newException(OutOfMemDefect, "out of memory")

  proc sharedCalloc(size: int): pointer =
    ## Zero-filled, like ``allocShared0``.
    result = cCalloc(1, csize_t(size))
    if result == nil:
      raise newException(OutOfMemDefect, "out of memory")

  proc sharedFree(p: pointer) =
    cFree(p)

  proc newSharedInjection(text: string;
      receivedAt: float): ptr SharedInjection =
    ## Copy ``text`` into a fresh, unlinked shared entry.
    result = cast[ptr SharedInjection](
      sharedMalloc(sizeof(SharedInjection) + text.len))
    result.next = nil
    result.receivedAt = receivedAt
    result.len = text.len
    if text.len > 0:
      copyMem(addr result.text[0], unsafeAddr text[0], text.len)

  proc newSharedSession(sessionId: string): ptr SharedSession =
    ## Copy ``sessionId`` into a fresh, empty, unlinked shared session.
    result = cast[ptr SharedSession](
      sharedCalloc(sizeof(SharedSession) + sessionId.len))
    result.idLen = sessionId.len
    if sessionId.len > 0:
      copyMem(addr result.id[0], unsafeAddr sessionId[0], sessionId.len)

  proc hasId(session: ptr SharedSession; sessionId: string): bool =
    session.idLen == sessionId.len and (sessionId.len == 0 or
      equalMem(addr session.id[0], unsafeAddr sessionId[0], sessionId.len))

  proc toPendingInjection(entry: ptr SharedInjection): PendingInjection =
    ## Copy ``entry`` onto the calling thread's heap.
    result.receivedAt = entry.receivedAt
    result.text = newString(entry.len)
    if entry.len > 0:
      copyMem(addr result.text[0], addr entry.text[0], entry.len)

  proc freeSession(session: ptr SharedSession) =
    ## Free an unlinked session and every entry still in it.
    var entry = session.head
    while entry != nil:
      let next = entry.next
      sharedFree(entry)
      entry = next
    sharedFree(session)

  # The destroy body is shared across both `=destroy` signatures below.
  # The by-value `proc =destroy(x: T)` is accepted only under the destructor
  # GCs (arc/orc/atomicArc/yrc, `defined(gcDestructors)`) and on the JS
  # backend; refc and `--mm:none` reject it and demand the legacy
  # `proc =destroy(x: var T)` — see `bindTypeHook`'s `notRefc` test in the
  # compiler's `semstmts.nim`.  CodeTracer's `ctNative` builds `--mm:refc`,
  # so a by-value-only hook breaks `ct-binary`.  Provide both forms over one
  # body so this transport compiles for every consumer regardless of mm,
  # without losing the move/sink-friendly by-value form where it is accepted.
  # This mirrors the same split in codetracer-trace-format-nim's
  # `member_view.nim` (`destroyContainerImageObj`).
  #
  # Under refc the hook still runs: the compiler gives a ``ref`` type
  # whose fields have destructors a finalizer that calls them, so the
  # owning thread's collector frees the shared state when it collects
  # the transport.  refc runs no collection when a thread or the
  # program exits, so a transport still reachable then keeps its state
  # until the process ends.
  template destroyInjectionQueue(queue: untyped) =
    ## Runs when the owning transport is destroyed.  By then no other
    ## thread may still be calling the queue methods on that transport:
    ## that would already be a use-after-free of the transport itself,
    ## which is the caller's lifetime to manage.
    let state = queue.state.addr[].load(moAcquire)
    if state != nil:
      var sessions: ptr SharedSession = nil
      withLock state.lock:
        sessions = state.sessions
        state.sessions = nil
      while sessions != nil:
        let next = sessions.next
        freeSession(sessions)
        sessions = next
      deinitLock(state.lock)
      sharedFree(state)

  when defined(gcDestructors):
    proc `=destroy`(queue: InjectionQueue) =
      destroyInjectionQueue(queue)
  else:
    proc `=destroy`(queue: var InjectionQueue) =
      destroyInjectionQueue(queue)

  proc `=copy`(dest: var InjectionQueue; source: InjectionQueue) {.error:
    "an injection queue has exactly one owning transport".}
  proc `=dup`(source: InjectionQueue): InjectionQueue {.error:
    "an injection queue has exactly one owning transport".}

type
  AcpTransport* = ref object of RootObj
    injectionQueue: InjectionQueue
      ## Lives on the base class so any transport (native stdio,
      ## in-memory fake, browser port, …) inherits the same default
      ## queue behaviour for free.  Private: every access goes through
      ## ``inject* / take* / peek*`` below, which are the only places
      ## that know the locking discipline.  Concrete transports MAY
      ## override those methods if they want richer semantics (e.g.
      ## wire-level interleaving) — see the method docs below.
  NativeStdioAcpTransport* = ref object of AcpTransport
    command*: string
    args*: seq[string]
    ## ``defaultTimeoutMs`` is retained as a backwards-compatible alias
    ## for :field:`idleTimeoutMs`.  Reads return the idle timeout; writes
    ## via the legacy ``defaultTimeoutMs`` parameter on
    ## :proc:`newNativeStdioAcpTransport` are interpreted as idle
    ## timeouts.  Prefer :field:`idleTimeoutMs` / :field:`hardDeadlineMs`
    ## in new code — see the follow-up-1 design note.
    defaultTimeoutMs*: int
    idleTimeoutMs*: int
      ## Maximum *silence* tolerated between frames before
      ## :proc:`pumpUntil` raises ``AcpError "no response for ..."``.
      ## The idle timer resets every time any frame (response OR
      ## notification) arrives, so a long-running stream that emits a
      ## chunk every few seconds keeps the connection alive
      ## indefinitely.  Default: 60 s — generous enough that a
      ## momentarily-slow agent doesn't trip it, tight enough that a
      ## truly hung child surfaces within a minute.
    hardDeadlineMs*: int
      ## Wall-clock cap on a single ``pumpUntil`` call regardless of
      ## stream activity.  Guards against runaway sessions that emit
      ## frames forever (e.g. an agent stuck in an infinite tool-call
      ## loop).  When exceeded, :proc:`pumpUntil` raises
      ## ``AcpError "wall-clock timeout exceeded ..."`` so the caller
      ## can distinguish "stuck silently" (idle) from "stuck loudly"
      ## (hard).  Default: 30 minutes.
    when not defined(js):
      process: Process
      when ownedChildTransport:
        ownedChild: OwnedPosixChild
      stdinStream: Stream
      stdoutStream: Stream
      readBuffer: string
      pendingResponses: Table[string, string]
      pendingNotifications: seq[string]
      writeLock: Lock
      closed: bool
  BrowserMessagePortAcpTransport* = ref object of AcpTransport
    endpointName*: string

type
  AcpServerError* = object of AcpError
    ## The agent's JSON-RPC error response to an :type:`AcpClient`
    ## request: ``msg`` is the error's ``message``, and ``code`` and
    ## ``data`` are its own (``data`` is nil when the error has none).
    code*: int
    data*: JsonNode
  AcpTransportClosedError* = object of AcpError
  AcpSessionLoadUnsupportedError* = object of AcpError
    ## Raised by :proc:`loadSession` when the connected agent did not
    ## advertise the optional ``loadSession`` capability during
    ## :proc:`initialize`.
    ##
    ## It is a *distinct* type, not a message variant, because callers
    ## have to tell the two unresolvable-session cases apart and say
    ## different things about them: "this agent cannot replay sessions
    ## at all" (this error, and no other session on this agent will load
    ## either) versus "this particular session is gone" (an
    ## :type:`AcpServerError` / :type:`AcpError` carrying the agent's own
    ## message).  Collapsing them would leave a UI unable to explain
    ## which one happened.
  AcpTransportCapabilities* = object
    kind*: AcpTransportKind
    requestResponse*: bool
    notifications*: bool
    eventDrain*: bool
  AcpRoundTrip* = proc(request: string): string {.closure.}
  AcpNotify* = proc(notification: string) {.closure.}
  AcpDrain* = proc(): seq[string] {.closure.}
  AcpNotificationCallback* = proc(notification: string) {.closure, gcsafe.}
    ## Synchronous per-frame callback invoked by
    ## :proc:`sendWithStream` for each server-initiated notification
    ## received while waiting for a matching response.  ``notification``
    ## is the raw NDJSON frame (one complete JSON-RPC object).  The
    ## callback runs on the same thread as the reader loop, so it must
    ## not block on anything that depends on additional ACP frames
    ## arriving (that would deadlock).
  AcpStreamRoundTrip* = proc(request: string;
                             onNotification: AcpNotificationCallback): string
                       {.closure.}
    ## Streaming round-trip variant: same contract as :type:`AcpRoundTrip`
    ## but fires ``onNotification`` for every notification frame that
    ## arrives before the matching response.  Transports that don't
    ## support progressive delivery (e.g. fake/in-memory) may invoke the
    ## callback for buffered notifications after the response — but the
    ## *return value* remains the response frame.
  SessionUpdateHandler* = proc(update: SessionUpdate) {.closure.}
  AcpInjectProc* = proc(sessionId, text: string) {.closure.}
    ## Closure form of :proc:`AcpTransport.injectUserMessage` — wired
    ## by :proc:`newAcpClient` so :proc:`AcpClient.injectUserMessage`
    ## can dispatch without re-importing the transport.
  AcpTakeInjectionsProc* = proc(sessionId: string): seq[PendingInjection]
                          {.closure.}
  AcpPeekInjectionsProc* = proc(sessionId: string): seq[PendingInjection]
                          {.closure.}
  AcpShutdownProc* = proc() {.closure, gcsafe.}
    ## Closure form of :proc:`AcpTransport.shutdown` — wired by
    ## :proc:`newAcpClient` so callers can terminate the underlying
    ## transport (e.g. kill the spawned ACP child) without holding a
    ## typed reference to it.  ``nil`` when the client was built from
    ## raw round-trip closures (the :proc:`newAcpClient` overload that
    ## takes a :type:`AcpRoundTrip`); in that case it is the
    ## constructor caller's job to clean up.
  AcpClient* = object
    roundTrip*: AcpRoundTrip
    streamRoundTrip*: AcpStreamRoundTrip
    notify*: AcpNotify
    drainNotifications*: AcpDrain
    injectUserMessage*: AcpInjectProc
    takeQueuedInjections*: AcpTakeInjectionsProc
    peekQueuedInjections*: AcpPeekInjectionsProc
    shutdown*: AcpShutdownProc
    subscriptions*: Table[string, seq[SessionUpdateHandler]]
    nextId*: int
    agentCapabilities*: AgentCapabilities
      ## What the agent advertised in its ``initialize`` response.
      ## Meaningful only when :field:`capabilitiesNegotiated` is true —
      ## the zero value is "everything off", which must not be mistaken
      ## for an agent that answered and said no.
    capabilitiesNegotiated*: bool
      ## True once :proc:`initialize` has completed a handshake on this
      ## client.  ACP requires ``initialize`` before any other method, so
      ## this doubles as the guard that stops an optional method being
      ## issued against an agent whose capabilities are simply unknown.

method send*(transport: AcpTransport; request: string): string {.base.} =
  raise newException(AcpError, "AcpTransport.send is not implemented")

method sendNotification*(transport: AcpTransport; notification: string) {.base.} =
  raise newException(AcpError, "AcpTransport.sendNotification is not implemented")

method drain*(transport: AcpTransport): seq[string] {.base.} =
  @[]

method sendWithStream*(transport: AcpTransport; request: string;
    onNotification: AcpNotificationCallback): string {.base.} =
  ## Default implementation: fall back to the buffered :proc:`send` and
  ## (after the response arrives) replay any buffered notifications by
  ## invoking ``onNotification`` for each.  Transports that can stream
  ## (e.g. :type:`NativeStdioAcpTransport`) override this to deliver
  ## notifications progressively as frames arrive.
  result = transport.send(request)
  if onNotification == nil:
    return
  for frame in transport.drain():
    onNotification(frame)

method capabilities*(transport: AcpTransport): AcpTransportCapabilities {.base.} =
  AcpTransportCapabilities(kind: atkCustom, requestResponse: true)

method shutdown*(transport: AcpTransport) {.base, gcsafe.} =
  ## Release any resources the transport holds (child process, sockets,
  ## file handles).  Default is a no-op so in-memory and other
  ## resourceless transports stay no-op; the
  ## :type:`NativeStdioAcpTransport` override terminates the spawned
  ## child.  Named ``shutdown`` rather than ``close`` to keep clear of
  ## :proc:`AsyncSocket.close` / :proc:`Stream.close` calls that show
  ## up in the same modules; callers above this layer expose ``close``
  ## as the public verb.
  discard

method capabilities*(transport: NativeStdioAcpTransport): AcpTransportCapabilities =
  AcpTransportCapabilities(kind: atkNativeStdio, requestResponse: true,
    notifications: true, eventDrain: true)

# --------------------------------------------------------------------------- #
#  Inject-prompt primitive (CMP-M3b).
#
#  ACP has no wire-level "the user typed something while the agent is
#  mid-turn" message; the protocol is request/response over
#  ``session/prompt``.  ``injectUserMessage`` is the client-side
#  affordance that buffers a follow-up user message keyed by session
#  id.  The daemon's auto-tick path then drains the queue at the next
#  turn boundary and folds the injected text into the next prompt.
#
#  The queue itself lives on the base :type:`AcpTransport` so every
#  transport (native stdio, in-memory fake, browser port, …) inherits
#  the same default semantics for free.  Concrete transports may
#  override the methods if they want richer behaviour — but
#  :type:`NativeStdioAcpTransport` (the load-bearing case for CMP-M3b)
#  is happy with the default.
# --------------------------------------------------------------------------- #

when defined(js):
  template withPendingTable(transport: AcpTransport; create: static bool;
      pending, body: untyped) =
    ## Run ``body`` with ``pending`` naming the transport's session table.
    ## JS is single-threaded, so there is nothing to lock.
    template pending: untyped = transport.injectionQueue.pending
    body
else:
  proc existingQueueState(transport: AcpTransport): ptr InjectionQueueState =
    ## The published queue state, or ``nil`` if nothing was ever injected.
    ## The acquire load pairs with the release half of the publishing
    ## compare-and-swap in :proc:`queueState`, so a non-nil result points
    ## at a fully initialised lock and session list.
    transport.injectionQueue.state.load(moAcquire)

  proc queueState(transport: AcpTransport): ptr InjectionQueueState =
    ## The queue state, created and published on first use.  Two threads
    ## may both find it missing and both build one; the compare-and-swap
    ## lets exactly one publish, and the loser frees its candidate and
    ## uses the winner's, so no injection can land in a discarded queue.
    result = existingQueueState(transport)
    if result == nil:
      let candidate = cast[ptr InjectionQueueState](
        sharedCalloc(sizeof(InjectionQueueState)))
        # Zeroed memory: a nil ``sessions`` list is an empty queue.
      initLock(candidate.lock)
      var published: ptr InjectionQueueState = nil
      if transport.injectionQueue.state.compareExchange(published, candidate,
          moAcquireRelease, moAcquire):
        result = candidate
      else:
        deinitLock(candidate.lock)
        sharedFree(candidate)
        result = published

  proc injectShared(transport: AcpTransport; sessionId, text: string) =
    ## Native :proc:`injectUserMessage`.  The text is copied into shared
    ## memory before the lock is taken; only the link happens under it.
    let entry = newSharedInjection(text, epochTime())
    let state = queueState(transport)
    withLock state.lock:
      var session = state.sessions
      while session != nil and not session.hasId(sessionId):
        session = session.next
      if session == nil:
        session = newSharedSession(sessionId)
        session.next = state.sessions
        state.sessions = session
      if session.tail == nil:
        session.head = entry
      else:
        session.tail.next = entry
      session.tail = entry

  proc takeShared(transport: AcpTransport;
      sessionId: string): seq[PendingInjection] =
    ## Native :proc:`takeQueuedInjections`.  The session is unlinked
    ## under the lock, so a drained session leaves nothing behind; its
    ## entries are then copied onto the caller's heap and freed without
    ## holding the lock, since no other thread can reach them any more.
    let state = existingQueueState(transport)
    if state == nil:
      return
    var session: ptr SharedSession = nil
    withLock state.lock:
      var link = addr state.sessions
      while link[] != nil:
        if link[].hasId(sessionId):
          session = link[]
          link[] = session.next
          break
        link = addr link[].next
    if session != nil:
      var entry = session.head
      while entry != nil:
        result.add toPendingInjection(entry)
        entry = entry.next
      freeSession(session)

  proc peekShared(transport: AcpTransport;
      sessionId: string): seq[PendingInjection] =
    ## Native :proc:`peekQueuedInjections`.  The entries stay linked, so
    ## they are copied onto the caller's heap while the lock is held.
    let state = existingQueueState(transport)
    if state == nil:
      return
    withLock state.lock:
      var session = state.sessions
      while session != nil and not session.hasId(sessionId):
        session = session.next
      if session != nil:
        var entry = session.head
        while entry != nil:
          result.add toPendingInjection(entry)
          entry = entry.next

method injectUserMessage*(transport: AcpTransport;
    sessionId, text: string) {.base.} =
  ## Default implementation: append ``text`` to the per-session FIFO
  ## queue on ``transport``.  Concrete transports may override for
  ## richer behaviour (e.g. wire-level interleaving), but
  ## :type:`NativeStdioAcpTransport` inherits this default.
  ##
  ## Thread-safe on native builds, under ``--mm:orc`` and ``--mm:refc``
  ## alike, including the very first call on a transport: any number of
  ## threads may inject, take and peek concurrently.  Entries injected by
  ## one thread are delivered in that thread's call order.  The queue
  ## keeps its own copy of ``text`` in shared memory, so the injecting
  ## thread may exit before the entry is taken; take and peek return
  ## copies allocated on the calling thread's heap.  The calls borrow
  ## ``transport`` and touch no reference count.  The caller must keep
  ## ``transport`` alive until every thread has stopped calling (under
  ## refc: reachable from the thread that allocated it, whose collector
  ## does not see references held by other threads), and must not copy
  ## the transport ``ref`` -- or anything holding it, such as an
  ## ``AcpClient``'s closures -- on another thread: under ORC reference
  ## counts are not atomic, so concurrent copies can free the transport
  ## early, and under refc the copy updates the count of an object on
  ## another thread's heap.  Hand a worker thread a ``ptr`` instead.
  ## On JS there is no concurrency and no locking.
  ##
  ## ``text`` may be empty; an empty injection is still recorded so
  ## the caller can use it as a "kick" signal.  The drain side
  ## decides how to fold empty entries into the next prompt.
  when defined(js):
    var entry = PendingInjection(text: text)
    withPendingTable(transport, create = true, pending):
      pending.mgetOrPut(sessionId, @[]).add move(entry)
  else:
    injectShared(transport, sessionId, text)

method takeQueuedInjections*(transport: AcpTransport;
    sessionId: string): seq[PendingInjection] {.base.} =
  ## Atomically drain the queue for ``sessionId`` — returns the
  ## entries in FIFO order and removes them from the queue, so every
  ## injected entry is returned by exactly one take.  Called at turn
  ## boundaries by the daemon.  Returns ``@[]`` if no pending
  ## injections.  Thread-safe, under the same terms as
  ## :proc:`injectUserMessage`.
  when defined(js):
    withPendingTable(transport, create = false, pending):
      # ``pop`` moves the seq out and drops the key, so a drained
      # session leaves nothing behind in the table.
      discard pending.pop(sessionId, result)
  else:
    result = takeShared(transport, sessionId)

method peekQueuedInjections*(transport: AcpTransport;
    sessionId: string): seq[PendingInjection] {.base.} =
  ## Read-only inspection (for logging / debug).  Returns a copy of
  ## the current queue without draining it.  Thread-safe, under the
  ## same terms as :proc:`injectUserMessage`.
  when defined(js):
    withPendingTable(transport, create = false, pending):
      result = pending.getOrDefault(sessionId)
  else:
    result = peekShared(transport, sessionId)

when not defined(js):
  const
    DefaultNativeStdioTimeoutMs* = 300_000
      ## Default *idle* timeout in milliseconds — i.e. the longest
      ## stretch of silence ``pumpUntil`` tolerates between frames
      ## before declaring the child unresponsive.  Bumped from the
      ## historical 30 s wall-clock value because real reviews
      ## legitimately stream tokens for 60–300 s; the previous default
      ## was tripping mid-review.  The follow-up-1 review then bumped
      ## it again from 60 s to 5 min because image-heavy ACP prompts
      ## (e.g. design-review with seven captures) commonly take 60–120 s
      ## to produce their first frame on slow back-ends and would
      ## otherwise trip a fresh stacked timeout.  Five minutes of pure
      ## silence really does indicate a hang; anything shorter risks
      ## killing legitimate workloads.  Callers that need a tighter
      ## probe still pass an explicit ``idleTimeoutMs`` (or the legacy
      ## ``defaultTimeoutMs`` alias) — see follow-up-1 design note.
    DefaultNativeStdioHardDeadlineMs* = 1_800_000
      ## Default *hard* wall-clock deadline — 30 minutes — that bounds
      ## a single ``pumpUntil`` regardless of whether frames are still
      ## arriving.  Guards against an agent stuck emitting noise
      ## forever from masking a logical hang.

  proc newNativeStdioAcpTransport*(command: string; args: seq[string] = @[];
      defaultTimeoutMs = -1;
      idleTimeoutMs = DefaultNativeStdioTimeoutMs;
      hardDeadlineMs = DefaultNativeStdioHardDeadlineMs;
      allowCommandOverride = true):
        NativeStdioAcpTransport =
    ## Spawn ``command args...`` and prepare a newline-delimited JSON-RPC
    ## pipe pair on its stdin/stdout. ``ISONIM_ACP_AGENT_CMD`` overrides
    ## ``command`` when set, to make CI and tests redirectable without
    ## recompiling.
    ##
    ## *Timeout semantics — follow-up 1.*  Two thresholds bound the
    ## read loop:
    ##
    ##   * ``idleTimeoutMs`` — maximum silence between frames.  The
    ##     internal idle timer resets each time the child emits
    ##     anything (response OR notification), so a long-running
    ##     streaming review that emits a token every few seconds runs
    ##     to completion.  When the gap exceeds the timeout,
    ##     ``pumpUntil`` raises
    ##     ``AcpError "no response for <N> ms"``.
    ##   * ``hardDeadlineMs`` — wall-clock cap on a single ``pumpUntil``
    ##     call.  Even with an active stream, exceeding this bound
    ##     raises ``AcpError "wall-clock timeout exceeded ..."``.
    ##
    ## *Backwards compatibility.*  The legacy ``defaultTimeoutMs``
    ## parameter is still accepted; when given a non-negative value it
    ## is interpreted as ``idleTimeoutMs`` (the new semantics) — this
    ## is the "Option (c)" path from the follow-up brief.  Existing
    ## callers continue to compile and now benefit automatically from
    ## the idle-reset behaviour.
    var resolvedCommand = command
    let envOverride = getEnv("ISONIM_ACP_AGENT_CMD")
    if allowCommandOverride and envOverride.len > 0:
      resolvedCommand = envOverride
    if resolvedCommand.len == 0:
      raise newException(AcpError,
        "NativeStdioAcpTransport requires a non-empty command")
    let resolved =
      if fileExists(resolvedCommand): resolvedCommand
      else: findExe(resolvedCommand)
    if resolved.len == 0:
      raise newException(AcpError,
        "NativeStdioAcpTransport: command not found on PATH: " &
        resolvedCommand)
    var process: Process
    var input: Stream
    var output: Stream
    when ownedChildTransport:
      var ownedChild: OwnedPosixChild
    try:
      when ownedChildTransport:
        ownedChild = openOwnedPosixChild(resolved, args)
      elif defined(wasm32):
        raise newException(OSError,
          "a WebAssembly build cannot start a process")
      else:
        process = startProcess(resolved, args = args,
          options = {poUsePath})
        input = process.inputStream()
        output = process.outputStream()
    except OSError as e:
      when ownedChildTransport:
        if e of OwnedPosixCleanupError: raise
      raise newException(AcpError,
        "NativeStdioAcpTransport: failed to spawn '" & resolved &
        "': " & e.msg)
    let effectiveIdle =
      if defaultTimeoutMs >= 0: defaultTimeoutMs else: idleTimeoutMs
    result = NativeStdioAcpTransport(
      command: resolved,
      args: args,
      defaultTimeoutMs: effectiveIdle,
      idleTimeoutMs: effectiveIdle,
      hardDeadlineMs: hardDeadlineMs,
      process: process,
      stdinStream: input,
      stdoutStream: output)
    when ownedChildTransport:
      result.ownedChild = ownedChild
    when not ownedChildTransport: initLock(result.writeLock)

  proc hasChild(transport: NativeStdioAcpTransport): bool =
    when ownedChildTransport: transport.ownedChild.isPresent()
    else: transport.process != nil

  proc childAlive(transport: NativeStdioAcpTransport): bool =
    when ownedChildTransport: transport.ownedChild.isAlive()
    else: transport.process != nil and transport.process.running

  proc readByte(transport: NativeStdioAcpTransport): Option[char] =
    ## Single-byte read.
    ##
    ## On POSIX we issue a raw ``read(2)`` against the child's stdout fd
    ## (which the constructor flipped to ``O_NONBLOCK``).  This is the
    ## difference that lets :proc:`pumpUntil` honour the idle timeout
    ## while the child is silent: a blocking ``fread`` via the wrapping
    ## ``FileStream`` would park the thread until the next byte or EOF
    ## arrived, defeating the deadline checks entirely.  EAGAIN /
    ## EWOULDBLOCK return ``none(char)``; the loop polls and re-checks
    ## the deadlines.
    when ownedChildTransport:
      try:
        return transport.ownedChild.readByte()
      except OwnedPosixClosedError:
        raise newException(AcpTransportClosedError,
          "ACP child '" & transport.command & "' closed its output")
    else:
      # Windows process pipes are named pipes. Avoid entering the
      # blocking stream read until PeekNamedPipe reports a byte ready.
      if not transport.process.hasData():
        return none(char)
      var ch: char
      let n = transport.stdoutStream.readData(addr ch, 1)
      if n == 1:
        some ch
      else:
        none(char)

  proc tryExtractFrame(transport: NativeStdioAcpTransport): Option[string] =
    let idx = transport.readBuffer.find('\n')
    if idx < 0:
      return none(string)
    let line = transport.readBuffer[0 ..< idx]
    transport.readBuffer.delete(0 .. idx)
    some line

  proc pumpUntil(transport: NativeStdioAcpTransport; matchId: string;
      idleTimeoutMs: int; hardDeadlineMs: int = -1;
      onNotification: AcpNotificationCallback = nil): string =
    ## Read frames until one with ``matchId`` arrives, the idle timer
    ## expires, or the hard wall-clock deadline elapses. Non-matching
    ## frames are sorted into pending tables. If ``matchId`` is empty,
    ## only drain currently-available bytes.
    ##
    ## *Idle timer.*  The idle timer is reset every time the child
    ## emits any frame — response or notification.  A stream that
    ## delivers a chunk every few seconds keeps the connection alive
    ## indefinitely.  Crossing ``idleTimeoutMs`` of silence raises
    ## ``AcpError "no response for <N> ms"``.
    ##
    ## *Hard deadline.*  Independent of idle, ``hardDeadlineMs``
    ## bounds the entire ``pumpUntil`` call.  When negative, the
    ## transport's :field:`hardDeadlineMs` is used; the distinct
    ## ``AcpError "wall-clock timeout exceeded ..."`` lets callers
    ## tell "stuck silently" from "stuck loudly".
    ##
    ## When ``onNotification`` is non-nil, each notification frame is
    ## passed to the callback *synchronously* before the response is
    ## returned.  The notification is ALSO appended to
    ## ``pendingNotifications`` so :proc:`drain` keeps working — the
    ## callback is additive, not replacing the buffered drain.
    let effectiveHardMs =
      if hardDeadlineMs >= 0: hardDeadlineMs
      else: transport.hardDeadlineMs
    let start = epochTime()
    let hardDeadline = start + (effectiveHardMs / 1000)
    var lastFrameAt = start
    while true:
      # First serve any pre-buffered matching response.
      if matchId.len > 0 and transport.pendingResponses.hasKey(matchId):
        return transport.pendingResponses[matchId]
      # Try to extract a complete frame from the buffer.
      let maybeFrame = transport.tryExtractFrame()
      if maybeFrame.isSome:
        let line = maybeFrame.get
        if line.len == 0:
          continue
        var parsed: JsonNode
        try:
          parsed = parseJson(line)
        except JsonParsingError:
          # Tolerate noise (banner lines etc.) without dying — ACP
          # servers should only emit framed JSON-RPC, but be lenient.
          # Treat noise as activity so the idle timer doesn't trip
          # on a chatty child that occasionally prints non-JSON.
          lastFrameAt = epochTime()
          continue
        # Real frame: reset the idle timer.
        lastFrameAt = epochTime()
        if parsed.hasKey("id") and (parsed.hasKey("result") or
            parsed.hasKey("error")):
          let frameId = parsed["id"]
          let frameIdText = frameId.idText
          if matchId.len > 0 and frameIdText == matchId:
            return line
          transport.pendingResponses[frameIdText] = line
        else:
          # Notification or server-initiated request — buffer for drain
          # AND fire the streaming callback if installed.
          transport.pendingNotifications.add line
          if onNotification != nil:
            try:
              onNotification(line)
            except CatchableError:
              # Callback exceptions are silently swallowed: a misbehaving
              # consumer must not break the reader loop.
              discard
        continue
      # Buffer empty; read more bytes.
      if not transport.childAlive() and transport.readBuffer.len == 0:
        # Drain whatever the pipe still has buffered.  On POSIX we read
        # the raw fd in a loop (the wrapping FileStream's fread caches
        # are bypassed by our non-blocking readByte path, so an
        # ``stdoutStream.readAll`` after exit might not see the bytes
        # the kernel still has queued).
        when ownedChildTransport:
          var residualBuf = ""
          while true:
            let next = transport.readByte()
            if next.isNone: break
            residualBuf.add next.get
          if residualBuf.len > 0:
            transport.readBuffer.add residualBuf
            continue
        else:
          var residual = transport.stdoutStream.readAll()
          if residual.len > 0:
            transport.readBuffer.add residual
            continue
        raise newException(AcpTransportClosedError,
          "ACP child '" & transport.command & "' exited before completing the request")
      if matchId.len == 0:
        # ``drain``-style call: stop once the buffer is empty.
        return ""
      let now = epochTime()
      if now > hardDeadline:
        raise newException(AcpError,
          "ACP request: wall-clock timeout exceeded (" &
          $effectiveHardMs & " ms, id=" & matchId & ")")
      let idleElapsedMs = int((now - lastFrameAt) * 1000)
      if idleElapsedMs > idleTimeoutMs:
        raise newException(AcpError,
          "ACP request: no response for " & $idleTimeoutMs &
          " ms (id=" & matchId & ")")
      # Try to read one chunk; fall back to a small sleep when stdout
      # is momentarily empty.
      let byte = transport.readByte()
      if byte.isSome:
        transport.readBuffer.add byte.get
      else:
        sleep(5)

  proc writeFrame(transport: NativeStdioAcpTransport; payload: string) =
    when ownedChildTransport:
      if not transport.childAlive():
        raise newException(AcpTransportClosedError,
          "ACP child '" & transport.command & "' is not running")
      try:
        transport.ownedChild.writeFrame(payload)
      except OwnedPosixClosedError:
        raise newException(AcpTransportClosedError,
          "ACP child '" & transport.command & "' closed its input")
    else:
      if transport.closed or not transport.childAlive():
        raise newException(AcpTransportClosedError,
          "ACP child '" & transport.command & "' is not running")
      acquire(transport.writeLock)
      try:
        transport.stdinStream.write(payload)
        transport.stdinStream.write("\n")
        transport.stdinStream.flush()
      finally:
        release(transport.writeLock)

  proc extractRequestId(payload: string): string =
    let node = parseJson(payload)
    if not node.hasKey("id"):
      return ""
    node["id"].idText

  method send*(transport: NativeStdioAcpTransport; request: string): string =
    let id = extractRequestId(request)
    if id.len == 0:
      raise newException(AcpError,
        "NativeStdioAcpTransport.send requires a JSON-RPC request with an id")
    transport.writeFrame(request)
    transport.pumpUntil(id, transport.idleTimeoutMs,
                        transport.hardDeadlineMs)

  method sendWithStream*(transport: NativeStdioAcpTransport;
      request: string;
      onNotification: AcpNotificationCallback): string =
    ## Streaming variant of :proc:`send`.  Writes the request frame and
    ## reads frames back from the child, invoking ``onNotification``
    ## *synchronously* for each notification before the matching
    ## response arrives.  Notifications are also appended to
    ## ``pendingNotifications`` so existing :proc:`drain` consumers keep
    ## seeing the same frames.
    let id = extractRequestId(request)
    if id.len == 0:
      raise newException(AcpError,
        "NativeStdioAcpTransport.sendWithStream requires a JSON-RPC request with an id")
    transport.writeFrame(request)
    transport.pumpUntil(id, transport.idleTimeoutMs,
                        transport.hardDeadlineMs,
                        onNotification = onNotification)

  method sendNotification*(transport: NativeStdioAcpTransport;
      notification: string) =
    transport.writeFrame(notification)

  method drain*(transport: NativeStdioAcpTransport): seq[string] =
    # Best-effort drain of any pending frames buffered since the last call.
    if transport.hasChild() and (transport.childAlive() or
        transport.readBuffer.len > 0):
      try:
        # ``matchId == ""`` returns as soon as the buffer is empty; the
        # idle/hard timeouts are unreachable in that branch but pass
        # the transport's configured defaults anyway for symmetry.
        discard transport.pumpUntil("", transport.idleTimeoutMs,
                                    transport.hardDeadlineMs)
      except AcpTransportClosedError:
        discard
    result = transport.pendingNotifications
    transport.pendingNotifications.setLen(0)

  proc close*(transport: NativeStdioAcpTransport) =
    ## POSIX shutdown owns an isolated session/group, not arbitrary detached
    ## descendants. Failed cleanup remains explicit and the transport stays closed.
    when ownedChildTransport:
      if transport == nil: return
      transport.ownedChild.close(gracefulMs = 1000, terminalMs = 2000)
    else:
      if transport == nil or transport.closed:
        return
      transport.closed = true
      if transport.process == nil:
        return
      try:
        if transport.childAlive():
          try:
            # Closing stdin signals graceful EOF to most ACP agents
            # (claude-code-acp included).
            transport.stdinStream.close()
          except CatchableError:
            discard
          # Give the child a moment to exit cleanly before SIGTERM.
          let deadline = epochTime() + 1.0
          while transport.childAlive() and epochTime() < deadline:
            sleep(20)
          if transport.childAlive():
            try: transport.process.terminate() except CatchableError: discard
          discard transport.process.waitForExit(timeout = 2_000)
      except CatchableError:
        discard
      try: transport.process.close() except CatchableError: discard
      deinitLock(transport.writeLock)


  method shutdown*(transport: NativeStdioAcpTransport) {.gcsafe.} =
    ## Dispatch-able alias for :proc:`close` so callers that only hold
    ## an :type:`AcpTransport` reference (or a closure captured by
    ## :proc:`newAcpClient`) can terminate the child without knowing
    ## the concrete transport type.
    {.cast(gcsafe).}:
      close(transport)

else:
  method send*(transport: NativeStdioAcpTransport; request: string): string =
    raise newException(AcpError,
      "native stdio ACP transport is not available on JS")

  method sendWithStream*(transport: NativeStdioAcpTransport;
      request: string;
      onNotification: AcpNotificationCallback): string =
    raise newException(AcpError,
      "native stdio ACP transport is not available on JS")

  method sendNotification*(transport: NativeStdioAcpTransport;
      notification: string) =
    raise newException(AcpError,
      "native stdio ACP transport is not available on JS")

method capabilities*(transport: BrowserMessagePortAcpTransport): AcpTransportCapabilities =
  AcpTransportCapabilities(kind: atkBrowserMessagePort, requestResponse: true,
    notifications: true, eventDrain: true)

method send*(transport: BrowserMessagePortAcpTransport; request: string): string =
  raise newException(AcpError, "browser message-port ACP host integration is not attached")

method sendWithStream*(transport: BrowserMessagePortAcpTransport;
    request: string; onNotification: AcpNotificationCallback): string =
  raise newException(AcpError, "browser message-port ACP host integration is not attached")

method sendNotification*(transport: BrowserMessagePortAcpTransport; notification: string) =
  raise newException(AcpError, "browser message-port ACP host integration is not attached")

proc newAcpClient*(transport: AcpTransport): AcpClient =
  AcpClient(
    roundTrip: proc(request: string): string = transport.send(request),
    streamRoundTrip: proc(request: string;
                          onNotification: AcpNotificationCallback): string =
      transport.sendWithStream(request, onNotification),
    notify: proc(notification: string) = transport.sendNotification(notification),
    drainNotifications: proc(): seq[string] = transport.drain(),
    injectUserMessage: proc(sessionId, text: string) =
      transport.injectUserMessage(sessionId, text),
    takeQueuedInjections: proc(sessionId: string): seq[PendingInjection] =
      transport.takeQueuedInjections(sessionId),
    peekQueuedInjections: proc(sessionId: string): seq[PendingInjection] =
      transport.peekQueuedInjections(sessionId),
    shutdown: proc() {.gcsafe.} =
      {.cast(gcsafe).}:
        transport.shutdown(),
    subscriptions: initTable[string, seq[SessionUpdateHandler]](),
    nextId: 1)

proc newAcpClient*(roundTrip: AcpRoundTrip; drain: AcpDrain = nil;
    notify: AcpNotify = nil;
    streamRoundTrip: AcpStreamRoundTrip = nil): AcpClient =
  AcpClient(
    roundTrip: roundTrip,
    streamRoundTrip: streamRoundTrip,
    notify: notify,
    drainNotifications: drain,
    subscriptions: initTable[string, seq[SessionUpdateHandler]](),
    nextId: 1)

proc connect*(config: AcpConnectConfig; transport: AcpTransport = nil): AcpClient =
  case config.kind
  of atkCustom, atkInMemory:
    if transport == nil:
      raise newException(AcpError, "connect requires an AcpTransport for custom/in-memory ACP connections")
    newAcpClient(transport)
  of atkNativeStdio:
    when defined(js):
      raise newException(AcpError, "native stdio ACP transport is not available on JS")
    else:
      newAcpClient(newNativeStdioAcpTransport(config.command, config.args))
  of atkBrowserMessagePort:
    when defined(js):
      newAcpClient(BrowserMessagePortAcpTransport(endpointName: config.endpointName))
    else:
      raise newException(AcpError, "browser message-port ACP transport is only available on JS")

proc requestId(client: var AcpClient): string =
  result = $client.nextId
  inc client.nextId

proc raiseIfServerError(response: JsonRpcResponse) =
  ## Raise ``response``, when it is an error response, as an
  ## :type:`AcpServerError` carrying the error's ``code`` and ``data``.
  ## :proc:`raiseIfError` cannot name that type from ``jsonrpc.nim`` and
  ## raises a plain :type:`AcpError`, which keeps only the message.
  if response.errorMessage.len > 0:
    var error = newException(AcpServerError, response.errorMessage)
    error.code = response.errorCode
    error.data = response.errorData
    raise error

proc parseCapabilities(node: JsonNode): AgentCapabilities =
  AgentCapabilities(
    streaming: node{"streaming"}.getBool(false),
    text: node{"text"}.getBool(true),
    images: node{"images"}.getBool(false),
    audio: node{"audio"}.getBool(false),
    resources: node{"resources"}.getBool(false) or node{"resourceLinks"}.getBool(false),
    permissions: node{"permissions"}.getBool(false),
    terminal: node{"terminal"}.getBool(false),
    filesystemRead: node{"filesystem"}{"readTextFile"}.getBool(false),
    filesystemWrite: node{"filesystem"}{"writeTextFile"}.getBool(false),
    # Optional in ACP; absent means "cannot replay sessions", which is
    # exactly the ``false`` default.
    loadSession: node{"loadSession"}.getBool(false))

proc initialize*(client: var AcpClient; req: InitializeRequest): InitializeResponse =
  let params = %*{
    "protocolVersion": req.protocolVersion,
    "clientInfo": {"name": req.clientInfo.name, "version": req.clientInfo.version},
    "clientCapabilities": {
      "streaming": req.clientCapabilities.streaming,
      "images": req.clientCapabilities.images,
      "audio": req.clientCapabilities.audio,
      "resources": req.clientCapabilities.resources,
      "permissions": req.clientCapabilities.permissions
    }
  }
  let response = decodeResponse(client.roundTrip(encodeRequest(JsonRpcRequest(
    id: client.requestId(), rpcMethod: "initialize", params: params))))
  response.raiseIfServerError()
  result = InitializeResponse(
    protocolVersion: response.result{"protocolVersion"}.wireInt32(1),
    agentCapabilities: parseCapabilities(response.result{"agentCapabilities"}),
    rawMeta: response.result{"_meta"})
  # Remember the handshake: optional methods (``session/load``) are
  # gated on it, and the caller should not have to carry the response
  # around to use them.
  client.agentCapabilities = result.agentCapabilities
  client.capabilitiesNegotiated = true

proc startSession*(client: var AcpClient; req: NewSessionRequest): NewSessionResponse =
  var params = %* {"cwd": req.cwd, "mcpServers": req.mcpServers}
  if req.meta != nil: params["_meta"] = req.meta
  let response = decodeResponse(client.roundTrip(encodeRequest(JsonRpcRequest(
    id: client.requestId(),
    rpcMethod: "session/new",
    params: params))))
  response.raiseIfServerError()
  NewSessionResponse(sessionId: response.result{"sessionId"}.getStr(""))

proc sendPrompt*(client: var AcpClient; req: PromptRequest): PromptResponse =
  var blocks = newJArray()
  for item in req.prompt:
    blocks.add contentBlockToJson(item)
  let response = decodeResponse(client.roundTrip(encodeRequest(JsonRpcRequest(
    id: client.requestId(),
    rpcMethod: "session/prompt",
    params: %*{"sessionId": req.sessionId, "prompt": blocks}))))
  response.raiseIfServerError()
  PromptResponse(
    sessionId: response.result{"sessionId"}.getStr(req.sessionId),
    stopReason: parseStopReason(response.result{"stopReason"}.getStr("end_turn")))


proc cancel*(client: var AcpClient; sessionId: string) =
  if client.notify == nil:
    raise newException(AcpError, "ACP transport does not support notifications")
  client.notify(encodeNotification(JsonRpcNotification(
    rpcMethod: "session/cancel",
    params: %*{"sessionId": sessionId})))

proc updateFromJson*(node: JsonNode): SessionUpdate =
  let update = node{"update"}
  let kindText = update{"sessionUpdate"}.getStr("custom")
  result.sessionId = node{"sessionId"}.getStr("")
  result.raw = node
  case kindText
  of "agent_message_chunk":
    result.kind = sukAgentMessageChunk
    result.content = contentBlockFromJson(update{"content"})
  of "agent_thought_chunk":
    result.kind = sukAgentThoughtChunk
    result.content = contentBlockFromJson(update{"content"})
  of "tool_call":
    result.kind = sukToolCall
    result.toolCallId = update{"toolCallId"}.getStr("")
    result.title = update{"title"}.getStr("")
    result.rawInput = update{"rawInput"}.getStr("")
  of "tool_call_update":
    result.kind = sukToolCallUpdate
    result.toolCallId = update{"toolCallId"}.getStr("")
    result.rawOutput = update{"rawOutput"}.getStr("")
    result.status = update{"status"}.getStr("")
  of "status":
    result.kind = sukStatus
    result.status = update{"status"}.getStr("")
  of "permission_request":
    result.kind = sukPermissionRequest
    result.permission = PermissionRequest(
      id: update{"id"}.getStr(""),
      sessionId: result.sessionId,
      title: update{"title"}.getStr(""))
    for option in update{"options"}.items:
      result.permission.options.add PermissionOption(
        id: option{"id"}.getStr(""),
        title: option{"title"}.getStr(""),
        kind: option{"kind"}.getStr(""))
  else:
    result.kind = sukCustom

proc subscribeUpdates*(client: var AcpClient; sessionId: string;
    handler: SessionUpdateHandler) =
  if not client.subscriptions.hasKey(sessionId):
    client.subscriptions[sessionId] = @[]
  client.subscriptions[sessionId].add handler

proc dispatch(client: AcpClient; update: SessionUpdate) =
  if client.subscriptions.hasKey(update.sessionId):
    for handler in client.subscriptions[update.sessionId]:
      handler(update)

proc drainUpdates*(client: AcpClient): seq[SessionUpdate] =
  if client.drainNotifications == nil:
    return @[]
  for frame in client.drainNotifications():
    let notification = decodeNotification(frame)
    if notification.rpcMethod == "session/update":
      let update = updateFromJson(notification.params)
      client.dispatch(update)
      result.add update

proc sendPromptStreaming*(client: var AcpClient; req: PromptRequest;
    onUpdate: SessionUpdateHandler): PromptResponse =
  ## Streaming variant of :proc:`sendPrompt`.  Decodes each
  ## ``session/update`` notification on-the-fly and invokes ``onUpdate``
  ## with the typed :type:`SessionUpdate` *before* the response arrives,
  ## then returns the same :type:`PromptResponse` :proc:`sendPrompt`
  ## would have returned.  Falls back to the buffered round-trip when
  ## the underlying transport doesn't expose a streaming hook (in which
  ## case ``onUpdate`` fires after the response, by way of
  ## ``drainUpdates``).
  var blocks = newJArray()
  for item in req.prompt:
    blocks.add contentBlockToJson(item)
  let frame = encodeRequest(JsonRpcRequest(
    id: client.requestId(),
    rpcMethod: "session/prompt",
    params: %*{"sessionId": req.sessionId, "prompt": blocks}))
  let snapshot = client
  var rawResponse: string
  if client.streamRoundTrip != nil:
    let notificationCb: AcpNotificationCallback =
      proc(raw: string) {.gcsafe.} =
        try:
          let note = decodeNotification(raw)
          if note.rpcMethod == "session/update":
            let update = updateFromJson(note.params)
            {.cast(gcsafe).}:
              snapshot.dispatch(update)
              if onUpdate != nil:
                onUpdate(update)
        except CatchableError:
          discard
    rawResponse = client.streamRoundTrip(frame, notificationCb)
  else:
    rawResponse = client.roundTrip(frame)
    # Best-effort fallback: drain any buffered notifications and fire
    # the callback after the response — preserves ordering even though
    # delivery is not progressive on this transport.
    if onUpdate != nil and client.drainNotifications != nil:
      for raw in client.drainNotifications():
        try:
          let note = decodeNotification(raw)
          if note.rpcMethod == "session/update":
            let update = updateFromJson(note.params)
            client.dispatch(update)
            onUpdate(update)
        except CatchableError:
          discard
  let response = decodeResponse(rawResponse)
  response.raiseIfServerError()
  PromptResponse(
    sessionId: response.result{"sessionId"}.getStr(req.sessionId),
    stopReason: parseStopReason(response.result{"stopReason"}.getStr("end_turn")))

proc loadSession*(client: var AcpClient; req: LoadSessionRequest;
    onUpdate: SessionUpdateHandler = nil): LoadSessionResponse =
  ## Re-open a session the agent already holds and collect the whole
  ## conversation it replays — the protocol's optional ``session/load``
  ## (https://agentclientprotocol.com/protocol/session-setup).
  ##
  ## The agent answers a load by emitting the session's history as
  ## ordinary ``session/update`` notifications and *then* responding, so
  ## this is the same decode path a live prompt turn takes: subscribers
  ## registered through :proc:`subscribeUpdates` fire, ``onUpdate`` (when
  ## given) fires per update, and every update is also returned in
  ## :field:`LoadSessionResponse.updates` so a caller that just wants the
  ## transcript does not have to install a handler.
  ##
  ## *The capability check.*  ``loadSession`` is optional in ACP.  The
  ## request is refused here, before it reaches the wire, whenever the
  ## handshake did not advertise it:
  ##
  ##   * no handshake at all → :type:`AcpError`.  This is a caller bug
  ##     (ACP requires ``initialize`` first) and must not be reported as
  ##     "the agent cannot do this", which would be a guess.
  ##   * handshake says no → :type:`AcpSessionLoadUnsupportedError`, which
  ##     a caller can distinguish from the agent's own "no such session".
  ##
  ## Refusing locally is deliberate: an agent that does not implement the
  ## method answers ``-32601 method not found``, a diagnostic that tells a
  ## user nothing about *why* their session will not open.
  ##
  ## Errors from the agent — a pruned session, a workspace mismatch — are
  ## raised, never flattened into an empty transcript: an empty session
  ## view reads as "the agent did nothing", which is a different and
  ## wrong statement.
  if not client.capabilitiesNegotiated:
    raise newException(AcpError,
      "session/load: the agent's capabilities are unknown; call " &
      "initialize before loading a session")
  if not client.agentCapabilities.loadSession:
    raise newException(AcpSessionLoadUnsupportedError,
      "session/load: the agent does not advertise the loadSession " &
      "capability, so session '" & req.sessionId & "' cannot be replayed")
  let frame = encodeRequest(JsonRpcRequest(
    id: client.requestId(),
    rpcMethod: "session/load",
    params: %*{
      "sessionId": req.sessionId,
      "cwd": req.cwd,
      "mcpServers": req.mcpServers}))
  let sessionId = req.sessionId
  let snapshot = client
  var collected: seq[SessionUpdate] = @[]
  var rawResponse: string

  proc absorb(raw: string) =
    ## Decode one replayed frame and fan it out.  Shared by the
    ## streaming and buffered arms so the two cannot disagree about what
    ## a replayed update is.
    try:
      let note = decodeNotification(raw)
      if note.rpcMethod != "session/update":
        return
      var update = updateFromJson(note.params)
      # A replay frame that omits ``sessionId`` still belongs to the
      # session that was asked for; stamping it here means a caller
      # holding several loaded sessions can always tell them apart.
      if update.sessionId.len == 0:
        update.sessionId = sessionId
      snapshot.dispatch(update)
      collected.add update
      if onUpdate != nil:
        onUpdate(update)
    except CatchableError:
      # A malformed frame must not abort a load that is otherwise
      # replaying fine; the transcript is reported short rather than not
      # at all.
      discard

  if client.streamRoundTrip != nil:
    let notificationCb: AcpNotificationCallback =
      proc(raw: string) {.gcsafe.} =
        {.cast(gcsafe).}:
          absorb(raw)
    rawResponse = client.streamRoundTrip(frame, notificationCb)
  else:
    rawResponse = client.roundTrip(frame)
    # Buffered transports deliver the replay to ``drain`` instead; the
    # ordering within the burst is preserved either way.
    if client.drainNotifications != nil:
      for raw in client.drainNotifications():
        absorb(raw)
  let response = decodeResponse(rawResponse)
  response.raiseIfServerError()
  # ACP's ``session/load`` result is ``null``; agents that echo the id
  # anyway are honoured, and the requested id is the fallback.
  let resolvedId =
    if response.result != nil and response.result.kind == JObject:
      response.result{"sessionId"}.getStr(req.sessionId)
    else:
      req.sessionId
  LoadSessionResponse(sessionId: resolvedId, updates: collected)
