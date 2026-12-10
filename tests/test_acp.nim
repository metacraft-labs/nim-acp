## Protocol dispatch tests use the shipped fake ACP peer / controlled raw-wire
## round trip only at the external agent boundary. This makes metadata, errors
## and capability variants deterministic; request encoding/client behavior stay
## production. Real stdio/HTTP/provider role delivery and inference are covered
## by the IsoNim editor integration and explicit real-authoring acceptance gate.
import std/json
import unittest
import nim_acp

suite "nim-acp":
  test "base injection queues preserve FIFO and sessions on this backend":
    let transport = newFakeAcpTransport()
    let independent = newFakeAcpTransport()
    check transport.peekQueuedInjections("session-a").len == 0
    check transport.takeQueuedInjections("session-a").len == 0
    transport.injectUserMessage("session-a", "first")
    transport.injectUserMessage("", "empty-session")
    transport.injectUserMessage("session-b", "other")
    transport.injectUserMessage("session-a", "")
    transport.injectUserMessage("session-a", "binary\0payload")
    independent.injectUserMessage("session-a", "independent")
    let preview = transport.peekQueuedInjections("session-a")
    check preview.len == 3
    check preview[0].text == "first"
    check preview[1].text == ""
    check preview[2].text == "binary\0payload"
    let drained = transport.takeQueuedInjections("session-a")
    check drained.len == 3
    check drained[0].text == "first"
    check drained[1].text == ""
    check drained[2].text == "binary\0payload"
    check transport.peekQueuedInjections("session-a").len == 0
    check transport.takeQueuedInjections("session-a").len == 0
    let other = transport.takeQueuedInjections("session-b")
    check other.len == 1
    check other[0].text == "other"
    let emptySession = transport.takeQueuedInjections("")
    check emptySession.len == 1
    check emptySession[0].text == "empty-session"
    let separate = independent.takeQueuedInjections("session-a")
    check separate.len == 1
    check separate[0].text == "independent"

  test "connect wraps reusable transport abstractions":
    let fake = newFakeAcpTransport()
    var client = connect(AcpConnectConfig(kind: atkInMemory), fake)
    let response = client.initialize(InitializeRequest(protocolVersion: 1))
    check response.agentCapabilities.streaming
    check fake.capabilities().notifications

  test "agent_client_acp_initialize_negotiates_capabilities":
    let fake = newFakeAcpTransport()
    var client = newAcpClient(fake)
    let response = client.initialize(InitializeRequest(
      protocolVersion: 1,
      clientInfo: ClientInfo(name: "test-client", version: "0.1.0"),
      clientCapabilities: ClientCapabilities(streaming: true, resources: true)))
    check response.protocolVersion == 1
    check response.agentCapabilities.streaming
    check response.agentCapabilities.resources
    check response.agentCapabilities.filesystemRead

  test "agent_client_prompt_turn_streams_updates":
    let fake = newFakeAcpTransport(@[
      promptTurn(@[
        thoughtChunk("checking repository"),
        toolCall("tool-1", "Run tests", """{"cmd":"just test"}"""),
        toolCallUpdate("tool-1", "completed", "2 passed"),
        messageChunk("hello from fake"),
        statusUpdate("completed")
      ])
    ])
    var client = newAcpClient(fake)
    discard client.initialize(InitializeRequest(protocolVersion: 1))
    let session = client.startSession(NewSessionRequest(cwd: "/tmp/project"))
    var subscribed: seq[SessionUpdateKind] = @[]
    client.subscribeUpdates(session.sessionId, proc(update: SessionUpdate) =
      subscribed.add update.kind)
    let prompt = client.sendPrompt(PromptRequest(
      sessionId: session.sessionId,
      prompt: @[textBlock("hello")]))
    check prompt.stopReason == srEndTurn
    let updates = client.drainUpdates()
    check updates.len == 5
    check updates[0].kind == sukAgentThoughtChunk
    check updates[1].kind == sukToolCall
    check updates[1].toolCallId == "tool-1"
    check updates[2].kind == sukToolCallUpdate
    check updates[2].status == "completed"
    check updates[3].kind == sukAgentMessageChunk
    check updates[3].content.text == "hello from fake"
    check updates[4].kind == sukStatus
    check subscribed == @[sukAgentThoughtChunk, sukToolCall, sukToolCallUpdate,
      sukAgentMessageChunk, sukStatus]

  test "cancel is sent as ACP notification without JSON-RPC id":
    let fake = newFakeAcpTransport(@[
      promptTurn(@[messageChunk("working")], stopReason = "cancelled")
    ])
    var client = newAcpClient(fake)
    discard client.initialize(InitializeRequest(protocolVersion: 1))
    let session = client.startSession(NewSessionRequest(cwd: "/tmp/project"))
    client.cancel(session.sessionId)
    check fake.receivedNotifications.len == 1
    let note = parseJson(fake.receivedNotifications[0])
    check note["jsonrpc"].getStr() == "2.0"
    check note["method"].getStr() == "session/cancel"
    check not note.hasKey("id")
    check note["params"]["sessionId"].getStr() == session.sessionId

    let updates = client.drainUpdates()
    check updates.len == 1
    check updates[0].kind == sukToolCallUpdate
    check updates[0].status == "cancelled"

  test "fake adapter scripts stop reasons and errors":
    var client = newAcpClient(newFakeAcpTransport(@[
      promptTurn(@[messageChunk("hit limit")], stopReason = "max_tokens"),
      promptTurn(@[], errorMessage = "agent failed")
    ]))
    let session = client.startSession(NewSessionRequest(cwd: "/tmp/project"))
    let limited = client.sendPrompt(PromptRequest(sessionId: session.sessionId, prompt: @[textBlock("one")]))
    check limited.stopReason == srMaxTokens
    expect AcpError:
      discard client.sendPrompt(PromptRequest(sessionId: session.sessionId, prompt: @[textBlock("two")]))


  # Under the JS target `int` is 32 bits, and std/json's `getInt` raises a
  # RangeDefect on a wire integer past 2^31-1. An integer JSON-RPC id is an
  # identity, so it is read in full; a number read into an `int` is held to
  # the 32-bit range on every target, so native and JS builds agree.
  test "an integer JSON-RPC id past the int range is read in full":
    for wire in ["10000000000", "-10000000000"]:
      let response = decodeResponse("{\"jsonrpc\": \"2.0\", \"id\": " &
        wire & ", \"result\": {}}")
      check response.id == wire
      # `idText` is the reading the native stdio transport matches a
      # response frame by, too.
      check parseJson(wire).idText == wire
    check (%"abc").idText == "abc"

  test "an error code past the int range reads as the 32-bit bound":
    for (wire, expected) in [("10000000000", int(high(int32))),
                             ("-10000000000", int(low(int32)))]:
      let response = decodeResponse("{\"jsonrpc\": \"2.0\", \"id\": 1, " &
        "\"error\": {\"code\": " & wire & ", \"message\": \"boom\"}}")
      check response.errorCode == expected
      check response.errorMessage == "boom"

  test "a protocolVersion past the int range reads as the 32-bit bound":
    for (wire, expected) in [("10000000000", int(high(int32))),
                             ("-10000000000", int(low(int32)))]:
      let answer = "{\"jsonrpc\": \"2.0\", \"id\": \"1\", \"result\": " &
        "{\"protocolVersion\": " & wire & ", \"agentCapabilities\": {}}}"
      var client = newAcpClient(proc(request: string): string = answer)
      let response = client.initialize(InitializeRequest(protocolVersion: 1))
      check response.protocolVersion == expected

  test "the fake agent echoes a protocolVersion past the int range as the bound":
    for (wire, expected) in [("10000000000", int(high(int32))),
                             ("-10000000000", int(low(int32)))]:
      let fake = newFakeAcpTransport()
      let answer = parseJson(fake.send("{\"jsonrpc\": \"2.0\", \"id\": \"1\", " &
        "\"method\": \"initialize\", \"params\": {\"protocolVersion\": " &
        wire & "}}"))
      check answer["result"]["protocolVersion"].getBiggestInt == expected


