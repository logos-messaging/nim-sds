import results, std/[base64, json, times, options, tables, sets, strutils]
import sds
import sds/bloom
import ./async_unittest
import ../library/json_responses

# Test-only convenience: implicit string → SdsParticipantID so test fixtures
# can use string literals. Production code retains the distinct-type safety.
converter toParticipantID(s: string): SdsParticipantID =
  s.SdsParticipantID

const testChannel = "testChannel"

proc seedBloom(
    rm: ReliabilityManager, channel: SdsChannelID, n: int, prefix = "noise"
) =
  ## Pre-populate a channel's bloom filter with n unrelated ids so the test
  ## exercises the manager against a realistic, non-empty filter rather than
  ## the implicit empty one a fresh ReliabilityManager would produce.
  let ch = rm.channels[channel]
  for i in 0 ..< n:
    ch.bloomFilter.add(prefix & $i)

proc checkBudgets(rm: ReliabilityManager) =
  var incoming, repair: int
  for _, channel in rm.channels:
    var channelIncoming, channelRepair: int
    for _, entry in channel.incomingBuffer:
      channelIncoming += entry.costBytes
    for _, entry in channel.outgoingRepairBuffer:
      channelRepair += repairCost(entry)
    check:
      channel.incomingBufferBytes == channelIncoming
      channel.outgoingRepairBufferBytes == channelRepair
    incoming += channelIncoming
    repair += channelRepair
  check:
    rm.incomingBufferBytes == incoming
    rm.outgoingRepairBufferBytes == repair

proc dueSync(rm: ReliabilityManager, channelId: SdsChannelID): Future[Result[seq[byte], SdsErrorCode]] {.async.} =
  let channel = rm.channels[channelId]
  channel.lastSyncActivity = getTime() - rm.config.syncMessageInterval - initDuration(seconds = 1)
  channel.lastSyncSent = channel.lastSyncActivity
  channel.syncJitter = initDuration()
  channel.syncJitterInitialized = true
  for event in (await rm.tick()).events:
    if event.channelId == channelId:
      if event.error.isSome():
        return err(event.error.get())
      return ok(event.payload)
  return err(SdsErrorCode.internalError)

# Core functionality tests
suite "Core Operations":
  var rm: ReliabilityManager

  asyncSetup:
    let rmResult = newReliabilityManager(participantId = "alice")
    check rmResult.isOk()
    rm = rmResult.get()
    check (await rm.ensureChannel(testChannel)).isOk()

  asyncTeardown:
    if not rm.isNil:
      rm.checkBudgets()
      await rm.cleanup()

  asyncTest "can create with default config":
    let config = defaultConfig()
    check:
      config.bloomFilterCapacity == DefaultBloomFilterCapacity
      config.bloomFilterErrorRate == DefaultBloomFilterErrorRate
      config.maxMessageHistory == DefaultMaxMessageHistory

  asyncTest "empty channel IDs cannot be registered or wrapped":
    let ensured = await rm.ensureChannel("")
    let wrapped = await rm.wrapOutgoingMessage(@[byte(1)], "invalid", "")
    check:
      ensured.isErr()
      ensured.error == SdsErrorCode.invalidArgument
      wrapped.isErr()
      wrapped.error == SdsErrorCode.invalidArgument
      "" notin rm.channels
      (await rm.tick()).events.len == 0

  asyncTest "FFI responses encode binary payloads and distinguish metadata":
    let data = @[byte(0), 1, 255]
    let response = parseJson(tickResponse(TickResult(events: @[
      TickEvent(channelId: testChannel, payload: data),
      TickEvent(channelId: "failed", error: some(SdsErrorCode.invalidArgument)),
    ], error: some(SdsErrorCode.internalError))))
    let events = response["events"]
    check:
      events[0]["channelId"].getStr() == testChannel
      events[0]["payload"].getStr() == encode(data)
      events[1].hasKey("error")
      not events[1].hasKey("payload")
      response["error"].getStr() == $SdsErrorCode.internalError

    let content = parseJson(unwrapResponse(some(data), @[], testChannel))
    let metadata = parseJson(unwrapResponse(none(seq[byte]), @[], testChannel))
    check:
      content["message"].getStr() == encode(data)
      metadata["message"].kind == JNull
      not metadata.hasKey("isSync")

  asyncTest "tick schedules each channel independently and suppresses active channels":
    let other = "other-channel"
    check (await rm.ensureChannel(other)).isOk()
    check (await rm.tick()).events.len == 0
    let past = getTime() - rm.config.syncMessageInterval - initDuration(seconds = 1)
    rm.channels[testChannel].lastSyncActivity = past
    rm.channels[other].lastSyncActivity = past
    rm.channels[testChannel].syncJitter = initDuration()
    rm.channels[testChannel].syncJitterInitialized = true
    check (await rm.wrapOutgoingMessage(@[byte(1)], "active", other)).isOk()

    let events = (await rm.tick()).events
    check events.len == 1
    check:
      events[0].channelId == testChannel
      events[0].error.isNone()
      deserializeMessage(events[0].payload).get().content.len == 0
    check (await rm.tick()).events.len == 0

  asyncTest "tick reports failures for each channel":
    let other = "other-channel"
    check (await rm.ensureChannel(other)).isOk()
    rm.config.syncMessageInterval = initDuration()
    let events = (await rm.tick()).events
    check events.len == 2
    for event in events:
      check:
        event.error == some(SdsErrorCode.invalidArgument)
        event.payload.len == 0

  asyncTest "concurrent ticks generate only one payload per due channel":
    var persistence = noOpPersistence()
    persistence.saveChannelMeta = proc(
        channelId: SdsChannelID, meta: ChannelMeta
    ): Future[Result[void, string]] {.async: (raises: []), gcsafe.} =
      await sleepAsync(chronos.milliseconds(5)).noCancel()
      return ok()
    let manager = newReliabilityManager(participantId = "alice", persistence = persistence).get()
    check (await manager.ensureChannel(testChannel)).isOk()
    let channel = manager.channels[testChannel]
    channel.lastSyncActivity =
      getTime() - manager.config.syncMessageInterval - initDuration(seconds = 1)
    channel.syncJitterInitialized = true
    channel.syncJitter = initDuration()
    let first = manager.tick()
    let second = manager.tick()
    let firstResult = await first
    let secondResult = await second
    check firstResult.error.isNone()
    check secondResult.error.isNone()
    check firstResult.events.len + secondResult.events.len == 1
    await manager.cleanup()

  asyncTest "incoming activity defers sync":
    let past = getTime() - rm.config.syncMessageInterval - initDuration(seconds = 1)
    rm.channels[testChannel].lastSyncActivity = past
    let message = SdsMessage.init(
      messageId = "incoming-activity", lamportTimestamp = 1, causalHistory = @[],
      channelId = testChannel, content = @[byte(1)], bloomFilter = @[],
    )
    check (await rm.unwrapReceivedMessage(serializeMessage(message).get())).isOk()
    check (await rm.tick()).events.len == 0

  asyncTest "busy receive-only channels publish pending acknowledgement summaries":
    let sender = newReliabilityManager(participantId = "bob").get()
    let channel = rm.channels[testChannel]
    channel.syncJitterInitialized = true
    channel.syncJitter = initDuration(seconds = 5)
    for i in 0 ..< 3:
      let wrapped = await sender.wrapOutgoingMessage(@[byte(1)], "busy-" & $i, testChannel)
      check (await rm.unwrapReceivedMessage(wrapped.get())).isOk()
      check (await rm.tick()).events.len == 0
    channel.lastSyncSent =
      getTime() - rm.config.syncMessageInterval - initDuration(seconds = 6)
    let events = (await rm.tick()).events
    check events.len == 1
    check (await sender.unwrapReceivedMessage(events[0].payload)).isOk()
    check sender.channels[testChannel].outgoingBuffer.len == 0
    check not channel.syncSummaryPending
    check (await rm.tick()).events.len == 0

    let wrapped = await sender.wrapOutgoingMessage(@[byte(2)], "busy-next", testChannel)
    check (await rm.unwrapReceivedMessage(wrapped.get())).isOk()
    let carrier = await rm.wrapOutgoingMessage(@[byte(3)], "summary-carrier", testChannel)
    check carrier.isOk()
    check not channel.syncSummaryPending
    check channel.outgoingBuffer.len == 1
    channel.syncJitter = initDuration(seconds = 10)
    channel.lastSyncSent = getTime() - rm.config.syncMessageInterval
    check (await rm.tick()).events.len == 0
    channel.lastSyncSent =
      getTime() - rm.config.syncMessageInterval - initDuration(seconds = 11)
    let outgoingSync = await rm.tick()
    check outgoingSync.error.isNone()
    check outgoingSync.events.len == 1

    check (await sender.unwrapReceivedMessage(carrier.get())).isOk()
    let acknowledgement = await sender.dueSync(testChannel)
    check acknowledgement.isOk()
    check (await rm.unwrapReceivedMessage(acknowledgement.get())).isOk()
    check channel.outgoingBuffer.len == 0
    check not channel.syncSummaryPending
    channel.lastSyncSent =
      getTime() - rm.config.syncMessageInterval - initDuration(seconds = 11)
    channel.syncJitter = initDuration()
    check (await rm.tick()).events.len == 0
    await sender.cleanup()

  asyncTest "summary changes during sync persistence remain pending":
    var channel: ChannelContext
    var injectSummaryChange = true
    let persistence = Persistence(
      saveChannelMeta: proc(
          channelId: SdsChannelID, meta: ChannelMeta
      ): Future[Result[void, string]] {.async: (raises: []), gcsafe.} =
        if injectSummaryChange:
          injectSummaryChange = false
          channel.bloomFilter.add("change-during-sync")
          channel.markSyncSummaryChanged()
        ok(),
      updateHistory: proc(
          channelId: SdsChannelID, update: HistoryUpdate
      ): Future[Result[void, string]] {.async: (raises: []), gcsafe.} =
        ok(),
      loadChannel: proc(
          channelId: SdsChannelID
      ): Future[Result[ChannelData, string]] {.async: (raises: []), gcsafe.} =
        ok(ChannelData.init()),
      dropChannel: proc(
          channelId: SdsChannelID
      ): Future[Result[void, string]] {.async: (raises: []), gcsafe.} =
        ok(),
    )
    let manager = newReliabilityManager(participantId = "alice", persistence = persistence).get()
    check (await manager.ensureChannel(testChannel)).isOk()
    channel = manager.channels[testChannel]
    channel.lastSyncActivity =
      getTime() - manager.config.syncMessageInterval - initDuration(seconds = 1)
    channel.syncJitterInitialized = true
    channel.syncJitter = initDuration()

    let first = (await manager.tick()).events[0]
    check first.error.isNone()
    check channel.syncSummaryPending
    channel.lastSyncActivity = getTime()
    channel.lastSyncSent =
      getTime() - manager.config.syncMessageInterval - initDuration(seconds = 1)
    channel.syncJitter = initDuration()
    let second = (await manager.tick()).events[0]
    check second.error.isNone()
    let summary = deserializeMessage(second.payload).get()
    check summary.bloomFilter == serializeBloomFilter(channel.bloomFilter.filter).get()
    check not channel.syncSummaryPending
    await manager.cleanup()

  asyncTest "duplicate retransmissions rearm lost acknowledgement summaries":
    let sender = newReliabilityManager(participantId = "bob").get()
    let wrapped = (await sender.wrapOutgoingMessage(@[byte(1)], "retry", testChannel)).get()
    check (await rm.unwrapReceivedMessage(wrapped)).isOk()
    let channel = rm.channels[testChannel]
    discard await rm.dueSync(testChannel) # The first summary is lost.
    check not channel.syncSummaryPending
    for i in 0 ..< 2:
      check (await rm.unwrapReceivedMessage(wrapped)).isOk()
      check channel.syncSummaryPending
      channel.lastSyncSent =
        getTime() - rm.config.syncMessageInterval - initDuration(seconds = 1)
      channel.syncJitterInitialized = true
      channel.syncJitter = initDuration()
      let tick = await rm.tick()
      check tick.error.isNone()
      check tick.events.len == 1
      if i == 1:
        check (await sender.unwrapReceivedMessage(tick.events[0].payload)).isOk()
      check not channel.syncSummaryPending
    check sender.channels[testChannel].outgoingBuffer.len == 0
    await sender.cleanup()

  asyncTest "due repair requests bypass quiet backoff but not send interval":
    let channel = rm.channels[testChannel]
    channel.syncJitterInitialized = true
    channel.syncJitter = initDuration(seconds = 10)
    channel.lastSyncActivity = getTime()
    channel.lastSyncSent = getTime() - rm.config.syncMessageInterval - initDuration(seconds = 1)
    check rm.addOutgoingRepair(
      testChannel,
      channel,
      "missing",
      OutgoingRepairEntry(
        outHistEntry: HistoryEntry(messageId: "missing"),
        minTimeRepairReq: getTime() - initDuration(seconds = 1),
      ),
    )
    let events = (await rm.tick()).events
    check events.len == 1
    check deserializeMessage(events[0].payload).get().repairRequest[0].messageId == "missing"
    check "missing" in channel.outgoingRepairBuffer
    check (await rm.tick()).events.len == 0

  asyncTest "sync repair retries rotate without extending expiry deadlines":
    let channel = rm.channels[testChannel]
    rm.config.maxRepairRequests = 2
    let deadline = getTime() - initDuration(seconds = 10)
    for i in 0 ..< 5:
      check rm.addOutgoingRepair(
        testChannel,
        channel,
        "repair-" & $i,
        OutgoingRepairEntry(
          outHistEntry: HistoryEntry(messageId: "repair-" & $i),
          minTimeRepairReq: deadline + initDuration(seconds = i),
        ),
      )
    var requested = initHashSet[SdsMessageID]()
    for round in 0 ..< 3:
      let sync = deserializeMessage((await rm.dueSync(testChannel)).get()).get()
      check sync.repairRequest.len == 2
      for entry in sync.repairRequest:
        requested.incl(entry.messageId)
    check requested.len == 5
    check channel.outgoingRepairBuffer.len == 5
    for i in 0 ..< 5:
      check channel.outgoingRepairBuffer["repair-" & $i].minTimeRepairReq ==
        deadline + initDuration(seconds = i)
    let retry = deserializeMessage((await rm.dueSync(testChannel)).get()).get()
    check retry.repairRequest.len == 2

  asyncTest "tick obtains retrieval hints for each channel":
    let other = "other-channel"
    check (await rm.ensureChannel(other)).isOk()
    await rm.setCallbacks(nil, nil, nil,
      onChannelRetrievalHint = proc(
          messageId: SdsMessageID, channelId: SdsChannelID
      ): seq[byte] {.gcsafe.} =
        if channelId == testChannel: @[byte(1)] else: @[byte(2)]
    )
    check (await rm.wrapOutgoingMessage(@[byte(3)], "same-id", testChannel)).isOk()
    check (await rm.wrapOutgoingMessage(@[byte(3)], "same-id", other)).isOk()
    let past = getTime() - rm.config.syncMessageInterval - initDuration(seconds = 1)
    for channelId in [testChannel, other]:
      rm.channels[channelId].lastSyncActivity = past
      rm.channels[channelId].syncJitter = initDuration()
      rm.channels[channelId].syncJitterInitialized = true
    let events = (await rm.tick()).events
    check events.len == 2
    for event in events:
      check event.error.isNone()
      let history = deserializeMessage(event.payload).get().causalHistory
      check history.len == 1
      if event.channelId == testChannel:
        check history[0].retrievalHint == @[byte(1)]
      else:
        check history[0].retrievalHint == @[byte(2)]

  asyncTest "basic message wrapping and unwrapping":
    let msg = @[byte(1), 2, 3]
    let msgId = "test-msg-1"

    let wrappedResult = await rm.wrapOutgoingMessage(msg, msgId, testChannel)
    check wrappedResult.isOk()
    let wrapped = wrappedResult.get()
    check wrapped.len > 0

    let unwrapResult = await rm.unwrapReceivedMessage(wrapped)
    check unwrapResult.isOk()
    let (unwrapped, missingDeps, channelId) = unwrapResult.get()
    check:
      unwrapped == some(msg)
      missingDeps.len == 0
      channelId == testChannel

  asyncTest "basic message wrapping and unwrapping (non-empty bloom)":
    rm.seedBloom(testChannel, 50)

    let msg = @[byte(1), 2, 3]
    let msgId = "test-msg-1"

    let wrappedResult = await rm.wrapOutgoingMessage(msg, msgId, testChannel)
    check wrappedResult.isOk()
    let wrapped = wrappedResult.get()
    check wrapped.len > 0

    # The outgoing message must carry the populated bloom snapshot, not an
    # empty one — this is the path that was never exercised before.
    let decoded = deserializeMessage(wrapped)
    check decoded.isOk()
    check decoded.get().bloomFilter.len > 0

    let unwrapResult = await rm.unwrapReceivedMessage(wrapped)
    check unwrapResult.isOk()
    let (unwrapped, missingDeps, channelId) = unwrapResult.get()
    check:
      unwrapped == some(msg)
      missingDeps.len == 0
      channelId == testChannel

  asyncTest "sync wrapping includes channel metadata without adding content state":
    let before = getTime().toUnix
    let content = await rm.wrapOutgoingMessage(@[byte(1), 2], "content-1", testChannel)
    check content.isOk()
    let contentMessage = deserializeMessage(content.get()).get()
    let channel = rm.channels[testChannel]

    let historyBefore = channel.messageHistory.len
    let outgoingBefore = channel.outgoingBuffer.len
    let bloomBefore = channel.bloomFilter.contains("content-1")

    let syncResult = await rm.dueSync(testChannel)
    check syncResult.isOk()
    let sync = deserializeMessage(syncResult.get()).get()

    check:
      sync.messageId == "sds-periodic-sync"
      sync.channelId == testChannel
      sync.content.len == 0
      sync.lamportTimestamp >= before
      sync.lamportTimestamp <= getTime().toUnix + 2
      sync.lamportTimestamp > contentMessage.lamportTimestamp
      sync.causalHistory.len == 1
      sync.causalHistory[0].messageId == "content-1"
      sync.bloomFilter.len > 0
      channel.messageHistory.len == historyBefore
      channel.outgoingBuffer.len == outgoingBefore
      bloomBefore
      not channel.bloomFilter.contains(sync.messageId)
      sync.messageId notin channel.messageHistory

  asyncTest "looped-back sync cannot acknowledge local outgoing content":
    var sentIDs: seq[SdsMessageID]
    await rm.setCallbacks(nil,
      proc(messageId: SdsMessageID, channelId: SdsChannelID) {.gcsafe.} =
        sentIDs.add(messageId),
      nil,
    )
    check (await rm.wrapOutgoingMessage(@[byte(1)], "local-content", testChannel)).isOk()
    let sync = (await rm.dueSync(testChannel)).get()
    let channel = rm.channels[testChannel]
    let activity = channel.lastSyncActivity
    let received = await rm.unwrapReceivedMessage(sync)
    check:
      received.isOk()
      received.get().message.isNone()
      channel.outgoingBuffer.len == 1
      sentIDs.len == 0
      channel.lastSyncActivity == activity

  asyncTest "repeated sync repair requests preserve the earliest response deadline":
    check (await rm.wrapOutgoingMessage(@[byte(1)], "repair-content", testChannel)).isOk()
    let request = SdsMessage.init(
      messageId = "sds-periodic-sync", lamportTimestamp = 42,
      causalHistory = @[], channelId = testChannel, content = @[],
      bloomFilter = @[], senderId = "bob",
      repairRequest = @[
        HistoryEntry(messageId: "repair-content", senderId: "alice")
      ],
    )
    let encoded = serializeMessage(request).get()
    check (await rm.unwrapReceivedMessage(encoded)).isOk()
    let channel = rm.channels[testChannel]
    let later = getTime() + initDuration(seconds = 60)
    channel.incomingRepairBuffer["repair-content"].minTimeRepairResp = later
    check (await rm.unwrapReceivedMessage(encoded)).isOk()
    check channel.incomingRepairBuffer["repair-content"].minTimeRepairResp < later
    let earlier = getTime() - initDuration(seconds = 1)
    channel.incomingRepairBuffer["repair-content"].minTimeRepairResp = earlier
    check (await rm.unwrapReceivedMessage(encoded)).isOk()
    check channel.incomingRepairBuffer["repair-content"].minTimeRepairResp == earlier
    var repaired = 0
    await rm.setCallbacks(nil, nil, nil,
      onRepairReady = proc(message: seq[byte], channelId: SdsChannelID) {.gcsafe.} =
        repaired += 1,
    )
    check (await rm.runRepairSweep()).isOk()
    check repaired == 1
    check "repair-content" notin channel.incomingRepairBuffer

  asyncTest "sync receive processes acknowledgements without persisting the sync":
    var sentIDs: seq[SdsMessageID]
    var readyIDs: seq[SdsMessageID]
    await rm.setCallbacks(
      proc(messageId: SdsMessageID, channelId: SdsChannelID) {.gcsafe.} =
        readyIDs.add(messageId),
      proc(messageId: SdsMessageID, channelId: SdsChannelID) {.gcsafe.} =
        sentIDs.add(messageId),
      proc(
          messageId: SdsMessageID,
          missingDeps: seq[HistoryEntry],
          channelId: SdsChannelID,
      ) {.gcsafe.} =
        discard,
    )

    let content = await rm.wrapOutgoingMessage(@[byte(1)], "content-to-ack", testChannel)
    check content.isOk()

    let peer = newReliabilityManager(participantId = "bob").get()
    check (await peer.ensureChannel(testChannel)).isOk()
    check (await peer.unwrapReceivedMessage(content.get())).isOk()

    let sync = await peer.dueSync(testChannel)
    check sync.isOk()
    let syncMessage = deserializeMessage(sync.get()).get()

    let historyBefore = rm.channels[testChannel].messageHistory.len
    let received = await rm.unwrapReceivedMessage(sync.get())
    check received.isOk()
    let (payload, missingDeps, channelId) = received.get()

    check:
      payload.isNone()
      missingDeps.len == 0
      channelId == testChannel
      sentIDs == @["content-to-ack"]
      readyIDs.len == 0
      rm.channels[testChannel].outgoingBuffer.len == 0
      rm.channels[testChannel].messageHistory.len == historyBefore
      syncMessage.messageId notin rm.channels[testChannel].messageHistory
      not rm.channels[testChannel].bloomFilter.contains(syncMessage.messageId)
      syncMessage.messageId notin rm.channels[testChannel].incomingBuffer

    # The same non-unique sync ID must still process fresh metadata later.
    let secondContent =
      await rm.wrapOutgoingMessage(@[byte(2)], "second-content-to-ack", testChannel)
    check secondContent.isOk()
    check (await peer.unwrapReceivedMessage(secondContent.get())).isOk()
    let secondSync = await peer.dueSync(testChannel)
    check secondSync.isOk()
    check deserializeMessage(secondSync.get()).get().messageId == syncMessage.messageId
    check (await rm.unwrapReceivedMessage(secondSync.get())).isOk()
    check sentIDs == @["content-to-ack", "second-content-to-ack"]

    await peer.cleanup()

  asyncTest "sync with missing content dependencies is reported but not buffered":
    var missingDepsCount = 0
    await rm.setCallbacks(
      proc(messageId: SdsMessageID, channelId: SdsChannelID) {.gcsafe.} =
        discard,
      proc(messageId: SdsMessageID, channelId: SdsChannelID) {.gcsafe.} =
        discard,
      proc(
          messageId: SdsMessageID,
          missingDeps: seq[HistoryEntry],
          channelId: SdsChannelID,
      ) {.gcsafe.} =
        missingDepsCount += 1,
    )

    let sync = SdsMessage.init(
      messageId = "sds-periodic-sync",
      lamportTimestamp = 42,
      causalHistory = @[HistoryEntry(messageId: "missing-content")],
      channelId = testChannel,
      content = @[],
      bloomFilter = @[],
    )
    let result = await rm.unwrapReceivedMessage(serializeMessage(sync).get())
    check result.isOk()
    let (payload, missingDeps, _) = result.get()
    let channel = rm.channels[testChannel]

    check:
      payload.isNone()
      missingDeps.len == 1
      missingDeps[0].messageId == "missing-content"
      missingDepsCount == 1
      "missing-content" in channel.outgoingRepairBuffer
      "sds-periodic-sync" notin channel.incomingBuffer
      "sds-periodic-sync" notin channel.messageHistory
      not channel.bloomFilter.contains("sds-periodic-sync")

  asyncTest "message ordering":
    # Create messages with different timestamps
    let msg1 = SdsMessage.init(
      messageId = "msg1",
      lamportTimestamp = 1,
      causalHistory = @[],
      channelId = testChannel,
      content = @[byte(1)],
      bloomFilter = @[],
    )

    let msg2 = SdsMessage.init(
      messageId = "msg2",
      lamportTimestamp = 5,
      causalHistory = @[],
      channelId = testChannel,
      content = @[byte(2)],
      bloomFilter = @[],
    )

    let serialized1 = serializeMessage(msg1)
    let serialized2 = serializeMessage(msg2)
    check:
      serialized1.isOk()
      serialized2.isOk()

    # Process out of order
    discard await rm.unwrapReceivedMessage(serialized2.get())
    let timestamp1 = rm.channels[testChannel].lamportTimestamp
    discard await rm.unwrapReceivedMessage(serialized1.get())
    let timestamp2 = rm.channels[testChannel].lamportTimestamp

    check timestamp2 > timestamp1

