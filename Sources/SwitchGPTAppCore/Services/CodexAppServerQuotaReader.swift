import Darwin
import Foundation
import SwitchGPTDesktopIntegration

public struct CodexAppServerQuotaReader: QuotaReading, ReadOnlyAccountProbing, Sendable {
  public var codexBinaryURL: URL {
    configuredCodexBinaryURL ?? BundledCodexExecutable.resolve(in: desktopApplicationURL)
  }
  public let includeTokenActivity: Bool
  public let timeout: Duration
  private let configuredCodexBinaryURL: URL?
  private let desktopApplicationURL: URL
  private let identityRecoveryBudget: Duration

  public init(
    codexBinaryURL: URL? = nil,
    timeout: Duration = .seconds(60),
    includeTokenActivity: Bool = true,
    desktopApplicationURL: URL = BundledCodexExecutable.defaultApplicationURL,
    allowsIdentityTimeoutRecovery: Bool = true
  ) {
    self.configuredCodexBinaryURL = codexBinaryURL?.standardizedFileURL
    self.desktopApplicationURL = desktopApplicationURL.standardizedFileURL
    self.includeTokenActivity = includeTokenActivity
    self.timeout = timeout
    self.identityRecoveryBudget = allowsIdentityTimeoutRecovery && timeout >= .seconds(5)
      ? min(timeout / 2, .seconds(15)) : .zero
  }

  public func fetchSnapshots(for accounts: [AccountRecord]) async throws
    -> [AccountID: AccountQuotaSnapshot]
  {
    let results = await fetchSnapshotResults(for: accounts)
    let snapshots = results.compactMapValues { try? $0.get() }
    if snapshots.isEmpty {
      for account in accounts {
        if case .failure(let error) = results[account.id] { throw error }
      }
    }
    return snapshots
  }

  public func fetchSnapshotResults(for accounts: [AccountRecord]) async
    -> [AccountID: AccountQuotaResult]
  {
    let realAccounts = accounts.enumerated().compactMap { index, account -> (Int, AccountRecord, String)? in
      guard case .codexHome(let path) = account.source else { return nil }
      return (index + 1, account, path)
    }

    guard !realAccounts.isEmpty else {
      return [:]
    }

    let codexBinaryURL = self.codexBinaryURL
    let inherited = QuotaRefreshTrace.current
    let batch = inherited ?? QuotaRefreshTrace(source: .directProbe)
    if inherited == nil { batch.batchStarted(accounts: realAccounts.count, parallelism: 4) }
    let results = await withTaskGroup(
      of: (AccountID, AccountQuotaResult).self,
      returning: [AccountID: AccountQuotaResult].self
    ) { group in
      // Each account starts its own app-server and several network reads. Bound the
      // fan-out so adding accounts does not overwhelm the local server or service.
      var pendingAccounts = realAccounts.makeIterator()
      func enqueue(_ slot: Int, _ account: AccountRecord, _ path: String) {
        let trace = batch.accountSlot == 0 ? batch.forAccount(slot) : batch
        group.addTask {
          do {
            let quota = try await trace.measureAccount(budget: timeout) {
              let snapshot = try await Self.readSnapshot(
                from: path, binaryURL: codexBinaryURL, timeout: timeout,
                includeTokenActivity: includeTokenActivity, identityRecoveryBudget: identityRecoveryBudget,
                trace: trace)
              return try trace.measure(.verifyIdentity) {
                guard let expectedIdentityHash = account.identityHash else {
                  throw QuotaReadingError.identityNotPinned
                }
                guard snapshot.identityHash == expectedIdentityHash
                  || PinnedAuthenticationIdentityReader.identityHashes(forEmail: snapshot.email)
                    .contains(expectedIdentityHash)
                else {
                  throw QuotaReadingError.identityMismatch
                }
                return AccountQuotaSnapshot(
                  email: snapshot.email, planName: snapshot.planName, usage: snapshot.usage)
              }
            }
            return (account.id, .success(quota))
          } catch let error as QuotaReadingError {
            return (account.id, .failure(error))
          } catch {
            return (account.id, .failure(.invalidProtocolResponse))
          }
        }
      }

      for _ in 0..<min(4, realAccounts.count) {
        if let (slot, account, path) = pendingAccounts.next() {
          enqueue(slot, account, path)
        }
      }

      var result: [AccountID: AccountQuotaResult] = [:]
      for await (accountID, attempt) in group {
        result[accountID] = attempt
        if let (slot, account, path) = pendingAccounts.next() {
          enqueue(slot, account, path)
        }
      }
      return result
    }
    if inherited == nil {
      let updated = results.values.filter { (try? $0.get()) != nil }.count
      batch.batchFinished(updated: updated, failed: results.count - updated)
    }
    return results
  }

