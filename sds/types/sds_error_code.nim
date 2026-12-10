type SdsErrorCode* {.pure.} = enum
  ## Each string is the stable error code that libsds sends to hosts.
  invalidArgument = "invalid_argument"
  outOfMemory = "out_of_memory"
  internalError = "internal_error"
  serializationError = "serialization_error"
  deserializationError = "deserialization_error"
  messageTooLarge = "message_too_large"
  persistenceError = "persistence_error"
    ## A persistence backend operation (read or write) failed.
  messageRejected = "message_rejected" ## The authorizer denied the incoming message.
  authorizationFailed = "authorization_failed"
    ## The authorizer could not authorize the incoming message.
  channelLoadCorrupt = "channel_load_corrupt"
    ## Persisted channel data could not be decoded.
  notSds = "not_sds" ## The payload is not an SDS message.
  bufferFull = "buffer_full"
    ## The message needs buffering for missing dependencies and the incoming
    ## buffer has no room for it. It was not processed; the sender resends it.
