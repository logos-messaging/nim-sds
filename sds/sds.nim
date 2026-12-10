import std/[algorithm, times, tables, sets, options, sysrand]
import chronos, results, chronicles
import ./[types, protobuf, sds_utils, rolling_bloom_filter]

export types, protobuf, sds_utils, rolling_bloom_filter

const periodicSyncMessageID = "sds-periodic-sync"

type TickEvent* = object
  channelId*: SdsChannelID
  payload*: seq[byte]
  error*: Option[SdsErrorCode]

type TickResult* = object
  events*: seq[TickEvent]
  error*: Option[SdsErrorCode]

proc randomSyncJitter(interval: times.Duration): Result[times.Duration, SdsErrorCode] =
  var randomBytes: array[8, byte]
  if not urandom(randomBytes):
    error "Failed to generate sync jitter"
    return err(SdsErrorCode.internalError)
  var randomValue: uint64
  for b in randomBytes:
    randomValue = (randomValue shl 8) or uint64(b)
  let maxJitterMs = interval.inMilliseconds div 2
  let ms = int64(randomValue mod uint64(maxJitterMs + 1))
  return ok(initDuration(milliseconds = ms))

proc newReliabilityManager*(
    participantId: SdsParticipantID,
    config: ReliabilityConfig = defaultConfig(),
    persistence: Persistence = noOpPersistence(),
): Result[ReliabilityManager, SdsErrorCode] =
  ## Creates a new multi-channel ReliabilityManager.
  ## `participantId` is REQUIRED (see `ReliabilityManager.new`).
  ## `persistence` defaults to a no-op backend; supply a real one to durably
  ## store SDS state across restarts.
  if participantId.len > MaxSenderIdLength:
    return err(SdsErrorCode.invalidArgument)
  try:
    let rm = ReliabilityManager.new(participantId, config, persistence)
    return ok(rm)
  except Exception:
    error "Failed to create ReliabilityManager", msg = getCurrentExceptionMsg()
    return err(SdsErrorCode.outOfMemory)

proc isAcknowledged*(
    msg: UnacknowledgedMessage,
    causalHistory: seq[HistoryEntry],
    rbf: Option[RollingBloomFilter],
): bool =
  if msg.message.messageId in causalHistory.getMessageIds():
    return true

  if rbf.isSome():
    return rbf.get().contains(msg.message.messageId)

  return false

proc isValid(entry: HistoryEntry): bool =
  entry.messageId.len <= MaxMessageIdLength and entry.senderId.len <= MaxSenderIdLength and
    entry.retrievalHint.len <= MaxRetrievalHintLength

proc hasValidFieldLengths(msg: SdsMessage): bool =
  if msg.messageId.len > MaxMessageIdLength or msg.senderId.len > MaxSenderIdLength or
      msg.channelId.len > MaxChannelIdLength or
      msg.causalHistory.len > MaxHistoryEntries or
      msg.repairRequest.len > MaxHistoryEntries:
    return false
  for entry in msg.causalHistory:
    if not entry.isValid():
      return false
  for entry in msg.repairRequest:
    if not entry.isValid():
      return false
  true

proc reviewAckStatus(
    rm: ReliabilityManager, msg: SdsMessage
): Future[Result[void, SdsErrorCode]] {.async: (raises: []).} =
  try:
    var rbf: Option[RollingBloomFilter]
    if msg.bloomFilter.len > 0:
      let bfResult = deserializeBloomFilter(msg.bloomFilter)
      if bfResult.isOk():
        let bf = bfResult.get()
        rbf = some(
          RollingBloomFilter.init(
            filter = bf,
            capacity = bf.capacity,
            minCapacity =
              (bf.capacity.float * (100 - CapacityFlexPercent).float / 100.0).int,
            maxCapacity =
              (bf.capacity.float * (100 + CapacityFlexPercent).float / 100.0).int,
          )
        )
      else:
        error "Failed to deserialize bloom filter", error = bfResult.error
        rbf = none[RollingBloomFilter]()
    else:
      rbf = none[RollingBloomFilter]()

    if msg.channelId notin rm.channels:
      return ok()

    let channel = rm.channels[msg.channelId]
    var toDelete: seq[(int, SdsMessageID)] = @[]
    var i = 0

    while i < channel.outgoingBuffer.len:
      let outMsg = channel.outgoingBuffer[i]
      if outMsg.isAcknowledged(msg.causalHistory, rbf):
        if not rm.onMessageSent.isNil():
          {.cast(raises: []).}:
            rm.onMessageSent(outMsg.message.messageId, outMsg.message.channelId)
        toDelete.add((i, outMsg.message.messageId))
      inc i

    for k in countdown(toDelete.high, 0):
      # Phase 2B: in-memory deletion only; the caller's op-end trySaveMeta
      # captures the new outgoingBuffer state. The msgId half of the
      # tuple is unused now that there is no per-row persistence call.
      channel.outgoingBuffer.delete(toDelete[k][0])
    ok()
  except CatchableError:
    error "Failed to review ack status", msg = getCurrentExceptionMsg()
    err(SdsErrorCode.internalError)

