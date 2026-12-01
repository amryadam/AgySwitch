import AgySwitchCore
import Foundation
import XCTest

final class QuotaTests: XCTestCase {
    private static let sampleJSON = """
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
                  "remaining_fraction": 0.996,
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

    func testParseValidAgyUsageJSONAndFloorPercent() throws {
        let now: Double = 1_796_133_600 // 2026-12-01T14:00:00Z
        let quota = try AccountQuota.parse(jsonData: Data(Self.sampleJSON.utf8), now: now)
        XCTAssertEqual(quota.groups.count, 2)
        XCTAssertEqual(quota.groups[0].shortName, "Gemini")
        XCTAssertEqual(quota.groups[1].shortName, "Claude/GPT")

        // 0.996 floors to 99% so reset countdown stays visible.
        let geminiWeekly = try XCTUnwrap(quota.groups[0].weeklyBucket)
        XCTAssertEqual(geminiWeekly.effectiveRemainingPercent(at: now), 99)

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

    func testDecodeAndReencodeCredentialFormats() throws {
        let json = Data("{\"id_token_email\":\"a@example.com\",\"token\":{\"access_token\":\"abc\"}}".utf8)
        let prefix = Data("go-keyring-base64:".utf8)

        // 1. go-keyring-base64
        let keyringPayload = prefix + json.base64EncodedData()
        XCTAssertEqual(try Identity.decodeCredentialJSON(keyringPayload), json)
        let updated = Data("{\"id_token_email\":\"a@example.com\",\"token\":{\"access_token\":\"xyz\"}}".utf8)
        XCTAssertEqual(Identity.encodeKeychainPayload(json: updated, matching: keyringPayload),
                       prefix + updated.base64EncodedData())

        // 2. Plain JSON
        XCTAssertEqual(try Identity.decodeCredentialJSON(json), json)
        XCTAssertEqual(Identity.encodeKeychainPayload(json: updated, matching: json), updated)

        // 3. UTF-8 BOM stripped for Go encoding/json compatibility
        let bomPayload = Data([0xEF, 0xBB, 0xBF]) + json
        XCTAssertEqual(try Identity.decodeCredentialJSON(bomPayload), json)

        // 4. 0x-hex wrapped go-keyring-base64
        let hexDigits = Array("0123456789abcdef".utf8)
        let hexBody = Data(keyringPayload.flatMap { [hexDigits[Int($0 >> 4)], hexDigits[Int($0 & 15)]] })
        let hexPayload = Data("0x".utf8) + hexBody
        XCTAssertEqual(try Identity.decodeCredentialJSON(hexPayload), json)
        XCTAssertEqual(Identity.encodeKeychainPayload(json: updated, matching: hexPayload),
                       prefix + updated.base64EncodedData())
    }

    func testFakeAgyNonActiveIsolationAndPermissionsAndCleanup() throws {
        let marker = FileManager.default.temporaryDirectory.appendingPathComponent("agy-test-marker-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: marker) }

        let script = try makeFakeAgy("""
        #!/bin/sh
        AUTH="$HOME/.gemini/antigravity-cli/antigravity-oauth-token"
        PERM=$(stat -f "%Lp" "$AUTH")
        printf '%s|%s|%s' "$HOME" "$SSH_TTY" "$PERM" > "\(marker.path)"
        cat <<'EOF'
        \(Self.sampleJSON)
        EOF
        """)
        defer { try? FileManager.default.removeItem(at: script) }

        let raw = makeRawCredential(email: "alt@example.com", token: "tok1")
        let outcome = QuotaFetcher.fetch(executable: script, email: "alt@example.com",
                                         rawCredential: raw, isActive: false, timeout: 10)
        if case .failure(let err) = outcome.result { XCTFail("Unexpected error: \(err)") }
        XCTAssertNil(outcome.refreshedRaw)

        let info = try String(contentsOf: marker, encoding: .utf8).split(separator: "|").map(String.init)
        XCTAssertEqual(info.count, 3)
        XCTAssertEqual(info[1], "/dev/agyswitch-usage")
        XCTAssertEqual(info[2], "600")
        XCTAssertFalse(FileManager.default.fileExists(atPath: info[0]), "Temp HOME must be removed")
    }

    func testFakeAgyTokenRotationPersistedEvenOnNonZeroExit() throws {
        let script = try makeFakeAgy("""
        #!/bin/sh
        AUTH="$HOME/.gemini/antigravity-cli/antigravity-oauth-token"
        printf '{"id_token_email":"alt@example.com","token":{"access_token":"rotated"}}' > "$AUTH"
        exit 1
        """)
        defer { try? FileManager.default.removeItem(at: script) }

        let raw = makeRawCredential(email: "alt@example.com", token: "old")
        let outcome = QuotaFetcher.fetch(executable: script, email: "alt@example.com",
                                         rawCredential: raw, isActive: false, timeout: 10)
        XCTAssertEqual(outcome.result, .failure(.commandFailed))
        let refreshed = try XCTUnwrap(outcome.refreshedRaw)
        XCTAssertTrue(refreshed.starts(with: Data("go-keyring-base64:".utf8)))
        let decoded = try Identity.decodeCredentialJSON(refreshed)
        XCTAssertTrue(String(decoding: decoded, as: UTF8.self).contains("rotated"))
    }

    func testFakeAgyTokenRotationRejectedForWrongEmail() throws {
        let script = try makeFakeAgy("""
        #!/bin/sh
        AUTH="$HOME/.gemini/antigravity-cli/antigravity-oauth-token"
        printf '{"id_token_email":"other@example.com","token":{"access_token":"rotated"}}' > "$AUTH"
        cat <<'EOF'
        \(Self.sampleJSON)
        EOF
        """)
        defer { try? FileManager.default.removeItem(at: script) }

        let raw = makeRawCredential(email: "alt@example.com", token: "old")
        let outcome = QuotaFetcher.fetch(executable: script, email: "alt@example.com",
                                         rawCredential: raw, isActive: false, timeout: 10)
        if case .failure(let err) = outcome.result { XCTFail("Unexpected error: \(err)") }
        XCTAssertNil(outcome.refreshedRaw)
    }

    func testFakeAgyTimeoutReturnsPromptly() throws {
        let script = try makeFakeAgy("""
        #!/bin/sh
        sleep 30
        """)
        defer { try? FileManager.default.removeItem(at: script) }

        let raw = makeRawCredential(email: "alt@example.com", token: "tok1")
        let start = Date()
        let outcome = QuotaFetcher.fetch(executable: script, email: "alt@example.com",
                                         rawCredential: raw, isActive: false, timeout: 0.4)
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertEqual(outcome.result, .failure(.timedOut))
        XCTAssertLessThan(elapsed, 4.0)
    }

    func testFakeAgyBackgroundChildHoldingStdoutDoesNotHang() throws {
        let script = try makeFakeAgy("""
        #!/bin/sh
        (sleep 20) &
        cat <<'EOF'
        \(Self.sampleJSON)
        EOF
        exit 0
        """)
        defer { try? FileManager.default.removeItem(at: script) }

        let raw = makeRawCredential(email: "alt@example.com", token: "tok1")
        let start = Date()
        let outcome = QuotaFetcher.fetch(executable: script, email: "alt@example.com",
                                         rawCredential: raw, isActive: false, timeout: 10)
        let elapsed = Date().timeIntervalSince(start)
        if case .failure(let err) = outcome.result { XCTFail("Unexpected error: \(err)") }
        XCTAssertLessThan(elapsed, 3.0)
    }

    func testAccountPoolQuotaIsolationAndRefreshGuards() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("agyswitch-pool-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let keychain = InMemoryKeychain()
        let pool = AccountPool(store: RegistryStore(home: tempDir), keychain: keychain)

        let rawA = makeRawCredential(email: "a@example.com", token: "tokA")
        let rawB = makeRawCredential(email: "b@example.com", token: "tokB")
        try keychain.write(service: "gemini", account: "antigravity", raw: rawA)
        let savedA = try pool.save(alias: "acctA", expectedEmail: "a@example.com").account
        try keychain.write(service: "gemini", account: "antigravity", raw: rawB)
        let savedB = try pool.save(alias: "acctB", expectedEmail: "b@example.com").account

        // B is active, A is non-active
        let targetB = try pool.quotaTarget(accountID: savedB.id)
        XCTAssertTrue(targetB.isActive)
        let targetA = try pool.quotaTarget(accountID: savedA.id)
        XCTAssertFalse(targetA.isActive)
        XCTAssertEqual(targetA.liveRaw, rawB)

        // Persist refreshed credential for non-active A succeeds
        let rotatedA = makeRawCredential(email: "a@example.com", token: "tokA2")
        try pool.persistRefreshedQuotaCredential(accountID: savedA.id, previousRaw: rawA, updatedRaw: rotatedA)
        XCTAssertEqual(try pool.quotaTarget(accountID: savedA.id).raw, rotatedA)

        // Persist skipped if previousRaw is stale
        let rotatedA3 = makeRawCredential(email: "a@example.com", token: "tokA3")
        try pool.persistRefreshedQuotaCredential(accountID: savedA.id, previousRaw: rawA, updatedRaw: rotatedA3)
        XCTAssertEqual(try pool.quotaTarget(accountID: savedA.id).raw, rotatedA)

        // Persist skipped if account is currently active
        let rotatedB = makeRawCredential(email: "b@example.com", token: "tokB2")
        try pool.persistRefreshedQuotaCredential(accountID: savedB.id, previousRaw: rawB, updatedRaw: rotatedB)
        XCTAssertEqual(try keychain.read(service: "agy-acct-vault", account: savedB.id), rawB)

        // Non-active isolation check detects live Keychain overwrite and restores expected live login
        try keychain.write(service: "gemini", account: "antigravity", raw: rotatedA)
        let isolated = try pool.verifyNonActiveIsolation(expectedLiveRaw: rawB, nonActiveEmail: "a@example.com")
        XCTAssertFalse(isolated)
        XCTAssertEqual(try keychain.read(service: "gemini", account: "antigravity"), rawB)
    }

    private func makeRawCredential(email: String, token: String) -> Data {
        let json = Data("{\"id_token_email\":\"\(email)\",\"token\":{\"access_token\":\"\(token)\"}}".utf8)
        return Data("go-keyring-base64:".utf8) + json.base64EncodedData()
    }

    private func makeFakeAgy(_ body: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("fake-agy-\(UUID().uuidString).sh")
        try body.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        return url
    }
}

private final class InMemoryKeychain: Keychain {
    private var entries: [String: Data] = [:]
    private func key(_ s: String, _ a: String) -> String { "\(s)\0\(a)" }
    func read(service: String, account: String) throws -> Data? { entries[key(service, account)] }
    func write(service: String, account: String, raw: Data) throws { entries[key(service, account)] = raw }
    func delete(service: String, account: String) throws { entries.removeValue(forKey: key(service, account)) }
    func clearActiveLogin() throws { entries.removeValue(forKey: key("gemini", "antigravity")) }
}