suite "session/new provider metadata":
  test "exact optional metadata survives production request encoding":
    var observed: JsonNode
    var client = newAcpClient(proc(request: string): string =
      observed = parseJson(request)
      $(%* {"jsonrpc": "2.0", "id": observed["id"], "result": {"sessionId": "metadata-session"}}))
    let metadata = %* {"systemPrompt": {"append": "Role guidance\nUnicode Ω"}, "providerExtension": {"keep": true}}
    let session = client.startSession(NewSessionRequest(cwd: "/project", mcpServers: @["server"], meta: metadata))
    check session.sessionId == "metadata-session"
    check observed["method"].getStr == "session/new"
    check observed["params"]["cwd"].getStr == "/project"
    check observed["params"]["mcpServers"][0].getStr == "server"
    check observed["params"]["_meta"] == metadata

  test "legacy callers omit metadata and send no extra user turn":
    var calls = 0
    var observed: JsonNode
    var client = newAcpClient(proc(request: string): string =
      inc calls
      observed = parseJson(request)
      $(%* {"jsonrpc": "2.0", "id": observed["id"], "result": {"sessionId": "legacy-session"}}))
    discard client.startSession(NewSessionRequest(cwd: "/project"))
    check calls == 1
    check observed["method"].getStr == "session/new"
    check not observed["params"].hasKey("_meta")