proc wrapMessage(
    rm: ReliabilityManager,
    message: seq[byte],
    messageId: SdsMessageID,
    channelId: SdsChannelID,
    lockHeld: bool = false,
): Future[Result[seq[byte], SdsErrorCode]] {.async: (raises: []), gcsafe.} =
  ## Wraps an outgoing message with reliability metadata.
  ## `lockHeld` is set only by tick, which holds the lock across scheduling.
  let isSync = message.len == 0
  if message.len > MaxMessageSize:
    return err(SdsErrorCode.messageTooLarge)
  if messageId.len > MaxMessageIdLength:
    return err(SdsErrorCode.invalidArgument)

  try:
    if not lockHeld:
      await rm.lock.acquire()
    try:
      try:
        let channel = (await rm.getOrCreateChannel(channelId)).valueOr:
          return err(error)
        let now = getTime()
        (await rm.updateLamportTimestamp(
          now.toUnix, channelId
        )).isOkOr:
          return err(error)

        let summaryVersion = channel.syncSummaryVersion
        let bfResult = serializeBloomFilter(channel.bloomFilter.filter)
        if bfResult.isErr():
          error "Failed to serialize bloom filter", channelId = channelId
          return err(SdsErrorCode.serializationError)

        # Try unsent requests first, then least-recently attempted requests.
        # Keep retry priority separate from the original expiry deadline.
        var repairReqs: seq[HistoryEntry] = @[]
        var expiredKeys: seq[SdsMessageID] = @[]
        var eligible: seq[(SdsMessageID, OutgoingRepairEntry)] = @[]
        var staleAttempts: seq[SdsMessageID]
        for msgId in channel.repairRequestAttempts.keys:
          if msgId notin channel.outgoingRepairBuffer:
            staleAttempts.add(msgId)
        for msgId in staleAttempts:
          channel.repairRequestAttempts.del(msgId)
        for msgId, repairEntry in channel.outgoingRepairBuffer:
          if now >= repairEntry.minTimeRepairReq:
            eligible.add((msgId, repairEntry))
        eligible.sort do(a, b: (SdsMessageID, OutgoingRepairEntry)) -> int:
          let attemptOrder = cmp(
            channel.repairRequestAttempts.getOrDefault(a[0]),
            channel.repairRequestAttempts.getOrDefault(b[0]),
          )
          if attemptOrder != 0:
            attemptOrder
          else:
            cmp(a[1].minTimeRepairReq, b[1].minTimeRepairReq)
        let take = min(eligible.len, rm.config.maxRepairRequests)
        for i in 0 ..< take:
          repairReqs.add(eligible[i][1].outHistEntry)
          expiredKeys.add(eligible[i][0])

        let causalHistory = (
          await rm.getRecentHistoryEntries(rm.config.maxCausalHistory, channelId)
        ).valueOr:
          return err(error)
        let msg = SdsMessage.init(
          messageId = messageId,
          lamportTimestamp = channel.lamportTimestamp,
          causalHistory = causalHistory,
          channelId = channelId,
          content = message,
          bloomFilter = bfResult.get(),
          senderId = rm.participantId,
          repairRequest = repairReqs,
        )
        let serialized = serializeMessage(msg).valueOr:
          return err(error)
        if serialized.len > MaxMessageSize + MaxMessageMetadataSize:
          return err(SdsErrorCode.messageTooLarge)

        if not isSync:
          for key in expiredKeys:
            rm.removeOutgoingRepair(channelId, channel, key)
          let unackMsg = UnacknowledgedMessage.init(
            message = msg, sendTime = getTime(), resendAttempts = 0
          )
          channel.outgoingBuffer.add(unackMsg)
          # Phase 2B: in-memory append only; op-end trySaveMeta covers it.

          channel.bloomFilter.add(msg.messageId)
          # addToHistory mutates in-memory state and queues the append/evict
          # on the channel's pending-history queue; sync is not content.
          (await rm.addToHistory(msg, channelId)).isOkOr:
            return err(error)

        # Op end: one meta snapshot + one history flush, paired under the
        # lock per the Persistence atomicity contract. tryUpdateHistory
        # flushes the channel's pending queue (this op's mutations PLUS
        # any leftovers from a prior failed write — R2 retry).
        await rm.trySaveMeta(channelId, channel)
        await rm.tryUpdateHistory(channelId)

        for key in expiredKeys:
          if isSync:
            channel.repairRequestAttempts[key] = now
          else:
            channel.repairRequestAttempts.del(key)
        # A normal outgoing message carries its own history entry as content,
        # so its single local history append is covered by this publication.
        let includedSummaryVersion =
          summaryVersion + (if isSync: 0'u64 else: 1'u64)
        if channel.syncSummaryVersion == includedSummaryVersion:
          channel.syncSummaryPending = false
        channel.lastSyncActivity = now
        channel.lastSyncSent = now
        return ok(serialized)
      except CatchableError:
        error "Failed to wrap message",
          channelId = channelId, msg = getCurrentExceptionMsg()
        return err(SdsErrorCode.serializationError)
    finally:
      if not lockHeld:
        rm.lock.release()
  except CatchableError:
    error "Failed to wrap message (lock)",
      channelId = channelId, msg = getCurrentExceptionMsg()
    return err(SdsErrorCode.serializationError)