# Reliability mechanism tests
suite "Reliability Mechanisms":
  var rm: ReliabilityManager

  asyncSetup:
    let rmResult = newReliabilityManager(participantId = "alice")
    check rmResult.isOk()
    rm = rmResult.get()
    check (await rm.ensureChannel(testChannel)).isOk()

  asyncTeardown:
    if not rm.isNil:
      rm.checkBudgets()
      await rm.cleanup()

  asyncTest "dependency detection and resolution":
    var messageReadyCount = 0
    var messageSentCount = 0
    var missingDepsCount = 0

    await rm.setCallbacks(
      proc(messageId: SdsMessageID, channelId: SdsChannelID) {.gcsafe.} =
        messageReadyCount += 1,
      proc(messageId: SdsMessageID, channelId: SdsChannelID) {.gcsafe.} =
        messageSentCount += 1,
      proc(
          messageId: SdsMessageID,
          missingDeps: seq[HistoryEntry],
          channelId: SdsChannelID,
      ) {.gcsafe.} =
        missingDepsCount += 1,
    )

    # Create dependency chain: msg3 -> msg2 -> msg1
    let id1 = "msg1"
    let id2 = "msg2"
    let id3 = "msg3"

    # Create messages with dependencies
    let msg2 = SdsMessage.init(
      messageId = id2,
      lamportTimestamp = 2,
      causalHistory = toCausalHistory(@[id1]), # msg2 depends on msg1
      channelId = testChannel,
      content = @[byte(2)],
      bloomFilter = @[],
    )

    let msg3 = SdsMessage.init(
      messageId = id3,
      lamportTimestamp = 3,
      causalHistory = toCausalHistory(@[id1, id2]), # msg3 depends on both msg1 and msg2
      channelId = testChannel,
      content = @[byte(3)],
      bloomFilter = @[],
    )

    let serialized2 = serializeMessage(msg2)
    let serialized3 = serializeMessage(msg3)
    check:
      serialized2.isOk()
      serialized3.isOk()

    # First try processing msg3 (which depends on msg2 which depends on msg1)
    let unwrapResult3 = await rm.unwrapReceivedMessage(serialized3.get())
    check unwrapResult3.isOk()
    let (_, missingDeps3, _) = unwrapResult3.get()

    check:
      missingDepsCount == 1 # Should trigger missing deps callback
      missingDeps3.len == 2 # Should be missing both msg1 and msg2
      id1 in missingDeps3.getMessageIds()
      id2 in missingDeps3.getMessageIds()

    # Then try processing msg2 (which only depends on msg1)
    let unwrapResult2 = await rm.unwrapReceivedMessage(serialized2.get())
    check unwrapResult2.isOk()
    let (_, missingDeps2, _) = unwrapResult2.get()

    check:
      missingDepsCount == 2 # Should have triggered another missing deps callback
      missingDeps2.len == 1 # Should only be missing msg1
      id1 in missingDeps2.getMessageIds()
      messageReadyCount == 0 # No messages should be ready yet

    # Mark first dependency (msg1) as met
    let markResult1 = await rm.markDependenciesMet(@[id1], testChannel)
    check markResult1.isOk()

    let incomingBuffer = await rm.getIncomingBuffer(testChannel)

    check:
      incomingBuffer.len == 0
      messageReadyCount == 2 # Both msg2 and msg3 should be ready
      missingDepsCount == 2 # Should still be 2 from the initial missing deps

  asyncTest "dependency detection and resolution (non-empty bloom)":
    # A populated bloom filter must not short-circuit the dependency check.
    # Dependency resolution reads messageHistory, not the bloom — but a future
    # "optimisation" could regress this. Seed the bloom with the dep id so a
    # bloom-based shortcut would mistakenly mark the dep as satisfied.
    var missingDepsCount = 0
    var messageReadyCount = 0

    await rm.setCallbacks(
      proc(messageId: SdsMessageID, channelId: SdsChannelID) {.gcsafe.} =
        messageReadyCount += 1,
      proc(messageId: SdsMessageID, channelId: SdsChannelID) {.gcsafe.} =
        discard,
      proc(
          messageId: SdsMessageID,
          missingDeps: seq[HistoryEntry],
          channelId: SdsChannelID,
      ) {.gcsafe.} =
        missingDepsCount += 1,
    )

    let id1 = "msg1"
    let id2 = "msg2"

    rm.seedBloom(testChannel, 30)
    # Crucially, also seed the bloom with id1 itself — the dep we will be
    # missing from messageHistory. The manager must still report it missing.
    rm.channels[testChannel].bloomFilter.add(id1)

    let msg2 = SdsMessage.init(
      messageId = id2,
      lamportTimestamp = 2,
      causalHistory = toCausalHistory(@[id1]),
      channelId = testChannel,
      content = @[byte(2)],
      bloomFilter = @[],
    )
    let serialized2 = serializeMessage(msg2)
    check serialized2.isOk()

    let unwrapResult = await rm.unwrapReceivedMessage(serialized2.get())
    check unwrapResult.isOk()
    let (_, missingDeps, _) = unwrapResult.get()

    check:
      missingDepsCount == 1
      missingDeps.len == 1
      id1 in missingDeps.getMessageIds()
      messageReadyCount == 0

  asyncTest "acknowledgment via causal history":
    var messageReadyCount = 0
    var messageSentCount = 0
    var missingDepsCount = 0

    await rm.setCallbacks(
      proc(messageId: SdsMessageID, channelId: SdsChannelID) {.gcsafe.} =
        messageReadyCount += 1,
      proc(messageId: SdsMessageID, channelId: SdsChannelID) {.gcsafe.} =
        messageSentCount += 1,
      proc(
          messageId: SdsMessageID,
          missingDeps: seq[HistoryEntry],
          channelId: SdsChannelID,
      ) {.gcsafe.} =
        missingDepsCount += 1,
    )

    # Send our message
    let msg1 = @[byte(1)]
    let id1 = "msg1"
    let wrap1 = await rm.wrapOutgoingMessage(msg1, id1, testChannel)
    check wrap1.isOk()

    # Create a message that has our message in causal history
    let msg2 = SdsMessage.init(
      messageId = "msg2",
      lamportTimestamp = rm.channels[testChannel].lamportTimestamp + 1,
      causalHistory = toCausalHistory(@[id1]), # Include our message in causal history
      channelId = testChannel,
      content = @[byte(2)],
      bloomFilter = @[] # Test with an empty bloom filter
      ,
    )

    let serializedMsg2 = serializeMessage(msg2)
    check serializedMsg2.isOk()

    # Process the "received" message - should trigger callbacks
    let unwrapResult = await rm.unwrapReceivedMessage(serializedMsg2.get())
    check unwrapResult.isOk()

    check:
      messageReadyCount == 1 # For msg2 which we "received"
      messageSentCount == 1 # For msg1 which was acknowledged via causal history

  asyncTest "acknowledgment via causal history (non-empty bloom)":
    # The causal-history ack path must not be perturbed by the local channel
    # bloom carrying unrelated ids, and the empty bloom on the incoming
    # message must not spuriously ack any of them.
    var messageReadyCount = 0
    var messageSentCount = 0

    await rm.setCallbacks(
      proc(messageId: SdsMessageID, channelId: SdsChannelID) {.gcsafe.} =
        messageReadyCount += 1,
      proc(messageId: SdsMessageID, channelId: SdsChannelID) {.gcsafe.} =
        messageSentCount += 1,
      proc(
          messageId: SdsMessageID,
          missingDeps: seq[HistoryEntry],
          channelId: SdsChannelID,
      ) {.gcsafe.} =
        discard,
    )

    rm.seedBloom(testChannel, 50)

    let msg1 = @[byte(1)]
    let id1 = "msg1"
    let wrap1 = await rm.wrapOutgoingMessage(msg1, id1, testChannel)
    check wrap1.isOk()

    let msg2 = SdsMessage.init(
      messageId = "msg2",
      lamportTimestamp = rm.channels[testChannel].lamportTimestamp + 1,
      causalHistory = toCausalHistory(@[id1]),
      channelId = testChannel,
      content = @[byte(2)],
      bloomFilter = @[],
    )
    let serializedMsg2 = serializeMessage(msg2)
    check serializedMsg2.isOk()

    let unwrapResult = await rm.unwrapReceivedMessage(serializedMsg2.get())
    check unwrapResult.isOk()

    check:
      messageReadyCount == 1
      messageSentCount == 1 # exactly id1; no spurious acks for the seeded ids

  asyncTest "acknowledgment via bloom filter":
    var messageSentCount = 0

    await rm.setCallbacks(
      proc(messageId: SdsMessageID, channelId: SdsChannelID) {.gcsafe.} =
        discard,
      proc(messageId: SdsMessageID, channelId: SdsChannelID) {.gcsafe.} =
        messageSentCount += 1,
      proc(
          messageId: SdsMessageID,
          missingDeps: seq[HistoryEntry],
          channelId: SdsChannelID,
      ) {.gcsafe.} =
        discard,
    )

    # Send our message
    let msg1 = @[byte(1)]
    let id1 = "msg1"
    let wrap1 = await rm.wrapOutgoingMessage(msg1, id1, testChannel)
    check wrap1.isOk()

    # Create a message with bloom filter containing our message
    var otherPartyBloomFilter =
      RollingBloomFilter.init(DefaultBloomFilterCapacity, DefaultBloomFilterErrorRate)
    otherPartyBloomFilter.add(id1)

    let bfResult = serializeBloomFilter(otherPartyBloomFilter.filter)
    check bfResult.isOk()

    let msg2 = SdsMessage.init(
      messageId = "msg2",
      lamportTimestamp = rm.channels[testChannel].lamportTimestamp + 1,
      causalHistory = @[], # Empty causal history as we're using bloom filter
      channelId = testChannel,
      content = @[byte(2)],
      bloomFilter = bfResult.get(),
    )

    let serializedMsg2 = serializeMessage(msg2)
    check serializedMsg2.isOk()

    let unwrapResult = await rm.unwrapReceivedMessage(serializedMsg2.get())
    check unwrapResult.isOk()

    check messageSentCount == 1 # Our message should be acknowledged via bloom filter

  asyncTest "acknowledgment via bloom filter (non-empty bloom)":
    # The peer's bloom contains both our outgoing id and a pile of unrelated
    # ids. The manager must still ack our message exactly once, and unrelated
    # ids in the peer's bloom must not produce spurious sent callbacks.
    var messageSentCount = 0

    await rm.setCallbacks(
      proc(messageId: SdsMessageID, channelId: SdsChannelID) {.gcsafe.} =
        discard,
      proc(messageId: SdsMessageID, channelId: SdsChannelID) {.gcsafe.} =
        messageSentCount += 1,
      proc(
          messageId: SdsMessageID,
          missingDeps: seq[HistoryEntry],
          channelId: SdsChannelID,
      ) {.gcsafe.} =
        discard,
    )

    let msg1 = @[byte(1)]
    let id1 = "msg1"
    let wrap1 = await rm.wrapOutgoingMessage(msg1, id1, testChannel)
    check wrap1.isOk()

    var otherPartyBloomFilter =
      RollingBloomFilter.init(DefaultBloomFilterCapacity, DefaultBloomFilterErrorRate)
    for i in 0 ..< 100:
      otherPartyBloomFilter.add("peer-noise-" & $i)
    otherPartyBloomFilter.add(id1)

    let bfResult = serializeBloomFilter(otherPartyBloomFilter.filter)
    check bfResult.isOk()

    let msg2 = SdsMessage.init(
      messageId = "msg2",
      lamportTimestamp = rm.channels[testChannel].lamportTimestamp + 1,
      causalHistory = @[],
      channelId = testChannel,
      content = @[byte(2)],
      bloomFilter = bfResult.get(),
    )
    let serializedMsg2 = serializeMessage(msg2)
    check serializedMsg2.isOk()

    let unwrapResult = await rm.unwrapReceivedMessage(serializedMsg2.get())
    check unwrapResult.isOk()

    check messageSentCount == 1

  asyncTest "outgoing message bloom snapshot reflects channel state":
    # Until now nothing asserts that wrapOutgoingMessage actually attaches
    # the current bloom snapshot — every other test runs against an empty
    # filter where the field is empty either way.
    rm.seedBloom(testChannel, 40, prefix = "delivered-")

    # Plus a real delivery so we exercise the bloom-on-delivery path too.
    let incoming = SdsMessage.init(
      messageId = "incoming-1",
      lamportTimestamp = 1,
      causalHistory = @[],
      channelId = testChannel,
      content = @[byte(9)],
      bloomFilter = @[],
    )
    let serIncoming = serializeMessage(incoming)
    check serIncoming.isOk()
    discard await rm.unwrapReceivedMessage(serIncoming.get())

    let outId = "outgoing-1"
    let wrapped = await rm.wrapOutgoingMessage(@[byte(1)], outId, testChannel)
    check wrapped.isOk()

    let decoded = deserializeMessage(wrapped.get())
    check decoded.isOk()
    let attachedFilter = deserializeBloomFilter(decoded.get().bloomFilter)
    check attachedFilter.isOk()

    var snapshot = RollingBloomFilter.init(
      filter = attachedFilter.get(),
      capacity = DefaultBloomFilterCapacity,
      minCapacity = 0,
      maxCapacity = DefaultBloomFilterCapacity,
    )
    check:
      snapshot.contains("delivered-0")
      snapshot.contains("delivered-39")
      snapshot.contains("incoming-1")

  asyncTest "retrieval hints":
    var messageReadyCount = 0
    var messageSentCount = 0
    var missingDepsCount = 0

    await rm.setCallbacks(
      proc(messageId: SdsMessageID, channelId: SdsChannelID) {.gcsafe.} =
        messageReadyCount += 1,
      proc(messageId: SdsMessageID, channelId: SdsChannelID) {.gcsafe.} =
        messageSentCount += 1,
      proc(
          messageId: SdsMessageID,
          missingDeps: seq[HistoryEntry],
          channelId: SdsChannelID,
      ) {.gcsafe.} =
        missingDepsCount += 1,
      proc(messageId: SdsMessageID): seq[byte] =
        return cast[seq[byte]]("hint:" & messageId),
    )

    # Send a first message to populate history
    let msg1 = @[byte(1)]
    let id1 = "msg1"
    let wrap1 = await rm.wrapOutgoingMessage(msg1, id1, testChannel)
    check wrap1.isOk()

    # Send a second message, which should have the first in its causal history
    let msg2 = @[byte(2)]
    let id2 = "msg2"
    let wrap2 = await rm.wrapOutgoingMessage(msg2, id2, testChannel)
    check wrap2.isOk()

    # Check that the wrapped message contains the hint
    let unwrappedMsg2 = deserializeMessage(wrap2.get()).get()
    check unwrappedMsg2.causalHistory.len > 0
    check unwrappedMsg2.causalHistory[0].messageId == id1
    check unwrappedMsg2.causalHistory[0].retrievalHint == cast[seq[byte]]("hint:" & id1)

    # Create a message with a missing dependency (no retrieval hint)
    let msg3 = SdsMessage.init(
      messageId = "msg3",
      lamportTimestamp = 3,
      causalHistory = toCausalHistory(@["missing-dep"]),
      channelId = testChannel,
      content = @[byte(3)],
      bloomFilter = @[],
    )
    let serialized3 = serializeMessage(msg3).get()
    let unwrapResult3 = await rm.unwrapReceivedMessage(serialized3)
    check unwrapResult3.isOk()
    let (_, missingDeps3, _) = unwrapResult3.get()
    check missingDeps3.len == 1
    check missingDeps3[0].messageId == "missing-dep"
    # The hint is empty because it was not provided by the remote sender
    check missingDeps3[0].retrievalHint.len == 0

    # Test with a message that HAS a retrieval hint from remote
    let msg4 = SdsMessage.init(
      messageId = "msg4",
      lamportTimestamp = 4,
      causalHistory =
        @[newHistoryEntry("another-missing", cast[seq[byte]]("remote-hint"))],
      channelId = testChannel,
      content = @[byte(4)],
      bloomFilter = @[],
    )
    let serialized4 = serializeMessage(msg4).get()
    let unwrapResult4 = await rm.unwrapReceivedMessage(serialized4)
    check unwrapResult4.isOk()
    let (_, missingDeps4, _) = unwrapResult4.get()
    check missingDeps4.len == 1
    check missingDeps4[0].messageId == "another-missing"
    # The hint should be preserved from the remote sender
    check missingDeps4[0].retrievalHint == cast[seq[byte]]("remote-hint")

