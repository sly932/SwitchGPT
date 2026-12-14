import XCTest
@testable import SwitchGPTAppCore

final class AllAccountsTokenActivityTests: XCTestCase {
  func testUsesDailyTotalsAndActualLongestTurnAcrossAccounts() {
    let first = account("first", activity: activity(100, peak: 70, seconds: 60, current: 2, longest: 4,
      days: [.init(startDate: "2026-10-07", tokens: 0),
        .init(startDate: "2026-10-08", tokens: 20),
        .init(startDate: "2026-10-09", tokens: 50)]))
    let second = account("second", activity: activity(200, peak: 80, seconds: 120, current: 3, longest: 5,
      days: [.init(startDate: "2026-10-07", tokens: 0),
        .init(startDate: "2026-10-08", tokens: 30)]))
    let summary = AllAccountsTokenActivity(accounts: [first, second], now: date("2026-10-09"))
    XCTAssertEqual(summary.activity, activity(300, peak: 50, seconds: 120, current: 2, longest: 2,
      days: [.init(startDate: "2026-10-07", tokens: 0),
        .init(startDate: "2026-10-08", tokens: 50),
        .init(startDate: "2026-10-09", tokens: 50)]))
    XCTAssertEqual(summary.contributingAccountCount, 2)
    XCTAssertFalse(summary.hasMissingData)
    XCTAssertEqual(summary.latestRecordedActiveDate, "2026-10-09")
  }

  func testIncludesLastSuccessfulActivityFromStaleAccounts() {
    let healthy = account("healthy", activity: activity(100))
    let stale = account("stale", activity: activity(9_000), stale: true)
    let missing = account("missing", activity: nil)
    let summary = AllAccountsTokenActivity(accounts: [healthy, stale, missing])
    XCTAssertEqual(summary.activity?.lifetimeTokens, 9_100)
    XCTAssertEqual(summary.accountCount, 3)
    XCTAssertEqual(summary.contributingAccountCount, 2)
    XCTAssertTrue(summary.hasStaleTokenActivity)
  }

  func testPeakUsesTheRenderedDateRangeAndLongestStreakUsesReturnedHistory() {
    let first = account("first", activity: activity(0, peak: 10_000, days: [
      .init(startDate: "2025-12-06", tokens: 9_000),
      .init(startDate: "2025-12-07", tokens: 9_000),
      .init(startDate: "2025-12-08", tokens: 30),
      .init(startDate: "2026-12-11", tokens: 20),
      .init(startDate: "2026-12-12", tokens: 10_000),
    ]))
    let summary = AllAccountsTokenActivity(accounts: [first], now: date("2026-12-11"))
    XCTAssertEqual(summary.activityCalendar.key(for: summary.activityCalendar.firstWeekStart),
      "2025-12-08")
    XCTAssertEqual(summary.activity?.peakDailyTokens, 30)
    XCTAssertEqual(summary.activity?.longestStreakDays, 3)
    XCTAssertEqual(summary.activity?.currentStreakDays, 1)
    XCTAssertEqual(summary.latestRecordedActiveDate, "2026-12-11")
  }

  func testLatestRecordedStreakCrossesYearsAndSurvivesMissingRecentDays() {
    let first = account("first", activity: activity(0, days: [
      .init(startDate: "2026-12-29", tokens: 0),
      .init(startDate: "2026-12-30", tokens: 20),
      .init(startDate: "2027-01-01", tokens: 10),
    ]))
    let second = account("second", activity: activity(0, days: [
      .init(startDate: "2026-12-31", tokens: 30),
    ]))
    let summary = AllAccountsTokenActivity(accounts: [first, second], now: date("2027-01-02"))
    XCTAssertEqual(summary.activity?.currentStreakDays, 3)
    XCTAssertEqual(summary.activity?.longestStreakDays, 3)
    XCTAssertEqual(summary.latestRecordedActiveDate, "2027-01-01")

    let afterGap = AllAccountsTokenActivity(accounts: [first, second], now: date("2027-01-03"))
    XCTAssertEqual(afterGap.activity?.currentStreakDays, 3)
    XCTAssertEqual(afterGap.activity?.longestStreakDays, 3)
    XCTAssertEqual(afterGap.latestRecordedActiveDate, "2027-01-01")
  }