proc wrapOutgoingMessage*(
    rm: ReliabilityManager,
    message: seq[byte],
    messageId: SdsMessageID,
    channelId: SdsChannelID,
): Future[Result[seq[byte], SdsErrorCode]] {.async: (raises: []), gcsafe.} =
  if message.len == 0:
    return err(SdsErrorCode.invalidArgument)
  return await wrapMessage(rm, message, messageId, channelId)

proc tick*(rm: ReliabilityManager): Future[TickResult] {.
    async: (raises: []), gcsafe
.} =
  ## Generate due sync payloads for loaded channels. Each error is returned
  ## alongside its channel so successful payloads are never lost.
  var events: seq[TickEvent]
  try:
    var channelIds: seq[SdsChannelID]
    await rm.lock.acquire()
    try:
      for channelId in rm.channels.keys:
        channelIds.add(channelId)
    finally:
      rm.lock.release()
    for channelId in channelIds:
      await rm.lock.acquire()
      try:
        # The channel may have been removed since channelIds was snapshotted.
        if channelId notin rm.channels:
          continue
        let channel = rm.channels[channelId]
        let interval = rm.config.syncMessageInterval
        if interval <= initDuration():
          events.add(TickEvent(channelId: channelId, error: some(SdsErrorCode.invalidArgument)))
          continue
        if not channel.syncJitterInitialized:
          let jitter = randomSyncJitter(interval)
          if jitter.isErr():
            events.add(TickEvent(channelId: channelId, error: some(jitter.error)))
            continue
          channel.syncJitter = jitter.get()
          channel.syncJitterInitialized = true
        let now = getTime()
        var dueRepair = false
        for _, entry in channel.outgoingRepairBuffer:
          if now >= entry.minTimeRepairReq:
            dueRepair = true
            break
        if now < channel.lastSyncActivity + interval + channel.syncJitter and
            not (dueRepair and now >= channel.lastSyncSent + interval) and
            not ((channel.syncSummaryPending or channel.outgoingBuffer.len > 0) and
              now >= channel.lastSyncSent + interval + channel.syncJitter):
          continue
        let jitter = randomSyncJitter(interval)
        if jitter.isErr():
          events.add(TickEvent(channelId: channelId, error: some(jitter.error)))
          continue
        let generated = await wrapMessage(rm, @[], periodicSyncMessageID, channelId, lockHeld = true)
        if generated.isErr():
          events.add(TickEvent(channelId: channelId, error: some(generated.error)))
        elif generated.value.len > 0:
          channel.syncJitter = jitter.get()
          events.add(TickEvent(channelId: channelId, payload: generated.value))
      finally:
        rm.lock.release()
  except CatchableError:
    error "Failed to tick SDS channels", msg = getCurrentExceptionMsg()
    return TickResult(events: events, error: some(SdsErrorCode.internalError))
  return TickResult(events: events)