  public func probe(codexHomePath: String) async throws -> ReadOnlyAccountProbe {
    let trace = Self.probeTrace
    return try await trace.measureAccount(budget: timeout) {
      try await Self.readSnapshot(
        from: codexHomePath, binaryURL: codexBinaryURL, timeout: timeout,
        includeTokenActivity: includeTokenActivity, identityRecoveryBudget: identityRecoveryBudget,
        trace: trace).probe
    }
  }

  public func probeActiveProfile(authenticationFileURL: URL) async throws -> ReadOnlyAccountProbe {
    let trace = Self.probeTrace
    return try await trace.measureAccount(budget: timeout) {
      let authentication = try trace.measure(.prepareCredentials) {
        try ReadOnlyAccountAuthentication(authenticationFileURL: authenticationFileURL)
      }
      return try await Self.readOnlySnapshot(
        authentication: authentication, binaryURL: codexBinaryURL, timeout: timeout,
        includeTokenActivity: includeTokenActivity, identityRecoveryBudget: identityRecoveryBudget,
        trace: trace).probe
    }
  }

  /// The caller owns the account lock and has verified that this is the inactive
  /// managed profile. Codex may renew directly into its authoritative auth.json.
  func probeManagedProfile(codexHomePath: String, refreshToken: Bool) async throws
    -> ReadOnlyAccountProbe
  {
    let trace = Self.probeTrace
    return try await trace.measureAccount(budget: timeout) {
      let profileURL = try trace.measure(.prepareCredentials) {
        let url = URL(fileURLWithPath: codexHomePath).standardizedFileURL
        let entries = try FileManager.default.contentsOfDirectory(atPath: url.path)
        guard !entries.contains("config.toml"), !entries.contains(".codex") else {
          throw QuotaReadingError.invalidHomePath
        }
        return url
      }
      let client = CodexAppServerClient(
        binaryURL: codexBinaryURL, codexHome: profileURL, timeout: timeout,
        includeTokenActivity: includeTokenActivity, access: .managed(refreshToken: refreshToken),
        identityRecoveryBudget: .zero, trace: trace)
      return try await Task.detached(priority: .utility) { try client.readSnapshot().probe }.value
    }
  }

  private static var probeTrace: QuotaRefreshTrace {
    QuotaRefreshTrace.current ?? QuotaRefreshTrace(source: .directProbe).forAccount(1)
  }

  private static func readSnapshot(
    from path: String, binaryURL: URL, timeout: Duration, includeTokenActivity: Bool,
    identityRecoveryBudget: Duration, trace: QuotaRefreshTrace
  )
    async throws -> ReadOnlyQuotaSnapshot
  {
    let home = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
    let activeHome = FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent(".codex", isDirectory: true).standardizedFileURL
    let authentication = try trace.measure(.prepareCredentials) {
      try home == activeHome
        ? ReadOnlyAccountAuthentication(authenticationFileURL: home.appendingPathComponent("auth.json"))
        : ReadOnlyAccountAuthentication(sourcePath: path)
    }
    return try await readOnlySnapshot(
      authentication: authentication, binaryURL: binaryURL, timeout: timeout,
      includeTokenActivity: includeTokenActivity, identityRecoveryBudget: identityRecoveryBudget,
      trace: trace
    )
  }

  private static func readOnlySnapshot(
    authentication: ReadOnlyAccountAuthentication, binaryURL: URL, timeout: Duration,
    includeTokenActivity: Bool, identityRecoveryBudget: Duration, trace: QuotaRefreshTrace
  ) async throws -> ReadOnlyQuotaSnapshot {
    let fileManager = FileManager.default
    let stagedHome = fileManager.temporaryDirectory
      .appendingPathComponent("switchgpt-readonly-" + UUID().uuidString, isDirectory: true)
    try trace.measure(.prepareSession) {
      try fileManager.createDirectory(
        at: stagedHome, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    }
    defer { try? fileManager.removeItem(at: stagedHome) }

    return try await Task.detached(priority: .utility) {
      let client = CodexAppServerClient(
        binaryURL: binaryURL,
        codexHome: stagedHome,
        timeout: timeout,
        includeTokenActivity: includeTokenActivity,
        access: .readOnly(authentication), identityRecoveryBudget: identityRecoveryBudget, trace: trace
      )
      return try client.readSnapshot()
    }.value
  }
}

private struct ReadOnlyQuotaSnapshot: Sendable {
  let identityHash: String
  let email: String
  let planName: String
  let usage: AccountUsage

  var probe: ReadOnlyAccountProbe {
    ReadOnlyAccountProbe(identityHash: identityHash, email: email, planName: planName, usage: usage)
  }
}

public struct MixedQuotaReader: QuotaReading, Sendable {
  private let mockReader: MockQuotaReader
  private let codexReader: CodexAppServerQuotaReader

  public init(codexReader: CodexAppServerQuotaReader = CodexAppServerQuotaReader()) {
    self.mockReader = MockQuotaReader()
    self.codexReader = codexReader
  }

