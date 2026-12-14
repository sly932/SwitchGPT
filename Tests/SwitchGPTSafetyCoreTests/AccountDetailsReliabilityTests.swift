import Foundation
import XCTest

@testable import SwitchGPTAppCore

final class AccountDetailsReliabilityTests: XCTestCase {
  func testRetriesFirstQuotaRequestAfterTransportFailure() async throws {
    let fixture = try DetailsFixture(responses: Array(DetailsFixture.responses.prefix(3)) + [
      DetailsFixture.quotaTransportError, DetailsFixture.rateLimits(details: true),
      DetailsFixture.tokenActivity,
    ])
    defer { fixture.remove() }
    let account = try fixture.account()
    let authenticationURL = fixture.home.appendingPathComponent("auth.json")
    let originalAuthentication = try Data(contentsOf: authenticationURL)

    let snapshots = try await fixture.reader.fetchSnapshots(for: [account])

    XCTAssertEqual(snapshots[account.id]?.usage.weekly.usedPercent, 12)
    XCTAssertEqual(try fixture.methods(), [
      "initialize", "account/login/start", "account/read", "account/rateLimits/read",
      "account/rateLimits/read", "account/usage/read",
    ])
    XCTAssertEqual(try Data(contentsOf: authenticationURL), originalAuthentication)
  }

  func testQuotaTransportRetryStopsAfterSecondFailureAndReportsSafeError() async throws {
    let fixture = try DetailsFixture(responses: Array(DetailsFixture.responses.prefix(3)) + [
      DetailsFixture.quotaTransportError, DetailsFixture.quotaTransportError,
    ])
    defer { fixture.remove() }
    let account = try fixture.account()

    let report = await AccountReportService(reader: fixture.reader)
      .report(accounts: [account], includeUsage: false)

    XCTAssertEqual(report.accounts.first?.error?.code, "quota_service_unavailable")
    XCTAssertEqual(try fixture.methods().filter { $0 == "account/rateLimits/read" }.count, 2)
  }

  func testReadOnlyQuotaRecoversFromOneEarlyProcessExit() async throws {
    let fixture = try DetailsFixture(responses: Array(DetailsFixture.responses.prefix(3)) + [
      DetailsFixture.exitBeforeQuotaReply(once: true), DetailsFixture.tokenActivity,
    ])
    defer { fixture.remove() }
    let account = try fixture.account()
    let authenticationURL = fixture.home.appendingPathComponent("auth.json")
    let originalAuthentication = try Data(contentsOf: authenticationURL)

    let snapshots = try await fixture.reader.fetchSnapshots(for: [account])

    XCTAssertEqual(snapshots[account.id]?.usage.weekly.usedPercent, 12)
    XCTAssertEqual(try fixture.methods(), [
      "initialize", "account/login/start", "account/read", "account/rateLimits/read",
      "initialize", "account/login/start", "account/read", "account/rateLimits/read",
      "account/usage/read",
    ])
    XCTAssertEqual(try Data(contentsOf: authenticationURL), originalAuthentication)
  }

  func testReadOnlyQuotaStopsAfterOneRestartOnRepeatedEarlyProcessExits() async throws {
    let fixture = try DetailsFixture(responses: Array(DetailsFixture.responses.prefix(3)) + [
      DetailsFixture.exitBeforeQuotaReply(),
    ])
    defer { fixture.remove() }
    let account = try fixture.account()

    let results = await fixture.reader.fetchSnapshotResults(for: [account])

    XCTAssertEqual(results[account.id], .failure(.timedOut))
    XCTAssertEqual(try fixture.methods(), [
      "initialize", "account/login/start", "account/read", "account/rateLimits/read",
      "initialize", "account/login/start", "account/read", "account/rateLimits/read",
    ])
  }

  func testReadOnlyQuotaRecoversFromOneStalledIdentityRead() async throws {
    var responses = DetailsFixture.responses
    responses[2]["delayOnce"] = 10
    responses[3] = DetailsFixture.rateLimits(details: true)
    let fixture = try DetailsFixture(responses: responses)
    defer { fixture.remove() }
    let account = try fixture.account()
    let started = ContinuousClock.now

    let snapshots = try await fixture.reader.fetchSnapshots(for: [account])

    XCTAssertEqual(snapshots[account.id]?.usage.weekly.usedPercent, 12)
    let elapsed = started.duration(to: .now)
    XCTAssertTrue(elapsed >= .milliseconds(4_500) && elapsed < .milliseconds(8_500))
    XCTAssertEqual(try fixture.methods(), [
      "initialize", "account/login/start", "account/read",
      "initialize", "account/login/start", "account/read", "account/rateLimits/read",
      "account/usage/read",
    ])
    let renewals = try fixture.events().compactMap { $0["refreshToken"] as? Bool }
    XCTAssertEqual(renewals, [false, false])
  }

  func testReadOnlyQuotaRestartsAfterExplicitIdentityTimeoutRPC() async throws {
    let errors = [DetailsFixture.identityTimeoutError, DetailsFixture.error(
      method: "account/read", code: -32603, message: "workspace routing discovery timed out")]
    for error in errors {
      var responses = DetailsFixture.responses
      responses[2]["errorOnce"] = error["error"]
      responses[3] = DetailsFixture.rateLimits(details: true)
      let fixture = try DetailsFixture(responses: responses)
      defer { fixture.remove() }
      let account = try fixture.account()
      let started = ContinuousClock.now

      let snapshots = try await fixture.reader.fetchSnapshots(for: [account])

      XCTAssertEqual(snapshots[account.id]?.usage.weekly.usedPercent, 12)
      XCTAssertTrue(started.duration(to: .now) < .seconds(5))
      XCTAssertEqual(try fixture.methods(), [
        "initialize", "account/login/start", "account/read",
        "initialize", "account/login/start", "account/read", "account/rateLimits/read",
        "account/usage/read",
      ])
      let renewals = try fixture.events().compactMap { $0["refreshToken"] as? Bool }
      XCTAssertEqual(renewals, [false, false])
    }
  }