proc processIncomingBuffer(
    rm: ReliabilityManager, channelId: SdsChannelID
): Future[Result[void, SdsErrorCode]] {.async: (raises: []).} =
  ## Cascade-deliver any buffered messages whose dependencies are now met.
  ## Each `addToHistory` call queues its append/evict on the channel's
  ## pending-history queue; the *caller* (a public protocol op) issues
  ## ONE `tryUpdateHistory` at op end to flush the whole cascade in a
  ## single round-trip.
  try:
    await rm.lock.acquire()
    try:
      if channelId notin rm.channels:
        error "Channel does not exist", channelId = channelId
        return ok()

      let channel = rm.channels[channelId]
      if channel.incomingBuffer.len == 0:
        return ok()

      var processed = initHashSet[SdsMessageID]()
      var readyToProcess = newSeq[SdsMessageID]()

      for msgId, entry in channel.incomingBuffer:
        if entry.missingDeps.len == 0:
          readyToProcess.add(msgId)

      while readyToProcess.len > 0:
        let msgId = readyToProcess.pop()
        if msgId in processed:
          continue

        if msgId in channel.incomingBuffer:
          (await rm.addToHistory(channel.incomingBuffer[msgId].message, channelId)).isOkOr:
            return err(error)
          if not rm.onMessageReady.isNil():
            {.cast(raises: []).}:
              rm.onMessageReady(msgId, channelId)
          processed.incl(msgId)

          for remainingId, entry in channel.incomingBuffer:
            if remainingId notin processed:
              if msgId in entry.missingDeps:
                # Phase 2B: in-memory dep-set shrink only; the parent op
                # (unwrap / markDeps) issues a single trySaveMeta at its
                # end that captures the final incomingBuffer state.
                channel.incomingBuffer[remainingId].missingDeps.excl(msgId)
                if channel.incomingBuffer[remainingId].missingDeps.len == 0:
                  readyToProcess.add(remainingId)

      for msgId in processed:
        # Phase 2B: in-memory deletion only; parent op's trySaveMeta covers
        # the drained buffer state.
        rm.removeIncoming(channelId, channel, msgId)
      ok()
    finally:
      rm.lock.release()
  except CatchableError:
    error "Failed to process incoming buffer",
      channelId = channelId, msg = getCurrentExceptionMsg()
    err(SdsErrorCode.internalError)

proc queueMissingRepairs(
    rm: ReliabilityManager, channelId: SdsChannelID, channel: ChannelContext,
    missingDeps: seq[HistoryEntry], now: Time,
) =
  if rm.participantId.len == 0:
    return
  for dep in missingDeps:
    if dep.messageId notin channel.outgoingRepairBuffer:
      let delay = computeTReq(
        rm.participantId, dep.messageId, rm.config.repairTMin, rm.config.repairTMax,
      )
      let entry = OutgoingRepairEntry(outHistEntry: dep, minTimeRepairReq: now + delay)
      if not rm.addOutgoingRepair(channelId, channel, dep.messageId, entry):
        warn "Outgoing repair buffer budget exhausted, skipping repair request",
          messageId = dep.messageId
        return

proc needsBuffering(
    rm: ReliabilityManager,
    msg: SdsMessage,
    channelId: SdsChannelID,
    channel: ChannelContext,
): bool =
  ## Whether a content message would go to the incoming buffer: a causal
  ## dependency is missing or is itself still buffered.
  if rm.checkDependencies(msg.causalHistory, channelId).len > 0:
    return true
  for dep in msg.causalHistory:
    if dep.messageId in channel.incomingBuffer:
      return true
  false

proc markReceived(channel: ChannelContext, msgId: SdsMessageID) =
  ## Adds a received content message to our bloom filter, which acknowledges
  ## it to its sender. Done only once the message is kept.
  channel.bloomFilter.add(msgId)
  channel.markSyncSummaryChanged()

