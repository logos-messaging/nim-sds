import std/[json, unittest]
import sds
import ../library/json_responses

suite "libsds error responses":
  test "errorResponse carries code and message":
    let response =
      parseJson(errorResponse(SdsErrorCode.notSds, "payload is not an SDS message"))

    check:
      response.len == 2
      response["code"].getStr() == "not_sds"
      response["message"].getStr() == "payload is not an SDS message"

  test "SdsErrorCode strings are the codes":
    # The array is indexed by SdsErrorCode, so a new value fails to compile
    # here until the table lists its code.
    const expected: array[SdsErrorCode, string] = [
      SdsErrorCode.invalidArgument: "invalid_argument",
      SdsErrorCode.outOfMemory: "out_of_memory",
      SdsErrorCode.internalError: "internal_error",
      SdsErrorCode.serializationError: "serialization_error",
      SdsErrorCode.deserializationError: "deserialization_error",
      SdsErrorCode.messageTooLarge: "message_too_large",
      SdsErrorCode.persistenceError: "persistence_error",
      SdsErrorCode.messageRejected: "message_rejected",
      SdsErrorCode.authorizationFailed: "authorization_failed",
      SdsErrorCode.channelLoadCorrupt: "channel_load_corrupt",
      SdsErrorCode.notSds: "not_sds",
      SdsErrorCode.bufferFull: "buffer_full",
    ]

    for error in SdsErrorCode:
      check $error == expected[error]

  test "unwrap decode failure is not_sds":
    let response = parseJson(
      reliabilityErrorResponse(SdsErrorCode.notSds, "error processing unwrap request")
    )

    check:
      response["code"].getStr() == "not_sds"
      response["message"].getStr() == "error processing unwrap request: notSds"

  test "channelLoadCorruptResponse carries code, message and channelIdBase64":
    let response = parseJson(channelLoadCorruptResponse("channel\x00id"))

    check:
      response.len == 3
      response["code"].getStr() == "channel_load_corrupt"
      response["message"].getStr() == "persisted channel data could not be decoded"
      response["channelIdBase64"].getStr() == "Y2hhbm5lbABpZA=="

  test "other deserialization errors keep deserialization_error":
    let response = parseJson(
      reliabilityErrorResponse(
        SdsErrorCode.deserializationError, "error processing wrap request"
      )
    )

    check:
      response["code"].getStr() == "deserialization_error"
      response["message"].getStr() ==
        "error processing wrap request: deserializationError"
