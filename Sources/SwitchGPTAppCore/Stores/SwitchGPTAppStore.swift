import Foundation
import Observation
import SwitchGPTSafetyCore

public enum SwitchGPTActivity: Equatable, Sendable {
  case ready
  case refreshing
  case simulating(targetName: String)
  case switching(targetName: String)
  case success(message: String)
  case partial(message: String)
  case failure(message: String)

  public var message: String {
    switch self {
    case .ready:
      return "Ready"
    case .refreshing:
      return "Refreshing usage…"
    case .simulating(let targetName):
      return "Simulating switch to " + targetName + "…"
    case .switching(let targetName):
      return "Switching ChatGPT to " + targetName + "…"
    case .success(let message), .partial(let message), .failure(let message):
      return message
    }
  }

  public var isBusy: Bool {
    switch self {
    case .refreshing, .simulating, .switching:
      return true
    case .ready, .success, .partial, .failure:
      return false
    }
  }

  public var isFailure: Bool {
    if case .failure = self {
      return true
    }
    return false
  }

  public var blocksAccountOnboarding: Bool {
    switch self {
    case .simulating, .switching:
      return true
    case .ready, .refreshing, .success, .partial, .failure:
      return false
    }
  }
}

public enum AccountOnboardingActivity: Equatable, Sendable {
  case idle
  case signingIn
  case failure(message: String)

  public var isInProgress: Bool {
    if case .signingIn = self { return true }
    return false
  }

  public var failureMessage: String? {
    if case .failure(let message) = self { return message }
    return nil
  }
}

@MainActor
@Observable
public final class SwitchGPTAppStore {
  public private(set) var accounts: [AccountRecord]
  public private(set) var currentAccountID: AccountID?
  public private(set) var activity: SwitchGPTActivity = .ready
  public private(set) var accountOnboardingActivity: AccountOnboardingActivity = .idle
  public private(set) var lastRefreshedAt: Date?
  public private(set) var quotaRefreshFailures: [AccountID: QuotaReadingError] = [:]
  public private(set) var lastPersistenceError: String?

  private let quotaReader: any QuotaReading
  private let accountProbe: any ReadOnlyAccountProbing
  private let accountOnboarder: any ManagedAccountOnboarding
  private let persistence: any PreviewStatePersisting
  private let credentialSynchronizer: any ActiveAccountCredentialSynchronizing
  private let backgroundUsageStore: BackgroundUsageSnapshotStore?

  public var quotaRefreshFailedAccountIDs: Set<AccountID> { Set(quotaRefreshFailures.keys) }

  public var allAccountsTokenActivity: AllAccountsTokenActivity {
    AllAccountsTokenActivity(accounts: accounts)
  }

  public init(
    quotaReader: any QuotaReading = MixedQuotaReader(),
    accountProbe: any ReadOnlyAccountProbing = CodexAppServerQuotaReader(),
    accountOnboarder: any ManagedAccountOnboarding = CodexManagedAccountOnboarder(),
    now: Date = Date(),
    persistence: any PreviewStatePersisting = NoopPreviewStateStore(),
    initialAccounts: [AccountRecord]? = nil,
    credentialSynchronizer: any ActiveAccountCredentialSynchronizing =
      NoopActiveAccountCredentialSynchronizer(),
    backgroundUsageStore: BackgroundUsageSnapshotStore? = nil
  ) {
    let defaultAccounts = initialAccounts ?? MockAccountCatalog.accounts(now: now)
    let startsWithoutDemoAccounts = initialAccounts?.isEmpty == true
    let loadedState: PreviewState?
    do {
      loadedState = try persistence.load()
    } catch {
      loadedState = nil
    }

    var migratedMockAccounts = false
    if let state = loadedState, Self.isUsablePreviewState(state) {
      if startsWithoutDemoAccounts {
        let realAccounts = state.accounts.filter { account in
          if case .mock = account.source { return false }
          return true
        }
        migratedMockAccounts = realAccounts.count != state.accounts.count
        self.accounts = realAccounts
        self.currentAccountID = state.currentAccountID.flatMap { currentID in
          realAccounts.contains(where: { $0.id == currentID }) ? currentID : nil
        }
        self.lastRefreshedAt = state.lastRefreshedAt
      } else {
        self.accounts = state.accounts
        self.currentAccountID = state.currentAccountID
        self.lastRefreshedAt = state.lastRefreshedAt
      }
    } else {
      self.accounts = defaultAccounts
      self.currentAccountID = defaultAccounts.first?.id
      self.lastRefreshedAt = nil
    }
    self.quotaReader = quotaReader
    self.accountProbe = accountProbe
    self.accountOnboarder = accountOnboarder
    self.persistence = persistence
    self.credentialSynchronizer = credentialSynchronizer
    self.backgroundUsageStore = backgroundUsageStore
    self.lastPersistenceError = nil

    if startsWithoutDemoAccounts, migratedMockAccounts {
      do {
        if accounts.isEmpty {
          try persistence.remove()
        } else {
          try persistence.save(
            PreviewState(
              accounts: accounts,
              currentAccountID: currentAccountID,
              lastRefreshedAt: lastRefreshedAt
            )
          )
        }
      } catch {
        self.lastPersistenceError = error.localizedDescription
      }
    }
  }