  func testExplicitIdentityTimeoutRPCRetryUsesOnlyTimeLeftInOriginalDeadline() async throws {
    var responses = DetailsFixture.responses
    responses[2]["errorOnce"] = DetailsFixture.identityTimeoutError["error"]
    responses[2]["delay"] = 3
    responses[3] = DetailsFixture.rateLimits(details: true)
    let fixture = try DetailsFixture(responses: responses)
    defer { fixture.remove() }
    let account = try fixture.account()
    let reader = CodexAppServerQuotaReader(codexBinaryURL: fixture.binary, timeout: .seconds(5))

    let results = await reader.fetchSnapshotResults(for: [account])

    XCTAssertEqual(results[account.id], .failure(.timedOut))
    XCTAssertEqual(try fixture.methods(), [
      "initialize", "account/login/start", "account/read",
      "initialize", "account/login/start", "account/read",
    ])
    let renewals = try fixture.events().compactMap { $0["refreshToken"] as? Bool }
    XCTAssertEqual(renewals, [false, false])
  }

  func testPermanentIdentityRPCErrorDoesNotRestartReadOnlySession() async throws {
    let cases: [(Int, String, QuotaReadingError)] = [
      (-32602, "invalid account/read params", .invalidProtocolResponse),
      (-32603, "workspace routing discovery unauthorized (401)", .authenticationRejected),
    ]
    for (code, message, expected) in cases {
      let fixture = try DetailsFixture(responses: Array(DetailsFixture.responses.prefix(2)) + [
        DetailsFixture.error(method: "account/read", code: code, message: message),
      ])
      defer { fixture.remove() }
      let account = try fixture.account()

      let results = await fixture.reader.fetchSnapshotResults(for: [account])

      XCTAssertEqual(results[account.id], .failure(expected))
      XCTAssertEqual(try fixture.methods(), ["initialize", "account/login/start", "account/read"])
      let renewals = try fixture.events().compactMap { $0["refreshToken"] as? Bool }
      XCTAssertEqual(renewals, [false])
    }
  }

  func testManagedIdentityTimeoutRPCDoesNotRepeatRenewal() async throws {
    let fixture = try DetailsFixture(responses: [DetailsFixture.responses[0], DetailsFixture.identityTimeoutError])
    defer { fixture.remove() }

    do {
      _ = try await fixture.reader.probeManagedProfile(codexHomePath: fixture.home.path, refreshToken: true)
      XCTFail("Expected the managed identity timeout to propagate")
    } catch {
      XCTAssertEqual(error as? QuotaReadingError, .timedOut)
    }
    XCTAssertEqual(try fixture.methods(), ["initialize", "account/read"])
    let renewals = try fixture.events().compactMap { $0["refreshToken"] as? Bool }
    XCTAssertEqual(renewals, [true])
  }

  func testSlowIdentityReadStillCompletesInItsFirstSession() async throws {
    var responses = DetailsFixture.responses
    responses[2]["delay"] = 3
    responses[3] = DetailsFixture.rateLimits(details: true)
    let fixture = try DetailsFixture(responses: responses)
    defer { fixture.remove() }
    let account = try fixture.account()

    let snapshots = try await fixture.reader.fetchSnapshots(for: [account])

    XCTAssertEqual(snapshots[account.id]?.usage.weekly.usedPercent, 12)
    XCTAssertEqual(try fixture.methods(), [
      "initialize", "account/login/start", "account/read", "account/rateLimits/read",
      "account/usage/read",
    ])
  }

  func testDisabledIdentityRecoveryKeepsConfiguredTimeout() async throws {
    var responses = DetailsFixture.responses
    responses[2]["delayOnce"] = 10
    let fixture = try DetailsFixture(responses: responses)
    defer { fixture.remove() }
    let account = try fixture.account()
    let reader = CodexAppServerQuotaReader(
      codexBinaryURL: fixture.binary, timeout: .seconds(5), allowsIdentityTimeoutRecovery: false)
    let started = ContinuousClock.now

    let results = await reader.fetchSnapshotResults(for: [account])

    XCTAssertEqual(results[account.id], .failure(.timedOut))
    let elapsed = started.duration(to: .now)
    XCTAssertTrue(elapsed >= .milliseconds(4_500) && elapsed < .seconds(7))
    XCTAssertEqual(try fixture.methods(), ["initialize", "account/login/start", "account/read"])
  }

  func testManagedQuotaEarlyProcessExitDoesNotRepeatRenewal() async throws {
    let responses = DetailsFixture.responses
    let fixture = try DetailsFixture(responses: [
      responses[0], responses[2], DetailsFixture.exitBeforeQuotaReply(once: true),
    ])
    defer { fixture.remove() }

    do {
      _ = try await fixture.reader.probeManagedProfile(
        codexHomePath: fixture.home.path, refreshToken: true)
      XCTFail("Expected a managed session that lost its process to fail without repeating renewal")
    } catch {
      XCTAssertEqual(error as? QuotaReadingError, .timedOut)
    }
    XCTAssertEqual(try fixture.methods(), ["initialize", "account/read", "account/rateLimits/read"])
    let renewals = try fixture.events().compactMap { $0["refreshToken"] as? Bool }
    XCTAssertEqual(renewals, [true])
  }

