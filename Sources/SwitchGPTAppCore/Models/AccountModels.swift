import Foundation

public struct AccountID: Hashable, Codable, Sendable, Identifiable {
  public let rawValue: String

  public var id: String { rawValue }

  public init(_ rawValue: String) {
    self.rawValue = rawValue
  }
}

public enum AccountAccent: String, CaseIterable, Codable, Equatable, Hashable, Sendable {
  case orange
  case blue
  case purple
  case green
}

public enum AccountSource: Codable, Equatable, Hashable, Sendable {
  case mock
  case codexHome(path: String)
}

public struct UsageWindow: Codable, Equatable, Hashable, Sendable {
  public let usedPercent: Int
  public let resetAt: Date

  public var remainingPercent: Int {
    100 - usedPercent
  }

  public init(usedPercent: Int, resetAt: Date) {
    self.usedPercent = min(max(usedPercent, 0), 100)
    self.resetAt = resetAt
  }
}

public struct CreditBalance: Codable, Equatable, Hashable, Sendable {
  public let hasCredits: Bool
  public let unlimited: Bool
  public let points: Decimal?

  public var isDisplayable: Bool {
    unlimited || points != nil || hasCredits
  }

  /// ChatGPT displays 1,000 credit points as US$40.
  public var usdBalance: Decimal? {
    points.map { $0 * Decimal(4) / Decimal(100) }
  }

  public init(hasCredits: Bool, unlimited: Bool, points: Decimal? = nil) {
    self.hasCredits = hasCredits
    self.unlimited = unlimited
    self.points = points
  }

  private enum CodingKeys: String, CodingKey {
    case hasCredits
    case unlimited
    case points
    case legacyBalance = "balance"
  }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    hasCredits = try container.decode(Bool.self, forKey: .hasCredits)
    unlimited = try container.decode(Bool.self, forKey: .unlimited)
    points =
      try container.decodeIfPresent(Decimal.self, forKey: .points)
      ?? container.decodeIfPresent(Decimal.self, forKey: .legacyBalance)
  }

  public func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(hasCredits, forKey: .hasCredits)
    try container.encode(unlimited, forKey: .unlimited)
    try container.encodeIfPresent(points, forKey: .points)
  }
}

/// Metadata-only reset-credit detail used by the read-only dashboard.
///
/// The app-server also returns an opaque identifier that can be used to redeem a
/// credit. SwitchGPT intentionally does not model or persist that identifier.
public struct RateLimitResetCredit: Codable, Equatable, Hashable, Sendable {
  public let expiresAt: Date?

  public init(expiresAt: Date?) {
    self.expiresAt = expiresAt
  }
}

public struct RateLimitResetCreditExpirationGroup: Equatable, Hashable, Sendable {
  public let expiresAt: Date?
  public let count: Int

  public init(expiresAt: Date?, count: Int) {
    self.expiresAt = expiresAt
    self.count = max(0, count)
  }
}

public struct RateLimitResetCreditsSummary: Codable, Equatable, Hashable, Sendable {
  public let availableCount: Int

  /// `nil` means the backend returned only the authoritative count. An empty
  /// array means details were loaded and no available detail rows were returned.
  public let credits: [RateLimitResetCredit]?

  public var nearestKnownExpiry: Date? {
    credits?.compactMap(\.expiresAt).min()
  }

  public var knownDetailCount: Int {
    credits?.count ?? 0
  }

  public var missingDetailCount: Int {
    max(availableCount - knownDetailCount, 0)
  }

  public var detailsAreComplete: Bool {
    credits != nil && missingDetailCount == 0
  }

  public var expirationGroups: [RateLimitResetCreditExpirationGroup] {
    let grouped = Dictionary(grouping: credits ?? [], by: \.expiresAt)
    return grouped.map { expiresAt, credits in
      RateLimitResetCreditExpirationGroup(expiresAt: expiresAt, count: credits.count)
    }
    .sorted { lhs, rhs in
      switch (lhs.expiresAt, rhs.expiresAt) {
      case (let left?, let right?):
        return left < right
      case (_?, nil):
        return true
      case (nil, _?):
        return false
      case (nil, nil):
        return false
      }
    }
  }