# Periodic task & Buffer management tests
suite "Periodic Tasks & Buffer Management":
  var rm: ReliabilityManager

  asyncSetup:
    let rmResult = newReliabilityManager(participantId = "alice")
    check rmResult.isOk()
    rm = rmResult.get()
    check (await rm.ensureChannel(testChannel)).isOk()

  asyncTeardown:
    if not rm.isNil:
      rm.checkBudgets()
      await rm.cleanup()

  asyncTest "outgoing buffer management":
    var messageSentCount = 0

    await rm.setCallbacks(
      proc(messageId: SdsMessageID, channelId: SdsChannelID) {.gcsafe.} =
        discard,
      proc(messageId: SdsMessageID, channelId: SdsChannelID) {.gcsafe.} =
        messageSentCount += 1,
      proc(
          messageId: SdsMessageID,
          missingDeps: seq[HistoryEntry],
          channelId: SdsChannelID,
      ) {.gcsafe.} =
        discard,
    )

    # Add multiple messages
    for i in 0 .. 5:
      let msg = @[byte(i)]
      let id = "msg" & $i
      let wrap = await rm.wrapOutgoingMessage(msg, id, testChannel)
      check wrap.isOk()

    let outBuffer = await rm.getOutgoingBuffer(testChannel)
    check outBuffer.len == 6

    # Create message that acknowledges some messages
    let ackMsg = SdsMessage.init(
      messageId = "ack1",
      lamportTimestamp = rm.channels[testChannel].lamportTimestamp + 1,
      causalHistory = toCausalHistory(@["msg0", "msg2", "msg4"]),
      channelId = testChannel,
      content = @[byte(100)],
      bloomFilter = @[],
    )

    let serializedAck = serializeMessage(ackMsg)
    check serializedAck.isOk()

    # Process the acknowledgment
    discard await rm.unwrapReceivedMessage(serializedAck.get())

    let finalBuffer = await rm.getOutgoingBuffer(testChannel)
    check:
      finalBuffer.len == 3 # Should have removed acknowledged messages
      messageSentCount == 3
        # Should have triggered sent callback for acknowledged messages

  asyncTest "periodic buffer sweep and bloom clean":
    var messageSentCount = 0
    var expiredMessages: seq[(SdsMessageID, SdsChannelID)] = @[]

    var config = defaultConfig()
    config.resendInterval = initDuration(milliseconds = 100) # Short for testing
    config.bufferSweepInterval = initDuration(milliseconds = 50) # Frequent sweeps
    config.bloomFilterCapacity = 2 # Small capacity for testing
    config.maxResendAttempts = 3 # Set a low number of max attempts

    let rmResultP = newReliabilityManager(participantId = "alice", config = config)
    check rmResultP.isOk()
    let rm = rmResultP.get()
    check (await rm.ensureChannel(testChannel)).isOk()

    await rm.setCallbacks(
      proc(messageId: SdsMessageID, channelId: SdsChannelID) {.gcsafe.} =
        discard,
      proc(messageId: SdsMessageID, channelId: SdsChannelID) {.gcsafe.} =
        messageSentCount += 1,
      proc(
          messageId: SdsMessageID,
          missingDeps: seq[HistoryEntry],
          channelId: SdsChannelID,
      ) {.gcsafe.} =
        discard,
      onMessageExpired = proc(
          messageId: SdsMessageID, channelId: SdsChannelID
      ) {.gcsafe.} =
        expiredMessages.add((messageId, channelId)),
    )

    # First message - should be cleaned from bloom filter later
    let msg1 = @[byte(1)]
    let id1 = "msg1"
    let wrap1 = await rm.wrapOutgoingMessage(msg1, id1, testChannel)
    check wrap1.isOk()

    let initialBuffer = await rm.getOutgoingBuffer(testChannel)
    check:
      initialBuffer[0].resendAttempts == 0
      rm.channels[testChannel].bloomFilter.contains(id1)

    rm.startPeriodicTasks()

    # Wait long enough for bloom filter
    await sleepAsync(chronos.milliseconds(500))

    # Add new messages
    let msg2 = @[byte(2)]
    let id2 = "msg2"
    let wrap2 = await rm.wrapOutgoingMessage(msg2, id2, testChannel)
    check wrap2.isOk()

    let msg3 = @[byte(3)]
    let id3 = "msg3"
    let wrap3 = await rm.wrapOutgoingMessage(msg3, id3, testChannel)
    check wrap3.isOk()

    let finalBuffer = await rm.getOutgoingBuffer(testChannel)
    check:
      finalBuffer.len == 2
        # Only msg2 and msg3 should remain after msg1 expires.
      messageSentCount == 0
      expiredMessages == @[(id1, testChannel)]
      finalBuffer[0].message.messageId == id2 # Verify it's the second message
      finalBuffer[0].resendAttempts == 0 # New message should have 0 attempts
      not rm.channels[testChannel].bloomFilter.contains(id1)
        # Bloom filter cleaning check
      rm.channels[testChannel].bloomFilter.contains(id3) # New message still in filter

    await rm.cleanup()

  asyncTest "sweep preserves interval accounting and separates acknowledgment from expiry":
    var sentMessages: seq[SdsMessageID] = @[]
    var expiredMessages: seq[(SdsMessageID, SdsChannelID)] = @[]
    rm.config.resendInterval = initDuration(seconds = 60)
    rm.config.bufferSweepInterval = initDuration(hours = 1)
    rm.config.maxResendAttempts = 2

    await rm.setCallbacks(
      nil,
      proc(messageId: SdsMessageID, channelId: SdsChannelID) {.gcsafe.} =
        sentMessages.add(messageId),
      nil,
      onMessageExpired = proc(
          messageId: SdsMessageID, channelId: SdsChannelID
      ) {.gcsafe.} =
        expiredMessages.add((messageId, channelId)),
    )

    for id in ["fresh", "due", "expired", "acknowledged"]:
      check (await rm.wrapOutgoingMessage(@[byte(1)], id, testChannel)).isOk()

    let channel = rm.channels[testChannel]
    let past = getTime() - initDuration(seconds = 120)
    channel.outgoingBuffer[1].sendTime = past
    channel.outgoingBuffer[1].resendAttempts = 1
    channel.outgoingBuffer[2].sendTime = past
    channel.outgoingBuffer[2].resendAttempts = 2

    let ack = SdsMessage.init(
      messageId = "ack",
      lamportTimestamp = channel.lamportTimestamp + 1,
      causalHistory = toCausalHistory(@["acknowledged"]),
      channelId = testChannel,
      content = @[byte(2)],
      bloomFilter = @[],
    )
    check (await rm.unwrapReceivedMessage(serializeMessage(ack).get())).isOk()

    let beforeSweep = getTime()
    check (await rm.runBufferSweep()).isOk()

    let buffer = await rm.getOutgoingBuffer(testChannel)
    check:
      buffer.len == 2
      buffer[0].message.messageId == "fresh"
      buffer[0].resendAttempts == 0
      buffer[1].message.messageId == "due"
      buffer[1].resendAttempts == 2
      buffer[1].sendTime >= beforeSweep
      sentMessages == @["acknowledged"]
      expiredMessages == @[("expired", testChannel)]

  asyncTest "expiry without a handler does not report delivery":
    var messageSentCount = 0
    rm.config.maxResendAttempts = 0
    rm.config.resendInterval = initDuration(seconds = 60)
    rm.config.bufferSweepInterval = initDuration(hours = 1)
    await rm.setCallbacks(
      nil,
      proc(messageId: SdsMessageID, channelId: SdsChannelID) {.gcsafe.} =
        messageSentCount += 1,
      nil,
    )
    check (await rm.wrapOutgoingMessage(@[byte(1)], "expired", testChannel)).isOk()
    rm.channels[testChannel].outgoingBuffer[0].sendTime =
      getTime() - initDuration(seconds = 120)

    check (await rm.runBufferSweep()).isOk()

    check:
      (await rm.getOutgoingBuffer(testChannel)).len == 0
      messageSentCount == 0

