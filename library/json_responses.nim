import std/[base64, json, jsonutils, options]
import sds

type SdsErrorCode* {.pure.} = enum
  ## Hosts match on the code; the message text may change.
  notSds = "not_sds"
  messageRejected = "message_rejected"
  authorizationFailed = "authorization_failed"
  channelLoadCorrupt = "channel_load_corrupt"
  invalidArgument = "invalid_argument"
  outOfMemory = "out_of_memory"
  internalError = "internal_error"
  serializationError = "serialization_error"
  deserializationError = "deserialization_error"
  messageTooLarge = "message_too_large"
  persistenceError = "persistence_error"

func errorCode*(error: ReliabilityError): SdsErrorCode =
  return
    case error
    of ReliabilityError.reInvalidArgument: SdsErrorCode.invalidArgument
    of ReliabilityError.reOutOfMemory: SdsErrorCode.outOfMemory
    of ReliabilityError.reInternalError: SdsErrorCode.internalError
    of ReliabilityError.reSerializationError: SdsErrorCode.serializationError
    of ReliabilityError.reDeserializationError: SdsErrorCode.deserializationError
    of ReliabilityError.reMessageTooLarge: SdsErrorCode.messageTooLarge
    of ReliabilityError.rePersistenceError: SdsErrorCode.persistenceError
    of ReliabilityError.reMessageRejected: SdsErrorCode.messageRejected
    of ReliabilityError.reAuthorizationError: SdsErrorCode.authorizationFailed
    of ReliabilityError.reChannelLoadCorrupt: SdsErrorCode.channelLoadCorrupt

proc errorNode*(code: SdsErrorCode, message: string): JsonNode =
  ## Returns a JsonNode so that callers can add fields before serializing.
  return %*{"code": $code, "message": message}

proc errorResponse*(code: SdsErrorCode, message: string): string =
  return $errorNode(code, message)

proc reliabilityErrorResponse*(error: ReliabilityError, context: string): string =
  # Bindings still match the error's name in the message.
  return errorResponse(errorCode(error), context & ": " & $error)

proc unwrapErrorResponse*(error: ReliabilityError): string =
  const context = "error processing unwrap request"
  # unwrapReceivedMessage also returns this for any exception, which is then
  # reported as not_sds too.
  if error == ReliabilityError.reDeserializationError:
    return errorResponse(SdsErrorCode.notSds, context & ": " & $error)
  return reliabilityErrorResponse(error, context)

proc channelLoadCorruptResponse*(channelId: SdsChannelID): string =
  var node = errorNode(
    SdsErrorCode.channelLoadCorrupt, "persisted channel data could not be decoded"
  )
  # Channel identifiers are wire bytes and need not be valid UTF-8.
  node["channelIdBase64"] = %encode(channelId)
  return $node

proc toJsonHook(event: TickEvent): JsonNode =
  result = newJObject()
  result["channelId"] = toJson(event.channelId)
  if event.error.isSome():
    result["error"] = toJson($event.error.get())
  else:
    result["payload"] = toJson(encode(event.payload))

proc toJsonHook(tick: TickResult): JsonNode =
  result = newJObject()
  result["events"] = toJson(tick.events)
  if tick.error.isSome():
    result["error"] = toJson($tick.error.get())

proc tickResponse*(tick: TickResult): string =
  return $toJson(tick)

proc unwrapResponse*(
    message: Option[seq[byte]], missingDeps: seq[HistoryEntry], channelId: SdsChannelID
): string =
  var node = newJObject()
  node["message"] =
    if message.isSome():
      %*encode(message.get())
    else:
      newJNull()
  node["channelId"] = %*channelId
  var missingDepsNode = newJArray()
  for dep in missingDeps:
    var depNode = newJObject()
    depNode["messageId"] = %*dep.messageId
    depNode["retrievalHint"] = %*encode(dep.retrievalHint)
    missingDepsNode.add(depNode)
  node["missingDeps"] = missingDepsNode
  return $node
