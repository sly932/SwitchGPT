import Foundation

/// A read-only summary of the last usable Token result for each saved account.
public struct AllAccountsTokenActivity: Equatable, Sendable {
  public let activity: AccountTokenActivity?
  public let accountCount: Int
  public let contributingAccountCount: Int
  public let hasMissingData: Bool
  public let hasStaleTokenActivity: Bool
  public let currentStreakIsLowerBound: Bool
  public let activityCalendar: TokenActivityCalendar

  public init(accounts: [AccountRecord], now: Date = Date()) {
    let activityCalendar = TokenActivityCalendar(now: now)
    self.activityCalendar = activityCalendar
    let activities = accounts.compactMap { $0.usage.tokenActivity }.filter(\.hasUsableData)
    accountCount = accounts.count
    contributingAccountCount = activities.count
    hasStaleTokenActivity = accounts.contains { $0.usage.tokenActivityIsStale }
    hasMissingData = activities.count < accounts.count || activities.contains {
      $0.lifetimeTokens == nil || $0.longestRunningTurnSec == nil || $0.dailyUsageBuckets == nil
    }
    guard !activities.isEmpty else {
      activity = nil
      currentStreakIsLowerBound = false
      return
    }

    let lifetimeTokens = activities.compactMap(\.lifetimeTokens)
    var byDate: [Date: (tokens: Int, accountCount: Int)] = [:]
    let dailyRecordsWereReturned = activities.contains { $0.dailyUsageBuckets != nil }
    for item in activities {
      // Match the individual chart: a duplicate date within one snapshot uses the last record.
      let accountDays = Dictionary(
        (item.dailyUsageBuckets ?? []).map { ($0.startDate, $0.tokens) },
        uniquingKeysWith: { _, latest in latest })
      for (key, tokens) in accountDays {
        guard let date = activityCalendar.date(for: key), date <= activityCalendar.today else {
          continue
        }
        byDate[date, default: (0, 0)].tokens += tokens
        byDate[date, default: (0, 0)].accountCount += 1
      }
    }

    let days = byDate.sorted { $0.key < $1.key }
    let peak = days.lazy.filter { $0.key >= activityCalendar.firstWeekStart }.map { $0.value.tokens }.max()
    let calendar = activityCalendar.calendar
    var runLength = 0
    var longestRun = 0
    var runStart: Date?
    var lastActiveDate: Date?
    for (date, entry) in days where entry.tokens > 0 {
      if calendar.date(byAdding: .day, value: -1, to: date) == lastActiveDate {
        runLength += 1
      } else {
        runStart = date
        runLength = 1
      }
      longestRun = max(longestRun, runLength)
      lastActiveDate = date
    }

    func isConfirmedZero(_ date: Date) -> Bool {
      guard let totals = byDate[date] else { return false }
      return totals.tokens == 0 && totals.accountCount == accounts.count
    }

    let today = activityCalendar.today
    let yesterday = calendar.date(byAdding: .day, value: -1, to: today)!
    let currentStreak: Int?
    if let lastActiveDate, lastActiveDate >= yesterday, let runStart {
      currentStreak = runLength
      let dayBeforeRun = calendar.date(byAdding: .day, value: -1, to: runStart)!
      currentStreakIsLowerBound = !isConfirmedZero(dayBeforeRun)
    } else {
      currentStreak = isConfirmedZero(today) && isConfirmedZero(yesterday) ? 0 : nil
      currentStreakIsLowerBound = false
    }

    activity = AccountTokenActivity(
      lifetimeTokens: lifetimeTokens.isEmpty ? nil : lifetimeTokens.reduce(0, +),
      peakDailyTokens: peak,
      longestRunningTurnSec: activities.compactMap(\.longestRunningTurnSec).max(),
      currentStreakDays: currentStreak,
      longestStreakDays: days.isEmpty ? nil : longestRun,
      dailyUsageBuckets: dailyRecordsWereReturned ? days.map { date, entry in
        .init(startDate: activityCalendar.key(for: date), tokens: entry.tokens)
      } : nil
    )
  }
}

/// UTC dates and whole-week boundaries shared by the Token chart and its summary.
public struct TokenActivityCalendar: Equatable, Sendable {
  public let calendar: Calendar
  public let today: Date
  public let firstWeekStart: Date
  public let lastWeekStart: Date

  public init(now: Date = Date()) {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(secondsFromGMT: 0)!
    calendar.firstWeekday = 2
    self.calendar = calendar
    let today = calendar.startOfDay(for: now)
    self.today = today
    let firstDay = calendar.date(byAdding: .day, value: -364, to: today)!
    firstWeekStart = calendar.dateInterval(of: .weekOfYear, for: firstDay)!.start
    lastWeekStart = calendar.dateInterval(of: .weekOfYear, for: today)!.start
  }

  public func date(for key: String) -> Date? {
    let parts = key.split(separator: "-")
    guard parts.count == 3, let year = Int(parts[0]), let month = Int(parts[1]),
      let day = Int(parts[2]),
      let date = calendar.date(from: DateComponents(year: year, month: month, day: day)),
      self.key(for: date) == key
    else { return nil }
    return date
  }

  public func key(for date: Date) -> String {
    let parts = calendar.dateComponents([.year, .month, .day], from: date)
    return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
  }
}

/// The Token amounts at which each heatmap mode enters a darker positive-usage band.
public enum TokenActivityColorScale: CaseIterable, Hashable, Sendable {
  case daily
  case weekly
  case cumulative

  public var thresholds: [Int] {
    switch self {
    case .daily: [50_000_000, 300_000_000, 1_000_000_000]
    case .weekly: [200_000_000, 1_500_000_000, 5_000_000_000]
    case .cumulative: [1_000_000_000, 5_000_000_000, 20_000_000_000]
    }
  }

  public func colorBand(for positiveTokens: Int) -> Int {
    thresholds.prefix(while: { positiveTokens >= $0 }).count
  }
}