  @discardableResult
  public func signInAccount(replacing accountID: AccountID? = nil) async -> AccountID? {
    guard !accountOnboardingActivity.isInProgress,
      !activity.blocksAccountOnboarding
    else { return nil }
    if let accountID,
      !accounts.contains(where: { $0.id == accountID && $0.identityHash != nil })
    {
      accountOnboardingActivity = .failure(message: "The selected account is unavailable")
      return nil
    }
    let realAccountCount = accounts.filter {
      if case .codexHome = $0.source { return true }
      return false
    }.count
    accountOnboardingActivity = .signingIn
    var managedPath: String?
    let previousLastRefreshedAt = lastRefreshedAt
    do {
      let path = try await accountOnboarder.signIn()
      managedPath = path
      try Task.checkCancellation()
      let probe = try await accountProbe.probe(codexHomePath: path)
      try Task.checkCancellation()
      let credentialLock = try AccountCredentialLock.acquireIfConfigured(for: persistence)
      defer { credentialLock?.release() }
      if let accountID,
        accounts.first(where: { $0.id == accountID })?.identityHash != probe.identityHash
      {
        try? accountOnboarder.discardManagedAccount(at: path)
        accountOnboardingActivity = .failure(
          message: "Signed in to a different account. Please use the selected account."
        )
        return nil
      }
      if let index = accounts.firstIndex(where: { $0.identityHash == probe.identityHash }) {
        let previous = accounts[index]
        accounts[index] = AccountRecord(
          id: previous.id,
          displayName: previous.displayName,
          email: probe.email ?? previous.email,
          detail: previous.detail,
          planName: probe.planName,
          symbolName: previous.symbolName,
          accent: previous.accent,
          usage: probe.usage,
          source: .codexHome(path: path),
          identityHash: previous.identityHash,
          usageRefreshedAt: Date()
        )
        if quotaRefreshFailedAccountIDs.subtracting([previous.id]).isEmpty {
          lastRefreshedAt = Date()
        }
        guard persistState() else {
          accounts[index] = previous
          lastRefreshedAt = previousLastRefreshedAt
          try? accountOnboarder.discardManagedAccount(at: path)
          accountOnboardingActivity = .failure(message: "Could not save the updated account")
          return nil
        }
        quotaRefreshFailures.removeValue(forKey: previous.id)
        if case .codexHome(let oldPath) = previous.source, oldPath != path {
          try? accountOnboarder.discardManagedAccount(at: oldPath)
        }
        if !activity.isBusy {
          activity = .success(message: "Account sign-in updated")
        }
        accountOnboardingActivity = .idle
        return previous.id
      }
      let fallbackName = "Account \(realAccountCount + 1)"
      let account = AccountRecord(
        id: AccountID("account-" + UUID().uuidString.lowercased()),
        displayName: probe.email ?? fallbackName,
        email: probe.email,
        detail: "",
        planName: probe.planName,
        symbolName: "person.crop.circle",
        accent: AccountAccent.allCases[accounts.count % AccountAccent.allCases.count],
        usage: probe.usage,
        source: .codexHome(path: path),
        identityHash: probe.identityHash,
        usageRefreshedAt: Date()
      )
      accounts.append(account)
      lastRefreshedAt = Date()
      guard persistState() else {
        accounts.removeAll { $0.id == account.id }
        lastRefreshedAt = previousLastRefreshedAt
        try? accountOnboarder.discardManagedAccount(at: path)
        managedPath = nil
        accountOnboardingActivity = .failure(message: "Could not save the added account")
        return nil
      }
      accountOnboardingActivity = .idle
      return account.id
    } catch is CancellationError {
      if let managedPath { try? accountOnboarder.discardManagedAccount(at: managedPath) }
      accountOnboardingActivity = .idle
      return nil
    } catch {
      if let managedPath { try? accountOnboarder.discardManagedAccount(at: managedPath) }
      if Task.isCancelled {
        accountOnboardingActivity = .idle
      } else {
        accountOnboardingActivity = .failure(message: error.localizedDescription)
      }
      return nil
    }
  }