  public init(availableCount: Int, credits: [RateLimitResetCredit]?) {
    let normalizedAvailableCount = max(0, availableCount)
    self.availableCount = normalizedAvailableCount
    self.credits = credits.map { Array($0.prefix(normalizedAvailableCount)) }
  }

  private enum CodingKeys: String, CodingKey {
    case availableCount
    case credits
  }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    let normalizedAvailableCount =
      max(0, try container.decode(Int.self, forKey: .availableCount))
    availableCount = normalizedAvailableCount
    let decodedCredits =
      try container.decodeIfPresent([RateLimitResetCredit].self, forKey: .credits)
    credits = decodedCredits.map { Array($0.prefix(normalizedAvailableCount)) }
  }
}

public struct AccountUsage: Codable, Equatable, Hashable, Sendable {
  public let weekly: UsageWindow
  public let fiveHour: UsageWindow?
  public let credits: CreditBalance?
  public let creditsWereLoaded: Bool
  public let resetCredits: RateLimitResetCreditsSummary?
  public let resetCreditsWereLoaded: Bool
  /// Last usable Token data, including data retained after a failed refresh.
  public let tokenActivity: AccountTokenActivity?
  /// Whether the latest Token activity attempt returned usable data.
  public let tokenActivityWasLoaded: Bool
  public let tokenActivityRefreshedAt: Date?
  public let tokenActivityAttemptedAt: Date?

  public var tokenActivityIsStale: Bool {
    tokenActivity?.hasUsableData == true && tokenActivityAttemptedAt != nil && !tokenActivityWasLoaded
  }

  var hasUnavailableDetails: Bool {
    !tokenActivityWasLoaded
      || (resetCredits.map { $0.availableCount > 0 && $0.credits == nil } ?? false)
  }

  public init(
    weekly: UsageWindow,
    fiveHour: UsageWindow? = nil,
    credits: CreditBalance? = nil,
    creditsWereLoaded: Bool? = nil,
    resetCredits: RateLimitResetCreditsSummary? = nil,
    resetCreditsWereLoaded: Bool? = nil,
    tokenActivity: AccountTokenActivity? = nil,
    tokenActivityWasLoaded: Bool = false,
    tokenActivityRefreshedAt: Date? = nil,
    tokenActivityAttemptedAt: Date? = nil
  ) {
    self.weekly = weekly
    self.fiveHour = fiveHour
    self.credits = credits
    self.creditsWereLoaded = creditsWereLoaded ?? (credits != nil)
    self.resetCredits = resetCredits
    self.resetCreditsWereLoaded = resetCreditsWereLoaded ?? (resetCredits != nil)
    self.tokenActivity = tokenActivity
    self.tokenActivityWasLoaded = tokenActivityWasLoaded
    self.tokenActivityRefreshedAt = tokenActivityRefreshedAt
    self.tokenActivityAttemptedAt = tokenActivityAttemptedAt
  }

  private enum CodingKeys: String, CodingKey {
    case weekly
    case fiveHour
    case credits
    case creditsWereLoaded
    case resetCredits
    case resetCreditsWereLoaded
    case tokenActivity
    case tokenActivityWasLoaded
    case tokenActivityRefreshedAt
    case tokenActivityAttemptedAt
  }