# A client over a scripted agent: every request frame is recorded in `sent`,
# and `answer` gives the reply body (`result` or `error`) for its method.
proc scriptedClient(sent: ref seq[JsonNode];
    answer: proc(rpcMethod: string): JsonNode): AcpClient =
  newAcpClient(proc(request: string): string =
    let frame = parseJson(request)
    sent[].add frame
    let reply = answer(frame["method"].getStr)
    reply["jsonrpc"] = %"2.0"
    reply["id"] = frame["id"]
    $reply)

suite "nim-acp JSON-RPC framing":
  test "every request carries JSON-RPC 2.0 and an id of its own":
    let sent = new seq[JsonNode]
    var client = scriptedClient(sent, proc(rpcMethod: string): JsonNode =
      case rpcMethod
      of "initialize": %*{"result": {"protocolVersion": 1,
          "agentCapabilities": {}}}
      of "session/new": %*{"result": {"sessionId": "s-1"}}
      else: %*{"result": {"stopReason": "end_turn"}})
    discard client.initialize(InitializeRequest(protocolVersion: 1))
    let session = client.startSession(NewSessionRequest(cwd: "/w"))
    discard client.sendPrompt(PromptRequest(sessionId: session.sessionId,
      prompt: @[textBlock("one")]))
    discard client.sendPrompt(PromptRequest(sessionId: session.sessionId,
      prompt: @[textBlock("two")]))
    check sent[].len == 4
    var ids: seq[string] = @[]
    for frame in sent[]:
      check frame["jsonrpc"].getStr == "2.0"
      let id = frame["id"].idText
      check id.len > 0
      check id notin ids
      ids.add id

  test "an id that is neither a string nor an integer reads as its JSON text":
    check newJNull().idText == "null"
    check (%1.5).idText == "1.5"
    check decodeResponse("""{"jsonrpc": "2.0", "id": null, "result": {}}""").id == "null"

  test "an error response raises even without a message or a code":
    let bare = decodeResponse("""{"jsonrpc": "2.0", "id": "1", "error": {}}""")
    check bare.errorCode == -32000
    check bare.errorMessage == "ACP error"
    expect AcpError:
      bare.raiseIfError()
    let odd = decodeResponse("""{"jsonrpc": "2.0", "id": "2", "error": """ &
      """{"code": "oops", "message": "x", "data": {"detail": [1]}}}""")
    check odd.errorCode == -32000
    check odd.errorMessage == "x"
    check odd.errorData == %*{"detail": [1]}
    expect AcpError:
      odd.raiseIfError()

  test "every client request raises the agent's error response":
    let sent = new seq[JsonNode]
    var client = scriptedClient(sent, proc(rpcMethod: string): JsonNode =
      %*{"error": {"code": -32603, "message": "refused: " & rpcMethod}})
    expect AcpError:
      discard client.initialize(InitializeRequest(protocolVersion: 1))
    expect AcpError:
      discard client.startSession(NewSessionRequest(cwd: "/w"))
    expect AcpError:
      discard client.sendPrompt(PromptRequest(sessionId: "s",
        prompt: @[textBlock("x")]))
    expect AcpError:
      discard client.sendPromptStreaming(PromptRequest(sessionId: "s",
        prompt: @[textBlock("x")]), nil)
    check sent[].len == 4

  test "decodeRequest reads the id, method and params a peer sent":
    let request = """{"jsonrpc": "2.0", "id": "req-7", "method": "initialize", """ &
      """"params": {"protocolVersion": 1}}"""
    let decoded = decodeRequest(request)
    check decoded.id == "req-7"
    check decoded.rpcMethod == "initialize"
    check decoded.params == %*{"protocolVersion": 1}
    # The fake agent answers with the id of the request it decoded.
    check parseJson(newFakeAcpTransport().send(request))["id"].getStr == "req-7"

  test "frame ends a message with a newline and splitFrames recovers them":
    check frame("{}") == "{}\n"
    check splitFrames(frame("a") & frame("b")) == @["a", "b"]
    check splitFrames("a\n\n\nb\n") == @["a", "b"]
    check splitFrames("").len == 0