  public func resetAccountOnboardingActivity() {
    guard !accountOnboardingActivity.isInProgress else { return }
    accountOnboardingActivity = .idle
  }

  @discardableResult
  public func addReadOnlyAccount(
    displayName: String,
    detail: String,
    codexHomePath: String
  ) async -> AccountID? {
    guard !activity.isBusy else { return nil }
    let name = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
    let path = codexHomePath.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !name.isEmpty, path.hasPrefix("/") else { return nil }

    activity = .refreshing
    do {
      let probe = try await accountProbe.probe(codexHomePath: path)
      guard !accounts.contains(where: { $0.identityHash == probe.identityHash }) else {
        activity = .failure(message: "This account is already configured")
        return nil
      }
      let trimmedDetail = detail.trimmingCharacters(in: .whitespacesAndNewlines)
      let account = AccountRecord(
        id: AccountID("account-" + UUID().uuidString.lowercased()),
        displayName: name,
        email: probe.email,
        detail: trimmedDetail.isEmpty ? "Read-only quota" : trimmedDetail,
        planName: probe.planName,
        symbolName: "person.crop.circle",
        accent: AccountAccent.allCases[accounts.count % AccountAccent.allCases.count],
        usage: probe.usage,
        source: .codexHome(path: path),
        identityHash: probe.identityHash,
        usageRefreshedAt: Date()
      )
      accounts.append(account)
      lastRefreshedAt = Date()
      if persistState() {
        activity = .success(message: "Added read-only account: " + account.displayName)
      }
      return account.id
    } catch {
      activity = .failure(message: error.localizedDescription)
      return nil
    }
  }

  public var currentAccount: AccountRecord? {
    guard let currentAccountID else { return nil }
    return accounts.first { $0.id == currentAccountID }
  }

  /// Replaces only the untouched two-account demo catalog with the currently active local
  /// account. The probe uses read-only desktop authentication.
  public func bootstrapCurrentAccountIfNeeded() async {
    guard !activity.isBusy else { return }
    guard accounts.isEmpty || Self.isUntouchedDemoCatalog(accounts) else { return }
    let activeHome = FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent(".codex", isDirectory: true)
    activity = .refreshing
    do {
      let probe = try await accountProbe.probeActiveProfile(
        authenticationFileURL: activeHome.appendingPathComponent("auth.json"))
      let account = AccountRecord(
        id: AccountID("account-" + UUID().uuidString.lowercased()),
        displayName: probe.email ?? "Current account",
        email: probe.email,
        detail: "",
        planName: probe.planName,
        symbolName: "person.crop.circle",
        accent: .orange,
        usage: probe.usage,
        source: .codexHome(path: activeHome.path),
        identityHash: probe.identityHash,
        usageRefreshedAt: Date()
      )
      accounts = [account]
      currentAccountID = account.id
      lastRefreshedAt = Date()
      if persistState() {
        activity = .success(message: "Current account quota loaded")
      }
    } catch {
      NSLog("[SwitchGPT/quota] current account bootstrap failed: %@", AccountReportError.safe(error).code)
      activity = .failure(message: "Could not load the current account quota")
    }
  }

