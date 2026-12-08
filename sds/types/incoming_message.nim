import std/sets
import ./sds_message_id
import ./sds_message
export sds_message_id, sds_message

type IncomingMessage* {.requiresInit.} = object
  message*: SdsMessage
  missingDeps*: HashSet[SdsMessageID]
  costBytes*: int ## Estimated memory charged to the incoming buffer budget.
  bufferSeq*: uint64 ## Arrival order, for eviction.

proc init*(
    T: type IncomingMessage, message: SdsMessage, missingDeps: HashSet[SdsMessageID]
): T =
  return T(message: message, missingDeps: missingDeps, costBytes: 0, bufferSeq: 0)