  func testQuotaAuthenticationAndPermanentErrorsDoNotRetry() async throws {
    let cases: [(Int, String, QuotaReadingError)] = [
      (-32603, "request failed: 401 Unauthorized; fixture", .authenticationRejected),
      (-32603, "codex account authentication required to read rate limits", .authenticationRejected),
      (-32601, "unknown method", .invalidProtocolResponse),
      (-32603, "request failed: 403 Forbidden; fixture", .invalidProtocolResponse),
    ]
    for (code, message, expected) in cases {
      let fixture = try DetailsFixture(responses: Array(DetailsFixture.responses.prefix(3)) + [
        DetailsFixture.error(method: "account/rateLimits/read", code: code, message: message),
      ])
      defer { fixture.remove() }
      let account = try fixture.account()

      let results = await fixture.reader.fetchSnapshotResults(for: [account])

      XCTAssertEqual(results[account.id], .failure(expected))
      XCTAssertEqual(try fixture.methods().filter { $0 == "account/rateLimits/read" }.count, 1)
    }
    XCTAssertTrue(QuotaReadingError.identityMismatch.needsSignIn)
  }

  func testNullQuotaResultReportsInvalidProtocolResponse() async throws {
    let fixture = try DetailsFixture(responses: Array(DetailsFixture.responses.prefix(3)) + [
      ["method": "account/rateLimits/read", "result": NSNull()],
    ])
    defer { fixture.remove() }
    let account = try fixture.account()

    let results = await fixture.reader.fetchSnapshotResults(for: [account])

    XCTAssertEqual(results[account.id], .failure(.invalidProtocolResponse))
    XCTAssertEqual(try fixture.methods().filter { $0 == "account/rateLimits/read" }.count, 1)
  }

  func testQuotaRPCErrorReportOmitsSensitiveResponseText() async throws {
    let markers = ["rpc-private@example.invalid", "rpc-fixture-token", "/tmp/rpc-fixture-home"]
    let fixture = try DetailsFixture(responses: Array(DetailsFixture.responses.prefix(3)) + [
      DetailsFixture.error(
        method: "account/rateLimits/read", code: -32602, message: markers.joined(separator: " ")),
    ])
    defer { fixture.remove() }
    let account = try fixture.account()

    let report = await AccountReportService(reader: fixture.reader)
      .report(accounts: [account], includeUsage: false)
    let encoder = JSONEncoder()
    encoder.outputFormatting = .withoutEscapingSlashes
    let encodedReport = String(decoding: try encoder.encode(report), as: UTF8.self)

    XCTAssertEqual(report.errorCount, 1)
    XCTAssertEqual(report.accounts.first?.error?.code, "invalid_protocol_response")
    XCTAssertTrue(markers.allSatisfy { !encodedReport.contains($0) })
  }

  func testDeletedAccountDirectoryOffersSignInRecovery() async throws {
    let fixture = try DetailsFixture(responses: [])
    defer { fixture.remove() }
    let account = try fixture.account()
    try FileManager.default.removeItem(at: fixture.home)

    let results = await fixture.reader.fetchSnapshotResults(for: [account])

    XCTAssertEqual(results[account.id], .failure(.invalidHomePath))
    XCTAssertTrue(QuotaReadingError.invalidHomePath.needsSignIn)
  }

  func testUnansweredQuotaRequestCannotExtendAccountDeadline() async throws {
    var responses = DetailsFixture.responses
    responses[3]["delay"] = 3
    let fixture = try DetailsFixture(responses: responses)
    defer { fixture.remove() }
    let account = try fixture.account()
    let reader = CodexAppServerQuotaReader(codexBinaryURL: fixture.binary, timeout: .seconds(1))
    let start = ContinuousClock.now

    let results = await reader.fetchSnapshotResults(for: [account])

    XCTAssertEqual(results[account.id], .failure(.timedOut))
    XCTAssertTrue(start.duration(to: .now) < .seconds(2))
    XCTAssertEqual(try fixture.methods().filter { $0 == "account/rateLimits/read" }.count, 1)
  }

  func testManagedQuotaRetryDoesNotReadAccountAgain() async throws {
    let responses = DetailsFixture.responses
    let fixture = try DetailsFixture(responses: [
      responses[0], responses[2], DetailsFixture.quotaTransportError,
      DetailsFixture.rateLimits(details: true), DetailsFixture.tokenActivity,
    ])
    defer { fixture.remove() }

    let probe = try await fixture.reader.probeManagedProfile(
      codexHomePath: fixture.home.path, refreshToken: true)

    XCTAssertEqual(probe.usage.weekly.usedPercent, 12)
    XCTAssertEqual(try fixture.methods(), [
      "initialize", "account/read", "account/rateLimits/read", "account/rateLimits/read",
      "account/usage/read",
    ])
  }

  func testDirectProbeReportsAuthenticationRejection() async throws {
    let fixture = try DetailsFixture(responses: Array(DetailsFixture.responses.prefix(3)) + [
      DetailsFixture.error(method: "account/rateLimits/read", code: -32603,
                           message: "request failed: 401 Unauthorized; fixture"),
    ])
    defer { fixture.remove() }

    do {
      _ = try await fixture.reader.probe(codexHomePath: fixture.home.path)
      XCTFail("Expected direct probe to fail")
    } catch {
      XCTAssertEqual(error as? QuotaReadingError, .authenticationRejected)
    }
    XCTAssertEqual(try fixture.methods().filter { $0 == "account/rateLimits/read" }.count, 1)
  }