  /// Migrates the active desktop account away from the mutable ~/.codex location into an
  /// app-managed private profile. A real switch is blocked until this preservation succeeds.
  public func preserveActiveAccountForSwitchingIfNeeded() async {
    guard !activity.isBusy else { return }
    let activeHome = FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent(".codex", isDirectory: true)
      .standardizedFileURL
    guard
      let index = accounts.firstIndex(where: { account in
        guard case .codexHome(let path) = account.source else { return false }
        return URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL == activeHome
      }), let expectedIdentity = accounts[index].identityHash
    else { return }

    activity = .refreshing
    var managedPath: String?
    do {
      let activeProbe = try await accountProbe.probeActiveProfile(
        authenticationFileURL: activeHome.appendingPathComponent("auth.json"))
      guard activeProbe.identityHash == expectedIdentity else {
        activity = .failure(
          message: "The active ChatGPT account no longer matches its saved identity")
        return
      }
      let path = try accountOnboarder.preserveAccount(from: activeHome.path)
      managedPath = path
      let preservedProbe = try await accountProbe.probe(codexHomePath: path)
      guard preservedProbe.identityHash == expectedIdentity else {
        try? accountOnboarder.discardManagedAccount(at: path)
        activity = .failure(message: "SwitchGPT could not verify the preserved account")
        return
      }

      let credentialLock = try AccountCredentialLock.acquireIfConfigured(for: persistence)
      defer { credentialLock?.release() }
      let previous = accounts[index]
      accounts[index] = AccountRecord(
        id: previous.id,
        displayName: previous.displayName,
        email: preservedProbe.email ?? previous.email,
        detail: previous.detail,
        planName: preservedProbe.planName,
        symbolName: previous.symbolName,
        accent: previous.accent,
        usage: preservedProbe.usage,
        source: .codexHome(path: path),
        identityHash: previous.identityHash,
        usageRefreshedAt: Date()
      )
      lastRefreshedAt = Date()
      if persistState() {
        activity = .success(message: "Current account secured for switching")
      } else {
        try? accountOnboarder.discardManagedAccount(at: path)
      }
    } catch {
      if let managedPath { try? accountOnboarder.discardManagedAccount(at: managedPath) }
      activity = .failure(message: "SwitchGPT could not secure the current account")
    }
  }

  /// Reconciles the UI's current marker with the identity actually active in ChatGPT. Adding an
  /// isolated account must never imply that the desktop client switched to that account.
  public func reconcileCurrentAccountWithDesktop() async {
    guard !activity.isBusy else { return }
    let synchronizedAccountID = synchronizeActiveAccountCredentials()
    let activeHome = FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent(".codex", isDirectory: true)
    let requestedAccounts = accounts
    let startedAt = Date()

    do {
      let activeProbe = try await accountProbe.probeActiveProfile(
        authenticationFileURL: activeHome.appendingPathComponent("auth.json"))
      guard let requested = requestedAccounts.first(where: { $0.identityHash == activeProbe.identityHash }),
        let index = accounts.firstIndex(where: {
          $0.id == requested.id && $0.source == requested.source && $0.identityHash == requested.identityHash
        })
      else { return }

      let previous = accounts[index]
      accounts[index] = applyingRefresh(
        AccountQuotaSnapshot(email: activeProbe.email, planName: activeProbe.planName, usage: activeProbe.usage),
        to: previous, startedAt: startedAt)
      currentAccountID = previous.id
      if previous.usageRefreshedAt.map({ $0 <= startedAt }) ?? true {
        quotaRefreshFailures.removeValue(forKey: previous.id)
      }
      _ = persistState()
    } catch {
      if let synchronizedAccountID,
        let requested = requestedAccounts.first(where: { $0.id == synchronizedAccountID }),
        let index = accounts.firstIndex(where: {
          $0.id == requested.id && $0.source == requested.source && $0.identityHash == requested.identityHash
        })
      {
        let previous = accounts[index]
        let updated = applyingRefresh(nil, to: previous, startedAt: startedAt)
        if updated != previous {
          accounts[index] = updated
          _ = persistState()
        }
      }
      NSLog(
        "[SwitchGPT/account] active account reconciliation failed: %@",
        AccountReportError.safe(error).code
      )
    }
  }