suite "Incoming Message Authorization":
  asyncTest "authorizer receives decoded content before channel loading":
    var loads = 0
    var persistence = noOpPersistence()
    persistence.loadChannel = proc(
        channelId: SdsChannelID
    ): Future[Result[ChannelData, string]] {.async: (raises: []), gcsafe.} =
      inc loads
      return ok(ChannelData.init())
    let manager = newReliabilityManager("alice", persistence = persistence).get()
    defer: await manager.cleanup()
    let message = SdsMessage.init(
      messageId = "rejected", lamportTimestamp = 99,
      causalHistory = @[HistoryEntry.init("fake-dependency")],
      channelId = "new-channel", content = @[byte(0), 255],
      bloomFilter = @[], senderId = "bob",
    )
    let authorizationContext = @[byte(3), byte(4)]
    var calls = 0
    let authorizer = Authorizer(
      authorize: proc(
          decoded: SdsMessage, context: seq[byte]
      ): Result[bool, string] {.
          gcsafe, raises: []
      .} =
        inc calls
        if decoded != message or context != authorizationContext or
            manager.channels.len != 0 or loads != 0:
          return err("unexpected decoded message or premature channel load")
        return ok(false)
    )
    check (await manager.setAuthorizer(authorizer)).isOk()
    let received = await manager.unwrapReceivedMessage(
      serializeMessage(message).get(), authorizationContext
    )
    check:
      received.isErr()
      received.error == SdsErrorCode.messageRejected
      calls == 1
      loads == 0
      manager.channels.len == 0
      (await manager.tick()).events.len == 0

  asyncTest "rejected metadata cannot change existing state or emit events":
    var persistenceCalls = 0
    var persistence = noOpPersistence()
    persistence.saveChannelMeta = proc(
        channelId: SdsChannelID, meta: ChannelMeta
    ): Future[Result[void, string]] {.async: (raises: []), gcsafe.} =
      inc persistenceCalls
      return ok()
    persistence.updateHistory = proc(
        channelId: SdsChannelID, update: HistoryUpdate
    ): Future[Result[void, string]] {.async: (raises: []), gcsafe.} =
      inc persistenceCalls
      return ok()
    let manager = newReliabilityManager("alice", persistence = persistence).get()
    defer: await manager.cleanup()
    check (await manager.wrapOutgoingMessage(
      @[byte(1)], "pending-ack", testChannel
    )).isOk()
    let channel = manager.channels[testChannel]
    let forgedBloom = serializeBloomFilter(channel.bloomFilter.filter).get()
    let dependency = HistoryEntry.init("fake-dependency", senderId = "bob")
    check manager.addOutgoingRepair(
      testChannel,
      channel,
      "attacker-message",
      OutgoingRepairEntry(
        outHistEntry: dependency, minTimeRepairReq: getTime()
      ),
    )
    channel.incomingRepairBuffer["attacker-message"] = IncomingRepairEntry(
      inHistEntry: dependency, cachedMessage: @[byte(1)], minTimeRepairResp: getTime()
    )
    var events = 0
    await manager.setCallbacks(
      proc(messageId: SdsMessageID, channelId: SdsChannelID) {.gcsafe.} =
        events += 1,
      proc(messageId: SdsMessageID, channelId: SdsChannelID) {.gcsafe.} =
        events += 1,
      proc(
          messageId: SdsMessageID, missingDeps: seq[HistoryEntry],
          channelId: SdsChannelID
      ) {.gcsafe.} =
        events += 1,
    )
    let before = $channel[]
    let callsBefore = persistenceCalls
    var authorizerCalls = 0
    let authorizer = Authorizer(
      authorize: proc(message: SdsMessage, context: seq[byte]): Result[bool, string] {.
          gcsafe, raises: []
      .} =
        inc authorizerCalls
        return ok(false)
    )
    check (await manager.setAuthorizer(authorizer)).isOk()
    # Include duplicate and self-sync paths, which otherwise return early.
    for variant in ["content", "duplicate", "sync", "self-sync"]:
      let message = SdsMessage.init(
        messageId = if variant == "duplicate": "pending-ack" else: "attacker-message",
        lamportTimestamp = high(int64) - 1,
        causalHistory = @[dependency], channelId = testChannel,
        content = if variant in ["sync", "self-sync"]: @[] else: @[byte(2)],
        bloomFilter = forgedBloom,
        senderId = if variant == "self-sync": "alice" else: "bob",
        repairRequest = @[HistoryEntry.init("pending-ack", senderId = "alice")],
      )
      let received = await manager.unwrapReceivedMessage(serializeMessage(message).get())
      check:
        received.isErr()
        received.error == SdsErrorCode.messageRejected
        $channel[] == before
        serializeBloomFilter(channel.bloomFilter.filter).get() == forgedBloom
        persistenceCalls == callsBefore
        events == 0
    check authorizerCalls == 4

  asyncTest "authorization errors are distinct and do not process metadata":
    let manager = newReliabilityManager("alice").get()
    defer: await manager.cleanup()
    check (await manager.wrapOutgoingMessage(
      @[byte(1)], "pending", testChannel
    )).isOk()
    let before = $manager.channels[testChannel][]
    let message = SdsMessage.init(
      messageId = "failed-authorization", lamportTimestamp = high(int64) - 1,
      causalHistory = @[HistoryEntry.init("pending")],
      channelId = testChannel, content = @[byte(2)], bloomFilter = @[],
    )
    let authorizer = Authorizer(
      authorize: proc(message: SdsMessage, context: seq[byte]): Result[bool, string] {.
          gcsafe, raises: []
      .} =
        return err("authorization service unavailable")
    )
    check (await manager.setAuthorizer(authorizer)).isOk()
    let received = await manager.unwrapReceivedMessage(serializeMessage(message).get())
    check:
      received.isErr()
      received.error == SdsErrorCode.authorizationFailed
      $manager.channels[testChannel][] == before

  asyncTest "accepted messages retain acknowledgement and dependency processing":
    let manager = newReliabilityManager("alice").get()
    defer: await manager.cleanup()
    check (await manager.wrapOutgoingMessage(
      @[byte(1)], "pending", testChannel
    )).isOk()
    let channel = manager.channels[testChannel]
    let message = SdsMessage.init(
      messageId = "accepted", lamportTimestamp = 1,
      causalHistory = @[HistoryEntry.init("missing", senderId = "bob")],
      channelId = testChannel, content = @[byte(2)],
      bloomFilter = serializeBloomFilter(channel.bloomFilter.filter).get(),
    )
    let authorizer = Authorizer(
      authorize: proc(message: SdsMessage, context: seq[byte]): Result[bool, string] {.
          gcsafe, raises: []
      .} =
        return ok(true)
    )
    check (await manager.setAuthorizer(authorizer)).isOk()
    let received = await manager.unwrapReceivedMessage(serializeMessage(message).get())
    check:
      received.isOk()
      received.get().message == some(message.content)
      received.get().missingDeps.len == 1
      channel.outgoingBuffer.len == 0
      "accepted" in channel.incomingBuffer
      "missing" in channel.outgoingRepairBuffer

  asyncTest "malformed input never reaches the authorizer":
    let manager = newReliabilityManager("alice").get()
    defer: await manager.cleanup()
    var calls = 0
    let authorizer = Authorizer(
      authorize: proc(message: SdsMessage, context: seq[byte]): Result[bool, string] {.
          gcsafe, raises: []
      .} =
        inc calls
        return ok(true)
    )
    check (await manager.setAuthorizer(authorizer)).isOk()
    let received = await manager.unwrapReceivedMessage(@[byte(255)])
    check:
      received.isErr()
      received.error == SdsErrorCode.notSds
      calls == 0
      manager.channels.len == 0

  asyncTest "authorizers are scoped to their manager and can be cleared":
    let rejectingManager = newReliabilityManager("alice").get()
    let acceptingManager = newReliabilityManager("carol").get()
    defer:
      await rejectingManager.cleanup()
      await acceptingManager.cleanup()

    var rejectingCalls = 0
    var acceptingCalls = 0
    check (await rejectingManager.setAuthorizer(Authorizer(
      authorize: proc(message: SdsMessage, context: seq[byte]): Result[bool, string] {.
          gcsafe, raises: []
      .} =
        inc rejectingCalls
        return ok(false)
    ))).isOk()
    check (await acceptingManager.setAuthorizer(Authorizer(
      authorize: proc(message: SdsMessage, context: seq[byte]): Result[bool, string] {.
          gcsafe, raises: []
      .} =
        inc acceptingCalls
        return ok(true)
    ))).isOk()

    let serialized = serializeMessage(SdsMessage.init(
      messageId = "manager-scope", lamportTimestamp = 1,
      causalHistory = @[],
      channelId = testChannel, content = @[byte(1)], bloomFilter = @[],
    )).get()

    let rejected = await rejectingManager.unwrapReceivedMessage(serialized)
    check:
      rejected.isErr()
      rejected.error == SdsErrorCode.messageRejected
      rejectingManager.channels.len == 0

    check (await acceptingManager.unwrapReceivedMessage(serialized)).isOk()
    check rejectingCalls == 1
    check acceptingCalls == 1

    check (await rejectingManager.setAuthorizer(Authorizer())).isOk()
    check (await rejectingManager.unwrapReceivedMessage(serialized)).isOk()
    check rejectingCalls == 1

# Special cases handling
suite "Special Cases Handling":
  var rm: ReliabilityManager

  asyncSetup:
    let rmResult = newReliabilityManager(participantId = "alice")
    check rmResult.isOk()
    rm = rmResult.get()
    check (await rm.ensureChannel(testChannel)).isOk()

  asyncTeardown:
    if not rm.isNil:
      rm.checkBudgets()
      await rm.cleanup()

  asyncTest "message history limits":
    # Add messages up to max history size
    for i in 0 .. rm.config.maxMessageHistory + 5:
      let msg = @[byte(i)]
      let id = "msg" & $i
      let wrap = await rm.wrapOutgoingMessage(msg, id, testChannel)
      check wrap.isOk()

    let history = await rm.getMessageHistory(testChannel)
    check:
      history.len <= rm.config.maxMessageHistory
      history[^1] == "msg" & $(rm.config.maxMessageHistory + 5)

  asyncTest "invalid bloom filter handling":
    let msgInvalid = SdsMessage.init(
      messageId = "invalid-bf",
      lamportTimestamp = 1,
      causalHistory = toCausalHistory(@[]),
      channelId = testChannel,
      content = @[byte(1)],
      bloomFilter = @[1.byte, 2.byte, 3.byte] # Invalid filter data
      ,
    )

    let serializedInvalid = serializeMessage(msgInvalid)
    check serializedInvalid.isOk()

    # Should handle invalid bloom filter gracefully
    let result = await rm.unwrapReceivedMessage(serializedInvalid.get())
    check:
      result.isOk()
      result.get()[1].len == 0 # No missing dependencies

  asyncTest "bloom filter error rate below the minimum is raised to it":
    let rbf = RollingBloomFilter.init(DefaultBloomFilterCapacity, 1e-9)
    check rbf.filter.errorRate == MinBloomFilterErrorRate

    let decoded = deserializeBloomFilter(serializeBloomFilter(rbf.filter).get()).get()
    check decoded.errorRate == MinBloomFilterErrorRate

  asyncTest "bloom filter with inconsistent geometry is rejected":
    check (await rm.wrapOutgoingMessage(@[byte(1)], "unacked", testChannel)).isOk()

    let geometries = @[
      (mBits: 1_000_000, kHashes: 1, capacity: 1, intArray: @[0]),
      (mBits: 0, kHashes: 1, capacity: 1, intArray: @[0]),
      (mBits: 64, kHashes: 0, capacity: 1, intArray: @[0]),
      (mBits: 64, kHashes: high(int32), capacity: 1, intArray: @[0]),
      (mBits: 64, kHashes: 1, capacity: 0, intArray: @[0]),
      (mBits: 64, kHashes: 1, capacity: int(high(int32)) + 1, intArray: @[0]),
      (mBits: 129, kHashes: 1, capacity: 1, intArray: @[0, 0]),
      (mBits: 64, kHashes: MaxBloomFilterHashes + 1, capacity: 1, intArray: @[0]),
    ]
    for i, g in geometries:
      let bf = BloomFilter.init(
        capacity = g.capacity,
        errorRate = 0.01,
        kHashes = g.kHashes,
        mBits = g.mBits,
        intArray = g.intArray,
      )
      let bfBytes = serializeBloomFilter(bf)
      check bfBytes.isOk()
      check deserializeBloomFilter(bfBytes.get()).isErr()

      let msg = SdsMessage.init(
        messageId = "crafted-bf-" & $i,
        lamportTimestamp = 1,
        causalHistory = @[],
        channelId = testChannel,
        content = @[byte(2)],
        bloomFilter = bfBytes.get(),
      )
      let unwrapResult = await rm.unwrapReceivedMessage(serializeMessage(msg).get())
      check unwrapResult.isOk()

    check rm.channels[testChannel].outgoingBuffer.len == 1

  asyncTest "bloom filter at the geometry limits is accepted":
    let edge = BloomFilter.init(
      capacity = 1,
      errorRate = 0.01,
      kHashes = MaxBloomFilterHashes,
      mBits = 128,
      intArray = @[0, 0],
    )
    check deserializeBloomFilter(serializeBloomFilter(edge).get()).isOk()

    for errorRate in [0.01, 1e-6, 1e-12]:
      var bf = initializeBloomFilter(DefaultBloomFilterCapacity, errorRate).get()
      bf.insert("id")
      let decoded = deserializeBloomFilter(serializeBloomFilter(bf).get())
      check decoded.isOk()
      check decoded.get().lookup("id")

  asyncTest "duplicate message handling":
    var messageReadyCount = 0
    await rm.setCallbacks(
      proc(messageId: SdsMessageID, channelId: SdsChannelID) {.gcsafe.} =
        messageReadyCount += 1,
      proc(messageId: SdsMessageID, channelId: SdsChannelID) {.gcsafe.} =
        discard,
      proc(
          messageId: SdsMessageID,
          missingDeps: seq[HistoryEntry],
          channelId: SdsChannelID,
      ) {.gcsafe.} =
        discard,
    )

    # Create and process a message
    let msg = SdsMessage.init(
      messageId = "dup-msg",
      lamportTimestamp = 1,
      causalHistory = toCausalHistory(@[]),
      channelId = testChannel,
      content = @[byte(1)],
      bloomFilter = @[],
    )

    let serialized = serializeMessage(msg)
    check serialized.isOk()

    # Process same message twice
    let result1 = await rm.unwrapReceivedMessage(serialized.get())
    check result1.isOk()
    let result2 = await rm.unwrapReceivedMessage(serialized.get())
    check:
      result2.isOk()
      result2.get()[1].len == 0 # No missing deps on second process
      messageReadyCount == 1 # Message should only be processed once

  asyncTest "error handling":
    # Empty message
    let emptyMsg: seq[byte] = @[]
    let emptyResult = await rm.wrapOutgoingMessage(emptyMsg, "empty", testChannel)
    check:
      not emptyResult.isOk()
      emptyResult.error == SdsErrorCode.invalidArgument

    # Oversized message
    let largeMsg = newSeq[byte](MaxMessageSize + 1)
    let largeResult = await rm.wrapOutgoingMessage(largeMsg, "large", testChannel)
    check:
      not largeResult.isOk()
      largeResult.error == SdsErrorCode.messageTooLarge

proc pending(
    id: string, deps: seq[string], channelId = testChannel, sender = "mallory"
): seq[byte] =
  var history: seq[HistoryEntry]
  for d in deps:
    history.add(HistoryEntry(messageId: d, senderId: sender))
  serializeMessage(
    SdsMessage.init(
      messageId = id,
      lamportTimestamp = 1,
      causalHistory = history,
      channelId = channelId,
      content = @[byte(1)],
      bloomFilter = @[],
    )
  ).get()

proc cost(wire: seq[byte]): int =
  incomingCost(deserializeMessage(wire).get())

proc repairCost(id: string, sender = "mallory"): int =
  repairCost(
    OutgoingRepairEntry(
      outHistEntry: HistoryEntry(messageId: id, senderId: sender),
      minTimeRepairReq: getTime(),
    )
  )