  public func fetchSnapshots(for accounts: [AccountRecord]) async throws
    -> [AccountID: AccountQuotaSnapshot]
  {
    let mockAccounts = accounts.filter {
      if case .mock = $0.source { return true }
      return false
    }
    let realAccounts = accounts.filter {
      if case .codexHome = $0.source { return true }
      return false
    }

    var result = try await mockReader.fetchSnapshots(for: mockAccounts)
    if !realAccounts.isEmpty {
      result.merge(try await codexReader.fetchSnapshots(for: realAccounts)) { _, latest in latest }
    }
    return result
  }

  public func fetchSnapshotResults(for accounts: [AccountRecord]) async
    -> [AccountID: AccountQuotaResult]
  {
    let mockAccounts = accounts.filter {
      if case .mock = $0.source { return true }
      return false
    }
    let mockResults = await mockReader.fetchSnapshotResults(for: mockAccounts)
    let codexResults = await codexReader.fetchSnapshotResults(for: accounts)
    return mockResults.merging(codexResults) { _, latest in latest }
  }
}

private struct ReadOnlyAccountAuthentication: Sendable {
  let accessToken: String
  let accountID: String
  let email: String
  let planType: String?
  let hasMatchingUserClaims: Bool

  init(sourcePath: String) throws {
    let sourceURL = URL(fileURLWithPath: sourcePath).standardizedFileURL
    let fileManager = FileManager.default
    var isDirectory: ObjCBool = false
    guard fileManager.fileExists(atPath: sourceURL.path, isDirectory: &isDirectory),
      isDirectory.boolValue
    else {
      throw QuotaReadingError.invalidHomePath
    }
    let sourceValues = try sourceURL.resourceValues(forKeys: [.isSymbolicLinkKey])
    guard sourceValues.isSymbolicLink != true else {
      throw QuotaReadingError.invalidHomePath
    }

    let homeAttributes = try fileManager.attributesOfItem(atPath: sourceURL.path)
    let homePermissions = (homeAttributes[.posixPermissions] as? NSNumber)?.intValue ?? 0
    guard homePermissions & 0o077 == 0 else {
      throw QuotaReadingError.insecureHomePermissions
    }

    try self.init(authenticationFileURL: sourceURL.appendingPathComponent("auth.json"))
  }

  init(authenticationFileURL authURL: URL) throws {
    let fileManager = FileManager.default
    guard fileManager.fileExists(atPath: authURL.path) else {
      throw QuotaReadingError.missingAuthenticationFile
    }
    let data: Data
    do {
      data = try SecureAuthenticationFileInstaller.readPrivateAuthenticationFile(at: authURL)
    } catch DesktopIntegrationError.insecureAuthenticationFile {
      throw QuotaReadingError.insecureHomePermissions
    } catch {
      throw QuotaReadingError.invalidAuthenticationFile
    }
    let credentials = try CodexCredentialClaims(authenticationData: data)
    guard let idClaims = credentials.idClaims,
      let email = idClaims["email"] as? String, !email.isEmpty,
      let accessToken = credentials.tokens["access_token"] as? String,
      let accessClaims = credentials.accessClaims
    else {
      throw QuotaReadingError.invalidAuthenticationFile
    }
    let idAuth = idClaims["https://api.openai.com/auth"] as? [String: Any]
    let accessAuth = accessClaims["https://api.openai.com/auth"] as? [String: Any]
    guard let accountID = credentials.accountID,
      !accountID.isEmpty, accountID.trimmingCharacters(in: .whitespacesAndNewlines) == accountID
    else {
      throw QuotaReadingError.invalidAuthenticationFile
    }
    if let accessAccount = accessAuth?["chatgpt_account_id"] as? String,
      accessAccount != accountID
    {
      throw QuotaReadingError.identityMismatch
    }
    let idUser = (idAuth?["chatgpt_user_id"] as? String) ?? (idAuth?["user_id"] as? String)
    let accessUser = (accessAuth?["chatgpt_user_id"] as? String) ?? (accessAuth?["user_id"] as? String)
    let idSubject = idClaims["sub"] as? String
    let accessSubject = accessClaims["sub"] as? String
    if let idUser, let accessUser, idUser != accessUser {
      throw QuotaReadingError.identityMismatch
    }
    self.accessToken = accessToken
    self.accountID = accountID
    self.email = email
    let accessPlanType = accessAuth?["chatgpt_plan_type"] as? String
    let idPlanType = idAuth?["chatgpt_plan_type"] as? String
    // The ID token may still refer to the previous workspace after a workspace switch.
    self.planType = (idAuth?["chatgpt_account_id"] as? String) == accountID
      ? idPlanType ?? accessPlanType
      : accessPlanType ?? idPlanType
    hasMatchingUserClaims = (idUser?.isEmpty == false && idUser == accessUser)
      || (idSubject?.isEmpty == false && idSubject == accessSubject)
  }