  @discardableResult
  public func addMockAccount(displayName: String, detail: String) -> AccountID? {
    guard !activity.isBusy else { return nil }

    let name = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !name.isEmpty else { return nil }

    let trimmedDetail = detail.trimmingCharacters(in: .whitespacesAndNewlines)
    let account = MockAccountCatalog.makeAdditionalAccount(
      displayName: name,
      detail: trimmedDetail.isEmpty ? "Additional workspace" : trimmedDetail,
      ordinal: accounts.count
    )
    accounts.append(account)
    if persistState() {
      activity = .success(message: "Added mock account: " + account.displayName)
    }
    return account.id
  }

  public func removeMockAccount(_ accountID: AccountID) {
    guard !activity.isBusy,
      accounts.count > 1,
      let index = accounts.firstIndex(where: { $0.id == accountID }),
      !isCurrent(accountID)
    else { return }

    guard case .mock = accounts[index].source else { return }
    let removed = accounts.remove(at: index)
    quotaRefreshFailures.removeValue(forKey: removed.id)
    if persistState() {
      activity = .success(message: "Removed mock account: " + removed.displayName)
    }
  }

  public func removeAccount(_ accountID: AccountID) {
    guard !activity.isBusy,
      accounts.count > 1,
      let index = accounts.firstIndex(where: { $0.id == accountID })
    else { return }
    guard !isCurrent(accountID) else { return }

    let credentialLock: TransactionLock?
    do {
      credentialLock = try AccountCredentialLock.acquireIfConfigured(for: persistence)
    } catch {
      activity = .failure(message: "Could not remove the account")
      return
    }
    defer { credentialLock?.release() }
    let previousAccounts = accounts
    let previousCurrentAccountID = currentAccountID
    let removed = accounts.remove(at: index)
    guard persistState() else {
      accounts = previousAccounts
      currentAccountID = previousCurrentAccountID
      return
    }
    quotaRefreshFailures.removeValue(forKey: removed.id)
    if case .codexHome(let path) = removed.source {
      try? accountOnboarder.discardManagedAccount(at: path)
    }
    activity = .success(message: "Removed account: " + removed.accountLabel)
  }

  public func selectAccount(_ accountID: AccountID) {
    guard !activity.isBusy, accounts.contains(where: { $0.id == accountID }) else { return }
    currentAccountID = accountID
    _ = persistState()
  }

  public func refresh(reportsActivity: Bool = true) async {
    guard !activity.isBusy, !accounts.isEmpty else { return }

    let trace = QuotaRefreshTrace(source: reportsActivity ? .dashboard : .dashboardBackground)
    trace.batchStarted(accounts: accounts.count, parallelism: min(4, accounts.count))
    let requestedAccounts = Dictionary(uniqueKeysWithValues: accounts.map { ($0.id, $0) })
    let startedAt = Date()
    if reportsActivity {
      activity = .refreshing
    }
    synchronizeActiveAccountCredentials(trace: trace)
    let results = await QuotaRefreshTrace.$current.withValue(trace) {
      await quotaReader.fetchSnapshotResults(for: accounts)
    }
    var updatedCount = 0
    var failedCount = 0
    var partialCount = 0
    var didChangeAccounts = false
    for index in accounts.indices {
      let account = accounts[index]
      guard let requested = requestedAccounts[account.id],
        account.source == requested.source, account.identityHash == requested.identityHash
      else { continue }
      let result = results[account.id] ?? .failure(.missingRateLimit)
      let updated = applyingRefresh(try? result.get(), to: account, startedAt: startedAt)
      if updated != account {
        accounts[index] = updated
        didChangeAccounts = true
      }
      // Token history can be updated independently of a newer quota snapshot.
      guard account.usageRefreshedAt.map({ $0 <= startedAt }) ?? true else { continue }
      switch result {
      case .success:
        updatedCount += 1
        quotaRefreshFailures.removeValue(forKey: account.id)
        if case .codexHome = account.source, updated.usage.hasUnavailableDetails {
          partialCount += 1
        }
      case .failure(let error):
        failedCount += 1
        quotaRefreshFailures[account.id] = error
      }
    }
    let hasUnavailableDetails = partialCount > 0

    guard updatedCount > 0 else {
      let saved = !didChangeAccounts || persistState(trace: trace)
      trace.batchFinished(updated: 0, failed: failedCount)
      if reportsActivity, saved {
        activity = .failure(message: "Could not refresh usage")
      }
      return
    }

    if updatedCount == accounts.count && updatedCount == requestedAccounts.count
      && !hasUnavailableDetails
    {
      lastRefreshedAt = startedAt
    }
    if persistState(trace: trace) {
      trace.batchFinished(updated: updatedCount, failed: failedCount, partial: partialCount)
      if reportsActivity {
        if failedCount == 0 && hasUnavailableDetails {
          activity = .partial(
            message: "Quota updated; some token activity or reset-credit details are unavailable.")
        } else if failedCount == 0 {
          activity = .success(message: "Usage refreshed")
        } else {
          let accountWord = failedCount == 1 ? "account" : "accounts"
          activity = .partial(
            message: "Updated \(updatedCount) of \(accounts.count) accounts. "
              + "\(failedCount) \(accountWord) kept previous usage."
          )
        }
      }
    } else {
      trace.batchFinished(updated: 0, failed: failedCount + updatedCount)
    }
  }