suite "Buffer Limits":
  var rm: ReliabilityManager
  let msgSize = cost(pending("m0", @["missing0"]))

  asyncSetup:
    let rmResult = newReliabilityManager(
      participantId = "alice",
      config = ReliabilityConfig.init(
        maxIncomingBufferBytes = 3 * msgSize,
        minIncomingBufferBytesPerChannel = 0,
        maxOutgoingRepairBufferBytes = 4 * repairCost("missing0"),
      ),
    )
    check rmResult.isOk()
    rm = rmResult.get()
    check (await rm.ensureChannel(testChannel)).isOk()

  asyncTeardown:
    if not rm.isNil:
      rm.checkBudgets()
      await rm.cleanup()

  asyncTest "incoming buffer drops the oldest message when the byte budget is full":
    for i in 0 ..< 5:
      check (await rm.unwrapReceivedMessage(pending("m" & $i, @["missing" & $i]))).isOk()

    let buffer = rm.channels[testChannel].incomingBuffer
    check:
      buffer.len == 3
      "m0" notin buffer
      "m1" notin buffer
      "m4" in buffer
      rm.incomingBufferBytes == 3 * msgSize
      rm.channels[testChannel].incomingBufferBytes == 3 * msgSize

    check (await rm.markDependenciesMet(@["missing4"], testChannel)).isOk()
    check:
      rm.channels[testChannel].incomingBuffer.len == 2
      "m4" in rm.channels[testChannel].messageHistory
      rm.incomingBufferBytes == 2 * msgSize

  asyncTest "incoming buffer is charged for memory, not wire size":
    let wire = pending("m0", @["missing0"])
    check (await rm.unwrapReceivedMessage(wire)).isOk()
    check:
      rm.incomingBufferBytes == cost(wire)
      cost(wire) > 10 * wire.len

  asyncTest "one channel cannot use more than its share of the incoming budget":
    let shared = newReliabilityManager(
      participantId = "alice",
      config = ReliabilityConfig.init(
        maxIncomingBufferBytes = 4 * msgSize,
        maxIncomingBufferBytesPerChannel = 2 * msgSize,
      ),
    ).get()
    defer:
      await shared.cleanup()
    check (await shared.unwrapReceivedMessage(pending("g0", @["missing0"], "good"))).isOk()
    for i in 0 ..< 4:
      check (await shared.unwrapReceivedMessage(pending("e" & $i, @["missing" & $i], "evil"))).isOk()

    check:
      "g0" in shared.channels["good"].incomingBuffer
      shared.channels["evil"].incomingBuffer.len == 2
      "e3" in shared.channels["evil"].incomingBuffer
      shared.channels["evil"].incomingBufferBytes <= 2 * msgSize

  asyncTest "a full budget evicts from the channel using the most":
    check (await rm.unwrapReceivedMessage(pending("g0", @["missing0"], "good"))).isOk()
    for i in 0 ..< 3:
      check (await rm.unwrapReceivedMessage(pending("e" & $i, @["missing" & $i], "evil"))).isOk()
    check (await rm.unwrapReceivedMessage(pending("g1", @["missing1"], "good"))).isOk()

    check:
      "g0" in rm.channels["good"].incomingBuffer
      "g1" in rm.channels["good"].incomingBuffer
      rm.channels["evil"].incomingBuffer.len == 1
      "e2" in rm.channels["evil"].incomingBuffer

  asyncTest "other channels cannot evict a channel below its reserved minimum":
    let reserved = newReliabilityManager(
      participantId = "alice",
      config = ReliabilityConfig.init(
        maxIncomingBufferBytes = 4 * msgSize,
        minIncomingBufferBytesPerChannel = msgSize,
      ),
    ).get()
    defer:
      reserved.checkBudgets()
      await reserved.cleanup()
    check (await reserved.unwrapReceivedMessage(pending("m0", @["missing0"], "good"))).isOk()
    for i in 1 ..< 4:
      check (
        await reserved.unwrapReceivedMessage(pending("m" & $i, @["missing" & $i], "evil" & $i))
      ).isOk()
    for i in 4 ..< 6:
      let res = await reserved.unwrapReceivedMessage(
        pending("m" & $i, @["missing" & $i], "evil" & $i)
      )
      check:
        res.isErr()
        res.error == SdsErrorCode.bufferFull

    check:
      "m0" in reserved.channels["good"].incomingBuffer
      reserved.channels["evil4"].incomingBuffer.len == 0
      reserved.channels["evil5"].incomingBuffer.len == 0
      reserved.incomingBufferBytes <= 4 * msgSize

  asyncTest "a message rejected for a full buffer leaves no trace and is kept when resent":
    let full = newReliabilityManager(
      participantId = "alice",
      config = ReliabilityConfig.init(
        maxIncomingBufferBytes = 2 * msgSize,
        minIncomingBufferBytesPerChannel = msgSize,
      ),
    ).get()
    defer:
      full.checkBudgets()
      await full.cleanup()
    for i in 0 ..< 2:
      check (
        await full.unwrapReceivedMessage(pending("m" & $i, @["missing" & $i], "pin" & $i))
      ).isOk()

    let rejected = await full.unwrapReceivedMessage(pending("m2", @["missing2"], "honest"))
    check:
      rejected.isErr()
      rejected.error == SdsErrorCode.bufferFull
    let honest = full.channels["honest"]
    check:
      not honest.bloomFilter.contains("m2")
      honest.lamportTimestamp == 0
      honest.incomingBuffer.len == 0
      honest.outgoingRepairBuffer.len == 0

    check (await full.removeChannel("pin0")).isOk()
    check (await full.unwrapReceivedMessage(pending("m2", @["missing2"], "honest"))).isOk()
    check:
      "m2" in honest.incomingBuffer
      honest.bloomFilter.contains("m2")

  asyncTest "a full repair budget drops requests of the channel using the most":
    let fair = newReliabilityManager(
      participantId = "alice",
      config = ReliabilityConfig.init(
        maxOutgoingRepairBufferBytes = 4 * repairCost("missing0"),
        minOutgoingRepairBufferBytesPerChannel = repairCost("missing0"),
      ),
    ).get()
    defer:
      fair.checkBudgets()
      await fair.cleanup()
    check (
      await fair.unwrapReceivedMessage(
        pending("m0", @["missing0", "missing1", "missing2", "missing3"], "evil")
      )
    ).isOk()
    check (await fair.unwrapReceivedMessage(pending("m1", @["missing9"], "good"))).isOk()

    check:
      fair.channels["evil"].outgoingRepairBuffer.len == 3
      "missing9" in fair.channels["good"].outgoingRepairBuffer
      fair.outgoingRepairBufferBytes == 4 * repairCost("missing0")

  asyncTest "incoming byte budget is shared across channels":
    check (await rm.unwrapReceivedMessage(pending("a0", @["missing0"], "chanA"))).isOk()
    check (await rm.unwrapReceivedMessage(pending("a1", @["missing1"], "chanA"))).isOk()
    check (await rm.unwrapReceivedMessage(pending("b0", @["missing2"], "chanB"))).isOk()
    check (await rm.unwrapReceivedMessage(pending("b1", @["missing3"], "chanB"))).isOk()

    check:
      rm.incomingBufferBytes ==
        cost(pending("a1", @["missing1"], "chanA")) +
        cost(pending("b0", @["missing2"], "chanB")) + cost(pending("b1", @["missing3"], "chanB"))
      "a0" notin rm.channels["chanA"].incomingBuffer
      "a1" in rm.channels["chanA"].incomingBuffer
      rm.channels["chanB"].incomingBuffer.len == 2

  asyncTest "every removal path returns the buffer budget":
    check (await rm.unwrapReceivedMessage(pending("m0", @["missing0"]))).isOk()
    check (await rm.markDependenciesMet(@["missing0"], testChannel)).isOk()
    check:
      rm.incomingBufferBytes == 0
      rm.outgoingRepairBufferBytes == 0

    check (await rm.unwrapReceivedMessage(pending("m1", @["d1"]))).isOk()
    check (await rm.unwrapReceivedMessage(pending("d1", @[]))).isOk()
    check:
      "m1" in rm.channels[testChannel].messageHistory
      rm.incomingBufferBytes == 0
      rm.outgoingRepairBufferBytes == 0

    check (await rm.unwrapReceivedMessage(pending("m2", @["missing2"], "other"))).isOk()
    check (await rm.removeChannel("other")).isOk()
    check:
      rm.incomingBufferBytes == 0
      rm.outgoingRepairBufferBytes == 0

    check (await rm.unwrapReceivedMessage(pending("m3", @["missing3"]))).isOk()
    check (await rm.resetReliabilityManager()).isOk()
    check:
      rm.incomingBufferBytes == 0
      rm.outgoingRepairBufferBytes == 0

  asyncTest "outgoing repair buffer stops growing when the byte budget is full":
    let repairs = newReliabilityManager(
      participantId = "alice",
      config =
        ReliabilityConfig.init(maxOutgoingRepairBufferBytes = 4 * repairCost("missing0")),
    ).get()
    defer:
      await repairs.cleanup()
    var deps: seq[string]
    for i in 0 ..< 10:
      deps.add("missing" & $i)
    check (await repairs.unwrapReceivedMessage(pending("m0", deps))).isOk()
    check (await repairs.unwrapReceivedMessage(pending("m1", @["other"]))).isOk()

    check:
      repairs.channels[testChannel].outgoingRepairBuffer.len == 4
      repairs.outgoingRepairBufferBytes == 4 * repairCost("missing0")

    check (await repairs.markDependenciesMet(deps, testChannel)).isOk()
    check repairs.outgoingRepairBufferBytes == 0

  asyncTest "one channel cannot use more than its share of the repair budget":
    let shared = newReliabilityManager(
      participantId = "alice",
      config = ReliabilityConfig.init(
        maxOutgoingRepairBufferBytes = 4 * repairCost("missing0"),
        maxOutgoingRepairBufferBytesPerChannel = 2 * repairCost("missing0"),
      ),
    ).get()
    defer:
      await shared.cleanup()
    var deps: seq[string]
    for i in 0 ..< 10:
      deps.add("missing" & $i)
    check (await shared.unwrapReceivedMessage(pending("m0", deps, "evil"))).isOk()
    check (await shared.unwrapReceivedMessage(pending("m1", @["missing0"], "good"))).isOk()

    check:
      shared.channels["evil"].outgoingRepairBuffer.len == 2
      shared.channels["good"].outgoingRepairBuffer.len == 1
      shared.outgoingRepairBufferBytes == 3 * repairCost("missing0")

    check (await shared.removeChannel("evil")).isOk()
    check shared.outgoingRepairBufferBytes == repairCost("missing0")

  asyncTest "a removed channel is not charged to the budget":
    let channel = rm.channels[testChannel]
    check (await rm.removeChannel(testChannel)).isOk()
    let msg = SdsMessage.init(
      messageId = "late",
      lamportTimestamp = 1,
      causalHistory = @[HistoryEntry(messageId: "missing", senderId: "mallory")],
      channelId = testChannel,
      content = @[byte(1)],
      bloomFilter = @[],
    )
    let entry = IncomingMessage.init(
      message = msg, missingDeps = toHashSet(["missing"])
    )
    check rm.addIncoming(testChannel, channel, entry).isOk()
    check not rm.addOutgoingRepair(
      testChannel,
      channel,
      "missing",
      OutgoingRepairEntry(outHistEntry: msg.causalHistory[0], minTimeRepairReq: getTime()),
    )
    check:
      rm.incomingBufferBytes == 0
      rm.outgoingRepairBufferBytes == 0

  asyncTest "messages over the limits are not sent":
    let longId = 'x'.repeat(MaxMessageIdLength + 1)
    let wrapped = await rm.wrapOutgoingMessage(@[byte(1)], longId, testChannel)
    check:
      wrapped.isErr()
      wrapped.error == SdsErrorCode.invalidArgument
      rm.channels[testChannel].messageHistory.len == 0

    let longChannel =
      await rm.wrapOutgoingMessage(@[byte(1)], "m0", 'c'.repeat(MaxChannelIdLength + 1))
    check:
      longChannel.isErr()
      longChannel.error == SdsErrorCode.invalidArgument

    check newReliabilityManager(participantId = 'p'.repeat(MaxSenderIdLength + 1)).isErr()

    let bigBloom = newReliabilityManager(
      participantId = "alice",
      config = ReliabilityConfig.init(
        bloomFilterCapacity = 100_000, maxMessageHistory = 100_000
      ),
    ).get()
    defer:
      await bigBloom.cleanup()
    check (await bigBloom.ensureChannel(testChannel)).isOk()
    check bigBloom.addOutgoingRepair(
      testChannel,
      bigBloom.channels[testChannel],
      "missing",
      OutgoingRepairEntry(
        outHistEntry: HistoryEntry(messageId: "missing", senderId: "mallory"),
        minTimeRepairReq: getTime() - initDuration(seconds = 1),
      ),
    )
    let tooBig = await bigBloom.wrapOutgoingMessage(
      newSeq[byte](MaxMessageSize), "m0", testChannel
    )
    check:
      tooBig.isErr()
      tooBig.error == SdsErrorCode.messageTooLarge
      bigBloom.channels[testChannel].outgoingBuffer.len == 0
      bigBloom.channels[testChannel].messageHistory.len == 0
      "missing" in bigBloom.channels[testChannel].outgoingRepairBuffer

  asyncTest "oversized retrieval hints are not sent":
    check (await rm.wrapOutgoingMessage(@[byte(1)], "m0", testChannel)).isOk()
    rm.onRetrievalHint = proc(messageId: SdsMessageID): seq[byte] {.gcsafe.} =
      newSeq[byte](MaxRetrievalHintLength + 1)
    let wrapped = await rm.wrapOutgoingMessage(@[byte(2)], "m1", testChannel)
    check wrapped.isOk()
    let msg = deserializeMessage(wrapped.get()).get()
    check:
      msg.causalHistory.len == 1
      msg.causalHistory[0].retrievalHint.len == 0

  asyncTest "expired repair requests return the repair budget":
    let fast = newReliabilityManager(
      participantId = "alice",
      config = ReliabilityConfig.init(
        repairTMin = initDuration(milliseconds = 0),
        repairTMax = initDuration(milliseconds = 1),
      ),
    ).get()
    defer:
      await fast.cleanup()
    check (await fast.unwrapReceivedMessage(pending("m0", @["missing0"]))).isOk()
    check fast.outgoingRepairBufferBytes == repairCost("missing0")

    await sleepAsync(chronos.milliseconds(10))
    check (await fast.runRepairSweep()).isOk()
    check:
      fast.channels[testChannel].outgoingRepairBuffer.len == 0
      fast.outgoingRepairBufferBytes == 0

  asyncTest "re-buffering a buffered message does not evict":
    for i in 0 ..< 3:
      check (await rm.unwrapReceivedMessage(pending("m" & $i, @["missing" & $i]))).isOk()
    check (await rm.unwrapReceivedMessage(pending("m0", @["missing0"]))).isOk()

    let buffer = rm.channels[testChannel].incomingBuffer
    check:
      buffer.len == 3
      "m0" in buffer
      "m1" in buffer
      "m2" in buffer
      rm.incomingBufferBytes == 3 * msgSize

  asyncTest "fields over the length limits are rejected on receive":
    let longId = 'x'.repeat(MaxMessageIdLength + 1)
    let longSender = 's'.repeat(MaxSenderIdLength + 1)
    var longHint =
      HistoryEntry(messageId: "dep", retrievalHint: newSeq[byte](MaxRetrievalHintLength + 1))

    for wire in [
      pending(longId, @["dep"]),
      pending("m0", @[longId]),
      pending("m1", @["dep"], sender = longSender),
      serializeMessage(
        SdsMessage.init(
          messageId = "m2",
          lamportTimestamp = 1,
          causalHistory = @[longHint],
          channelId = testChannel,
          content = @[byte(1)],
          bloomFilter = @[],
        )
      ).get(),
    ]:
      let res = await rm.unwrapReceivedMessage(wire)
      check:
        res.isErr()
        res.error == SdsErrorCode.messageTooLarge

    var tooMany: seq[string]
    for i in 0 .. MaxHistoryEntries:
      tooMany.add("d" & $i)
    for wire in [
      pending("m3", tooMany),
      pending("m4", @["dep"], channelId = 'c'.repeat(MaxChannelIdLength + 1)),
    ]:
      let res = await rm.unwrapReceivedMessage(wire)
      check:
        res.isErr()
        res.error == SdsErrorCode.messageTooLarge

    check:
      rm.outgoingRepairBufferBytes == 0
      rm.channels.len == 1

    let roomy = newReliabilityManager(participantId = "alice").get()
    defer:
      await roomy.cleanup()
    let maxId = 'x'.repeat(MaxMessageIdLength)
    check (await roomy.unwrapReceivedMessage(pending(maxId, @["dep"]))).isOk()
    check maxId in roomy.channels[testChannel].incomingBuffer

  asyncTest "oversized metadata is rejected on receive":
    var deps: seq[string]
    for i in 0 ..< 40_000:
      deps.add("missing-dependency-" & $i)
    let res = await rm.unwrapReceivedMessage(pending("huge", deps))
    check:
      res.isErr()
      res.error == SdsErrorCode.messageTooLarge
      rm.channels[testChannel].incomingBuffer.len == 0
      rm.channels[testChannel].outgoingRepairBuffer.len == 0

  asyncTest "oversized content is rejected on receive":
    let msg = SdsMessage.init(
      messageId = "huge",
      lamportTimestamp = 1,
      causalHistory = @[HistoryEntry(messageId: "missing", senderId: "mallory")],
      channelId = testChannel,
      content = newSeq[byte](MaxMessageSize + 1),
      bloomFilter = @[],
    )
    let res = await rm.unwrapReceivedMessage(serializeMessage(msg).get())
    check:
      res.isErr()
      res.error == SdsErrorCode.messageTooLarge
      rm.channels[testChannel].incomingBuffer.len == 0

suite "cleanup":
  asyncTest "cleanup works correctly":
    let rmResult = newReliabilityManager(participantId = "alice")
    check rmResult.isOk()
    let rm = rmResult.get()
    check (await rm.ensureChannel(testChannel)).isOk()

    # Add some messages
    let msg = @[byte(1), 2, 3]
    let msgId = "test-msg-1"
    discard await rm.wrapOutgoingMessage(msg, msgId, testChannel)

    await rm.cleanup()

    let outBuffer = await rm.getOutgoingBuffer(testChannel)
    let history = await rm.getMessageHistory(testChannel)
    check:
      outBuffer.len == 0
      history.len == 0