  func accountMetadata(from data: Data) throws -> CodexAccountMetadata {
    guard let response = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      var account = response["account"] as? [String: Any],
      account["type"] as? String == "chatgpt"
    else {
      throw QuotaReadingError.invalidProtocolResponse
    }
    if let routing = response["workspaceRouting"] as? [String: Any],
      let routedAccount = routing["chatgptAccountId"] as? String, routedAccount != accountID
    {
      throw QuotaReadingError.identityMismatch
    }
    if let returnedEmail = account["email"] as? String, !returnedEmail.isEmpty {
      guard returnedEmail.caseInsensitiveCompare(email) == .orderedSame else {
        throw QuotaReadingError.identityMismatch
      }
    } else {
      // An externally supplied access token may omit email. In this case the
      // two tokens from the original private file must identify the same user.
      guard hasMatchingUserClaims else { throw QuotaReadingError.identityMismatch }
    }
    account["email"] = email
    return try CodexAccountDecoder.decode(from: JSONSerialization.data(withJSONObject: account))
  }

}

struct CodexCredentialClaims {
  let tokens: [String: Any]
  let mode: String?
  let idClaims: [String: Any]?
  let accessClaims: [String: Any]?
  let accountID: String?
  let userID: String?

  init(authenticationData: Data) throws {
    guard let document = try? JSONSerialization.jsonObject(with: authenticationData) as? [String: Any],
      let tokens = document["tokens"] as? [String: Any]
    else { throw QuotaReadingError.invalidAuthenticationFile }
    idClaims = PinnedAuthenticationIdentityReader.claims(fromJWT: tokens["id_token"] as? String)
    accessClaims = PinnedAuthenticationIdentityReader.claims(
      fromJWT: tokens["access_token"] as? String)
    let idAuth = idClaims?["https://api.openai.com/auth"] as? [String: Any]
    let accessAuth = accessClaims?["https://api.openai.com/auth"] as? [String: Any]
    self.tokens = tokens
    mode = document["auth_mode"] as? String
    accountID = (tokens["account_id"] as? String)
      ?? (accessAuth?["chatgpt_account_id"] as? String)
      ?? (idAuth?["chatgpt_account_id"] as? String)
    userID = (accessAuth?["chatgpt_user_id"] as? String)
      ?? (accessAuth?["user_id"] as? String)
      ?? (accessClaims?["sub"] as? String)
  }

}

private struct CodexAppServerClient: Sendable {
  enum Access: Sendable {
    case readOnly(ReadOnlyAccountAuthentication)
    case managed(refreshToken: Bool)

    var storageMode: String {
      switch self {
      case .readOnly: "ephemeral"
      case .managed: "file"
      }
    }

    var experimentalAPI: Bool {
      if case .readOnly = self { return true }
      return false
    }

    var refreshToken: Bool {
      if case .managed(let refreshToken) = self { return refreshToken }
      return false
    }

    var traceAccess: QuotaRefreshTrace.Access {
      switch self {
      case .readOnly: .readOnly
      case .managed(refreshToken: true): .managedRenewal
      case .managed(refreshToken: false): .managed
      }
    }
  }

  let binaryURL: URL
  let codexHome: URL
  let timeout: Duration
  let includeTokenActivity: Bool
  let access: Access
  let identityRecoveryBudget: Duration
  let trace: QuotaRefreshTrace

  func readSnapshot() throws -> ReadOnlyQuotaSnapshot {
    let deadline = ContinuousClock.now.advanced(by: timeout)
    do {
      do {
        return try runSession(1, deadline: deadline)
      } catch {
        guard case .readOnly = access else { throw error }
        let retryDeadline: ContinuousClock.Instant
        switch error {
        case let pipe as AppServerPipeFailure where pipe.canRestartReadOnlySession:
          retryDeadline = pipe.isIdentityTimeout ? deadline.advanced(by: identityRecoveryBudget) : deadline
        case let response as AppServerResponseError where response.canRetryIdentityRead:
          retryDeadline = deadline
        default:
          throw error
        }
        let remaining = ContinuousClock.now.duration(to: retryDeadline)
        guard remaining >= .milliseconds(500) else { throw error }
        // The previous read-only process has been reaped. The new process uses the existing
        // access token. Only an initial identity timeout can use the separate recovery budget.
        trace.forSession(2, access: access.traceAccess).event(.session, .retrying, budget: remaining, error: error)
        return try runSession(2, deadline: retryDeadline)
      }
    } catch let error as AppServerResponseError {
      throw error.quotaReadingError
    } catch let error as AppServerPipeFailure {
      throw error.quotaReadingError
    }
  }

  private func runSession(_ attempt: Int, deadline: ContinuousClock.Instant) throws -> ReadOnlyQuotaSnapshot {
    let trace = trace.forSession(attempt, access: access.traceAccess)
    let client = Self(binaryURL: binaryURL, codexHome: codexHome, timeout: timeout,
                      includeTokenActivity: includeTokenActivity, access: access,
                      identityRecoveryBudget: identityRecoveryBudget, trace: trace)
    return try trace.measure(.session) {
      try client.exchange(deadline: deadline, identifyIdentityTimeout: attempt == 1 && identityRecoveryBudget > .zero)
    }
  }

