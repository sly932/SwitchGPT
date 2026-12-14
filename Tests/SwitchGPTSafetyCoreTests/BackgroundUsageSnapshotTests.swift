import XCTest

@testable import SwitchGPTAppCore

final class BackgroundUsageSnapshotTests: XCTestCase {
  @MainActor
  func testDashboardLoadsSuccessfulSnapshotsWithoutChangingSelectionOrSavedAccountState() throws {
    let fixture = makeFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let savedAt = Date(timeIntervalSince1970: 100)
    let firstRefresh = Date(timeIntervalSince1970: 200.5)
    let partialRefresh = Date(timeIntervalSince1970: 300)
    let accounts = [account("first", at: savedAt), account("second", at: savedAt)]
    let saved = PreviewState(
      accounts: accounts, currentAccountID: accounts[1].id, lastRefreshedAt: savedAt)
    let persistence = PreviewStateFileStore(
      fileURL: fixture.directory.appendingPathComponent("preview-state.json"))
    try persistence.save(saved)
    try fixture.snapshots.save(
      [accounts[0].id: snapshot(20), accounts[1].id: snapshot(21)],
      for: accounts, refreshedAt: firstRefresh)
    try fixture.snapshots.save([accounts[0].id: snapshot(30)], for: accounts, refreshedAt: partialRefresh)

    let store = SwitchGPTAppStore(persistence: persistence, backgroundUsageStore: fixture.snapshots)
    store.reloadBackgroundUsage()

    XCTAssertEqual(store.accounts.map(\.usage.weekly.usedPercent), [30, 21])
    XCTAssertEqual(store.accounts.map(\.usageRefreshedAt), [partialRefresh, firstRefresh])
    XCTAssertEqual(store.lastRefreshedAt, firstRefresh)
    XCTAssertEqual(store.currentAccountID, accounts[1].id)
    XCTAssertEqual(try persistence.load(), saved)
  }

  func testOverlayRejectsOlderAndMismatchedSnapshots() throws {
    let fixture = makeFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let older = Date(timeIntervalSince1970: 100)
    let refreshed = Date(timeIntervalSince1970: 200)
    let newer = Date(timeIntervalSince1970: 300)
    let accounts = [account("first", at: older), account("second", at: older), account("third", at: older)]
    try fixture.snapshots.save(
      [accounts[0].id: snapshot(20), accounts[1].id: snapshot(20), accounts[2].id: snapshot(20)],
      for: accounts, refreshedAt: refreshed)
    try fixture.snapshots.save([accounts[0].id: snapshot(9)], for: accounts, refreshedAt: older)
    XCTAssertEqual(try fixture.snapshots.overlay(on: accounts).accounts.map(\.usage.weekly.usedPercent), [20, 20, 20])

    let changedAccounts = [account("first", at: newer), account("second", at: older, path: "/relocated"),
      account("third", at: older, identity: "abcdefabcdef"), account("new", at: older)]
    let result = try fixture.snapshots.overlay(on: changedAccounts)
    XCTAssertEqual(result.accounts, changedAccounts)
    XCTAssertNil(result.lastCompleteRefresh)
  }

  func testCompleteAndPartialFailuresKeepSavedTokensUntilANewSuccess() throws {
    let fixture = makeFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let original = Date(timeIntervalSince1970: 100)
    let completeFailure = Date(timeIntervalSince1970: 200)
    let partialFailure = Date(timeIntervalSince1970: 300)
    let recovery = Date(timeIntervalSince1970: 400)
    let saved = account("first", at: original)

    try fixture.snapshots.save([:], for: [saved], refreshedAt: completeFailure)
    let failed = try XCTUnwrap(fixture.snapshots.overlay(on: [saved]).accounts.first)
    XCTAssertEqual(failed.usage.weekly.usedPercent, 10)
    XCTAssertEqual(failed.usageRefreshedAt, original)
    XCTAssertEqual(failed.usage.tokenActivity?.lifetimeTokens, 10)
    XCTAssertEqual(failed.usage.tokenActivityRefreshedAt, original)
    XCTAssertEqual(failed.usage.tokenActivityAttemptedAt, completeFailure)
    XCTAssertTrue(failed.usage.tokenActivityIsStale)

    try fixture.snapshots.save(
      [saved.id: snapshot(30, tokens: nil)], for: [saved], refreshedAt: partialFailure)
    let partial = try XCTUnwrap(fixture.snapshots.overlay(on: [saved]).accounts.first)
    XCTAssertEqual(partial.usage.weekly.usedPercent, 30)
    XCTAssertEqual(partial.usageRefreshedAt, partialFailure)
    XCTAssertEqual(partial.usage.tokenActivity?.lifetimeTokens, 10)
    XCTAssertEqual(partial.usage.tokenActivityRefreshedAt, original)
    XCTAssertEqual(partial.usage.tokenActivityAttemptedAt, partialFailure)
    XCTAssertTrue(partial.usage.tokenActivityIsStale)

    try fixture.snapshots.save([saved.id: snapshot(35, tokens: 0)], for: [saved], refreshedAt: recovery)
    let recovered = try XCTUnwrap(fixture.snapshots.overlay(on: [saved]).accounts.first)
    XCTAssertEqual(recovered.usage.weekly.usedPercent, 35)
    XCTAssertEqual(recovered.usage.tokenActivity?.lifetimeTokens, 0)
    XCTAssertEqual(recovered.usage.tokenActivityRefreshedAt, recovery)
    XCTAssertEqual(recovered.usage.tokenActivityAttemptedAt, recovery)
    XCTAssertTrue(recovered.usage.tokenActivityWasLoaded)
    XCTAssertFalse(recovered.usage.tokenActivityIsStale)
  }