  public init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    weekly = try container.decode(UsageWindow.self, forKey: .weekly)
    fiveHour = try container.decodeIfPresent(UsageWindow.self, forKey: .fiveHour)
    credits = try container.decodeIfPresent(CreditBalance.self, forKey: .credits)
    creditsWereLoaded =
      try container.decodeIfPresent(Bool.self, forKey: .creditsWereLoaded) ?? false
    resetCredits =
      try container.decodeIfPresent(RateLimitResetCreditsSummary.self, forKey: .resetCredits)
    resetCreditsWereLoaded =
      try container.decodeIfPresent(Bool.self, forKey: .resetCreditsWereLoaded) ?? false
    tokenActivity = try container.decodeIfPresent(AccountTokenActivity.self, forKey: .tokenActivity)
    tokenActivityWasLoaded =
      try container.decodeIfPresent(Bool.self, forKey: .tokenActivityWasLoaded) ?? false
    tokenActivityRefreshedAt = try container.decodeIfPresent(Double.self, forKey: .tokenActivityRefreshedAt)
      .map(Date.init(timeIntervalSince1970:))
    tokenActivityAttemptedAt = try container.decodeIfPresent(Double.self, forKey: .tokenActivityAttemptedAt)
      .map(Date.init(timeIntervalSince1970:))
  }

  public func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(weekly, forKey: .weekly)
    try container.encodeIfPresent(fiveHour, forKey: .fiveHour)
    try container.encodeIfPresent(credits, forKey: .credits)
    try container.encode(creditsWereLoaded, forKey: .creditsWereLoaded)
    try container.encodeIfPresent(resetCredits, forKey: .resetCredits)
    try container.encode(resetCreditsWereLoaded, forKey: .resetCreditsWereLoaded)
    try container.encodeIfPresent(tokenActivity, forKey: .tokenActivity)
    try container.encode(tokenActivityWasLoaded, forKey: .tokenActivityWasLoaded)
    // The saved preview's ISO-8601 encoder truncates dates to seconds. Preserve Token ordering
    // when a successful read and a failure occur within the same second.
    try container.encodeIfPresent(tokenActivityRefreshedAt?.timeIntervalSince1970, forKey: .tokenActivityRefreshedAt)
    try container.encodeIfPresent(tokenActivityAttemptedAt?.timeIntervalSince1970, forKey: .tokenActivityAttemptedAt)
  }

  public func withTokenActivity(_ activity: AccountTokenActivity) -> AccountUsage {
    replacingTokenActivity(activity, wasLoaded: true, refreshedAt: nil, attemptedAt: nil)
  }

  /// Apply one query result while preserving any separately newer quota or Token data.
  func applyingTokenActivityAttempt(
    from refreshedUsage: AccountUsage?, at attemptedAt: Date, previousUsageRefreshedAt: Date?,
    replaceQuota: Bool = true
  ) -> AccountUsage {
    let activity = refreshedUsage?.tokenActivityWasLoaded == true
      ? refreshedUsage?.usableTokenActivity : nil
    let attempt = (refreshedUsage ?? self).replacingTokenActivity(
      activity, wasLoaded: activity != nil, refreshedAt: activity.map { _ in attemptedAt },
      attemptedAt: attemptedAt)
    if refreshedUsage != nil && replaceQuota {
      return attempt.mergingTokenActivity(
        from: self, usageRefreshedAt: nil, otherUsageRefreshedAt: previousUsageRefreshedAt)
    }
    return mergingTokenActivity(
      from: attempt, usageRefreshedAt: previousUsageRefreshedAt, otherUsageRefreshedAt: nil)
  }

  /// Combine Token history and attempt status independently of the chosen quota snapshot.
  func mergingTokenActivity(
    from other: AccountUsage, usageRefreshedAt: Date?, otherUsageRefreshedAt: Date?
  ) -> AccountUsage {
    let savedActivity = usableTokenActivity
    let incomingActivity = other.usableTokenActivity
    let savedSuccess = tokenSuccessDate(legacyQuotaRefreshedAt: usageRefreshedAt)
    let incomingSuccess = other.tokenSuccessDate(legacyQuotaRefreshedAt: otherUsageRefreshedAt)
    let savedAttempt = tokenActivityAttemptedAt ?? (tokenActivityWasLoaded ? savedSuccess : nil)
    let incomingAttempt = other.tokenActivityAttemptedAt ?? (other.tokenActivityWasLoaded ? incomingSuccess : nil)
    let takeIncomingActivity = incomingActivity != nil
      && (savedActivity == nil || isLater(incomingSuccess, than: savedSuccess))
    let takeIncomingAttempt = isLater(incomingAttempt, than: savedAttempt)
    guard takeIncomingActivity || takeIncomingAttempt else { return self }

    let activity = takeIncomingActivity ? incomingActivity : savedActivity
    let succeededAt = takeIncomingActivity ? incomingSuccess : savedSuccess
    let attemptedAt = takeIncomingAttempt ? incomingAttempt : savedAttempt
    let wasLoaded = attemptedAt.map { $0 == succeededAt }
      ?? (takeIncomingActivity ? other.tokenActivityWasLoaded : tokenActivityWasLoaded)
    return replacingTokenActivity(
      activity, wasLoaded: wasLoaded, refreshedAt: succeededAt, attemptedAt: attemptedAt)
  }

  private var usableTokenActivity: AccountTokenActivity? {
    tokenActivity.flatMap { $0.hasUsableData ? $0 : nil }
  }

  private func tokenSuccessDate(legacyQuotaRefreshedAt: Date?) -> Date? {
    guard usableTokenActivity != nil else { return nil }
    return tokenActivityRefreshedAt ?? (tokenActivityAttemptedAt == nil ? legacyQuotaRefreshedAt : nil)
  }

  private func isLater(_ date: Date?, than other: Date?) -> Bool {
    date.map { later in other.map { later > $0 } ?? true } ?? false
  }

  private func replacingTokenActivity(
    _ activity: AccountTokenActivity?, wasLoaded: Bool, refreshedAt: Date?, attemptedAt: Date?
  ) -> AccountUsage {
    AccountUsage(
      weekly: weekly,
      fiveHour: fiveHour,
      credits: credits,
      creditsWereLoaded: creditsWereLoaded,
      resetCredits: resetCredits,
      resetCreditsWereLoaded: resetCreditsWereLoaded,
      tokenActivity: activity,
      tokenActivityWasLoaded: wasLoaded,
      tokenActivityRefreshedAt: refreshedAt,
      tokenActivityAttemptedAt: attemptedAt
    )
  }
}