  private func exchange(deadline: ContinuousClock.Instant, identifyIdentityTimeout: Bool) throws
    -> ReadOnlyQuotaSnapshot
  {
    guard ContinuousClock.now < deadline else { throw AppServerPipeFailure.deadline }
    guard FileManager.default.isExecutableFile(atPath: binaryURL.path) else {
      trace.event(.launchProcess, .failed, error: QuotaReadingError.missingCodexBinary)
      throw QuotaReadingError.missingCodexBinary
    }

    let process = Process()
    process.executableURL = binaryURL
    process.currentDirectoryURL = codexHome
    process.arguments = [
      "-c", "cli_auth_credentials_store=\"\(access.storageMode)\"",
      "-c", "project_root_markers=[]", "app-server", "--stdio",
    ]

    var environment = ProcessInfo.processInfo.environment.filter {
      !$0.key.hasPrefix("CODEX_TOKEN_")
    }
    environment["CODEX_HOME"] = codexHome.path
    for key in [
      "OPENAI_API_KEY", "CODEX_API_KEY", "CODEX_ACCESS_TOKEN",
      "CODEX_REFRESH_TOKEN_URL_OVERRIDE", "CODEX_REVOKE_TOKEN_URL_OVERRIDE",
      "CODEX_APP_SERVER_LOGIN_CLIENT_ID", "CODEX_APP_SERVER_LOGIN_ISSUER", "RUST_LOG",
    ] {
      environment.removeValue(forKey: key)
    }
    process.environment = environment

    let input = Pipe()
    let output = Pipe()
    let writeFD = input.fileHandleForWriting.fileDescriptor
    let writeFlags = fcntl(writeFD, F_GETFL)
    guard writeFlags >= 0, fcntl(writeFD, F_SETFL, writeFlags | O_NONBLOCK) == 0,
      fcntl(writeFD, F_SETNOSIGPIPE, 1) == 0
    else {
      trace.event(.launchProcess, .failed, error: AppServerPipeFailure.write(errno))
      throw QuotaReadingError.processLaunchFailed
    }
    process.standardInput = input
    process.standardOutput = output
    process.standardError = FileHandle.nullDevice

    do {
      try trace.measure(.launchProcess) { try process.run() }
    } catch {
      throw QuotaReadingError.processLaunchFailed
    }

    let timeRemaining = max(0, ContinuousClock.now.duration(to: deadline).timeInterval)
    let dispatchDeadline = DispatchTime.now() + timeRemaining
    let timeoutItem = DispatchWorkItem {
      if process.isRunning {
        process.terminate()
      }
    }
    let killItem = DispatchWorkItem {
      if process.isRunning {
        _ = kill(process.processIdentifier, SIGKILL)
      }
    }
    DispatchQueue.global(qos: .utility).asyncAfter(
      deadline: dispatchDeadline,
      execute: timeoutItem
    )
    DispatchQueue.global(qos: .utility).asyncAfter(
      deadline: dispatchDeadline + .seconds(1),
      execute: killItem
    )

    defer {
      let stopStartedAt = ContinuousClock.now
      let stopKill = DispatchWorkItem {
        if process.isRunning {
          _ = kill(process.processIdentifier, SIGKILL)
        }
      }
      if process.isRunning {
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + .seconds(1), execute: stopKill)
        process.terminate()
      }
      process.waitUntilExit()
      stopKill.cancel()
      timeoutItem.cancel()
      killItem.cancel()
      trace.processStopped(since: stopStartedAt, status: process.terminationStatus,
                           signaled: process.terminationReason == .uncaughtSignal)
    }

    return try requestSnapshot(input: input, output: output, deadline: deadline,
                               identifyIdentityTimeout: identifyIdentityTimeout)
  }