  @MainActor
  func testMixedRefreshRetainsReasonsAndRetryUpdatesOnlySelectedAccount() async throws {
    let fixture = try DetailsFixture(responses: [])
    defer { fixture.remove() }
    let temporary = try fixture.account(id: "temporary")
    let rejected = try fixture.account(id: "rejected")
    let healthy = try fixture.account(id: "healthy")
    let accounts = [temporary, rejected, healthy]
    let updatedUsage = AccountUsage(weekly: UsageWindow(usedPercent: 12, resetAt: Date()))
    let reader = UpdatingDetailsReader(usage: updatedUsage, failures: [
      temporary.id: .quotaServiceUnavailable, rejected.id: .authenticationRejected,
    ])
    let store = SwitchGPTAppStore(quotaReader: reader, initialAccounts: accounts)

    await store.refresh()

    XCTAssertEqual(store.quotaRefreshFailures[temporary.id], .quotaServiceUnavailable)
    XCTAssertEqual(store.quotaRefreshFailures[temporary.id]?.needsSignIn, false)
    XCTAssertEqual(store.quotaRefreshFailures[rejected.id], .authenticationRejected)
    XCTAssertEqual(store.quotaRefreshFailures[rejected.id]?.needsSignIn, true)
    XCTAssertEqual(store.accounts.map(\.usage.weekly), [temporary.usage.weekly, rejected.usage.weekly, updatedUsage.weekly])

    await reader.recover(temporary.id)
    let refreshed = await store.refreshAccount(temporary.id)

    XCTAssertTrue(refreshed)
    XCTAssertEqual(store.quotaRefreshFailedAccountIDs, [rejected.id])
    XCTAssertEqual(store.accounts.map(\.usage.weekly), [updatedUsage.weekly, rejected.usage.weekly, updatedUsage.weekly])
    let requests = await reader.requests
    XCTAssertEqual(requests, [accounts.map(\.id), [temporary.id]])
  }

  func testRetriesCountOnlyResetCreditsAfterReadingTokenActivity() async throws {
    let fixture = try DetailsFixture(responses: DetailsFixture.responses + [
      DetailsFixture.rateLimits(details: true)
    ])
    defer { fixture.remove() }
    let account = try fixture.account()
    let snapshots = try await fixture.reader.fetchSnapshots(for: [account])
    XCTAssertEqual(snapshots[account.id]?.usage.resetCredits?.knownDetailCount, 2)
    XCTAssertEqual(snapshots[account.id]?.usage.tokenActivity?.lifetimeTokens, 123)
    XCTAssertEqual(try fixture.methods(), [
      "initialize", "account/login/start", "account/read", "account/rateLimits/read", "account/usage/read",
      "account/rateLimits/read",
    ])
    let sourceAuth = try Data(contentsOf: fixture.home.appendingPathComponent("auth.json"))
    XCTAssertEqual(sourceAuth, try fixtureChatGPTAuthentication(email: "fixture@example.test"))
  }