  func testTrailingZeroDoesNotChangeTheLatestRecordedActiveRun() {
    let account = account("first", activity: activity(0, days: [
      .init(startDate: "2026-12-10", tokens: 10),
      .init(startDate: "2026-12-11", tokens: 10),
      .init(startDate: "2026-12-12", tokens: 0),
    ]))
    let summary = AllAccountsTokenActivity(accounts: [account], now: date("2026-12-14"))
    XCTAssertEqual(summary.activity?.currentStreakDays, 2)
    XCTAssertEqual(summary.activity?.longestStreakDays, 2)
    XCTAssertEqual(summary.latestRecordedActiveDate, "2026-12-11")
  }

  func testExplicitZeroIsDifferentFromMissingDailyRecords() {
    let zeros = account("zeros", activity: activity(0, days: [
      .init(startDate: "2026-12-10", tokens: 0), .init(startDate: "2026-12-11", tokens: 0),
    ]))
    let confirmed = AllAccountsTokenActivity(accounts: [zeros], now: date("2026-12-11"))
    XCTAssertEqual(confirmed.activity?.peakDailyTokens, 0)
    XCTAssertEqual(confirmed.activity?.longestStreakDays, 0)
    XCTAssertEqual(confirmed.activity?.currentStreakDays, 0)

    let missing = account("missing", activity: activity(nil, days: []))
    let partial = AllAccountsTokenActivity(accounts: [zeros, missing], now: date("2026-12-11"))
    XCTAssertEqual(partial.activity?.peakDailyTokens, 0)
    XCTAssertEqual(partial.activity?.currentStreakDays, 0)
    XCTAssertNil(partial.latestRecordedActiveDate)
    XCTAssertTrue(partial.hasMissingData)
    XCTAssertFalse(partial.hasStaleTokenActivity)
  }

  func testFixedColorBandsAtEveryTokenThreshold() {
    let thresholdsByMode: [(TokenActivityColorScale, [Int])] = [
      (.daily, [50_000_000, 300_000_000, 1_000_000_000]),
      (.weekly, [200_000_000, 1_500_000_000, 5_000_000_000]),
      (.cumulative, [1_000_000_000, 5_000_000_000, 20_000_000_000]),
    ]
    for (mode, thresholds) in thresholdsByMode {
      XCTAssertEqual(mode.thresholds, thresholds)
      for (band, threshold) in thresholds.enumerated() {
        XCTAssertEqual(mode.colorBand(for: threshold - 1), band)
        XCTAssertEqual(mode.colorBand(for: threshold), band + 1)
      }
    }
  }

  func testUnknownValuesStayUnknownAndPartialDataIsIdentified() {
    let partial = account("partial", activity: activity(0))
    let missing = account("missing", activity: nil)
    let summary = AllAccountsTokenActivity(accounts: [partial, missing])
    XCTAssertEqual(summary.activity?.lifetimeTokens, 0)
    XCTAssertNil(summary.activity?.peakDailyTokens)
    XCTAssertNil(summary.activity?.dailyUsageBuckets)
    XCTAssertNil(summary.activity?.currentStreakDays)
    XCTAssertNil(summary.latestRecordedActiveDate)
    XCTAssertEqual(summary.accountCount, 2)
    XCTAssertEqual(summary.contributingAccountCount, 1)
    XCTAssertTrue(summary.hasMissingData)
    XCTAssertNil(AllAccountsTokenActivity(accounts: [missing]).activity)
    XCTAssertNil(AllAccountsTokenActivity(accounts: []).activity)
  }

  func testDuplicateDateWithinOneAccountUsesLatestValueBeforeSummingAccounts() {
    let first = account("first", activity: activity(100, days: [
      .init(startDate: "2026-10-09", tokens: 10),
      .init(startDate: "2026-10-09", tokens: 20)]))
    let second = account("second", activity: activity(100, days: [
      .init(startDate: "2026-10-09", tokens: 30)]))
    XCTAssertEqual(AllAccountsTokenActivity(accounts: [first, second]).activity?.dailyUsageBuckets,
      [.init(startDate: "2026-10-09", tokens: 50)])
    let emptyDays = account("empty", activity: activity(0, days: []))
    XCTAssertEqual(AllAccountsTokenActivity(accounts: [emptyDays]).activity?.dailyUsageBuckets, [])
    XCTAssertNil(AllAccountsTokenActivity(accounts: [emptyDays]).activity?.peakDailyTokens)
  }