  /// Refreshes one target immediately before switching so the confirmation always uses current
  /// quota and membership data without making unrelated accounts a point of failure.
  @discardableResult
  public func refreshAccount(_ accountID: AccountID, recoveringExpiredSwitchTarget: Bool = false)
    async -> Bool
  {
    guard !activity.isBusy,
      let account = accounts.first(where: { $0.id == accountID })
    else { return false }

    let trace = QuotaRefreshTrace(source: recoveringExpiredSwitchTarget ? .switchTarget : .dashboardAccount)
    trace.batchStarted(accounts: 1, parallelism: 1)
    var refreshed = false
    var partial = false
    defer {
      trace.batchFinished(updated: refreshed ? 1 : 0, failed: refreshed ? 0 : 1, partial: partial ? 1 : 0)
    }
    activity = .refreshing
    synchronizeActiveAccountCredentials(trace: trace)
    let startedAt = Date()
    let result = await QuotaRefreshTrace.$current.withValue(trace) {
      await quotaReader.fetchSnapshotResults(for: [account])[accountID]
    }
    do {
      let snapshot: AccountQuotaSnapshot?
      if case .success(let ordinary) = result {
        snapshot = ordinary
      } else if recoveringExpiredSwitchTarget,
        let fileStore = persistence as? PreviewStateFileStore,
        fileStore.fileURL == PreviewStateFileStore.defaultStore.fileURL,
        let synchronizer = credentialSynchronizer as? ActiveAccountCredentialSynchronizer
      {
        snapshot = try await QuotaRefreshTrace.$current.withValue(trace.forAccount(1)) {
          try await BackgroundUsageRefresh(credentialSynchronizer: synchronizer)
            .recoverExpiredSwitchTarget(account)
        }
      } else {
        snapshot = nil
      }
      guard let index = accounts.firstIndex(where: {
        $0.id == accountID && $0.source == account.source && $0.identityHash == account.identityHash
      })
      else {
        activity = .failure(message: "Could not refresh the selected account")
        return false
      }
      let previous = accounts[index]
      let updated = applyingRefresh(snapshot, to: previous, startedAt: startedAt)
      accounts[index] = updated
      if previous.usageRefreshedAt.map({ $0 > startedAt }) == true {
        guard updated == previous || persistState(trace: trace.forAccount(1)) else { return false }
        refreshed = true
        partial = updated.usage.hasUnavailableDetails
        activity = partial
          ? .partial(message: "Quota updated; some token activity or reset-credit details are unavailable.")
          : .success(message: "Selected account refreshed")
        return true
      }
      guard snapshot != nil else {
        if case .failure(let error) = result {
          quotaRefreshFailures[accountID] = error
        } else {
          quotaRefreshFailures[accountID] = .missingRateLimit
        }
        if updated == previous || persistState(trace: trace.forAccount(1)) {
          activity = .failure(message: "Could not refresh the selected account")
        }
        return false
      }

      let hasUnavailableDetails: Bool
      if case .codexHome = previous.source {
        hasUnavailableDetails = updated.usage.hasUnavailableDetails
      } else {
        hasUnavailableDetails = false
      }
      if persistState(trace: trace.forAccount(1)) {
        refreshed = true
        partial = hasUnavailableDetails
        quotaRefreshFailures.removeValue(forKey: accountID)
        activity = hasUnavailableDetails
          ? .partial(message: "Quota updated; some token activity or reset-credit details are unavailable.")
          : .success(message: "Selected account refreshed")
        return true
      }
      return false
    } catch {
      if let index = accounts.firstIndex(where: {
        $0.id == accountID && $0.source == account.source && $0.identityHash == account.identityHash
      }) {
        let current = accounts[index]
        if current.usageRefreshedAt.map({ $0 <= startedAt }) ?? true {
          quotaRefreshFailures[accountID] = error as? QuotaReadingError ?? .invalidProtocolResponse
        }
        let updated = applyingRefresh(nil, to: current, startedAt: startedAt)
        if updated != current {
          accounts[index] = updated
          guard persistState(trace: trace.forAccount(1)) else { return false }
        }
      }
      activity = .failure(message: "Could not refresh the selected account")
      return false
    }
  }

