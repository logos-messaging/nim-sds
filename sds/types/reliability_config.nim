import std/times
import chronicles

const
  DefaultMaxMessageHistory* = 500
  DefaultMaxCausalHistory* = 10
  DefaultResendInterval* = initDuration(seconds = 60)
  DefaultMaxResendAttempts* = 5
  DefaultSyncMessageInterval* = initDuration(seconds = 30)
  DefaultBufferSweepInterval* = initDuration(seconds = 60)
  DefaultRepairTMin* = initDuration(seconds = 30)
  DefaultRepairTMax* = initDuration(seconds = 300)
  DefaultNumResponseGroups* = 1
  DefaultMaxRepairRequests* = 3
  DefaultRepairSweepInterval* = initDuration(seconds = 5)
  DefaultMaxIncomingBufferBytes* = 32 * 1024 * 1024
  DefaultMaxIncomingBufferBytesPerChannel* = 8 * 1024 * 1024
  DefaultMinIncomingBufferBytesPerChannel* = 256 * 1024
  DefaultMaxOutgoingRepairBufferBytes* = 4 * 1024 * 1024
  DefaultMaxOutgoingRepairBufferBytesPerChannel* = 256 * 1024
  DefaultMinOutgoingRepairBufferBytesPerChannel* = 32 * 1024
  DefaultMaxIncomingBufferAge* = initDuration(minutes = 10)
  MaxMessageSize* = 1024 * 1024 # 1 MB
  MaxMessageMetadataSize* = 64 * 1024
  MaxMessageIdLength* = 128
  MaxChannelIdLength* = 256
  MaxHistoryEntries* = 256
  MaxSenderIdLength* = 256
  MaxRetrievalHintLength* = 1024
  AllocationOverheadBytes* = 48
    ## Estimated heap cost of one string or seq beyond its payload.
  EntryOverheadBytes* = 256
    ## Estimated cost of one buffer entry beyond its fields: object and table slot.

import ./rolling_bloom_filter
export rolling_bloom_filter

type ReliabilityConfig* {.requiresInit.} = object
  bloomFilterCapacity*: int
  bloomFilterErrorRate*: float
  maxMessageHistory*: int
  maxCausalHistory*: int
  resendInterval*: Duration
  maxResendAttempts*: int
  syncMessageInterval*: Duration
  bufferSweepInterval*: Duration
  ## SDS-R config
  repairTMin*: Duration
  repairTMax*: Duration
  numResponseGroups*: int
  maxRepairRequests*: int
  repairSweepInterval*: Duration
  maxIncomingBufferBytes*: int
    ## Estimated memory of messages buffered for missing dependencies, across
    ## all channels. Past this, the channel using the most drops its oldest.
  maxIncomingBufferBytesPerChannel*: int
    ## Share of `maxIncomingBufferBytes` one channel may use. Past this, the
    ## channel drops its oldest message. A received message whose estimated
    ## memory exceeds it is rejected.
  minIncomingBufferBytesPerChannel*: int
    ## Bytes of a channel's buffer that other channels cannot evict.
  maxOutgoingRepairBufferBytes*: int
    ## Estimated memory of missing dependencies queued for SDS-R repair,
    ## across all channels. Past this, the channel using the most drops one.
  maxOutgoingRepairBufferBytesPerChannel*: int
    ## Share of `maxOutgoingRepairBufferBytes` one channel may use.
  minOutgoingRepairBufferBytesPerChannel*: int
  maxIncomingBufferAge*: Duration
    ## How long a message may wait for missing dependencies before they are
    ## treated as irretrievably lost and it is dropped. Zero disables it.
    ## Bytes of a channel's repair requests that other channels cannot evict.

