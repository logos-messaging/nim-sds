import std/[sets, times]
import ./sds_message_id
import ./sds_message
export sds_message_id, sds_message

type IncomingMessage* {.requiresInit.} = object
  message*: SdsMessage
  missingDeps*: HashSet[SdsMessageID]
  costBytes*: int ## Estimated memory charged to the incoming buffer budget.
  bufferSeq*: uint64 ## Arrival order, for eviction.
  bufferedAt*: Time
    ## When the message entered the buffer, for the age sweep. Not persisted:
    ## a message restored from a snapshot is aged from the restore.

proc init*(
    T: type IncomingMessage, message: SdsMessage, missingDeps: HashSet[SdsMessageID]
): T =
  return T(
    message: message,
    missingDeps: missingDeps,
    costBytes: 0,
    bufferSeq: 0,
    bufferedAt: Time(),
  )