  private func applyingRefresh(
    _ snapshot: AccountQuotaSnapshot?, to account: AccountRecord, startedAt: Date
  ) -> AccountRecord {
    let replaceQuota = account.usageRefreshedAt.map { $0 <= startedAt } ?? true
    let usage: AccountUsage
    if case .codexHome = account.source {
      usage = account.usage.applyingTokenActivityAttempt(
        from: snapshot?.usage, at: startedAt, previousUsageRefreshedAt: account.usageRefreshedAt,
        replaceQuota: replaceQuota)
    } else {
      usage = replaceQuota ? snapshot?.usage ?? account.usage : account.usage
    }
    guard let snapshot, replaceQuota else {
      var updated = account
      updated.usage = usage
      return updated
    }
    return AccountRecord(
      id: account.id, displayName: account.displayName, email: snapshot.email ?? account.email,
      detail: account.detail, planName: snapshot.planName, symbolName: account.symbolName,
      accent: account.accent, usage: usage, source: account.source,
      identityHash: account.identityHash, usageRefreshedAt: startedAt)
  }

  @discardableResult
  private func synchronizeActiveAccountCredentials(trace: QuotaRefreshTrace? = nil) -> AccountID? {
    let start = ContinuousClock.now
    trace?.event(.credentialSync, .started)
    do {
      if let accountID = try credentialSynchronizer.synchronize(accounts: accounts) {
        currentAccountID = accountID
        trace?.event(.credentialSync, .succeeded, since: start)
        return accountID
      } else {
        trace?.event(.credentialSync, .unavailable, since: start)
      }
    } catch {
      // Keep querying saved profiles when the desktop is signed out or unavailable.
      if let trace {
        trace.event(.credentialSync, .failed, since: start, error: error)
      } else {
        NSLog("[SwitchGPT/account] active credential synchronization failed: %@", AccountReportError.safe(error).code)
      }
    }
    return nil
  }

  public func refreshIfStale(
    maxAge: TimeInterval,
    now: Date = Date(),
    reportsActivity: Bool = true
  ) async {
    guard maxAge >= 0 else { return }
    guard !accounts.isEmpty else { return }
    reloadBackgroundUsage()
    guard let lastRefreshedAt else {
      await refresh(reportsActivity: reportsActivity)
      return
    }
    if now.timeIntervalSince(lastRefreshedAt) >= maxAge {
      await refresh(reportsActivity: reportsActivity)
    }
  }