proc init*(
    T: type ReliabilityConfig,
    bloomFilterCapacity: int = DefaultBloomFilterCapacity,
    bloomFilterErrorRate: float = DefaultBloomFilterErrorRate,
    maxMessageHistory: int = DefaultMaxMessageHistory,
    maxCausalHistory: int = DefaultMaxCausalHistory,
    resendInterval: Duration = DefaultResendInterval,
    maxResendAttempts: int = DefaultMaxResendAttempts,
    syncMessageInterval: Duration = DefaultSyncMessageInterval,
    bufferSweepInterval: Duration = DefaultBufferSweepInterval,
    repairTMin: Duration = DefaultRepairTMin,
    repairTMax: Duration = DefaultRepairTMax,
    numResponseGroups: int = DefaultNumResponseGroups,
    maxRepairRequests: int = DefaultMaxRepairRequests,
    repairSweepInterval: Duration = DefaultRepairSweepInterval,
    maxIncomingBufferBytes: int = DefaultMaxIncomingBufferBytes,
    maxIncomingBufferBytesPerChannel: int = DefaultMaxIncomingBufferBytesPerChannel,
    minIncomingBufferBytesPerChannel: int = DefaultMinIncomingBufferBytesPerChannel,
    maxOutgoingRepairBufferBytes: int = DefaultMaxOutgoingRepairBufferBytes,
    maxOutgoingRepairBufferBytesPerChannel: int =
      DefaultMaxOutgoingRepairBufferBytesPerChannel,
    minOutgoingRepairBufferBytesPerChannel: int =
      DefaultMinOutgoingRepairBufferBytesPerChannel,
    maxIncomingBufferAge: Duration = DefaultMaxIncomingBufferAge,
): T =
  # Bloom is rebuilt by replaying messageHistory on restart and is also the
  # outgoing summary peers see. A bloom smaller than the log causes continuous
  # clean() churn and incomplete summaries to peers, with no compensating gain.
  if maxMessageHistory > bloomFilterCapacity:
    warn "maxMessageHistory > bloomFilterCapacity will cause continuous bloom rebuilds and incomplete summaries to peers; reduce maxMessageHistory or increase bloomFilterCapacity unless you have a specific reason",
      maxMessageHistory = maxMessageHistory, bloomFilterCapacity = bloomFilterCapacity
  if bloomFilterErrorRate > 0.0 and bloomFilterErrorRate < MinBloomFilterErrorRate:
    warn "bloomFilterErrorRate below the minimum is raised to the minimum",
      bloomFilterErrorRate = bloomFilterErrorRate,
      minBloomFilterErrorRate = MinBloomFilterErrorRate
  if maxCausalHistory > MaxHistoryEntries or maxRepairRequests > MaxHistoryEntries:
    warn "maxCausalHistory and maxRepairRequests are capped at MaxHistoryEntries, which peers enforce",
      maxCausalHistory = maxCausalHistory,
      maxRepairRequests = maxRepairRequests,
      maxHistoryEntries = MaxHistoryEntries
  let
    incomingMax = max(maxIncomingBufferBytes, 0)
    incomingShare = clamp(maxIncomingBufferBytesPerChannel, 0, incomingMax)
    repairMax = max(maxOutgoingRepairBufferBytes, 0)
    repairShare = clamp(maxOutgoingRepairBufferBytesPerChannel, 0, repairMax)
  return T(
    bloomFilterCapacity: bloomFilterCapacity,
    bloomFilterErrorRate: bloomFilterErrorRate,
    maxMessageHistory: maxMessageHistory,
    maxCausalHistory: min(maxCausalHistory, MaxHistoryEntries),
    resendInterval: resendInterval,
    maxResendAttempts: maxResendAttempts,
    syncMessageInterval: syncMessageInterval,
    bufferSweepInterval: bufferSweepInterval,
    repairTMin: repairTMin,
    repairTMax: repairTMax,
    numResponseGroups: numResponseGroups,
    maxRepairRequests: min(maxRepairRequests, MaxHistoryEntries),
    repairSweepInterval: repairSweepInterval,
    maxIncomingBufferBytes: incomingMax,
    maxIncomingBufferBytesPerChannel: incomingShare,
    minIncomingBufferBytesPerChannel:
      clamp(minIncomingBufferBytesPerChannel, 0, incomingShare),
    maxOutgoingRepairBufferBytes: repairMax,
    maxOutgoingRepairBufferBytesPerChannel: repairShare,
    minOutgoingRepairBufferBytesPerChannel:
      clamp(minOutgoingRepairBufferBytesPerChannel, 0, repairShare),
    maxIncomingBufferAge: maxIncomingBufferAge,
  )