  func testActiveReadWithoutEmailUsesMatchingClaimsFromThePrivateFile() async throws {
    var responses = DetailsFixture.responses
    responses[2]["result"] = ["account": [
      "type": "chatgpt", "email": NSNull(), "planType": "pro",
    ]]
    responses[3] = DetailsFixture.rateLimits(details: true)
    let fixture = try DetailsFixture(responses: responses)
    defer { fixture.remove() }
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fixture.home.path)
    let probe = try await fixture.reader.probeActiveProfile(
      authenticationFileURL: fixture.home.appendingPathComponent("auth.json")
    )
    XCTAssertEqual(probe.email, "fixture@example.test")
    XCTAssertEqual(probe.usage.weekly.usedPercent, 12)
  }

  func testReadOnlyProbeRejectsMismatchedReturnedEmailBeforeReadingQuota() async throws {
    var responses = DetailsFixture.responses
    responses[2]["result"] = ["account": [
      "type": "chatgpt", "email": "someone-else@example.test", "planType": "pro",
    ]]
    let fixture = try DetailsFixture(responses: responses)
    defer { fixture.remove() }
    do {
      _ = try await fixture.reader.probe(codexHomePath: fixture.home.path)
      XCTFail("Quota must not be queried for another identity")
    } catch {
      XCTAssertEqual(error as? QuotaReadingError, .identityMismatch)
    }
    XCTAssertEqual(try fixture.methods(), ["initialize", "account/login/start", "account/read"])
  }

  func testRetriesTransientTokenFailureOnceWithoutLosingQuota() async throws {
    var responses = DetailsFixture.responses
    responses[3] = DetailsFixture.rateLimits(details: true)
    responses[4] = DetailsFixture.error(method: "account/usage/read", code: -32603)
    responses.append(DetailsFixture.tokenActivity)
    let fixture = try DetailsFixture(responses: responses)
    defer { fixture.remove() }
    let account = try fixture.account()
    let snapshots = try await fixture.reader.fetchSnapshots(for: [account])
    XCTAssertEqual(snapshots[account.id]?.usage.weekly.usedPercent, 12)
    XCTAssertEqual(snapshots[account.id]?.usage.tokenActivity?.lifetimeTokens, 123)
    XCTAssertEqual(try fixture.methods().filter { $0 == "account/usage/read" }.count, 2)
  }

  func testUnsupportedTokenMethodIsNotRetriedAndQuotaSurvives() async throws {
    var responses = DetailsFixture.responses
    responses[3] = DetailsFixture.rateLimits(details: true)
    responses[4] = DetailsFixture.error(method: "account/usage/read", code: -32601)
    let fixture = try DetailsFixture(responses: responses)
    defer { fixture.remove() }
    let account = try fixture.account()
    let snapshots = try await fixture.reader.fetchSnapshots(for: [account])
    XCTAssertEqual(snapshots[account.id]?.usage.weekly.usedPercent, 12)
    XCTAssertEqual(snapshots[account.id]?.usage.tokenActivityWasLoaded, false)
    XCTAssertEqual(try fixture.methods().filter { $0 == "account/usage/read" }.count, 1)
  }

  func testTransientTokenFailuresStopAfterOneRetry() async throws {
    var responses = DetailsFixture.responses
    responses[3] = DetailsFixture.rateLimits(details: true)
    responses[4] = DetailsFixture.error(method: "account/usage/read", code: -32603)
    responses.append(responses[4])
    let fixture = try DetailsFixture(responses: responses)
    defer { fixture.remove() }
    let account = try fixture.account()
    let snapshots = try await fixture.reader.fetchSnapshots(for: [account])
    XCTAssertEqual(snapshots[account.id]?.usage.weekly.usedPercent, 12)
    XCTAssertEqual(snapshots[account.id]?.usage.tokenActivityWasLoaded, false)
    XCTAssertEqual(try fixture.methods().filter { $0 == "account/usage/read" }.count, 2)
  }

  func testFailedDetailRetryPreservesQuotaAndSuccessfulTokenRead() async throws {
    let fixture = try DetailsFixture(responses: DetailsFixture.responses + [
      DetailsFixture.error(method: "account/rateLimits/read", code: -32603)
    ])
    defer { fixture.remove() }
    let account = try fixture.account()
    let snapshots = try await fixture.reader.fetchSnapshots(for: [account])
    XCTAssertEqual(snapshots[account.id]?.usage.resetCredits?.availableCount, 2)
    XCTAssertNil(snapshots[account.id]?.usage.resetCredits?.credits)
    XCTAssertEqual(snapshots[account.id]?.usage.tokenActivity?.lifetimeTokens, 123)
    XCTAssertEqual(try fixture.methods().filter { $0 == "account/rateLimits/read" }.count, 2)
  }

  func testMissingSummaryOnRetryDoesNotEraseTheKnownResetCount() async throws {
    var retry = DetailsFixture.rateLimits(details: true)
    var result = retry["result"] as! [String: Any]
    result.removeValue(forKey: "rateLimitResetCredits")
    retry["result"] = result
    let fixture = try DetailsFixture(responses: DetailsFixture.responses + [retry])
    defer { fixture.remove() }
    let account = try fixture.account()
    let snapshots = try await fixture.reader.fetchSnapshots(for: [account])
    XCTAssertEqual(snapshots[account.id]?.usage.resetCredits?.availableCount, 2)
    XCTAssertNil(snapshots[account.id]?.usage.resetCredits?.credits)
    XCTAssertEqual(snapshots[account.id]?.usage.tokenActivity?.lifetimeTokens, 123)
  }

  func testRetryUsesTheNewResetInventoryInsteadOfThePreviousCount() async throws {
    var retry = DetailsFixture.rateLimits(details: true)
    var result = retry["result"] as! [String: Any]
    result["rateLimitResetCredits"] = ["availableCount": 0, "credits": [] as [Any]]
    retry["result"] = result
    let fixture = try DetailsFixture(responses: DetailsFixture.responses + [retry])
    defer { fixture.remove() }
    let account = try fixture.account()
    let snapshots = try await fixture.reader.fetchSnapshots(for: [account])
    XCTAssertEqual(snapshots[account.id]?.usage.resetCredits?.availableCount, 0)
    XCTAssertEqual(snapshots[account.id]?.usage.resetCredits?.knownDetailCount, 0)
    XCTAssertEqual(snapshots[account.id]?.usage.tokenActivity?.lifetimeTokens, 123)
  }

  func testOptionalReadDoesNotExtendTheAccountDeadline() async throws {
    var responses = DetailsFixture.responses
    responses[3] = DetailsFixture.rateLimits(details: true)
    responses[4]["delay"] = 2
    let fixture = try DetailsFixture(responses: responses)
    defer { fixture.remove() }
    let account = try fixture.account()
    let start = Date()
    let snapshots = try await CodexAppServerQuotaReader(
      codexBinaryURL: fixture.binary, timeout: .milliseconds(500)
    ).fetchSnapshots(for: [account])
    XCTAssertTrue(Date().timeIntervalSince(start) < 1.5)
    XCTAssertEqual(snapshots[account.id]?.usage.weekly.usedPercent, 12)
    XCTAssertEqual(snapshots[account.id]?.usage.tokenActivityWasLoaded, false)
    XCTAssertEqual(try fixture.methods().filter { $0 == "account/usage/read" }.count, 1)
  }

  func testExitedServerDoesNotTerminateQuotaReader() async throws {
    var responses = DetailsFixture.responses
    responses[0]["exitAfterReply"] = true
    let fixture = try DetailsFixture(responses: responses)
    defer { fixture.remove() }
    do {
      _ = try await fixture.reader.probe(codexHomePath: fixture.home.path)
      XCTFail("Expected the incomplete exchange to fail")
    } catch {
      XCTAssertTrue(error is QuotaReadingError)
    }
  }

  func testServerIgnoringTerminationIsStoppedAfterDeadline() async throws {
    var responses = DetailsFixture.responses
    responses[0]["ignoreTerminate"] = true
    responses[0]["delay"] = 8
    let fixture = try DetailsFixture(responses: responses)
    defer { fixture.remove() }
    let reader = CodexAppServerQuotaReader(codexBinaryURL: fixture.binary, timeout: .milliseconds(500))
    let start = ContinuousClock.now
    do {
      _ = try await reader.probe(codexHomePath: fixture.home.path)
      XCTFail("Expected a deadline error")
    } catch {
      XCTAssertEqual(error as? QuotaReadingError, .timedOut)
      XCTAssertTrue(start.duration(to: .now) < .seconds(4))
    }
  }

  func testMultiAccountReaderLimitsConcurrencyAndQueriesTheQueue() async throws {
    var responses = DetailsFixture.responses
    responses[0]["delay"] = 0.2
    responses[3] = DetailsFixture.rateLimits(details: true)
    let fixture = try DetailsFixture(responses: responses)
    defer { fixture.remove() }
    let accounts = try (0..<9).map { try fixture.account(id: "account-\($0)") }
    let snapshots = try await fixture.reader.fetchSnapshots(for: accounts)
    XCTAssertEqual(Set(snapshots.keys), Set(accounts.map(\.id)))
    var running = 0
    var peak = 0
    for event in try fixture.events() {
      if event["event"] as? String == "start" { running += 1 }
      if event["event"] as? String == "end" { running -= 1 }
      peak = max(peak, running)
    }
    XCTAssertEqual(peak, 4)
    XCTAssertEqual(running, 0)
  }

  func testQueuedHealthyAccountStillRunsWhenFirstAccountsFailIdentityCheck() async throws {
    var responses = DetailsFixture.responses
    responses[3] = DetailsFixture.rateLimits(details: true)
    let fixture = try DetailsFixture(responses: responses)
    defer { fixture.remove() }
    var accounts = try (0..<4).map {
      try fixture.account(id: "mismatch-\($0)", identityHash: "000000000000")
    }
    accounts.append(try fixture.account(id: "healthy"))
    let snapshots = try await fixture.reader.fetchSnapshots(for: accounts)
    XCTAssertEqual(Set(snapshots.keys), [AccountID("healthy")])
  }

  @MainActor
  func testBothRefreshPathsReportMissingDetailsAsPartial() async throws {
    let fixture = try DetailsFixture(responses: [])
    defer { fixture.remove() }
    let account = try fixture.account()
    for missingToken in [true, false] {
      let usage = AccountUsage(
        weekly: account.usage.weekly,
        resetCredits: .init(availableCount: 2, credits: missingToken ? [] : nil),
        tokenActivity: missingToken ? nil : .init(
          lifetimeTokens: 123, peakDailyTokens: nil, longestRunningTurnSec: nil,
          currentStreakDays: nil, longestStreakDays: nil, dailyUsageBuckets: nil),
        tokenActivityWasLoaded: !missingToken)
      let store = SwitchGPTAppStore(
        quotaReader: DetailsReader(usage: usage), initialAccounts: [account])
      await store.refresh()
      XCTAssertEqual(store.activity, .partial(
        message: "Quota updated; some token activity or reset-credit details are unavailable."))
      XCTAssertNil(store.lastRefreshedAt)
      XCTAssertTrue(store.quotaRefreshFailedAccountIDs.isEmpty)
      let refreshed = await store.refreshAccount(account.id)
      XCTAssertTrue(refreshed)
      XCTAssertEqual(store.activity, .partial(
        message: "Quota updated; some token activity or reset-credit details are unavailable."))
      XCTAssertNil(store.lastRefreshedAt)
    }
  }

  @MainActor
  func testRefreshPreservesTokenHistoryThroughFailureRestartAndRecovery() async throws {
    let fixture = try DetailsFixture(responses: [])
    defer { fixture.remove() }
    let account = try fixture.account()
    let persistence = PreviewStateFileStore(fileURL: fixture.root
      .appendingPathComponent("state").appendingPathComponent("preview-state.json"))
    let tokenActivity = AccountTokenActivity(
      lifetimeTokens: 123, peakDailyTokens: 100, longestRunningTurnSec: 20,
      currentStreakDays: 1, longestStreakDays: 1,
      dailyUsageBuckets: [.init(startDate: "2026-11-04", tokens: 100)])
    let reader = UpdatingDetailsReader(
      usage: account.usage.withTokenActivity(tokenActivity), failures: [:])
    let store = SwitchGPTAppStore(
      quotaReader: reader, persistence: persistence, initialAccounts: [account])
    await store.refresh()
    let tokenTime = store.accounts[0].usage.tokenActivityRefreshedAt
    XCTAssertTrue(tokenTime != nil)

    let quotaOnly = AccountUsage(weekly: .init(usedPercent: 45, resetAt: Date()))
    await reader.updateUsage(quotaOnly)
    let refreshedQuota = await store.refreshAccount(account.id)
    XCTAssertTrue(refreshedQuota)
    XCTAssertEqual(store.accounts[0].usage.weekly.usedPercent, 45)
    XCTAssertEqual(store.accounts[0].usage.tokenActivity, tokenActivity)
    XCTAssertEqual(store.accounts[0].usage.tokenActivityRefreshedAt, tokenTime)
    XCTAssertTrue(store.accounts[0].usage.tokenActivityIsStale)
    XCTAssertEqual(store.allAccountsTokenActivity.activity?.lifetimeTokens, 123)

    await reader.fail(account.id)
    let refreshedWithQuotaFailure = await store.refreshAccount(account.id)
    XCTAssertFalse(refreshedWithQuotaFailure)
    await store.refresh()
    XCTAssertEqual(store.quotaRefreshFailures[account.id], .timedOut)
    XCTAssertEqual(store.accounts[0].usage.weekly.usedPercent, 45)
    XCTAssertEqual(store.allAccountsTokenActivity.activity?.lifetimeTokens, 123)

    let restarted = SwitchGPTAppStore(quotaReader: reader, persistence: persistence)
    XCTAssertEqual(restarted.accounts.first?.id, account.id)
    XCTAssertEqual(restarted.allAccountsTokenActivity.activity?.lifetimeTokens, 123)
    XCTAssertTrue(restarted.accounts[0].usage.tokenActivityIsStale)
    XCTAssertTrue(restarted.accounts[0].usage.tokenActivityAttemptedAt != nil)

    let zero = AccountTokenActivity(
      lifetimeTokens: 0, peakDailyTokens: 0, longestRunningTurnSec: 0,
      currentStreakDays: 0, longestStreakDays: 0, dailyUsageBuckets: [])
    await reader.recover(account.id)
    await reader.updateUsage(quotaOnly.withTokenActivity(zero))
    await restarted.refresh()
    XCTAssertEqual(restarted.allAccountsTokenActivity.activity?.lifetimeTokens, 0)
    XCTAssertFalse(restarted.accounts[0].usage.tokenActivityIsStale)
  }

  @MainActor
  func testStartupReconciliationKeepsCachedTokenActivityOnPartialRead() async throws {
    let fixture = try DetailsFixture(responses: [])
    defer { fixture.remove() }
    var account = try fixture.account()
    account.usageRefreshedAt = Date(timeIntervalSince1970: 1_800)
    let activity = AccountTokenActivity(
      lifetimeTokens: 40, peakDailyTokens: nil, longestRunningTurnSec: nil,
      currentStreakDays: nil, longestStreakDays: nil, dailyUsageBuckets: nil)
    account.usage = account.usage.withTokenActivity(activity)
    let updatedQuota = AccountUsage(weekly: .init(usedPercent: 47, resetAt: Date()))
    let probe = DetailsProbe(result: .success(.init(
      identityHash: account.identityHash!, email: nil, planName: "Pro", usage: updatedQuota)))
    let store = SwitchGPTAppStore(accountProbe: probe, initialAccounts: [account])

    await store.reconcileCurrentAccountWithDesktop()

    XCTAssertEqual(store.currentAccount?.usage.weekly.usedPercent, 47)
    XCTAssertEqual(store.currentAccount?.usage.tokenActivity, activity)
    XCTAssertEqual(store.currentAccount?.usage.tokenActivityRefreshedAt, account.usageRefreshedAt)
    XCTAssertEqual(store.currentAccount?.usage.tokenActivityIsStale, true)
  }

  @MainActor
  func testStartupFailureOnlyMarksTokenHistoryForTheVerifiedProfile() async throws {
    let fixture = try DetailsFixture(responses: [])
    defer { fixture.remove() }
    var verified = try fixture.account(id: "verified")
    var other = try fixture.account(id: "other", identityHash: "abcdefabcdef")
    let activity = AccountTokenActivity(
      lifetimeTokens: 40, peakDailyTokens: nil, longestRunningTurnSec: nil,
      currentStreakDays: nil, longestStreakDays: nil, dailyUsageBuckets: nil)
    verified.usage = verified.usage.withTokenActivity(activity)
    other.usage = other.usage.withTokenActivity(activity)
    let store = SwitchGPTAppStore(
      accountProbe: DetailsProbe(result: .failure(.timedOut)), initialAccounts: [other, verified],
      credentialSynchronizer: DetailsSynchronizer(accountID: verified.id))

    await store.reconcileCurrentAccountWithDesktop()

    XCTAssertEqual(store.currentAccountID, verified.id)
    XCTAssertEqual(store.accounts.map(\.usage.tokenActivityIsStale), [false, true])
    XCTAssertEqual(store.accounts.map(\.usage.tokenActivity), [activity, activity])
  }
}