  public func reloadBackgroundUsage() {
    guard let backgroundUsageStore, !accounts.isEmpty else { return }
    do {
      let merged = try backgroundUsageStore.overlay(on: accounts)
      if merged.accounts != accounts {
        for (previous, updated) in zip(accounts, merged.accounts)
        where previous.usageRefreshedAt != updated.usageRefreshedAt {
          quotaRefreshFailures.removeValue(forKey: updated.id)
        }
        accounts = merged.accounts
      }
      if let complete = merged.lastCompleteRefresh,
        lastRefreshedAt.map({ $0 < complete }) ?? true
      {
        lastRefreshedAt = complete
      }
    } catch {
      NSLog("[SwitchGPT/quota] could not read saved background usage")
    }
  }

  public var needsAccountMetadataRefresh: Bool {
    accounts.contains { account in
      guard case .codexHome = account.source else { return false }
      return account.email == nil || account.planName == "ChatGPT" || account.planName == "Unknown"
        || !account.usage.creditsWereLoaded || !account.usage.resetCreditsWereLoaded
    }
  }

  public func simulateSwitch(to targetID: AccountID) async {
    guard let target = accounts.first(where: { $0.id == targetID }), !isCurrent(target.id)
    else {
      return
    }
    guard !activity.isBusy else { return }

    activity = .simulating(targetName: target.accountLabel)
    do {
      try await Task.sleep(nanoseconds: 450_000_000)
    } catch {
      activity = .ready
      return
    }
    currentAccountID = target.id
    if persistState() {
      activity = .success(message: "Simulation complete — no desktop account changed")
    }
  }

  public func beginRealSwitch(to targetID: AccountID) -> Bool {
    guard !activity.isBusy,
      let target = accounts.first(where: { $0.id == targetID }),
      case .codexHome = target.source
    else { return false }
    activity = .switching(targetName: target.accountLabel)
    return true
  }

  public func completeRealSwitch(to targetID: AccountID, receiptRecorded: Bool = true) {
    guard let target = accounts.first(where: { $0.id == targetID }) else {
      activity = .failure(message: "The switched account is no longer configured")
      return
    }
    currentAccountID = target.id
    if persistState() {
      activity = .success(
        message: "ChatGPT switched to " + target.accountLabel
          + (receiptRecorded
            ? ". A private metadata-only verification receipt was saved."
            : ". The local verification receipt could not be saved.")
      )
    }
  }

  public func failRealSwitch(message: String) {
    activity = .failure(message: message)
  }

  public func resetActivity() {
    guard !activity.isBusy else { return }
    activity = .ready
  }

  private func persistState(trace: QuotaRefreshTrace? = nil) -> Bool {
    guard !accounts.isEmpty else { return true }
    let state = PreviewState(
      accounts: accounts,
      currentAccountID: currentAccountID,
      lastRefreshedAt: lastRefreshedAt
    )
    let start = ContinuousClock.now
    trace?.event(.saveSnapshots, .started)
    do {
      try persistence.save(state)
      trace?.event(.saveSnapshots, .succeeded, since: start)
      lastPersistenceError = nil
      return true
    } catch {
      trace?.event(.saveSnapshots, .failed, since: start, error: error)
      lastPersistenceError = error.localizedDescription
      activity = .failure(message: "Could not save local preview state")
      return false
    }
  }

  private static func isUsablePreviewState(_ state: PreviewState) -> Bool {
    guard !state.accounts.isEmpty,
      state.accounts.allSatisfy({ account in
        switch account.source {
        case .mock:
          return account.identityHash == nil
        case .codexHome(let path):
          return path.hasPrefix("/") && Self.isValidIdentityHash(account.identityHash)
        }
      })
    else { return false }

    if let currentAccountID = state.currentAccountID {
      guard state.accounts.contains(where: { $0.id == currentAccountID }) else { return false }
    }

    return true
  }

  private static func isValidIdentityHash(_ value: String?) -> Bool {
    guard let value, value.count == 12 else { return false }
    return value.allSatisfy { $0.isHexDigit }
  }

  private func isCurrent(_ accountID: AccountID) -> Bool {
    currentAccountID.map { $0 == accountID } ?? false
  }

  private static func isUntouchedDemoCatalog(_ accounts: [AccountRecord]) -> Bool {
    guard accounts.count == 2 else { return false }
    return Set(accounts.map(\.id)) == Set([AccountID("personal"), AccountID("work")])
      && accounts.allSatisfy { account in
        if case .mock = account.source { return true }
        return false
      }
  }
}