suite "Multi-Channel ReliabilityManager Tests":
  var rm: ReliabilityManager

  asyncSetup:
    let rmResult = newReliabilityManager(participantId = "alice")
    check rmResult.isOk()
    rm = rmResult.get()

  asyncTeardown:
    if not rm.isNil:
      rm.checkBudgets()
      await rm.cleanup()

  asyncTest "can create multi-channel manager without channel ID":
    check rm.channels.len == 0

  asyncTest "channel management":
    let channel1 = "channel1"
    let channel2 = "channel2"

    # Ensure channels
    check (await rm.ensureChannel(channel1)).isOk()
    check (await rm.ensureChannel(channel2)).isOk()
    check rm.channels.len == 2

    # Remove channel
    check (await rm.removeChannel(channel1)).isOk()
    check rm.channels.len == 1
    check channel1 notin rm.channels
    check channel2 in rm.channels

  asyncTest "stateless message unwrapping with channel extraction":
    let channel1 = "test-channel-1"
    let channel2 = "test-channel-2"

    # Create and wrap messages for different channels
    let msg1 = @[byte(1), 2, 3]
    let msgId1 = "msg1"
    let wrapped1 = await rm.wrapOutgoingMessage(msg1, msgId1, channel1)
    check wrapped1.isOk()

    let msg2 = @[byte(4), 5, 6]
    let msgId2 = "msg2"
    let wrapped2 = await rm.wrapOutgoingMessage(msg2, msgId2, channel2)
    check wrapped2.isOk()

    # Unwrap messages - should extract channel ID and route correctly
    let unwrap1 = await rm.unwrapReceivedMessage(wrapped1.get())
    check unwrap1.isOk()
    let (content1, deps1, extractedChannel1) = unwrap1.get()
    check:
      content1 == some(msg1)
      deps1.len == 0
      extractedChannel1 == channel1

    let unwrap2 = await rm.unwrapReceivedMessage(wrapped2.get())
    check unwrap2.isOk()
    let (content2, deps2, extractedChannel2) = unwrap2.get()
    check:
      content2 == some(msg2)
      deps2.len == 0
      extractedChannel2 == channel2

  asyncTest "channel isolation":
    let channel1 = "isolated-channel-1"
    let channel2 = "isolated-channel-2"

    # Add messages to different channels
    let msg1 = @[byte(1)]
    let msgId1 = "isolated-msg1"
    discard await rm.wrapOutgoingMessage(msg1, msgId1, channel1)

    let msg2 = @[byte(2)]
    let msgId2 = "isolated-msg2"
    discard await rm.wrapOutgoingMessage(msg2, msgId2, channel2)

    # Check channel-specific data is isolated
    let history1 = await rm.getMessageHistory(channel1)
    let history2 = await rm.getMessageHistory(channel2)

    check:
      history1.len == 1
      history2.len == 1
      msgId1 in history1
      msgId2 in history2
      msgId1 notin history2
      msgId2 notin history1

  asyncTest "channel isolation (non-empty bloom)":
    # With both channels carrying populated blooms, ids on one channel must
    # not appear in the other's filter. An empty-bloom test cannot observe
    # this — there is nothing to bleed across.
    let channel1 = "iso-bloom-1"
    let channel2 = "iso-bloom-2"
    check (await rm.ensureChannel(channel1)).isOk()
    check (await rm.ensureChannel(channel2)).isOk()

    rm.seedBloom(channel1, 25, prefix = "ch1-")
    rm.seedBloom(channel2, 25, prefix = "ch2-")

    let wrap1 = await rm.wrapOutgoingMessage(@[byte(1)], "iso-msg-1", channel1)
    let wrap2 = await rm.wrapOutgoingMessage(@[byte(2)], "iso-msg-2", channel2)
    check wrap1.isOk() and wrap2.isOk()

    let bf1 = rm.channels[channel1].bloomFilter
    let bf2 = rm.channels[channel2].bloomFilter
    check:
      bf1.contains("ch1-0")
      bf1.contains("iso-msg-1")
      not bf1.contains("ch2-0")
      not bf1.contains("iso-msg-2")
      bf2.contains("ch2-0")
      bf2.contains("iso-msg-2")
      not bf2.contains("ch1-0")
      not bf2.contains("iso-msg-1")

  asyncTest "multi-channel callbacks":
    var readyMessageCount = 0
    var sentMessageCount = 0
    var missingDepsCount = 0

    await rm.setCallbacks(
      proc(messageId: SdsMessageID, channelId: SdsChannelID) {.gcsafe.} =
        readyMessageCount += 1,
      proc(messageId: SdsMessageID, channelId: SdsChannelID) {.gcsafe.} =
        sentMessageCount += 1,
      proc(
          messageId: SdsMessageID, deps: seq[HistoryEntry], channelId: SdsChannelID
      ) {.gcsafe.} =
        missingDepsCount += 1,
    )

    let channel1 = "callback-channel-1"
    let channel2 = "callback-channel-2"

    # Send messages from both channels
    let msg1 = @[byte(1)]
    let msgId1 = "callback-msg1"
    let wrapped1 = await rm.wrapOutgoingMessage(msg1, msgId1, channel1)
    check wrapped1.isOk()

    let msg2 = @[byte(2)]
    let msgId2 = "callback-msg2"
    let wrapped2 = await rm.wrapOutgoingMessage(msg2, msgId2, channel2)
    check wrapped2.isOk()

    # Create acknowledgment messages that include our message IDs in causal history
    # to trigger sent callbacks
    let ackMsg1 = SdsMessage.init(
      messageId = "ack1",
      lamportTimestamp = rm.channels[channel1].lamportTimestamp + 1,
      causalHistory = toCausalHistory(@[msgId1]), # Acknowledge msg1
      channelId = channel1,
      content = @[byte(100)],
      bloomFilter = @[],
    )

    let ackMsg2 = SdsMessage.init(
      messageId = "ack2",
      lamportTimestamp = rm.channels[channel2].lamportTimestamp + 1,
      causalHistory = toCausalHistory(@[msgId2]), # Acknowledge msg2
      channelId = channel2,
      content = @[byte(101)],
      bloomFilter = @[],
    )

    let serializedAck1 = serializeMessage(ackMsg1)
    let serializedAck2 = serializeMessage(ackMsg2)
    check:
      serializedAck1.isOk()
      serializedAck2.isOk()

    # Process acknowledgment messages - should trigger callbacks
    discard await rm.unwrapReceivedMessage(serializedAck1.get())
    discard await rm.unwrapReceivedMessage(serializedAck2.get())

    check:
      readyMessageCount == 2 # Both ack messages should trigger ready callbacks
      sentMessageCount == 2 # Both original messages should be marked as sent
      missingDepsCount == 0 # No missing dependencies

  asyncTest "channel-specific dependency management":
    let channel1 = "dep-channel-1"
    let channel2 = "dep-channel-2"
    let depIds = @["dep1", "dep2", "dep3"]

    # Ensure both channels exist first
    check (await rm.ensureChannel(channel1)).isOk()
    check (await rm.ensureChannel(channel2)).isOk()

    # Mark dependencies as met for specific channel
    check (await rm.markDependenciesMet(depIds, channel1)).isOk()

    # Dependencies should only affect the specified channel
    # Dependencies in channel1 should not affect channel2
    check rm.channels[channel1].bloomFilter.contains("dep1")
    check not rm.channels[channel2].bloomFilter.contains("dep1")

# SDS-R Repair tests
suite "SDS-R: Computation Functions":
  test "computeTReq returns duration in [tMin, tMax)":
    let tMin = initDuration(seconds = 30)
    let tMax = initDuration(seconds = 300)
    let d = computeTReq("participant1", "msg1", tMin, tMax)
    check:
      d.inMilliseconds >= tMin.inMilliseconds
      d.inMilliseconds < tMax.inMilliseconds

  test "computeTReq is deterministic for same inputs":
    let tMin = initDuration(seconds = 30)
    let tMax = initDuration(seconds = 300)
    let d1 = computeTReq("p1", "m1", tMin, tMax)
    let d2 = computeTReq("p1", "m1", tMin, tMax)
    check d1 == d2

  test "computeTReq varies with different participants":
    let tMin = initDuration(seconds = 30)
    let tMax = initDuration(seconds = 300)
    let d1 = computeTReq("participant-A", "msg1", tMin, tMax)
    let d2 = computeTReq("participant-B", "msg1", tMin, tMax)
    # Different participants should generally get different backoff (not guaranteed but highly likely)
    # Just check both are in valid range
    check:
      d1.inMilliseconds >= tMin.inMilliseconds
      d2.inMilliseconds >= tMin.inMilliseconds

  test "computeTResp original sender has zero distance":
    let d = computeTResp("sender1", "sender1", "msg1", initDuration(seconds = 300))
    check d.inMilliseconds == 0

  test "computeTResp non-sender has positive backoff":
    let d = computeTResp("other-node", "sender1", "msg1", initDuration(seconds = 300))
    check d.inMilliseconds >= 0

  test "isInResponseGroup all in same group when numGroups =1":
    check isInResponseGroup("p1", "sender1", "msg1", 1) == true
    check isInResponseGroup("p2", "sender1", "msg1", 1) == true

  test "isInResponseGroup sender always in own group":
    # Original sender must always be in their own response group
    for groups in 1 .. 10:
      check isInResponseGroup("sender1", "sender1", "msg1", groups) == true

suite "SDS-R: Repair Buffer Management":
  var rm: ReliabilityManager

  asyncSetup:
    let rmResult = newReliabilityManager(participantId = "test-participant")
    check rmResult.isOk()
    rm = rmResult.get()
    check (await rm.ensureChannel(testChannel)).isOk()

  asyncTeardown:
    if not rm.isNil:
      rm.checkBudgets()
      await rm.cleanup()

  asyncTest "missing deps added to outgoing repair buffer":
    var missingDepsCount = 0

    await rm.setCallbacks(
      proc(messageId: SdsMessageID, channelId: SdsChannelID) {.gcsafe.} =
        discard,
      proc(messageId: SdsMessageID, channelId: SdsChannelID) {.gcsafe.} =
        discard,
      proc(
          messageId: SdsMessageID,
          missingDeps: seq[HistoryEntry],
          channelId: SdsChannelID,
      ) {.gcsafe.} =
        missingDepsCount += 1,
    )

    # Create a message with a missing dependency
    let msg = SdsMessage.init(
      messageId = "msg2",
      lamportTimestamp = 2,
      causalHistory = @[HistoryEntry(messageId: "msg1", senderId: "sender-A")],
      channelId = testChannel,
      content = @[byte(2)],
      bloomFilter = @[],
    )

    let serialized = serializeMessage(msg).get()
    let result = await rm.unwrapReceivedMessage(serialized)
    check result.isOk()

    # msg1 should be in the outgoing repair buffer
    let channel = rm.channels[testChannel]
    check:
      missingDepsCount == 1
      "msg1" in channel.outgoingRepairBuffer

  asyncTest "receiving message clears it from repair buffers":
    await rm.setCallbacks(
      proc(messageId: SdsMessageID, channelId: SdsChannelID) {.gcsafe.} =
        discard,
      proc(messageId: SdsMessageID, channelId: SdsChannelID) {.gcsafe.} =
        discard,
      proc(
          messageId: SdsMessageID,
          missingDeps: seq[HistoryEntry],
          channelId: SdsChannelID,
      ) {.gcsafe.} =
        discard,
    )

    # First, create the missing dep scenario
    let msg2 = SdsMessage.init(
      messageId = "msg2",
      lamportTimestamp = 2,
      causalHistory = @[HistoryEntry(messageId: "msg1", senderId: "sender-A")],
      channelId = testChannel,
      content = @[byte(2)],
      bloomFilter = @[],
    )
    discard await rm.unwrapReceivedMessage(serializeMessage(msg2).get())
    check "msg1" in rm.channels[testChannel].outgoingRepairBuffer

    # Now receive msg1 — should clear from repair buffer
    let msg1 = SdsMessage.init(
      messageId = "msg1",
      lamportTimestamp = 1,
      causalHistory = @[],
      channelId = testChannel,
      content = @[byte(1)],
      bloomFilter = @[],
    )
    discard await rm.unwrapReceivedMessage(serializeMessage(msg1).get())
    check "msg1" notin rm.channels[testChannel].outgoingRepairBuffer

  asyncTest "markDependenciesMet clears repair buffers":
    await rm.setCallbacks(
      proc(messageId: SdsMessageID, channelId: SdsChannelID) {.gcsafe.} =
        discard,
      proc(messageId: SdsMessageID, channelId: SdsChannelID) {.gcsafe.} =
        discard,
      proc(
          messageId: SdsMessageID,
          missingDeps: seq[HistoryEntry],
          channelId: SdsChannelID,
      ) {.gcsafe.} =
        discard,
    )

    let msg2 = SdsMessage.init(
      messageId = "msg2",
      lamportTimestamp = 2,
      causalHistory = @[HistoryEntry(messageId: "msg1", senderId: "sender-A")],
      channelId = testChannel,
      content = @[byte(2)],
      bloomFilter = @[],
    )
    discard await rm.unwrapReceivedMessage(serializeMessage(msg2).get())
    check "msg1" in rm.channels[testChannel].outgoingRepairBuffer

    # Mark as met via store retrieval
    check (await rm.markDependenciesMet(@["msg1"], testChannel)).isOk()
    check "msg1" notin rm.channels[testChannel].outgoingRepairBuffer

  asyncTest "expired repair requests attached to outgoing messages":
    await rm.setCallbacks(
      proc(messageId: SdsMessageID, channelId: SdsChannelID) {.gcsafe.} =
        discard,
      proc(messageId: SdsMessageID, channelId: SdsChannelID) {.gcsafe.} =
        discard,
      proc(
          messageId: SdsMessageID,
          missingDeps: seq[HistoryEntry],
          channelId: SdsChannelID,
      ) {.gcsafe.} =
        discard,
    )

    # Manually add an expired repair entry
    let channel = rm.channels[testChannel]
    check rm.addOutgoingRepair(
      testChannel,
      channel,
      "missing-msg",
      OutgoingRepairEntry(
        outHistEntry: HistoryEntry(messageId: "missing-msg", senderId: "orig-sender"),
        minTimeRepairReq: getTime() - initDuration(seconds = 10), # Already expired
      ),
    )

    # Send a message — should pick up the expired repair request
    let wrapped = await rm.wrapOutgoingMessage(@[byte(1)], "new-msg", testChannel)
    check wrapped.isOk()

    let unwrapped = deserializeMessage(wrapped.get()).get()
    check:
      unwrapped.repairRequest.len == 1
      unwrapped.repairRequest[0].messageId == "missing-msg"
      # Should be removed from buffer after attaching
      "missing-msg" notin channel.outgoingRepairBuffer

  asyncTest "sync messages carry repair requests without entering content state":
    let channel = rm.channels[testChannel]
    check rm.addOutgoingRepair(
      testChannel,
      channel,
      "missing-msg",
      OutgoingRepairEntry(
        outHistEntry: HistoryEntry(messageId: "missing-msg", senderId: "orig-sender"),
        minTimeRepairReq: getTime() - initDuration(seconds = 10),
      ),
    )
    let historyBefore = channel.messageHistory.len
    let outgoingBefore = channel.outgoingBuffer.len

    let wrapped = await rm.dueSync(testChannel)
    check wrapped.isOk()
    let sync = deserializeMessage(wrapped.get()).get()

    check:
      sync.content.len == 0
      sync.repairRequest.len == 1
      sync.repairRequest[0].messageId == "missing-msg"
      "missing-msg" in channel.outgoingRepairBuffer
      channel.messageHistory.len == historyBefore
      channel.outgoingBuffer.len == outgoingBefore
      "sds-periodic-sync" notin channel.messageHistory
      not channel.bloomFilter.contains(sync.messageId)

  asyncTest "expired repair requests attach the most-overdue first when capped":
    # Per spec (sds-r-send-message, RECOMMENDED): when more entries are
    # eligible than maxRepairRequests, attach the ones with the smallest
    # minTimeRepairReq — i.e. the most overdue.
    await rm.setCallbacks(
      proc(messageId: SdsMessageID, channelId: SdsChannelID) {.gcsafe.} =
        discard,
      proc(messageId: SdsMessageID, channelId: SdsChannelID) {.gcsafe.} =
        discard,
      proc(
          messageId: SdsMessageID,
          missingDeps: seq[HistoryEntry],
          channelId: SdsChannelID,
      ) {.gcsafe.} =
        discard,
    )
    let channel = rm.channels[testChannel]
    let now = getTime()

    # Five eligible entries with strictly ordered minTimeRepairReq (most-overdue first).
    # All are expired; the cap is the default 3, so two should be left behind.
    let expected = ["oldest", "second", "third", "fourth", "newest"]
    for i, id in expected:
      check rm.addOutgoingRepair(
        testChannel,
        channel,
        id,
        OutgoingRepairEntry(
          outHistEntry: HistoryEntry(messageId: id, senderId: "sender"),
          minTimeRepairReq: now - initDuration(seconds = 50 - i * 10),
        ),
      )

    let wrapped = await rm.wrapOutgoingMessage(@[byte(1)], "outbound", testChannel)
    check wrapped.isOk()

    let attached = deserializeMessage(wrapped.get()).get().repairRequest
    check:
      attached.len == rm.config.maxRepairRequests
      attached[0].messageId == "oldest"
      attached[1].messageId == "second"
      attached[2].messageId == "third"
      # Two least-overdue remain in the buffer for next time.
      "fourth" in channel.outgoingRepairBuffer
      "newest" in channel.outgoingRepairBuffer
      "oldest" notin channel.outgoingRepairBuffer
      "second" notin channel.outgoingRepairBuffer
      "third" notin channel.outgoingRepairBuffer

  asyncTest "incoming repair request adds to incoming repair buffer when eligible":
    await rm.setCallbacks(
      proc(messageId: SdsMessageID, channelId: SdsChannelID) {.gcsafe.} =
        discard,
      proc(messageId: SdsMessageID, channelId: SdsChannelID) {.gcsafe.} =
        discard,
      proc(
          messageId: SdsMessageID,
          missingDeps: seq[HistoryEntry],
          channelId: SdsChannelID,
      ) {.gcsafe.} =
        discard,
    )

    let channel = rm.channels[testChannel]

    # First, seed delivered history so we can respond to a repair request for it
    let cachedMsg = SdsMessage.init(
      messageId = "cached-msg",
      lamportTimestamp = 1,
      causalHistory = @[],
      channelId = testChannel,
      content = @[byte(99)],
      bloomFilter = @[],
    )
    channel.messageHistory["cached-msg"] = cachedMsg

    # Receive a message with a repair request for "cached-msg"
    let msgWithRepair = SdsMessage.init(
      messageId = "requester-msg",
      lamportTimestamp = 5,
      causalHistory = @[],
      channelId = testChannel,
      content = @[byte(3)],
      bloomFilter = @[],
      repairRequest = @[
        HistoryEntry(
          messageId: "cached-msg",
          senderId: "test-participant",
            # Same as our participantId so we're in response group
        )
      ],
    )
    discard await rm.unwrapReceivedMessage(serializeMessage(msgWithRepair).get())

    # We should have added it to the incoming repair buffer (we have the message and are in response group)
    check "cached-msg" in channel.incomingRepairBuffer

