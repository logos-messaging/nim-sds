import std/sets
import ./sds_message_id
import ./sds_message
export sds_message_id, sds_message

type IncomingMessage* {.requiresInit.} = object
  message*: SdsMessage
  missingDeps*: HashSet[SdsMessageID]
  wireSize*: int ## Bytes charged to the incoming buffer budget.
  bufferSeq*: uint64 ## Arrival order across all channels, for eviction.

proc init*(
    T: type IncomingMessage,
    message: SdsMessage,
    missingDeps: HashSet[SdsMessageID],
    wireSize: int = 0,
): T =
  return T(message: message, missingDeps: missingDeps, wireSize: wireSize, bufferSeq: 0)
