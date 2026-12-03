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
  DefaultMaxIncomingBufferMessages* = 10_000
  DefaultMaxOutgoingRepairBufferBytes* = 1024 * 1024
  DefaultMaxOutgoingRepairBufferBytesPerChannel* = 64 * 1024
  MaxMessageSize* = 1024 * 1024 # 1 MB
  MaxMessageMetadataSize* = 64 * 1024
  MaxMessageIdLength* = 128
  MaxChannelIdLength* = 256
  MaxHistoryEntries* = 256
  MaxSenderIdLength* = 256
  MaxRetrievalHintLength* = 1024
  RepairEntryOverhead* = 64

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
    ## Wire bytes of messages buffered for missing dependencies, across all
    ## channels. The oldest buffered message is dropped past this.
  maxIncomingBufferMessages*: int
    ## Messages buffered for missing dependencies, across all channels.
  maxOutgoingRepairBufferBytes*: int
    ## Bytes of missing dependencies queued for SDS-R repair, across all
    ## channels. New ones are skipped past this.
  maxOutgoingRepairBufferBytesPerChannel*: int
    ## Share of `maxOutgoingRepairBufferBytes` one channel may use.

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
    maxIncomingBufferMessages: int = DefaultMaxIncomingBufferMessages,
    maxOutgoingRepairBufferBytes: int = DefaultMaxOutgoingRepairBufferBytes,
    maxOutgoingRepairBufferBytesPerChannel: int =
      DefaultMaxOutgoingRepairBufferBytesPerChannel,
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
    maxIncomingBufferBytes: maxIncomingBufferBytes,
    maxIncomingBufferMessages: max(maxIncomingBufferMessages, 1),
    maxOutgoingRepairBufferBytes: maxOutgoingRepairBufferBytes,
    maxOutgoingRepairBufferBytesPerChannel: maxOutgoingRepairBufferBytesPerChannel,
  )
