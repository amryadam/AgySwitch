import AgySwitchCore
import Foundation
import XCTest

final class QuotaTests: XCTestCase {
    func testParseValidAgyUsageJSON() throws {
        let json = """
        {
          "conversation_id": "",
          "status": "SUCCESS",
          "command": {
            "name": "usage",
            "data": {
              "groups": [
                {
                  "name": "Gemini Models",
                  "buckets": [
                    {
                      "id": "gemini-weekly",
                      "name": "Weekly Limit Remaining",
                      "window": "weekly",
                      "remaining_fraction": 0.9726,
                      "reset_time": "2026-12-08T14:04:43Z"
                    },
                    {
                      "id": "gemini-5h",
                      "name": "Five Hour Limit Remaining",
                      "window": "5h",
                      "remaining_fraction": 0.8905,
                      "reset_time": "2026-12-01T19:04:43Z"
                    }
                  ]
                },
                {
                  "name": "Claude and GPT models",
                  "buckets": [
                    {
                      "id": "3p-weekly",
                      "name": "Weekly Limit Remaining",
                      "window": "weekly",
                      "remaining_fraction": 0.2582,
                      "reset_time": "2026-12-07T12:25:08Z"
                    },
                    {
                      "id": "3p-5h",
                      "name": "Five Hour Limit Remaining",
                      "window": "5h",
                      "remaining_fraction": 1,
                      "reset_time": "1970-01-01T00:00:00Z"
                    }
                  ]
                }
              ]
            }
          }
        }
        """

        let now: Double = 1_796_133_600 // 2026-12-01T14:00:00Z
        let quota = try AccountQuota.parse(jsonData: Data(json.utf8), now: now)
        XCTAssertEqual(quota.groups.count, 2)
        XCTAssertEqual(quota.groups[0].shortName, "Gemini")
        XCTAssertEqual(quota.groups[1].shortName, "Claude/GPT")

        let gemini5h = try XCTUnwrap(quota.groups[0].fiveHourBucket)
        XCTAssertEqual(gemini5h.effectiveRemainingPercent(at: now), 89)
        XCTAssertNotNil(gemini5h.remainingResetSeconds(at: now))

        let claude5h = try XCTUnwrap(quota.groups[1].fiveHourBucket)
        XCTAssertEqual(claude5h.effectiveRemainingPercent(at: now), 100)
        XCTAssertNil(claude5h.resetTime)

        // Past reset time should report 100% remaining and nil countdown.
        let farFuture = now + 86400 * 30
        XCTAssertEqual(gemini5h.effectiveRemainingPercent(at: farFuture), 100)
        XCTAssertNil(gemini5h.remainingResetSeconds(at: farFuture))
    }

    func testParseInvalidJSONThrows() {
        XCTAssertThrowsError(try AccountQuota.parse(jsonData: Data("{}".utf8)))
        XCTAssertThrowsError(try AccountQuota.parse(jsonData: Data("{\"status\":\"ERROR\"}".utf8)))
    }

    func testDecodeAndReencodeKeychainPayloadPreservesPrefix() throws {
        let json = Data("{\"id_token_email\":\"a@example.com\",\"token\":{\"access_token\":\"abc\"}}".utf8)
        let original = Data("go-keyring-base64:".utf8) + json.base64EncodedData()
        let decoded = try Identity.decodeCredentialJSON(original)
        XCTAssertEqual(decoded, json)

        let updatedJSON = Data("{\"id_token_email\":\"a@example.com\",\"token\":{\"access_token\":\"xyz\"}}".utf8)
        let reencoded = Identity.encodeKeychainPayload(json: updatedJSON, matching: original)
        XCTAssertEqual(reencoded, Data("go-keyring-base64:".utf8) + updatedJSON.base64EncodedData())
    }
}