suite "nim-acp content blocks":
  test "content blocks encode to the ACP wire shape":
    check contentBlockToJson(textBlock("hi")) == %*{"type": "text", "text": "hi"}
    check contentBlockToJson(imageBlock("file:///a.png", "image/png")) ==
      %*{"type": "image", "uri": "file:///a.png", "mimeType": "image/png"}
    check contentBlockToJson(imageBlock("file:///b.png")) ==
      %*{"type": "image", "uri": "file:///b.png"}
    check contentBlockToJson(resourceBlock("file:///r.txt", "text/plain")) ==
      %*{"type": "resource", "uri": "file:///r.txt", "mimeType": "text/plain"}
    check contentBlockToJson(ContentBlock(kind: cbAudio, mimeType: "audio/wav",
      data: "UklGRg==")) ==
      %*{"type": "audio", "mimeType": "audio/wav", "data": "UklGRg=="}

  test "content blocks decode from the ACP wire shape":
    let image = contentBlockFromJson(
      %*{"type": "image", "uri": "file:///a.png", "mimeType": "image/png"})
    check image.kind == cbImage
    check image.uri == "file:///a.png"
    check image.mimeType == "image/png"
    let audio = contentBlockFromJson(
      %*{"type": "audio", "mimeType": "audio/wav", "data": "UklGRg=="})
    check audio.kind == cbAudio
    check audio.data == "UklGRg=="
    check contentBlockFromJson(%*{"type": "resource",
        "uri": "file:///r"}).kind == cbResource
    let link = contentBlockFromJson(%*{"type": "resource_link",
        "uri": "file:///l"})
    check link.kind == cbResource
    check link.uri == "file:///l"
    let untyped = contentBlockFromJson(%*{"text": "bare"})
    check untyped.kind == cbText
    check untyped.text == "bare"
    for item in [textBlock("t"), imageBlock("file:///i", "image/png"),
                 resourceBlock("file:///r", "text/plain"),
                 ContentBlock(kind: cbAudio, mimeType: "audio/wav",
                     data: "AA==")]:
      check contentBlockFromJson(contentBlockToJson(item)) == item

  test "sendPrompt sends each prompt block in order":
    let sent = new seq[JsonNode]
    var client = scriptedClient(sent, proc(rpcMethod: string): JsonNode =
      %*{"result": {"stopReason": "end_turn"}})
    discard client.sendPrompt(PromptRequest(sessionId: "s-1",
      prompt: @[textBlock("look"), imageBlock("file:///shot.png",
          "image/png")]))
    check sent[^1]["method"].getStr == "session/prompt"
    check sent[^1]["params"] == %*{"sessionId": "s-1", "prompt": [
      {"type": "text", "text": "look"},
      {"type": "image", "uri": "file:///shot.png", "mimeType": "image/png"}]}

suite "nim-acp stop reasons":
  test "each stop reason round trips through its wire name":
    for (reason, wire) in [(srEndTurn, "end_turn"), (srCancelled, "cancelled"),
                           (srMaxTokens, "max_tokens"), (srError, "error")]:
      check $reason == wire
      check parseStopReason(wire) == reason
    # A stop reason this model does not name ends the turn normally.
    check parseStopReason("refusal") == srEndTurn

  test "sendPrompt reports the stop reason the agent gave":
    var client = newAcpClient(newFakeAcpTransport(@[
      promptTurn(@[], stopReason = "cancelled"),
      promptTurn(@[], stopReason = "error")]))
    let session = client.startSession(NewSessionRequest(cwd: "/w"))
    check client.sendPrompt(PromptRequest(sessionId: session.sessionId,
      prompt: @[textBlock("one")])).stopReason == srCancelled
    check client.sendPrompt(PromptRequest(sessionId: session.sessionId,
      prompt: @[textBlock("two")])).stopReason == srError

  test "a bare prompt result reads as the requested session and end_turn":
    let sent = new seq[JsonNode]
    var client = scriptedClient(sent, proc(rpcMethod: string): JsonNode =
      %*{"result": {}})
    let prompt = PromptRequest(sessionId: "s-9", prompt: @[textBlock("x")])
    let buffered = client.sendPrompt(prompt)
    check buffered.sessionId == "s-9"
    check buffered.stopReason == srEndTurn
    let streamed = client.sendPromptStreaming(prompt, nil)
    check streamed.sessionId == "s-9"
    check streamed.stopReason == srEndTurn