private struct DetailsProbe: ReadOnlyAccountProbing {
  let result: Result<ReadOnlyAccountProbe, QuotaReadingError>
  func probe(codexHomePath: String) async throws -> ReadOnlyAccountProbe { try result.get() }
  func probeActiveProfile(authenticationFileURL: URL) async throws -> ReadOnlyAccountProbe {
    try result.get()
  }
}

private struct DetailsSynchronizer: ActiveAccountCredentialSynchronizing {
  let accountID: AccountID
  func synchronize(accounts: [AccountRecord]) throws -> AccountID? { accountID }
}

private struct DetailsReader: QuotaReading {
  let usage: AccountUsage
  func fetchSnapshots(for accounts: [AccountRecord]) async throws
    -> [AccountID: AccountQuotaSnapshot]
  {
    Dictionary(uniqueKeysWithValues: accounts.map {
      ($0.id, AccountQuotaSnapshot(planName: "Pro", usage: usage))
    })
  }
}

private actor UpdatingDetailsReader: QuotaReading {
  var usage: AccountUsage
  var failures: [AccountID: QuotaReadingError]
  private(set) var requests: [[AccountID]] = []

  init(usage: AccountUsage, failures: [AccountID: QuotaReadingError]) {
    self.usage = usage
    self.failures = failures
  }

  func recover(_ id: AccountID) { failures.removeValue(forKey: id) }
  func fail(_ id: AccountID) { failures[id] = .timedOut }
  func updateUsage(_ usage: AccountUsage) { self.usage = usage }

  func fetchSnapshots(for accounts: [AccountRecord]) async throws -> [AccountID: AccountQuotaSnapshot] {
    await fetchSnapshotResults(for: accounts).compactMapValues { try? $0.get() }
  }

  func fetchSnapshotResults(for accounts: [AccountRecord]) async -> [AccountID: AccountQuotaResult] {
    requests.append(accounts.map(\.id))
    return Dictionary(uniqueKeysWithValues: accounts.map { account in
      let result: AccountQuotaResult = failures[account.id].map { .failure($0) }
        ?? .success(AccountQuotaSnapshot(planName: "Pro", usage: usage))
      return (account.id, result)
    })
  }
}