  private func requestSnapshot(
    input: Pipe, output: Pipe, deadline: ContinuousClock.Instant, identifyIdentityTimeout: Bool
  ) throws -> ReadOnlyQuotaSnapshot
  {
    var nextID = 1
    _ = try request(
      .initialize, method: "initialize",
      params: [
        "clientInfo": [
          "name": "switchgpt-read-only",
          "title": "SwitchGPT read-only quota reader",
          "version": "0.1.0",
        ],
        "capabilities": ["experimentalApi": access.experimentalAPI],
      ],
      input: input,
      output: output,
      nextID: &nextID, deadline: deadline
    )
    try trace.measure(.notifyInitialized) {
      try sendNotification(method: "initialized", input: input, deadline: deadline)
    }
    if case .readOnly(let authentication) = access {
      var params: [String: Any] = [
        "type": "chatgptAuthTokens",
        "accessToken": authentication.accessToken,
        "chatgptAccountId": authentication.accountID,
      ]
      if let planType = authentication.planType { params["chatgptPlanType"] = planType }
      let loginData = try request(
        .stageSignIn, method: "account/login/start", params: params, input: input, output: output,
        nextID: &nextID, deadline: deadline
      )
      try trace.measure(.decodeSignIn) {
        guard let login = try? JSONSerialization.jsonObject(with: loginData) as? [String: Any],
          login["type"] as? String == "chatgptAuthTokens"
        else {
          throw QuotaReadingError.invalidProtocolResponse
        }
      }
    }
    let accountData = try request(
      .readIdentity, method: "account/read",
      params: ["refreshToken": access.refreshToken],
      input: input,
      output: output,
      nextID: &nextID, deadline: deadline, identifyIdentityTimeout: identifyIdentityTimeout
    )
    let accountMetadata = try trace.measure(.decodeIdentity) {
      switch access {
      case .readOnly(let authentication):
        return try authentication.accountMetadata(from: accountData)
      case .managed:
        return try CodexAccountDecoder.decode(from: accountData)
      }
    }
    let rateLimitsData = try readRequiredRateLimits(
      input: input, output: output, nextID: &nextID, deadline: deadline)
    var (quotaUsage, planName) = try trace.measure(.decodeQuota) {
      try (CodexRateLimitDecoder.decodeUsage(from: rateLimitsData),
           CodexRateLimitDecoder.decodePlanName(from: rateLimitsData, fallback: accountMetadata.planName))
    }
    // Token activity is optional on older app-server builds and can be unavailable
    // independently of rate limits. Keep the valid quota snapshot in that case.
    let tokenActivity: AccountTokenActivity?
    if includeTokenActivity {
      tokenActivity = readTokenActivity(
        input: input, output: output, nextID: &nextID, deadline: deadline)
    } else {
      tokenActivity = nil
    }

    // A count-only response means the separate detail lookup did not return rows.
    // Retry it once after token activity, within the original account deadline.
    // Never replace a valid snapshot with an error or reuse saved expiration data.
    if let resetCredits = quotaUsage.resetCredits, resetCredits.availableCount > 0, resetCredits.credits == nil {
      if ContinuousClock.now < deadline, let retriedData = try? request(
        .readResetDetails, method: "account/rateLimits/read", params: NSNull(),
        input: input, output: output, nextID: &nextID, deadline: deadline),
        let retriedUsage = try? trace.measure(.decodeResetDetails, {
          try CodexRateLimitDecoder.decodeUsage(from: retriedData)
        }), retriedUsage.resetCredits != nil
      {
        quotaUsage = retriedUsage
        planName = (try? CodexRateLimitDecoder.decodePlanName(
          from: retriedData, fallback: planName)) ?? planName
      }
      if quotaUsage.resetCredits?.credits == nil { trace.event(.readResetDetails, .unavailable) }
    }
    return ReadOnlyQuotaSnapshot(
      identityHash: accountMetadata.identityHash,
      email: accountMetadata.email,
      planName: planName,
      usage: tokenActivity.map { quotaUsage.withTokenActivity($0) } ?? quotaUsage
    )
  }

  private func readRequiredRateLimits(
    input: Pipe, output: Pipe, nextID: inout Int, deadline: ContinuousClock.Instant
  ) throws -> Data {
    do {
      return try request(
        .readQuota, method: "account/rateLimits/read", params: NSNull(), input: input, output: output,
        nextID: &nextID, deadline: deadline)
    } catch let error as AppServerResponseError
      where error.isTransientQuotaFailure && ContinuousClock.now < deadline
    {
      // Retry the read in the same session. account/read may already have renewed a managed login.
      trace.event(.readQuota, .retrying, attempt: 2, error: error)
      return try request(
        .readQuota, method: "account/rateLimits/read", params: NSNull(), input: input, output: output,
        nextID: &nextID, deadline: deadline, attempt: 2)
    }
  }

  private func readTokenActivity(
    input: Pipe, output: Pipe, nextID: inout Int, deadline: ContinuousClock.Instant
  ) -> AccountTokenActivity? {
    for attempt in 1...2 {
      do {
        let data = try request(.readTokenActivity, method: "account/usage/read", params: NSNull(),
                               input: input, output: output, nextID: &nextID, deadline: deadline,
                               attempt: attempt)
        return try trace.measure(.decodeTokenActivity, attempt: attempt) {
          try CodexTokenActivityDecoder.decode(from: data)
        }
      } catch let error as AppServerResponseError
        where attempt == 1 && error.isRetryable && ContinuousClock.now < deadline
      {
        trace.event(.readTokenActivity, .retrying, attempt: 2, error: error)
        continue
      } catch {
        return nil
      }
    }
    return nil
  }

  private func sendNotification(
    method: String, input: Pipe, deadline: ContinuousClock.Instant
  ) throws {
    let encoded = try JSONSerialization.data(withJSONObject: ["method": method])
    try writeLine(encoded, input: input, deadline: deadline)
  }