proc unwrapReceivedMessage*(
    rm: ReliabilityManager,
    message: seq[byte],
    authorizationContext: seq[byte] = @[],
): Future[
    Result[
      tuple[
        message: Option[seq[byte]],
        missingDeps: seq[HistoryEntry],
        channelId: SdsChannelID,
      ],
      SdsErrorCode,
    ]
] {.async: (raises: []).} =
  ## Decodes and optionally authorizes before processing reliability metadata.
  if message.len > MaxMessageSize + MaxMessageMetadataSize:
    return err(SdsErrorCode.messageTooLarge)
  try:
    let channelId = extractChannelId(message).valueOr:
      return err(SdsErrorCode.notSds)

    let msg = deserializeMessage(message).valueOr:
      return err(SdsErrorCode.notSds)
    if msg.content.len > MaxMessageSize or not msg.hasValidFieldLengths() or
        incomingCost(msg) > rm.config.maxIncomingBufferBytesPerChannel:
      return err(SdsErrorCode.messageTooLarge)

    if not rm.authorizer.authorize.isNil():
      let accepted = rm.authorizer.authorize(msg, authorizationContext).valueOr:
        error "Incoming SDS message authorization failed",
          channelId = channelId, messageId = msg.messageId, reason = error
        return err(SdsErrorCode.authorizationFailed)
      if not accepted:
        debug "Incoming SDS message rejected",
          channelId = channelId, messageId = msg.messageId
        return err(SdsErrorCode.messageRejected)

    let isSync = msg.content.len == 0
    if isSync and rm.participantId.len > 0 and msg.senderId == rm.participantId:
      return ok((none(seq[byte]), newSeq[HistoryEntry](), channelId))

    let channel = (await rm.getOrCreateChannel(channelId)).valueOr:
      return err(error)
    channel.lastSyncActivity = getTime()

    # Admission: a message that would need buffering but cannot fit is
    # rejected before any state changes, so it is not acknowledged through our
    # bloom filter and its sender resends it.
    if not isSync and msg.messageId notin channel.messageHistory and
        msg.messageId notin channel.incomingBuffer and
        rm.needsBuffering(msg, channelId, channel) and
        not rm.canBufferIncoming(channelId, incomingCost(msg)):
      debug "Incoming buffer full, rejecting message",
        channelId = channelId, messageId = msg.messageId
      return err(SdsErrorCode.bufferFull)

    # SDS-R: opportunistic repair-buffer cleanup — applies to duplicates too,
    # so rebroadcasts cancel redundant responses on peers that already have the message.
    # Phase 2B: in-memory deletes only; op-end trySaveMeta covers it.
    if not isSync:
      rm.removeOutgoingRepair(channelId, channel, msg.messageId)
      channel.incomingRepairBuffer.del(msg.messageId)

    if not isSync and msg.messageId in channel.messageHistory:
      channel.markSyncSummaryChanged()
      # Duplicate: no history change. Still flush the meta (repair-buffer
      # dels above are mutations) and the history queue (any pending
      # entries from a prior failed write get retried here too).
      await rm.trySaveMeta(channelId, channel)
      await rm.tryUpdateHistory(channelId)
      return ok((some(msg.content), @[], channelId))

    (await rm.updateLamportTimestamp(msg.lamportTimestamp, channelId)).isOkOr:
      return err(error)
    (await rm.reviewAckStatus(msg)).isOkOr:
      return err(error)

    # SDS-R: process incoming repair requests from this message. We can only
    # answer for messages we have actually delivered (i.e. that live in
    # messageHistory) — buffered-but-undelivered messages are not in a state
    # to confidently rebroadcast.
    let now = getTime()
    for repairEntry in msg.repairRequest:
      # Remove from our own outgoing repair buffer (someone else is also requesting).
      # Phase 2B: in-memory delete only; op-end trySaveMeta covers it.
      rm.removeOutgoingRepair(channelId, channel, repairEntry.messageId)
      if repairEntry.messageId in channel.messageHistory and rm.participantId.len > 0 and
          repairEntry.senderId.len > 0:
        if isInResponseGroup(
          rm.participantId, repairEntry.senderId, repairEntry.messageId,
          rm.config.numResponseGroups,
        ):
          let serialized =
            serializeMessage(channel.messageHistory[repairEntry.messageId])
          if serialized.isOk():
            let tResp = computeTResp(
              rm.participantId, repairEntry.senderId, repairEntry.messageId,
              rm.config.repairTMax,
            )
            let inEntry = IncomingRepairEntry(
              inHistEntry: repairEntry,
              cachedMessage: serialized.get(),
              minTimeRepairResp: now + tResp,
            )
            # Phase 2B: in-memory insert only; op-end trySaveMeta covers it.
            if repairEntry.messageId notin channel.incomingRepairBuffer or
                inEntry.minTimeRepairResp <
                  channel.incomingRepairBuffer[repairEntry.messageId].minTimeRepairResp:
              channel.incomingRepairBuffer[repairEntry.messageId] = inEntry

    var missingDeps = rm.checkDependencies(msg.causalHistory, channelId)
    var evictedFrom: seq[SdsChannelID]

    if isSync:
      if missingDeps.len > 0:
        if not rm.onMissingDependencies.isNil():
          {.cast(raises: []).}:
            rm.onMissingDependencies(msg.messageId, missingDeps, channelId)

        # A sync is never buffered, but its missing content dependencies
        # still need to be fetched and may be requested through SDS-R.
        rm.queueMissingRepairs(channelId, channel, missingDeps, now)
    elif missingDeps.len == 0:
      var depsInBuffer = false
      for msgId, entry in channel.incomingBuffer.pairs():
        if msgId in msg.causalHistory.getMessageIds():
          depsInBuffer = true
          break
      if depsInBuffer:
        let entry =
          IncomingMessage.init(
            message = msg,
            missingDeps = initHashSet[SdsMessageID](),
          )
        # Phase 2B: in-memory insert only; op-end trySaveMeta covers it.
        evictedFrom = rm.addIncoming(channelId, channel, entry).valueOr:
          return err(error)
        channel.markReceived(msg.messageId)
      else:
        channel.markReceived(msg.messageId)
        (await rm.addToHistory(msg, channelId)).isOkOr:
          return err(error)
        # Unblock any buffered messages that were waiting on this one.
        for pendingId, entry in channel.incomingBuffer:
          if msg.messageId in entry.missingDeps:
            channel.incomingBuffer[pendingId].missingDeps.excl(msg.messageId)
        # Cascade — addToHistory calls within processIncomingBuffer queue
        # their entries on the channel's pending-history queue, flushed
        # by the single op-end tryUpdateHistory below.
        (await rm.processIncomingBuffer(channelId)).isOkOr:
          return err(error)
        if not rm.onMessageReady.isNil():
          {.cast(raises: []).}:
            rm.onMessageReady(msg.messageId, channelId)
    else:
      let entry = IncomingMessage.init(
        message = msg,
        missingDeps = missingDeps.getMessageIds().toHashSet(),
      )
      # Phase 2B: in-memory insert only; op-end trySaveMeta covers it.
      evictedFrom = rm.addIncoming(channelId, channel, entry).valueOr:
        return err(error)
      channel.markReceived(msg.messageId)
      if not rm.onMissingDependencies.isNil():
        {.cast(raises: []).}:
          rm.onMissingDependencies(msg.messageId, missingDeps, channelId)

      # SDS-R: add missing deps to outgoing repair buffer
      rm.queueMissingRepairs(channelId, channel, missingDeps, now)

    # Op end: one meta snapshot + one history flush, paired under the
    # lock. The flush is the single point where any cascade-driven
    # appends/evicts hit disk (R2 queue absorbs failures).
    await rm.trySaveMeta(channelId, channel)
    for id in evictedFrom:
      if id != channelId and id in rm.channels:
        await rm.trySaveMeta(id, rm.channels[id])
    await rm.tryUpdateHistory(channelId)

    let payload = if isSync: none(seq[byte]) else: some(msg.content)
    return ok((payload, missingDeps, channelId))
  except CatchableError:
    error "Failed to unwrap message", msg = getCurrentExceptionMsg()
    return err(SdsErrorCode.deserializationError)