  func testOverlayKeepsNewerQuotaAndAttemptWhenOlderReadReturnsNewerTokenData() throws {
    let fixture = makeFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let original = Date(timeIntervalSince1970: 100)
    let tokenSuccess = Date(timeIntervalSince1970: 200)
    let backgroundFailure = Date(timeIntervalSince1970: 300)
    let foregroundFailure = Date(timeIntervalSince1970: 400)
    let saved = account("first", at: original)
    try fixture.snapshots.save(
      [saved.id: snapshot(30, tokens: nil)], for: [saved], refreshedAt: backgroundFailure)
    try fixture.snapshots.save(
      [saved.id: snapshot(20, tokens: 200)], for: [saved], refreshedAt: tokenSuccess)
    let background = try XCTUnwrap(fixture.snapshots.overlay(on: [saved]).accounts.first)
    XCTAssertEqual(background.usage.weekly.usedPercent, 30)
    XCTAssertEqual(background.usage.tokenActivity?.lifetimeTokens, 200)
    XCTAssertEqual(background.usage.tokenActivityAttemptedAt, backgroundFailure)

    var foreground = saved
    foreground.usage = saved.usage.applyingTokenActivityAttempt(
      from: snapshot(40, tokens: nil).usage, at: foregroundFailure, previousUsageRefreshedAt: original)
    foreground.usageRefreshedAt = foregroundFailure
    let combined = try XCTUnwrap(fixture.snapshots.overlay(on: [foreground]).accounts.first)
    XCTAssertEqual(combined.usage.weekly.usedPercent, 40)
    XCTAssertEqual(combined.usageRefreshedAt, foregroundFailure)
    XCTAssertEqual(combined.usage.tokenActivity?.lifetimeTokens, 200)
    XCTAssertEqual(combined.usage.tokenActivityRefreshedAt, tokenSuccess)
    XCTAssertEqual(combined.usage.tokenActivityAttemptedAt, foregroundFailure)
    XCTAssertTrue(combined.usage.tokenActivityIsStale)
  }

  func testFailureOnlyAppliesToAttemptedAndUnchangedProfiles() throws {
    let fixture = makeFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let earlier = Date(timeIntervalSince1970: 100)
    let later = Date(timeIntervalSince1970: 200)
    let accounts = [account("first", at: earlier), account("second", at: earlier)]
    try fixture.snapshots.save(
      [:], for: accounts, attemptedAccountIDs: [accounts[0].id], refreshedAt: later)
    let updated = try fixture.snapshots.overlay(on: accounts).accounts
    XCTAssertTrue(updated[0].usage.tokenActivityIsStale)
    XCTAssertEqual(updated[1], accounts[1])

    let relocated = [account("first", at: earlier, path: "/new-profile"), accounts[1]]
    XCTAssertEqual(try fixture.snapshots.overlay(on: relocated).accounts, relocated)
  }