  private func writeLine(_ data: Data, input: Pipe, deadline: ContinuousClock.Instant) throws {
    let fd = input.fileHandleForWriting.fileDescriptor
    try (data + Data([0x0A])).withUnsafeBytes { bytes in
      guard let start = bytes.baseAddress else { return }
      var offset = 0
      while offset < bytes.count {
        try waitForPipe(fd, event: Int16(POLLOUT), deadline: deadline)
        let count = Darwin.write(fd, start.advanced(by: offset), bytes.count - offset)
        if count < 0, errno == EINTR || errno == EAGAIN { continue }
        guard count > 0 else { throw AppServerPipeFailure.write(count < 0 ? errno : 0) }
        offset += count
      }
    }
  }

  private func waitForPipe(_ fd: Int32, event: Int16, deadline: ContinuousClock.Instant) throws {
    while true {
      let remaining = ContinuousClock.now.duration(to: deadline).timeInterval
      guard remaining > 0 else { throw AppServerPipeFailure.deadline }
      let milliseconds = min(ceil(remaining * 1_000), Double(Int32.max))
      var descriptor = pollfd(fd: fd, events: event, revents: 0)
      let ready = poll(&descriptor, 1, Int32(milliseconds))
      if ready < 0, errno == EINTR { continue }
      if ready == 0 { throw AppServerPipeFailure.deadline }
      if ready < 0 { throw AppServerPipeFailure.poll(errno) }
      guard descriptor.revents & (event | Int16(POLLHUP)) != 0 else {
        throw AppServerPipeFailure.event(descriptor.revents)
      }
      return
    }
  }

  private func request(
    _ stage: QuotaRefreshTrace.Stage,
    method: String,
    params: Any,
    input: Pipe,
    output: Pipe,
    nextID: inout Int,
    deadline: ContinuousClock.Instant,
    attempt: Int = 1,
    identifyIdentityTimeout: Bool = false
  ) throws -> Data {
    let requestID = nextID
    nextID += 1
    return try trace.measure(stage, attempt: attempt) {
      do {
        guard ContinuousClock.now < deadline else { throw AppServerPipeFailure.deadline }
        let message: [String: Any] = ["id": requestID, "method": method, "params": params]
        let encoded = try JSONSerialization.data(withJSONObject: message)
        try writeLine(encoded, input: input, deadline: deadline)
        return try receiveResponse(requestID: requestID, output: output, deadline: deadline,
                                   stage: stage, attempt: attempt)
      } catch AppServerPipeFailure.deadline where identifyIdentityTimeout {
        throw AppServerPipeFailure.identityAttemptDeadline
      } catch let error as AppServerPipeFailure
        where identifyIdentityTimeout && error.canRestartReadOnlySession && ContinuousClock.now >= deadline
      {
        throw AppServerPipeFailure.identityAttemptDeadline
      }
    }
  }

  private func receiveResponse(
    requestID: Int, output: Pipe, deadline: ContinuousClock.Instant,
    stage: QuotaRefreshTrace.Stage, attempt: Int
  ) throws -> Data {
    var buffer = Data()
    var malformed = 0
    var otherResponseID = 0
    defer { trace.ignoredFrames(stage, attempt: attempt, malformed: malformed, otherResponseID: otherResponseID) }
    while true {
      // A descendant can inherit stdout even after the app-server exits.
      // Wait for data only until the account deadline.
      try waitForPipe(output.fileHandleForReading.fileDescriptor, event: Int16(POLLIN), deadline: deadline)
      let chunk = output.fileHandleForReading.availableData
      if chunk.isEmpty {
        throw AppServerPipeFailure.responseEOF
      }
      buffer.append(chunk)

      while let newline = buffer.firstIndex(of: 0x0A) {
        let line = buffer.prefix(upTo: newline)
        buffer.removeSubrange(...newline)
        guard !line.isEmpty else { continue }
        guard let response = (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any] else {
          malformed += 1
          continue
        }
        guard let responseID = response["id"] as? NSNumber else { continue }
        guard responseID.intValue == requestID else {
          otherResponseID += 1
          continue
        }

        if let error = response["error"] as? [String: Any] {
          let code = (error["code"] as? NSNumber)?.intValue
          let message = error["message"] as? String ?? ""
          throw AppServerResponseError(stage: stage, code: code, message: message)
        }
        guard let result = response["result"] as? [String: Any] else {
          throw AppServerPipeFailure.invalidResult
        }
        return try JSONSerialization.data(withJSONObject: result)
      }
    }
  }
}

private enum AppServerPipeFailure: QuotaRefreshTraceFailure {
  case deadline, identityAttemptDeadline, responseEOF, write(Int32), poll(Int32), event(Int16), invalidResult

  var canRestartReadOnlySession: Bool {
    switch self {
    case .identityAttemptDeadline, .responseEOF: true
    case .write(let code): code == EPIPE
    case .event(let flags): flags & Int16(POLLHUP | POLLERR) != 0
    case .deadline, .poll, .invalidResult: false
    }
  }