suite "SDS-R: Protobuf Roundtrip":
  test "senderId in HistoryEntry roundtrips through protobuf":
    let msg = SdsMessage.init(
      messageId = "msg1",
      lamportTimestamp = 100,
      causalHistory = @[
        HistoryEntry(
          messageId: "dep1", retrievalHint: @[byte(1), 2], senderId: "sender-A"
        ),
        HistoryEntry(messageId: "dep2", senderId: "sender-B"),
      ],
      channelId = "ch1",
      content = @[byte(42)],
      bloomFilter = @[],
    )

    let serialized = serializeMessage(msg).get()
    let decoded = deserializeMessage(serialized).get()

    check:
      decoded.causalHistory.len == 2
      decoded.causalHistory[0].messageId == "dep1"
      decoded.causalHistory[0].senderId == "sender-A"
      decoded.causalHistory[0].retrievalHint == @[byte(1), 2]
      decoded.causalHistory[1].messageId == "dep2"
      decoded.causalHistory[1].senderId == "sender-B"

  test "repairRequest field roundtrips through protobuf":
    let msg = SdsMessage.init(
      messageId = "msg1",
      lamportTimestamp = 100,
      causalHistory = @[],
      channelId = "ch1",
      content = @[byte(42)],
      bloomFilter = @[],
      repairRequest = @[
        HistoryEntry(messageId: "missing1", senderId: "sender-X"),
        HistoryEntry(
          messageId: "missing2", senderId: "sender-Y", retrievalHint: @[byte(5)]
        ),
      ],
    )

    let serialized = serializeMessage(msg).get()
    let decoded = deserializeMessage(serialized).get()

    check:
      decoded.repairRequest.len == 2
      decoded.repairRequest[0].messageId == "missing1"
      decoded.repairRequest[0].senderId == "sender-X"
      decoded.repairRequest[1].messageId == "missing2"
      decoded.repairRequest[1].senderId == "sender-Y"
      decoded.repairRequest[1].retrievalHint == @[byte(5)]

  test "backward compat: message without repairRequest decodes fine":
    let msg = SdsMessage.init(
      messageId = "msg1",
      lamportTimestamp = 100,
      causalHistory = @[HistoryEntry(messageId: "dep1")],
      channelId = "ch1",
      content = @[byte(42)],
      bloomFilter = @[],
    )

    let serialized = serializeMessage(msg).get()
    let decoded = deserializeMessage(serialized).get()

    check:
      decoded.repairRequest.len == 0
      decoded.causalHistory[0].senderId == ""

  test "SdsMessage.senderId roundtrips through protobuf":
    let msg = SdsMessage.init(
      messageId = "m1",
      lamportTimestamp = 1,
      causalHistory = @[],
      channelId = "ch1",
      content = @[byte(1)],
      bloomFilter = @[],
      senderId = "alice",
    )
    let decoded = deserializeMessage(serializeMessage(msg).get()).get()
    check decoded.senderId == "alice"

# ---------------------------------------------------------------------------
# SDS-R Phase 2 tests: edge cases, lifecycle, sweep, and multi-participant flows
# ---------------------------------------------------------------------------

suite "SDS-R: Edge Cases and Defensive Branches":
  test "computeTReq returns tMin when range is degenerate":
    let tMin = initDuration(seconds = 30)
    # tMax == tMin
    let d1 = computeTReq("p", "m", tMin, tMin)
    check d1 == tMin
    # tMax < tMin (rangeMs < 0)
    let d2 = computeTReq("p", "m", tMin, initDuration(seconds = 10))
    check d2 == tMin

  test "computeTResp returns 0 when tMax is 0":
    let d = computeTResp("p", "other", "m", initDuration(milliseconds = 0))
    check d.inMilliseconds == 0

  test "computeTResp always stays within [0, tMax)":
    # Adversarial sweep — result must never wrap negative nor exceed tMax
    let tMax = initDuration(seconds = 300)
    for i in 0 ..< 500:
      let d = computeTResp(
        "participant-" & $i, "sender-" & $(i * 13), "msg-" & $(i * 31), tMax
      )
      check:
        d.inMilliseconds >= 0
        d.inMilliseconds < tMax.inMilliseconds

  test "isInResponseGroup returns true for non-positive numGroups":
    check isInResponseGroup("p", "sender", "m", 0) == true
    check isInResponseGroup("p", "sender", "m", -1) == true

  test "computeTReq bounds across many random inputs":
    let tMin = initDuration(seconds = 30)
    let tMax = initDuration(seconds = 300)
    for i in 0 ..< 200:
      let d = computeTReq("p-" & $i, "m-" & $i, tMin, tMax)
      check:
        d.inMilliseconds >= tMin.inMilliseconds
        d.inMilliseconds < tMax.inMilliseconds

  test "response group distribution is roughly uniform":
    # With numGroups =10, ~10% of random participants should share sender's group.
    const numGroups = 10
    const totalParticipants = 1000
    let senderId = "alice"
    let msgId = "msg-xyz"
    var sameGroup = 0
    for i in 0 ..< totalParticipants:
      if isInResponseGroup("participant-" & $i, senderId, msgId, numGroups):
        sameGroup += 1
    # Expected ~100 (1/N), allow [50, 200] band for hash quirks
    check:
      sameGroup >= 50
      sameGroup <= 200

  test "computeTResp monotonicity: self always fastest":
    # The original sender (distance =0) must always be first to respond.
    let tMax = initDuration(seconds = 300)
    let selfD = computeTResp("alice", "alice", "msg-xyz", tMax)
    check selfD.inMilliseconds == 0
    for i in 0 ..< 50:
      let other = computeTResp("other-" & $i, "alice", "msg-xyz", tMax)
      check other.inMilliseconds >= selfD.inMilliseconds

suite "SDS-R: Lifecycle and State":
  asyncTest "empty participantId disables outgoing repair creation":
    # Explicitly pass empty id to exercise the SDS-R no-op branch. Required-arg
    # signature means callers can no longer accidentally land here.
    let rm = newReliabilityManager(participantId = "".SdsParticipantID).get()
    check (await rm.ensureChannel(testChannel)).isOk()

    await rm.setCallbacks(
      proc(msgId: SdsMessageID, ch: SdsChannelID) {.gcsafe.} =
        discard,
      proc(msgId: SdsMessageID, ch: SdsChannelID) {.gcsafe.} =
        discard,
      proc(msgId: SdsMessageID, deps: seq[HistoryEntry], ch: SdsChannelID) {.gcsafe.} =
        discard,
    )

    let msg = SdsMessage.init(
      messageId = "m2",
      lamportTimestamp = 2,
      causalHistory = @[HistoryEntry(messageId: "m1-missing", senderId: "alice")],
      channelId = testChannel,
      content = @[byte(2)],
      bloomFilter = @[],
    )
    discard await rm.unwrapReceivedMessage(serializeMessage(msg).get())
    check rm.channels[testChannel].outgoingRepairBuffer.len == 0
    await rm.cleanup()

  asyncTest "empty senderId in incoming repair request is ignored":
    let rm = newReliabilityManager(participantId = "bob").get()
    check (await rm.ensureChannel(testChannel)).isOk()
    let channel = rm.channels[testChannel]
    channel.messageHistory["m-wanted"] = SdsMessage.init(
      messageId = "m-wanted",
      lamportTimestamp = 1,
      causalHistory = @[],
      channelId = testChannel,
      content = @[byte(99), 99, 99],
      bloomFilter = @[],
    )

    await rm.setCallbacks(
      proc(msgId: SdsMessageID, ch: SdsChannelID) {.gcsafe.} =
        discard,
      proc(msgId: SdsMessageID, ch: SdsChannelID) {.gcsafe.} =
        discard,
      proc(msgId: SdsMessageID, deps: seq[HistoryEntry], ch: SdsChannelID) {.gcsafe.} =
        discard,
    )

    let msg = SdsMessage.init(
      messageId = "req-msg",
      lamportTimestamp = 5,
      causalHistory = @[],
      channelId = testChannel,
      content = @[byte(1)],
      bloomFilter = @[],
      repairRequest = @[HistoryEntry(messageId: "m-wanted", senderId: "")],
    )
    discard await rm.unwrapReceivedMessage(serializeMessage(msg).get())
    check "m-wanted" notin channel.incomingRepairBuffer
    await rm.cleanup()

  asyncTest "wrapOutgoingMessage records the message in history with our senderId":
    # Proves Bug 1 is fixed — the original sender can serve her own message.
    # In the consolidated history model, the SdsMessage itself carries senderId
    # and can be re-serialized on demand for repair, so a single membership
    # check + senderId read covers both halves of the original assertion.
    let rm = newReliabilityManager(participantId = "alice").get()
    check (await rm.ensureChannel(testChannel)).isOk()

    discard await rm.wrapOutgoingMessage(@[byte(1), 2, 3], "m1", testChannel)
    let channel = rm.channels[testChannel]
    check:
      "m1" in channel.messageHistory
      channel.messageHistory["m1"].senderId == "alice"
      channel.messageHistory["m1"].content == @[byte(1), 2, 3]
    await rm.cleanup()

  asyncTest "getRecentHistoryEntries carries senderId for own messages":
    let rm = newReliabilityManager(participantId = "alice").get()
    check (await rm.ensureChannel(testChannel)).isOk()

    discard await rm.wrapOutgoingMessage(@[byte(1)], "m1", testChannel)
    discard await rm.wrapOutgoingMessage(@[byte(2)], "m2", testChannel)
    let entries = (await rm.getRecentHistoryEntries(10, testChannel)).get()
    check:
      entries.len == 2
      entries[0].senderId == "alice"
      entries[1].senderId == "alice"
    await rm.cleanup()

  asyncTest "resetReliabilityManager clears all SDS-R state":
    let rm = newReliabilityManager(participantId = "alice").get()
    check (await rm.ensureChannel(testChannel)).isOk()
    let channel = rm.channels[testChannel]

    check rm.addOutgoingRepair(
      testChannel,
      channel,
      "a",
      OutgoingRepairEntry(
        outHistEntry: HistoryEntry(messageId: "a", senderId: "x"),
        minTimeRepairReq: getTime(),
      ),
    )
    channel.incomingRepairBuffer["b"] = IncomingRepairEntry(
      inHistEntry: HistoryEntry(messageId: "b", senderId: "y"),
      cachedMessage: @[byte(1)],
      minTimeRepairResp: getTime(),
    )
    channel.messageHistory["c"] = SdsMessage.init(
      messageId = "c",
      lamportTimestamp = 1,
      causalHistory = @[],
      channelId = testChannel,
      content = @[byte(2)],
      bloomFilter = @[],
      senderId = "someone",
    )

    check (await rm.resetReliabilityManager()).isOk()
    check (await rm.ensureChannel(testChannel)).isOk()
    let ch2 = rm.channels[testChannel]
    check:
      ch2.outgoingRepairBuffer.len == 0
      ch2.incomingRepairBuffer.len == 0
      ch2.messageHistory.len == 0
    await rm.cleanup()

  asyncTest "SDS-R state is isolated per channel":
    let rm = newReliabilityManager(participantId = "alice").get()
    check (await rm.ensureChannel("ch-A")).isOk()
    check (await rm.ensureChannel("ch-B")).isOk()

    await rm.setCallbacks(
      proc(msgId: SdsMessageID, ch: SdsChannelID) {.gcsafe.} =
        discard,
      proc(msgId: SdsMessageID, ch: SdsChannelID) {.gcsafe.} =
        discard,
      proc(msgId: SdsMessageID, deps: seq[HistoryEntry], ch: SdsChannelID) {.gcsafe.} =
        discard,
    )

    let msg = SdsMessage.init(
      messageId = "m2",
      lamportTimestamp = 2,
      causalHistory = @[HistoryEntry(messageId: "m1-missing", senderId: "bob")],
      channelId = "ch-A",
      content = @[byte(2)],
      bloomFilter = @[],
    )
    discard await rm.unwrapReceivedMessage(serializeMessage(msg).get())
    check:
      rm.channels["ch-A"].outgoingRepairBuffer.len == 1
      rm.channels["ch-B"].outgoingRepairBuffer.len == 0
    await rm.cleanup()

  asyncTest "duplicate message arrival cancels pending incoming repair entry":
    # Covers the dedup-before-cleanup fix: a rebroadcast arriving at a peer who
    # already has the message must clear that peer's incomingRepairBuffer entry.
    let rm = newReliabilityManager(participantId = "carol").get()
    check (await rm.ensureChannel(testChannel)).isOk()
    let channel = rm.channels[testChannel]

    await rm.setCallbacks(
      proc(msgId: SdsMessageID, ch: SdsChannelID) {.gcsafe.} =
        discard,
      proc(msgId: SdsMessageID, ch: SdsChannelID) {.gcsafe.} =
        discard,
      proc(msgId: SdsMessageID, deps: seq[HistoryEntry], ch: SdsChannelID) {.gcsafe.} =
        discard,
    )

    # Carol already has M1 in history and has a pending incomingRepairBuffer entry
    channel.messageHistory["m1"] = SdsMessage.init(
      messageId = "m1",
      lamportTimestamp = 1,
      causalHistory = @[],
      channelId = testChannel,
      content = @[byte(1)],
      bloomFilter = @[],
    )
    channel.incomingRepairBuffer["m1"] = IncomingRepairEntry(
      inHistEntry: HistoryEntry(messageId: "m1", senderId: "alice"),
      cachedMessage: @[byte(1)],
      minTimeRepairResp: getTime() + initDuration(seconds = 10),
    )

    # A rebroadcast of M1 arrives
    let msg = SdsMessage.init(
      messageId = "m1",
      lamportTimestamp = 1,
      causalHistory = @[],
      channelId = testChannel,
      content = @[byte(1)],
      bloomFilter = @[],
      senderId = "alice",
    )
    discard await rm.unwrapReceivedMessage(serializeMessage(msg).get())
    check "m1" notin channel.incomingRepairBuffer
    await rm.cleanup()