  @MainActor
  func testSummaryNeverFetchesAndFollowsBothExistingRefreshPathsAndRemoval() async {
    let first = account("first", activity: activity(10))
    let second = account("second", activity: activity(20))
    let reader = SummaryTestReader()
    let store = SwitchGPTAppStore(quotaReader: reader, initialAccounts: [first, second])
    XCTAssertEqual(store.allAccountsTokenActivity.activity?.lifetimeTokens, 30)
    XCTAssertEqual(store.allAccountsTokenActivity.activity?.lifetimeTokens, 30)
    let initialCalls = await reader.calls
    XCTAssertEqual(initialCalls, 0)

    await reader.set(snapshots: [first.id: snapshot(100), second.id: snapshot(200)])
    await store.refresh()
    XCTAssertEqual(store.allAccountsTokenActivity.activity?.lifetimeTokens, 300)
    let refreshedCalls = await reader.calls
    XCTAssertEqual(refreshedCalls, 1)

    await reader.set(snapshots: [first.id: snapshot(150)])
    await store.refresh()
    XCTAssertEqual(store.accounts[1].usage.tokenActivity?.lifetimeTokens, 200)
    XCTAssertEqual(store.allAccountsTokenActivity.activity?.lifetimeTokens, 350)
    XCTAssertFalse(store.allAccountsTokenActivity.hasStaleTokenActivity)

    await reader.set(snapshots: [second.id: snapshot(250)])
    let refreshed = await store.refreshAccount(second.id)
    XCTAssertTrue(refreshed)
    XCTAssertEqual(store.allAccountsTokenActivity.activity?.lifetimeTokens, 400)
    XCTAssertFalse(store.allAccountsTokenActivity.hasStaleTokenActivity)
    store.removeMockAccount(second.id)
    XCTAssertEqual(store.allAccountsTokenActivity.activity?.lifetimeTokens, 150)
    let finalCalls = await reader.calls
    _ = store.allAccountsTokenActivity
    let afterReadCalls = await reader.calls
    XCTAssertEqual(afterReadCalls, finalCalls)
  }

  private func activity(_ lifetime: Int?, peak: Int? = nil, seconds: Int? = nil,
    current: Int? = nil, longest: Int? = nil, days: [AccountTokenActivity.DailyBucket]? = nil
  ) -> AccountTokenActivity {
    .init(lifetimeTokens: lifetime, peakDailyTokens: peak, longestRunningTurnSec: seconds,
      currentStreakDays: current, longestStreakDays: longest, dailyUsageBuckets: days)
  }

  private func date(_ value: String) -> Date {
    TokenActivityCalendar().date(for: value)!
  }

  private func account(_ id: String, activity: AccountTokenActivity?, stale: Bool = false) -> AccountRecord {
    .init(id: AccountID(id), displayName: id, detail: "", planName: "Plus",
      symbolName: "person", accent: .blue,
      usage: .init(weekly: .init(usedPercent: 10, resetAt: Date()), tokenActivity: activity,
        tokenActivityWasLoaded: activity != nil && !stale,
        tokenActivityAttemptedAt: stale ? date("2026-12-11") : nil))
  }

  private func snapshot(_ tokens: Int) -> AccountQuotaSnapshot {
    .init(planName: "Plus", usage: account("fixture", activity: activity(tokens)).usage)
  }
}

private actor SummaryTestReader: QuotaReading {
  private(set) var calls = 0
  private var snapshots: [AccountID: AccountQuotaSnapshot] = [:]
  func set(snapshots: [AccountID: AccountQuotaSnapshot]) { self.snapshots = snapshots }
  func fetchSnapshots(for accounts: [AccountRecord]) async throws -> [AccountID: AccountQuotaSnapshot] {
    calls += 1
    return snapshots.filter { key, _ in accounts.contains { $0.id == key } }
  }
}