  func testTokenOrderingPreservesFractionalSecondsInSavedState() throws {
    let fixture = makeFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let success = Date(timeIntervalSince1970: 100.125)
    let failure = Date(timeIntervalSince1970: 100.5)
    var saved = account("first", at: success)
    saved.usage = saved.usage.applyingTokenActivityAttempt(
      from: nil, at: failure, previousUsageRefreshedAt: success)
    let persistence = PreviewStateFileStore(fileURL: fixture.directory.appendingPathComponent("preview-state.json"))
    try persistence.save(PreviewState(accounts: [saved], currentAccountID: saved.id))
    let reloaded = try XCTUnwrap(persistence.load()?.accounts.first)

    XCTAssertEqual(reloaded.usage.tokenActivityRefreshedAt, success)
    XCTAssertEqual(reloaded.usage.tokenActivityAttemptedAt, failure)
    XCTAssertTrue(reloaded.usage.tokenActivityIsStale)
    try fixture.snapshots.save([saved.id: snapshot(20)], for: [saved], refreshedAt: success)
    let overlaid = try XCTUnwrap(fixture.snapshots.overlay(on: [reloaded]).accounts.first)
    XCTAssertEqual(overlaid.usage.tokenActivityRefreshedAt, success)
    XCTAssertEqual(overlaid.usage.tokenActivityAttemptedAt, failure)
    XCTAssertTrue(overlaid.usage.tokenActivityIsStale)
  }

  func testOverlayIgnoresMissingCacheAndRejectsUntrustedFile() throws {
    let fixture = makeFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let accounts = [account("first", at: Date(timeIntervalSince1970: 100))]
    XCTAssertEqual(try fixture.snapshots.overlay(on: accounts).accounts, accounts)

    try fixture.snapshots.save([accounts[0].id: snapshot(20)], for: accounts)
    try FileManager.default.setAttributes(
      [.posixPermissions: 0o644], ofItemAtPath: fixture.snapshots.fileURL.path)
    XCTAssertThrowsError(try fixture.snapshots.overlay(on: accounts)) { error in
      XCTAssertEqual(error as? PreviewStatePersistenceError, .insecureFile)
    }
    XCTAssertThrowsError(try fixture.snapshots.save([accounts[0].id: snapshot(30)], for: accounts)) { error in
      XCTAssertEqual(error as? PreviewStatePersistenceError, .insecureFile)
    }

    let target = fixture.directory.appendingPathComponent("original.json")
    try FileManager.default.moveItem(at: fixture.snapshots.fileURL, to: target)
    try FileManager.default.createSymbolicLink(at: fixture.snapshots.fileURL, withDestinationURL: target)
    let original = try Data(contentsOf: target)
    XCTAssertThrowsError(try fixture.snapshots.save([accounts[0].id: snapshot(30)], for: accounts))
    XCTAssertEqual(try Data(contentsOf: target), original)
  }

  func testSaveRebuildsMalformedOwnedCache() throws {
    let fixture = makeFixture()
    defer { try? FileManager.default.removeItem(at: fixture.directory) }
    let accounts = [account("first", at: Date(timeIntervalSince1970: 100))]
    try fixture.snapshots.save([accounts[0].id: snapshot(20)], for: accounts)
    let malformedCaches = [
      Data("{".utf8),
      Data(#"{"schemaVersion":99,"entries":{}}"#.utf8),
      Data(repeating: 0, count: PreviewStateFileStore.maximumFileSize + 1),
    ]

    for malformedCache in malformedCaches {
      try malformedCache.write(to: fixture.snapshots.fileURL)
      XCTAssertThrowsError(try fixture.snapshots.overlay(on: accounts))
      try fixture.snapshots.save([accounts[0].id: snapshot(30)], for: accounts)
      let updated = try fixture.snapshots.overlay(on: accounts)
      XCTAssertEqual(updated.accounts.map(\.usage.weekly.usedPercent), [30])
    }
  }

  private func makeFixture() -> (directory: URL, snapshots: BackgroundUsageSnapshotStore) {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("switchgpt-background-usage-" + UUID().uuidString, isDirectory: true)
    return (directory, BackgroundUsageSnapshotStore(fileURL: directory.appendingPathComponent("usage.json")))
  }

  private func account(
    _ id: String, at date: Date, path: String? = nil, identity: String = "0123456789ab"
  ) -> AccountRecord {
    AccountRecord(
      id: AccountID(id), displayName: id, detail: "", planName: "ChatGPT Plus",
      symbolName: "person", accent: .green, usage: snapshot(10).usage,
      source: .codexHome(path: path ?? "/profiles/" + id), identityHash: identity,
      usageRefreshedAt: date)
  }

  private func snapshot(_ usedPercent: Int, tokens: Int? = 10) -> AccountQuotaSnapshot {
    let quota = AccountUsage(
      weekly: UsageWindow(usedPercent: usedPercent, resetAt: Date(timeIntervalSince1970: 1_000)))
    let usage = tokens.map {
      quota.withTokenActivity(.init(
        lifetimeTokens: $0, peakDailyTokens: nil, longestRunningTurnSec: nil,
        currentStreakDays: nil, longestStreakDays: nil, dailyUsageBuckets: nil))
    } ?? quota
    return AccountQuotaSnapshot(planName: "ChatGPT Pro", usage: usage)
  }
}