private struct DetailsFixture {
  let root: URL
  let home: URL
  let binary: URL
  let eventsURL: URL

  var reader: CodexAppServerQuotaReader {
    CodexAppServerQuotaReader(codexBinaryURL: binary, timeout: .seconds(5))
  }

  static var tokenActivity: [String: Any] {
    ["method": "account/usage/read", "result": [
      "summary": ["lifetimeTokens": 123], "dailyUsageBuckets": [] as [Any],
    ]]
  }

  static var responses: [[String: Any]] {
    [
      ["method": "initialize", "result": [:] as [String: Any]],
      ["method": "account/login/start", "result": ["type": "chatgptAuthTokens"]],
      ["method": "account/read", "result": [
        "account": ["type": "chatgpt", "email": "fixture@example.test", "planType": "pro"]
      ]],
      rateLimits(details: false), tokenActivity,
    ]
  }

  static func rateLimits(details: Bool) -> [String: Any] {
    ["method": "account/rateLimits/read", "result": [
      "rateLimits": ["primary": [
        "usedPercent": 12, "windowDurationMins": 10080, "resetsAt": 1_900_000_000
      ]],
      "rateLimitResetCredits": [
        "availableCount": 2,
        "credits": details ? [
          ["status": "available", "expiresAt": 1_900_000_001],
          ["status": "available", "expiresAt": 1_900_000_002],
        ] as Any : NSNull(),
      ],
    ]]
  }

