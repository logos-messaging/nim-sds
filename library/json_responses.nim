import std/[base64, enumutils, json, jsonutils, options]
import sds

proc errorNode*(error: SdsErrorCode, message: string): JsonNode =
  ## Returns a JsonNode so that callers can add fields before serializing.
  return %*{"code": $error, "message": message}

proc errorResponse*(error: SdsErrorCode, message: string): string =
  return $errorNode(error, message)

proc reliabilityErrorResponse*(error: SdsErrorCode, context: string): string =
  # $error is the code; the message names the enum value instead.
  return errorResponse(error, context & ": " & symbolName(error))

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
