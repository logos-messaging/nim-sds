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

  test "errorCode maps every ReliabilityError":
    # The array is indexed by ReliabilityError, so a new value fails to compile
    # here until the table lists its code.
    const expected: array[ReliabilityError, SdsErrorCode] = [
      ReliabilityError.reInvalidArgument: SdsErrorCode.invalidArgument,
      ReliabilityError.reOutOfMemory: SdsErrorCode.outOfMemory,
      ReliabilityError.reInternalError: SdsErrorCode.internalError,
      ReliabilityError.reSerializationError: SdsErrorCode.serializationError,
      ReliabilityError.reDeserializationError: SdsErrorCode.deserializationError,
      ReliabilityError.reMessageTooLarge: SdsErrorCode.messageTooLarge,
      ReliabilityError.rePersistenceError: SdsErrorCode.persistenceError,
      ReliabilityError.reMessageRejected: SdsErrorCode.messageRejected,
      ReliabilityError.reAuthorizationError: SdsErrorCode.authorizationFailed,
    ]

    for error in ReliabilityError:
      check errorCode(error) == expected[error]

  test "unwrap deserialization error is not_sds":
    let response =
      parseJson(unwrapErrorResponse(ReliabilityError.reDeserializationError))

    check:
      response["code"].getStr() == "not_sds"
      response["message"].getStr() ==
        "error processing unwrap request: reDeserializationError"

  test "unwrap passes other errors through errorCode":
    let response = parseJson(unwrapErrorResponse(ReliabilityError.reMessageRejected))

    check:
      response["code"].getStr() == "message_rejected"
      response["message"].getStr() ==
        "error processing unwrap request: reMessageRejected"

  test "other deserialization errors keep deserialization_error":
    let response = parseJson(
      reliabilityErrorResponse(
        ReliabilityError.reDeserializationError, "error processing wrap request"
      )
    )

    check:
      response["code"].getStr() == "deserialization_error"
      response["message"].getStr() ==
        "error processing wrap request: reDeserializationError"