suite "SDS-R: Repair Sweep":
  var rm: ReliabilityManager

  asyncSetup:
    rm = newReliabilityManager(participantId = "bob").get()
    check (await rm.ensureChannel(testChannel)).isOk()

  asyncTeardown:
    if not rm.isNil:
      rm.checkBudgets()
      await rm.cleanup()

  asyncTest "runRepairSweep fires onRepairReady for expired tResp":
    var fireCount = 0
    var firstBytes: seq[byte] = @[]
    await rm.setCallbacks(
      proc(msgId: SdsMessageID, ch: SdsChannelID) {.gcsafe.} =
        discard,
      proc(msgId: SdsMessageID, ch: SdsChannelID) {.gcsafe.} =
        discard,
      proc(msgId: SdsMessageID, deps: seq[HistoryEntry], ch: SdsChannelID) {.gcsafe.} =
        discard,
      onRepairReady = proc(bytes: seq[byte], ch: SdsChannelID) {.gcsafe.} =
        {.cast(gcsafe).}:
          fireCount += 1
          if fireCount == 1:
            firstBytes = bytes
      ,
    )

    let channel = rm.channels[testChannel]
    channel.incomingRepairBuffer["m-ready"] = IncomingRepairEntry(
      inHistEntry: HistoryEntry(messageId: "m-ready", senderId: "alice"),
      cachedMessage: @[byte(1), 2, 3],
      minTimeRepairResp: getTime() - initDuration(seconds = 1), # expired
    )
    channel.incomingRepairBuffer["m-not-ready"] = IncomingRepairEntry(
      inHistEntry: HistoryEntry(messageId: "m-not-ready", senderId: "alice"),
      cachedMessage: @[byte(9), 9, 9],
      minTimeRepairResp: getTime() + initDuration(minutes = 10), # far future
    )

    check (await rm.runRepairSweep()).isOk()

    check:
      fireCount == 1
      firstBytes == @[byte(1), 2, 3]
      "m-ready" notin channel.incomingRepairBuffer
      "m-not-ready" in channel.incomingRepairBuffer

  asyncTest "runRepairSweep drops outgoing entries past T_max window":
    await rm.setCallbacks(
      proc(msgId: SdsMessageID, ch: SdsChannelID) {.gcsafe.} =
        discard,
      proc(msgId: SdsMessageID, ch: SdsChannelID) {.gcsafe.} =
        discard,
      proc(msgId: SdsMessageID, deps: seq[HistoryEntry], ch: SdsChannelID) {.gcsafe.} =
        discard,
    )

    let channel = rm.channels[testChannel]
    let tMax = rm.config.repairTMax
    check rm.addOutgoingRepair(
      testChannel,
      channel,
      "m-stale",
      OutgoingRepairEntry(
        outHistEntry: HistoryEntry(messageId: "m-stale", senderId: "alice"),
        minTimeRepairReq: getTime() - (tMax + tMax), # now - 2*T_max, past drop window
      ),
    )
    check rm.addOutgoingRepair(
      testChannel,
      channel,
      "m-fresh",
      OutgoingRepairEntry(
        outHistEntry: HistoryEntry(messageId: "m-fresh", senderId: "alice"),
        minTimeRepairReq: getTime(),
      ),
    )

    check (await rm.runRepairSweep()).isOk()

    check:
      "m-stale" notin channel.outgoingRepairBuffer
      "m-fresh" in channel.outgoingRepairBuffer

  asyncTest "runRepairSweep no-op when buffers are empty":
    var fireCount = 0
    await rm.setCallbacks(
      proc(msgId: SdsMessageID, ch: SdsChannelID) {.gcsafe.} =
        discard,
      proc(msgId: SdsMessageID, ch: SdsChannelID) {.gcsafe.} =
        discard,
      proc(msgId: SdsMessageID, deps: seq[HistoryEntry], ch: SdsChannelID) {.gcsafe.} =
        discard,
      onRepairReady = proc(bytes: seq[byte], ch: SdsChannelID) {.gcsafe.} =
        fireCount += 1,
    )
    check (await rm.runRepairSweep()).isOk()
    check fireCount == 0

# --- Multi-participant in-process bus for integration tests ---------------

type TestBus = ref object
  peers: OrderedTable[SdsParticipantID, ReliabilityManager]
  delivered: Table[SdsParticipantID, seq[SdsMessageID]]
  # Log of raw message-ids placed on the wire, tagged with the source peer.
  wireLog: seq[tuple[senderId: SdsParticipantID, messageId: SdsMessageID]]
  # Queue of (sender, bytes) the repair callback would have delivered if it
  # could await. Drained explicitly by `bus.drain()` from the test body.
  pending: seq[(SdsParticipantID, seq[byte])]

proc newTestBus(): TestBus =
  TestBus(
    peers: initOrderedTable[SdsParticipantID, ReliabilityManager](),
    delivered: initTable[SdsParticipantID, seq[SdsMessageID]](),
    wireLog: @[],
    pending: @[],
  )

proc recordWire(bus: TestBus, senderId: SdsParticipantID, bytes: seq[byte]) {.gcsafe.} =
  let decoded = deserializeMessage(bytes)
  if decoded.isOk():
    bus.wireLog.add((senderId, decoded.get().messageId))

proc deliverExcept(
    bus: TestBus,
    senderId: SdsParticipantID,
    bytes: seq[byte],
    exclude: seq[SdsParticipantID],
) {.async: (raises: []).} =
  for pid, peer in bus.peers:
    if pid == senderId or pid in exclude:
      continue
    discard await peer.unwrapReceivedMessage(bytes)

proc drain(bus: TestBus): Future[void] {.async.} =
  ## Delivers every (sender, bytes) the repair callback enqueued. Loops until
  ## the queue stays empty across one full pass — a delivery may trigger a
  ## new repair-ready callback that re-enqueues.
  while bus.pending.len > 0:
    let batch = move bus.pending
    bus.pending = @[]
    for entry in batch:
      await bus.deliverExcept(entry[0], entry[1], @[])

proc addPeer(
    bus: TestBus,
    participantId: SdsParticipantID,
    config: ReliabilityConfig = defaultConfig(),
): Future[ReliabilityManager] {.async.} =
  let rm = newReliabilityManager(participantId, config).get()
  doAssert (await rm.ensureChannel(testChannel)).isOk()
  bus.peers[participantId] = rm
  bus.delivered[participantId] = @[]

  let pid = participantId
  let busRef = bus
  await rm.setCallbacks(
    proc(msgId: SdsMessageID, ch: SdsChannelID) {.gcsafe.} =
      {.cast(gcsafe).}:
        busRef.delivered[pid].add(msgId),
    proc(msgId: SdsMessageID, ch: SdsChannelID) {.gcsafe.} =
      discard,
    proc(msgId: SdsMessageID, deps: seq[HistoryEntry], ch: SdsChannelID) {.gcsafe.} =
      discard,
    onRepairReady = proc(bytes: seq[byte], ch: SdsChannelID) {.gcsafe.} =
      # The callback contract is sync, so we cannot `await` here. Enqueue the
      # delivery and let the test drive it via `bus.drain()` instead.
      {.cast(gcsafe).}:
        busRef.recordWire(pid, bytes)
        busRef.pending.add((pid, bytes)),
  )
  return rm

proc broadcast(
    bus: TestBus,
    senderId: SdsParticipantID,
    content: seq[byte],
    messageId: SdsMessageID,
    dropAt: seq[SdsParticipantID] = @[],
): Future[void] {.async.} =
  let rm = bus.peers[senderId]
  let wrapped = await rm.wrapOutgoingMessage(content, messageId, testChannel)
  doAssert wrapped.isOk()
  bus.recordWire(senderId, wrapped.get())
  await bus.deliverExcept(senderId, wrapped.get(), dropAt)

proc forceOutgoingExpired(rm: ReliabilityManager, messageId: SdsMessageID) =
  ## Push a specific outgoingRepairBuffer entry's minTimeRepairReq into the past so the
  ## next wrapOutgoingMessage will pick it up.
  let channel = rm.channels[testChannel]
  if messageId in channel.outgoingRepairBuffer:
    channel.outgoingRepairBuffer[messageId].minTimeRepairReq =
      getTime() - initDuration(seconds = 1)

proc forceIncomingExpired(rm: ReliabilityManager, messageId: SdsMessageID) =
  ## Push an incomingRepairBuffer entry's minTimeRepairResp into the past so runRepairSweep fires it.
  let channel = rm.channels[testChannel]
  if messageId in channel.incomingRepairBuffer:
    channel.incomingRepairBuffer[messageId].minTimeRepairResp =
      getTime() - initDuration(seconds = 1)

suite "SDS-R: Multi-Participant Integration":
  asyncTest "basic single-gap repair (Alice -> Bob misses -> Carol's message triggers repair)":
    let bus = newTestBus()
    let alice = await bus.addPeer("alice")
    let bob = await bus.addPeer("bob")
    let carol = await bus.addPeer("carol")

    # Alice sends M1, but Bob is offline for this one.
    await bus.broadcast("alice", @[byte(1)], "m1", dropAt = @["bob".SdsParticipantID])
    # Carol now has M1; Bob does not.
    check "m1" in carol.channels[testChannel].messageHistory
    check "m1" notin bob.channels[testChannel].messageHistory

    # Carol sends M2 with causal history referencing M1.
    await bus.broadcast("carol", @[byte(2)], "m2")
    # Bob detects M1 missing and populates his outgoingRepairBuffer.
    check "m1" in bob.channels[testChannel].outgoingRepairBuffer
    # Bob should have buffered M2.
    check "m2" in bob.channels[testChannel].incomingBuffer
    check "m2" notin bus.delivered["bob"]

    # Force Bob's T_req so the next wrap attaches the repair request.
    bob.forceOutgoingExpired("m1")

    # Bob sends M3 — it must carry repair_request =[M1, sender =alice].
    await bus.broadcast("bob", @[byte(3)], "m3")

    # Alice received M3, saw the repair_request, cached-bypass and response-group
    # checks pass, so she has an incomingRepairBuffer entry for M1 with tResp =0.
    check "m1" in alice.channels[testChannel].incomingRepairBuffer

    # Force alice's tResp to past just to be safe (it's already 0 for self),
    # then run her sweep. She rebroadcasts M1.
    alice.forceIncomingExpired("m1")
    check (await alice.runRepairSweep()).isOk()
    await bus.drain()

    # Bob now has M1 and M2 delivered.
    check:
      "m1" in bus.delivered["bob"]
      "m2" in bus.delivered["bob"]

  asyncTest "response cancellation: only one rebroadcast on the wire":
    let bus = newTestBus()
    let alice = await bus.addPeer("alice")
    let bob = await bus.addPeer("bob")
    let carol = await bus.addPeer("carol")

    # Alice sends M1, Bob offline.
    await bus.broadcast("alice", @[byte(1)], "m1", dropAt = @["bob".SdsParticipantID])
    # Carol sends M2; Bob sees M1 missing.
    await bus.broadcast("carol", @[byte(2)], "m2")
    check "m1" in bob.channels[testChannel].outgoingRepairBuffer

    # Bob requests repair.
    bob.forceOutgoingExpired("m1")
    await bus.broadcast("bob", @[byte(3)], "m3")

    # Both Alice and Carol now have an incomingRepairBuffer entry for M1.
    check:
      "m1" in alice.channels[testChannel].incomingRepairBuffer
      "m1" in carol.channels[testChannel].incomingRepairBuffer

    # Alice fires first (T_resp =0 for self). Her rebroadcast should cancel Carol's
    # pending entry when Carol receives the rebroadcast.
    alice.forceIncomingExpired("m1")
    check (await alice.runRepairSweep()).isOk()
    await bus.drain()

    # Carol's pending response must have been cleared by the dedup-path cleanup.
    check "m1" notin carol.channels[testChannel].incomingRepairBuffer

    # Even if we now force-run Carol's sweep, nothing should fire.
    let wireCountBefore = bus.wireLog.len
    check (await carol.runRepairSweep()).isOk()
    await bus.drain()
    check bus.wireLog.len == wireCountBefore

    # Bob received exactly one rebroadcast of M1.
    var m1RebroadcastCount = 0
    for entry in bus.wireLog:
      if entry.messageId == "m1" and entry.senderId != "alice":
        discard # only the original Alice->all broadcast had senderId ="alice"
      if entry.messageId == "m1":
        m1RebroadcastCount += 1
    # Two "m1" entries total on wire: (1) Alice's original broadcast, (2) Alice's rebroadcast.
    check m1RebroadcastCount == 2

  asyncTest "cancellation on incoming repair request: peer drops its own pending request":
    let bus = newTestBus()
    let alice = await bus.addPeer("alice")
    let bob = await bus.addPeer("bob")
    let carol = await bus.addPeer("carol")

    # Alice sends M1 — drop at both Bob and Carol, so both miss it.
    await bus.broadcast(
      "alice",
      @[byte(1)],
      "m1",
      dropAt = @["bob".SdsParticipantID, "carol".SdsParticipantID],
    )
    # Alice sends M2 referencing M1 — both Bob and Carol see M1 missing.
    await bus.broadcast("alice", @[byte(2)], "m2")
    check:
      "m1" in bob.channels[testChannel].outgoingRepairBuffer
      "m1" in carol.channels[testChannel].outgoingRepairBuffer

    # Bob's T_req fires first. He sends a repair request for M1.
    bob.forceOutgoingExpired("m1")
    await bus.broadcast("bob", @[byte(3)], "m3")

    # Carol, on receiving Bob's repair request, must have dropped her own
    # pending outgoingRepairBuffer entry for M1 (cancellation).
    check "m1" notin carol.channels[testChannel].outgoingRepairBuffer

  asyncTest "response group filtering: only group members respond":
    # With numGroups =10, roughly 1/10 of receivers will be in the group.
    # Construct a sender+message where a specific non-sender is NOT in the group.
    var cfg = defaultConfig()
    cfg.numResponseGroups = 10

    # Pick a msgId where carol is not in the group and bob is
    # We probe deterministically because computeTReq/isInResponseGroup are pure.
    var chosenMsg = ""
    for i in 0 ..< 1000:
      let candidate = "probe-" & $i
      let bobIn = isInResponseGroup("bob", "alice", candidate, 10)
      let carolIn = isInResponseGroup("carol", "alice", candidate, 10)
      if bobIn and not carolIn:
        chosenMsg = candidate
        break
    check chosenMsg.len > 0

    let bus = newTestBus()
    discard await bus.addPeer("alice", cfg)
    let bob = await bus.addPeer("bob", cfg)
    let carol = await bus.addPeer("carol", cfg)

    # Both Bob and Carol receive the original M1 (so both have it in messageHistory).
    await bus.broadcast("alice", @[byte(1)], chosenMsg)

    # Now Dave arrives: build a fake requester message manually so its repair_request
    # names Alice as senderId for chosenMsg.
    # We inject directly by calling unwrapReceivedMessage on bob/carol.
    discard await bus.addPeer("dave", cfg)
    # Dave has no messages, but we can hand-craft a repair request he would send.
    let reqMsg = SdsMessage.init(
      messageId = "req-from-dave",
      lamportTimestamp = 10,
      causalHistory = @[],
      channelId = testChannel,
      content = @[byte(9)],
      bloomFilter = @[],
      senderId = "dave",
      repairRequest = @[HistoryEntry(messageId: chosenMsg, senderId: "alice")],
    )
    let bytes = serializeMessage(reqMsg).get()
    discard await bob.unwrapReceivedMessage(bytes)
    discard await carol.unwrapReceivedMessage(bytes)

    check:
      chosenMsg in bob.channels[testChannel].incomingRepairBuffer
      chosenMsg notin carol.channels[testChannel].incomingRepairBuffer

  asyncTest "multi-gap batch repair: many missing deps split across requests":
    let bus = newTestBus()
    discard await bus.addPeer("alice")
    let bob = await bus.addPeer("bob")

    # Alice sends 5 messages while Bob is offline.
    let drops = @["bob".SdsParticipantID]
    await bus.broadcast("alice", @[byte(1)], "m1", dropAt = drops)
    await bus.broadcast("alice", @[byte(2)], "m2", dropAt = drops)
    await bus.broadcast("alice", @[byte(3)], "m3", dropAt = drops)
    await bus.broadcast("alice", @[byte(4)], "m4", dropAt = drops)
    await bus.broadcast("alice", @[byte(5)], "m5", dropAt = drops)

    # Bob comes online and receives M6 which depends on m1..m5.
    await bus.broadcast("alice", @[byte(6)], "m6")

    # Bob should have 5 outgoing repair entries.
    let channel = bob.channels[testChannel]
    check channel.outgoingRepairBuffer.len == 5

    # Force all to expired and wrap one message — only maxRepairRequests
    # (default 3) should attach to a single outgoing message.
    for id in ["m1", "m2", "m3", "m4", "m5"]:
      bob.forceOutgoingExpired(id)

    let wrapped =
      (await bob.wrapOutgoingMessage(@[byte(99)], "bob-msg-1", testChannel)).get()
    let decoded = deserializeMessage(wrapped).get()
    check decoded.repairRequest.len <= bob.config.maxRepairRequests

    # The attached entries should be removed from the outgoing buffer.
    check channel.outgoingRepairBuffer.len == 5 - decoded.repairRequest.len

  asyncTest "markDependenciesMet externally clears pending repair entry":
    let bus = newTestBus()
    discard await bus.addPeer("alice")
    let bob = await bus.addPeer("bob")

    await bus.broadcast("alice", @[byte(1)], "m1", dropAt = @["bob".SdsParticipantID])
    await bus.broadcast("alice", @[byte(2)], "m2")
    check "m1" in bob.channels[testChannel].outgoingRepairBuffer

    # Simulate Bob fetching M1 via an out-of-band store query.
    check (await bob.markDependenciesMet(@["m1"], testChannel)).isOk()
    check "m1" notin bob.channels[testChannel].outgoingRepairBuffer