  var isIdentityTimeout: Bool {
    if case .identityAttemptDeadline = self { return true }
    return false
  }

  var quotaReadingError: QuotaReadingError {
    switch self {
    case .deadline, .identityAttemptDeadline, .responseEOF: .timedOut
    case .write, .poll, .event, .invalidResult: .invalidProtocolResponse
    }
  }

  var traceFailure: QuotaRefreshTrace.Failure {
    switch self {
    case .deadline: .init(quotaReadingError, kind: .requestDeadline)
    case .identityAttemptDeadline: .init(quotaReadingError, kind: .identityAttemptDeadline)
    case .responseEOF: .init(quotaReadingError, kind: .responseEOF)
    case .invalidResult: .init(quotaReadingError, kind: .invalidResult)
    case .write(let code): systemFailure(.pipeWrite, code: Int(code))
    case .poll(let code): systemFailure(.pipePoll, code: Int(code))
    case .event(let flags): systemFailure(.pipeEvent, code: Int(flags))
    }
  }

  private func systemFailure(_ kind: QuotaRefreshTrace.Failure.Kind, code: Int) -> QuotaRefreshTrace.Failure {
    var failure = QuotaRefreshTrace.Failure(quotaReadingError, kind: kind)
    failure.systemCode = code
    return failure
  }
}

private struct AppServerResponseError: QuotaRefreshTraceFailure {
  let stage: QuotaRefreshTrace.Stage
  let code: Int?
  let httpStatus: Int?
  let authenticationRejected: Bool
  let isTransientQuotaFailure: Bool
  let isTransportFailure: Bool
  let timeoutKind: QuotaRefreshTrace.Failure.Kind?

  init(stage: QuotaRefreshTrace.Stage, code: Int?, message: String) {
    self.stage = stage
    self.code = code
    let routingUnauthorized = stage == .readIdentity && code == -32603
      && message.localizedCaseInsensitiveContains("workspace routing discovery unauthorized (401)")
    httpStatus = routingUnauthorized ? 401 : message
      .range(of: #"(?<= failed: )[1-5][0-9]{2}(?= )"#, options: .regularExpression)
      .flatMap { Int(message[$0]) }
    authenticationRejected = httpStatus == 401
      || message == "codex account authentication required to read rate limits"
      || message == "codex account authentication required to read token usage"
    isTransportFailure = message.localizedCaseInsensitiveContains("error sending request")
    isTransientQuotaFailure = code == -32603 && !authenticationRejected
      && (httpStatus.map { $0 == 408 || (500...599).contains($0) } ?? isTransportFailure)
    if code == -32603 && httpStatus == nil && !authenticationRejected {
      timeoutKind = Self.timeoutKind(stage: stage, message: message)
    } else {
      timeoutKind = nil
    }
  }

  var canRetryIdentityRead: Bool {
    stage == .readIdentity && (timeoutKind != nil || isTransientQuotaFailure)
  }

  var traceFailure: QuotaRefreshTrace.Failure {
    let kind: QuotaRefreshTrace.Failure.Kind
    if authenticationRejected { kind = .authentication }
    else if httpStatus != nil { kind = .http }
    else if let timeoutKind { kind = timeoutKind }
    else if isTransportFailure { kind = .transport }
    else { kind = .rpc }
    var failure = QuotaRefreshTrace.Failure(quotaReadingError, kind: kind)
    failure.rpcCode = code
    failure.httpStatus = httpStatus
    return failure
  }

  var quotaReadingError: QuotaReadingError {
    if authenticationRejected { return .authenticationRejected }
    if timeoutKind != nil { return .timedOut }
    if isTransientQuotaFailure { return .quotaServiceUnavailable }
    return .invalidProtocolResponse
  }

  var isRetryable: Bool {
    // Authentication, invalid parameters and unsupported methods require action
    // outside this read. Only retry potentially transient server failures.
    !authenticationRejected && ![-32600, -32601, -32602].contains(code ?? 0)
  }

  private static func timeoutKind(
    stage: QuotaRefreshTrace.Stage, message: String
  ) -> QuotaRefreshTrace.Failure.Kind? {
    switch stage {
    case .readIdentity:
      if message.localizedCaseInsensitiveContains("workspace routing discovery timed out") {
        return .workspaceRoutingTimeout
      }
      if message.localizedCaseInsensitiveContains("timed out loading ChatGPT account policy") {
        return .accountPolicyTimeout
      }
    case .readTokenActivity:
      if message.localizedCaseInsensitiveContains("token usage profile fetch timed out") {
        return .tokenUsageTimeout
      }
    default:
      break
    }
    return nil
  }
}

extension Duration {
  fileprivate var timeInterval: TimeInterval {
    let components = self.components
    return TimeInterval(components.seconds) + TimeInterval(components.attoseconds)
      / 1_000_000_000_000_000_000
  }
}