proc markDependenciesMet*(
    rm: ReliabilityManager, messageIds: seq[SdsMessageID], channelId: SdsChannelID
): Future[Result[void, SdsErrorCode]] {.async: (raises: []).} =
  ## Marks the specified message dependencies as met.
  try:
    if channelId notin rm.channels:
      return err(SdsErrorCode.invalidArgument)

    let channel = rm.channels[channelId]

    for msgId in messageIds:
      if not channel.bloomFilter.contains(msgId):
        channel.bloomFilter.add(msgId)
        channel.markSyncSummaryChanged()

      # Phase 2B: in-memory dep-set shrink + repair-buffer dels only; the
      # op-end trySaveMeta below covers all mutations atomically.
      for pendingId, entry in channel.incomingBuffer:
        if msgId in entry.missingDeps:
          channel.incomingBuffer[pendingId].missingDeps.excl(msgId)

      # SDS-R: clear from repair buffers (dependency now met).
      rm.removeOutgoingRepair(channelId, channel, msgId)
      channel.incomingRepairBuffer.del(msgId)

    (await rm.processIncomingBuffer(channelId)).isOkOr:
      return err(error)

    # Op end: one meta snapshot + one history flush, paired under the lock.
    # The flush covers any cascade-driven appends/evicts queued during
    # processIncomingBuffer.
    if channelId in rm.channels:
      await rm.trySaveMeta(channelId, rm.channels[channelId])
      await rm.tryUpdateHistory(channelId)
    return ok()
  except CatchableError:
    error "Failed to mark dependencies as met",
      channelId = channelId, msg = getCurrentExceptionMsg()
    return err(SdsErrorCode.internalError)

proc setCallbacks*(
    rm: ReliabilityManager,
    onMessageReady: MessageReadyCallback,
    onMessageSent: MessageSentCallback,
    onMissingDependencies: MissingDependenciesCallback,
    onRetrievalHint: RetrievalHintProvider = nil,
    onRepairReady: RepairReadyCallback = nil,
    onMessageExpired: MessageExpiredCallback = nil,
    onChannelRetrievalHint: ChannelRetrievalHintProvider = nil,
) {.async: (raises: []).} =
  ## Sets the callback functions for various events in the ReliabilityManager.
  try:
    await rm.lock.acquire()
    try:
      rm.onMessageReady = onMessageReady
      rm.onMessageSent = onMessageSent
      rm.onMissingDependencies = onMissingDependencies
      rm.onRetrievalHint = onRetrievalHint
      rm.onChannelRetrievalHint = onChannelRetrievalHint
      rm.onRepairReady = onRepairReady
      rm.onMessageExpired = onMessageExpired
    finally:
      rm.lock.release()
  except CatchableError:
    error "Failed to set callbacks", msg = getCurrentExceptionMsg()

proc setAuthorizer*(
    rm: ReliabilityManager, authorizer: Authorizer
): Future[Result[void, SdsErrorCode]] {.async: (raises: []).} =
  ## Sets the manager-wide authorization policy for incoming messages.
  try:
    await rm.lock.acquire()
    try:
      rm.authorizer = authorizer
    finally:
      rm.lock.release()
    return ok()
  except CatchableError:
    error "Failed to set authorizer", msg = getCurrentExceptionMsg()
    return err(SdsErrorCode.internalError)