  static func error(method: String, code: Int, message: String = "fixture error") -> [String: Any] {
    ["method": method, "error": ["code": code, "message": message]]
  }

  static var identityTimeoutError: [String: Any] {
    error(method: "account/read", code: -32603, message: "timed out loading ChatGPT account policy")
  }

  static func exitBeforeQuotaReply(once: Bool = false) -> [String: Any] {
    var response = rateLimits(details: true)
    response["exitBeforeReply"] = once ? "once" : "always"
    return response
  }

  static var quotaTransportError: [String: Any] {
    ["method": "account/rateLimits/read", "error": [
      "code": -32603, "message": "failed to fetch rate limits: error sending request for url",
    ]]
  }

  init(responses: [[String: Any]]) throws {
    root = FileManager.default.temporaryDirectory
      .appendingPathComponent("switchgpt-detail-fixture-" + UUID().uuidString)
    home = root.appendingPathComponent("home")
    binary = root.appendingPathComponent("fixture-codex")
    eventsURL = root.appendingPathComponent("events.jsonl")
    try FileManager.default.createDirectory(
      at: home, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    let auth = home.appendingPathComponent("auth.json")
    try fixtureChatGPTAuthentication(email: "fixture@example.test").write(to: auth)
    try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: auth.path)
    let encoded = String(decoding: try JSONSerialization.data(withJSONObject: responses), as: UTF8.self)
    let logPath = String(decoding: try JSONEncoder().encode(eventsURL.path), as: UTF8.self)
    let script = """
      #!/usr/bin/python3
      import json, sys, time, os, signal, fcntl
      responses = json.loads(r'''\(encoded)''')
      log_path = json.loads(r'''\(logPath)''')
      def first_occurrence(name):
          try:
              with open(log_path + '.' + name, 'x'):
                  return True
          except FileExistsError:
              return False
      def event(value):
          with open(log_path, 'a') as f:
              fcntl.flock(f, fcntl.LOCK_EX)
              f.write(json.dumps(value) + '\\n')
              f.flush()
      def stop(*args):
          event({'event':'end', 'pid':os.getpid()})
          sys.exit(0)
      signal.signal(signal.SIGTERM, signal.SIG_IGN if responses[0].get('ignoreTerminate') else stop)
      event({'event':'start', 'pid':os.getpid()})
      index = 0
      for line in sys.stdin:
          request = json.loads(line)
          if 'id' not in request:
              continue
          method = request['method']
          request_event = {'method':method}
          if method == 'account/read':
              request_event['refreshToken'] = request['params']['refreshToken']
          event(request_event)
          response = responses[index] if index < len(responses) else {}
          index += 1
          if response.get('method') != method:
              result = {'error':{'code':-32601, 'message':'unexpected fixture request'}}
          else:
              time.sleep(response.get('delay', 0))
              if response.get('delayOnce') and first_occurrence('delayed'):
                  time.sleep(response['delayOnce'])
              if response.get('exitBeforeReply') == 'always':
                  stop()
              if response.get('exitBeforeReply') == 'once' and first_occurrence('exited'):
                  stop()
              if response.get('errorOnce') and first_occurrence('error-' + str(index)):
                  result = {'error':response['errorOnce']}
              else:
                  result = {k:v for k,v in response.items() if k in ['result','error']}
          result['id'] = request['id']
          print(json.dumps(result), flush=True)
          if response.get('exitAfterReply'):
              stop()
      stop()
      """
    try Data(script.utf8).write(to: binary)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: binary.path)
  }

  func account(id: String = "fixture", identityHash: String? = nil) throws -> AccountRecord {
    let data = try JSONSerialization.data(withJSONObject: [
      "account": ["email": "fixture@example.test", "planType": "pro"]
    ])
    let identity = try CodexAccountDecoder.decode(from: data).identityHash
    return AccountRecord(
      id: AccountID(id), displayName: "Fixture", detail: "", planName: "Pro",
      symbolName: "person", accent: .blue,
      usage: AccountUsage(weekly: .init(usedPercent: 20, resetAt: Date())),
      source: .codexHome(path: home.path), identityHash: identityHash ?? identity)
  }

  func events() throws -> [[String: Any]] {
    try String(contentsOf: eventsURL, encoding: .utf8).split(separator: "\n").map {
      try JSONSerialization.jsonObject(with: Data($0.utf8)) as! [String: Any]
    }
  }

  func methods() throws -> [String] { try events().compactMap { $0["method"] as? String } }
  func remove() { try? FileManager.default.removeItem(at: root) }
}

func fixtureChatGPTAuthentication(email: String, accountID: String = "fixture-workspace")
  throws -> Data
{
  let claims: [String: Any] = [
    "email": email,
    "sub": "fixture-user",
    "https://api.openai.com/auth": ["chatgpt_account_id": accountID],
  ]
  let encoded = try JSONSerialization.data(withJSONObject: claims, options: [.sortedKeys])
    .base64EncodedString()
    .replacingOccurrences(of: "+", with: "-")
    .replacingOccurrences(of: "/", with: "_")
    .replacingOccurrences(of: "=", with: "")
  let jwt = "eyJhbGciOiJub25lIn0.\(encoded).fixture"
  return try JSONSerialization.data(withJSONObject: [
    "auth_mode": "chatgpt",
    "tokens": [
      "id_token": jwt, "access_token": jwt, "refresh_token": "fixture-refresh-token",
      "account_id": accountID,
    ],
  ], options: [.sortedKeys])
}