/// The account-level usage returned by Codex services. Missing values are unknown, not zero.
public struct AccountTokenActivity: Codable, Equatable, Hashable, Sendable {
  public struct DailyBucket: Codable, Equatable, Hashable, Sendable {
    public let startDate: String
    public let tokens: Int

    public init(startDate: String, tokens: Int) {
      self.startDate = startDate
      self.tokens = tokens
    }
  }

  public let lifetimeTokens: Int?
  public let peakDailyTokens: Int?
  public let longestRunningTurnSec: Int?
  public let currentStreakDays: Int?
  public let longestStreakDays: Int?
  public let dailyUsageBuckets: [DailyBucket]?

  public var hasUsableData: Bool {
    lifetimeTokens != nil || peakDailyTokens != nil || longestRunningTurnSec != nil
      || currentStreakDays != nil || longestStreakDays != nil || dailyUsageBuckets?.isEmpty == false
  }

  public init(
    lifetimeTokens: Int?,
    peakDailyTokens: Int?,
    longestRunningTurnSec: Int?,
    currentStreakDays: Int?,
    longestStreakDays: Int?,
    dailyUsageBuckets: [DailyBucket]?
  ) {
    self.lifetimeTokens = lifetimeTokens
    self.peakDailyTokens = peakDailyTokens
    self.longestRunningTurnSec = longestRunningTurnSec
    self.currentStreakDays = currentStreakDays
    self.longestStreakDays = longestStreakDays
    self.dailyUsageBuckets = dailyUsageBuckets
  }
}