proc checkUnacknowledgedMessages(
    rm: ReliabilityManager, channelId: SdsChannelID
): Future[Result[void, SdsErrorCode]] {.async: (raises: []).} =
  ## Persistence model (PLAN_SNAPSHOT_PERSISTENCE.md phase 2.2): per-entry
  ## saveOutgoing / removeOutgoing calls are replaced by a single
  ## `trySaveMeta` at the end of the pass, *only* if the buffer actually
  ## changed (resend-attempt incremented, or entry expired). Failure is
  ## logged but does not abort the pass — next tick reissues a fresh
  ## snapshot.
  try:
    await rm.lock.acquire()
    try:
      if channelId notin rm.channels:
        error "Channel does not exist", channelId = channelId
        return ok()

      let channel = rm.channels[channelId]
      let now = getTime()
      var newOutgoingBuffer: seq[UnacknowledgedMessage] = @[]
      var dirty = false

      for unackMsg in channel.outgoingBuffer:
        let elapsed = now - unackMsg.sendTime
        if elapsed > rm.config.resendInterval:
          if unackMsg.resendAttempts < rm.config.maxResendAttempts:
            var updatedMsg = unackMsg
            updatedMsg.resendAttempts += 1
            updatedMsg.sendTime = now
            newOutgoingBuffer.add(updatedMsg)
            dirty = true
          else:
            debug "giving up on unacknowledged message",
              messageId = unackMsg.message.messageId, channelId,
              attempts = unackMsg.resendAttempts
            if not rm.onMessageExpired.isNil():
              {.cast(raises: []).}:
                rm.onMessageExpired(unackMsg.message.messageId, channelId)
            dirty = true # entry dropped from newOutgoingBuffer
        else:
          newOutgoingBuffer.add(unackMsg)

      channel.outgoingBuffer = newOutgoingBuffer
      if dirty:
        await rm.trySaveMeta(channelId, channel)
      ok()
    finally:
      rm.lock.release()
  except CatchableError:
    error "Failed to check unacknowledged messages",
      channelId = channelId, msg = getCurrentExceptionMsg()
    err(SdsErrorCode.internalError)

proc expireIncomingBuffer(
    rm: ReliabilityManager, channelId: SdsChannelID
): Future[Result[void, SdsErrorCode]] {.async: (raises: []).} =
  ## Drops buffered messages older than `maxIncomingBufferAge`: their missing
  ## dependencies are treated as irretrievably lost, as the SDS spec allows.
  if rm.config.maxIncomingBufferAge <= initDuration():
    return ok()
  try:
    await rm.lock.acquire()
    try:
      let channel = rm.channels.getOrDefault(channelId)
      if channel.isNil():
        return ok()
      let now = getTime()
      var expired: seq[SdsMessageID]
      for msgId, entry in channel.incomingBuffer:
        if now - entry.bufferedAt > rm.config.maxIncomingBufferAge:
          expired.add(msgId)
      if expired.len == 0:
        return ok()
      for msgId in expired:
        info "Dropping buffered message, its dependencies are irretrievably lost",
          channelId = channelId, messageId = msgId
        rm.removeIncoming(channelId, channel, msgId)
      await rm.trySaveMeta(channelId, channel)
      ok()
    finally:
      rm.lock.release()
  except CatchableError:
    error "Failed to expire buffered messages",
      channelId = channelId, msg = getCurrentExceptionMsg()
    err(SdsErrorCode.internalError)

proc runBufferSweep*(
    rm: ReliabilityManager
): Future[Result[void, SdsErrorCode]] {.async: (raises: []).} =
  ## Runs one pass of the outgoing-message, incoming-buffer and bloom-filter
  ## maintenance sweep.
  try:
    for channelId, channel in rm.channels:
      # Background maintenance has no caller to return to: a persistence
      # error is logged (by reliabilityErr) and the sweep continues; the
      # next tick retries.
      discard await rm.checkUnacknowledgedMessages(channelId)
      discard await rm.expireIncomingBuffer(channelId)
      await rm.cleanBloomFilter(channelId)
    ok()
  except CatchableError:
    error "Error in buffer sweep", msg = getCurrentExceptionMsg()
    err(SdsErrorCode.internalError)

proc periodicBufferSweep(rm: ReliabilityManager) {.async: (raises: [CancelledError]).} =
  while true:
    discard await rm.runBufferSweep()
    await sleepAsync(chronos.milliseconds(rm.config.bufferSweepInterval.inMilliseconds))