public struct AccountRecord: Codable, Equatable, Hashable, Identifiable, Sendable {
  public let id: AccountID
  public let displayName: String
  public let email: String?
  public let detail: String
  public let planName: String
  public let symbolName: String
  public let accent: AccountAccent
  public let source: AccountSource
  public let identityHash: String?
  public var usage: AccountUsage
  /// The last time this account's usage snapshot was read successfully.
  public var usageRefreshedAt: Date?

  public init(
    id: AccountID,
    displayName: String,
    email: String? = nil,
    detail: String,
    planName: String,
    symbolName: String,
    accent: AccountAccent,
    usage: AccountUsage,
    source: AccountSource = .mock,
    identityHash: String? = nil,
    usageRefreshedAt: Date? = nil
  ) {
    self.id = id
    self.displayName = displayName
    self.email = email
    self.detail = detail
    self.planName = planName
    self.symbolName = symbolName
    self.accent = accent
    self.source = source
    self.identityHash = identityHash
    self.usage = usage
    self.usageRefreshedAt = usageRefreshedAt
  }

  public var accountLabel: String {
    let normalizedEmail = email?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    return normalizedEmail.isEmpty ? displayName : normalizedEmail
  }

  public func compactAccountLabel(maximumLength: Int = 30) -> String {
    let label = accountLabel
    guard maximumLength >= 8, label.count > maximumLength else { return label }

    if let atIndex = label.lastIndex(of: "@") {
      let domain = String(label[atIndex...])
      let localPart = String(label[..<atIndex])
      let availableLocalCharacters = maximumLength - domain.count - 1
      if availableLocalCharacters >= 4 {
        return String(localPart.prefix(availableLocalCharacters)) + "…" + domain
      }
    }

    let prefixCount = (maximumLength - 1) / 2
    let suffixCount = maximumLength - prefixCount - 1
    return String(label.prefix(prefixCount)) + "…" + String(label.suffix(suffixCount))
  }
}

public enum MockAccountCatalog {
  public static func accounts(now: Date = Date()) -> [AccountRecord] {
    let calendar = Calendar.autoupdatingCurrent
    let personalWeeklyReset = calendar.date(byAdding: .day, value: 4, to: now) ?? now
    let workWeeklyReset = calendar.date(byAdding: .day, value: 3, to: now) ?? now

    return [
      AccountRecord(
        id: AccountID("personal"),
        displayName: "Personal",
        detail: "Private workspace",
        planName: "ChatGPT Plus",
        symbolName: "person.crop.circle.fill",
        accent: .orange,
        usage: AccountUsage(
          weekly: UsageWindow(usedPercent: 21, resetAt: personalWeeklyReset)
        )
      ),
      AccountRecord(
        id: AccountID("work"),
        displayName: "Work",
        detail: "Team workspace",
        planName: "ChatGPT Plus",
        symbolName: "briefcase.circle.fill",
        accent: .blue,
        usage: AccountUsage(
          weekly: UsageWindow(usedPercent: 64, resetAt: workWeeklyReset)
        )
      ),
    ]
  }

  public static func makeAdditionalAccount(
    displayName: String,
    detail: String,
    ordinal: Int,
    now: Date = Date()
  ) -> AccountRecord {
    let calendar = Calendar.autoupdatingCurrent
    let resetDays = 2 + (ordinal % 4)
    let weeklyReset = calendar.date(byAdding: .day, value: resetDays, to: now) ?? now
    let accentIndex = max(0, ordinal) % AccountAccent.allCases.count
    let usedPercent = min(20 + (max(0, ordinal - 2) * 17), 84)

    return AccountRecord(
      id: AccountID("mock-" + UUID().uuidString.lowercased()),
      displayName: displayName,
      detail: detail,
      planName: "ChatGPT Plus",
      symbolName: "person.crop.circle.badge.plus",
      accent: AccountAccent.allCases[accentIndex],
      usage: AccountUsage(
        weekly: UsageWindow(usedPercent: usedPercent, resetAt: weeklyReset)
      )
    )
  }
}