proc runRepairSweep*(
    rm: ReliabilityManager
): Future[Result[void, SdsErrorCode]] {.async: (raises: []).} =
  ## SDS-R: Runs a single pass of the repair sweep.
  ## - Incoming: fires onRepairReady for expired T_resp entries and removes them
  ## - Outgoing: drops entries past T_max window
  ## Exposed so it can be driven directly in tests; also invoked by periodicRepairSweep.
  ## Acquires rm.lock so the repair buffers cannot be observed mid-mutation by
  ## a concurrent wrapOutgoingMessage / unwrapReceivedMessage on another task.
  ##
  ## Persistence model (PLAN_SNAPSHOT_PERSISTENCE.md phase 2.1): per-entry
  ## removeIncomingRepair / removeOutgoingRepair calls are replaced by a
  ## single `trySaveMeta` per *dirty* channel at the end of that channel's
  ## sweep. A persistence failure is logged but DOES NOT abort the sweep —
  ## in-memory state is the source of truth and the next op (or sweep tick)
  ## will issue a fresh self-contained snapshot.
  try:
    await rm.lock.acquire()
    try:
      let now = getTime()
      for channelId, channel in rm.channels:
        var dirty = false
        try:
          # Check incoming repair buffer for expired T_resp (time to rebroadcast)
          var toRebroadcast: seq[SdsMessageID] = @[]
          for msgId, entry in channel.incomingRepairBuffer:
            if now >= entry.minTimeRepairResp:
              toRebroadcast.add(msgId)

          for msgId in toRebroadcast:
            let entry = channel.incomingRepairBuffer[msgId]
            channel.incomingRepairBuffer.del(msgId)
            dirty = true
            if not rm.onRepairReady.isNil():
              {.cast(raises: []).}:
                rm.onRepairReady(entry.cachedMessage, channelId)

          # Drop expired outgoing repair entries past T_max
          var toRemove: seq[SdsMessageID] = @[]
          let tMaxDuration = rm.config.repairTMax
          for msgId, entry in channel.outgoingRepairBuffer:
            if now - entry.minTimeRepairReq > tMaxDuration:
              toRemove.add(msgId)
          for msgId in toRemove:
            rm.removeOutgoingRepair(channelId, channel, msgId)
            dirty = true
        except CatchableError:
          error "Error in repair sweep for channel",
            channelId = channelId, msg = getCurrentExceptionMsg()
        # Snapshot only if this channel actually mutated. Skipping the call
        # when clean honours the dirty-flag guard in ANALYSIS_SNAPSHOT_SAVE_POINTS
        # — otherwise an idle node still issues 0.2 saves/s/channel just
        # because the periodic sweep ran.
        if dirty:
          await rm.trySaveMeta(channelId, channel)
      ok()
    finally:
      rm.lock.release()
  except CatchableError:
    error "Error in repair sweep", msg = getCurrentExceptionMsg()
    err(SdsErrorCode.internalError)

proc periodicRepairSweep(rm: ReliabilityManager) {.async: (raises: [CancelledError]).} =
  ## SDS-R: Periodically checks repair buffers for expired entries.
  while true:
    try:
      # Background maintenance: log a failed pass and retry next tick.
      discard await rm.runRepairSweep()
    except CatchableError:
      error "Error in periodic repair sweep", msg = getCurrentExceptionMsg()
    await sleepAsync(chronos.milliseconds(rm.config.repairSweepInterval.inMilliseconds))

proc startPeriodicTasks*(rm: ReliabilityManager) =
  ## Starts the periodic background tasks (buffer sweep and SDS-R repair
  ## sweep). The futures are kept on the manager so `cleanup`
  ## can cancel them — without that, the loops would outlive a cleaned-up
  ## manager and keep firing against cleared state.
  rm.periodicTasks.add(FutureBase(rm.periodicBufferSweep()))
  rm.periodicTasks.add(FutureBase(rm.periodicRepairSweep()))

proc resetReliabilityManager*(
    rm: ReliabilityManager
): Future[Result[void, SdsErrorCode]] {.async: (raises: []).} =
  ## Resets the ReliabilityManager to its initial state.
  try:
    await rm.lock.acquire()
    try:
      try:
        for channelId, channel in rm.channels:
          (await rm.dropChannelFromPersistence(channelId)).isOkOr:
            return err(error)
          channel.lamportTimestamp = 0
          channel.messageHistory.clear()
          channel.outgoingBuffer.setLen(0)
          rm.clearBuffers(channelId, channel)
          channel.pendingHistoryAppends.clear()
          channel.pendingHistoryEvicts.clear()
          channel.bloomFilter = RollingBloomFilter.init(
            rm.config.bloomFilterCapacity, rm.config.bloomFilterErrorRate
          )
        rm.channels.clear()
        return ok()
      except CatchableError:
        error "Failed to reset ReliabilityManager", msg = getCurrentExceptionMsg()
        return err(SdsErrorCode.internalError)
    finally:
      rm.lock.release()
  except CatchableError:
    error "Failed to reset ReliabilityManager (lock)", msg = getCurrentExceptionMsg()
    return err(SdsErrorCode.internalError)
