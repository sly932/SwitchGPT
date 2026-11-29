import Foundation
import OSLog

struct QuotaRefreshTrace: Sendable {
  enum Source: String, Sendable {
    case dashboard, dashboardBackground, dashboardAccount, switchTarget
    case cliQuota, cliUsage, scheduled, directProbe
  }

  enum Stage: String {
    case batch, account, loadAccounts, lockCredentials, credentialSync, prepareCredentials
    case prepareSession, session, launchProcess, stopProcess
    case initialize, notifyInitialized, stageSignIn, decodeSignIn, readIdentity, decodeIdentity, verifyIdentity
    case readQuota, decodeQuota, readTokenActivity, decodeTokenActivity
    case readResetDetails, decodeResetDetails, checkRenewal, scheduledProfile, saveSnapshots
  }

  enum Outcome: String {
    case started, succeeded, failed, retrying, unavailable, partial
  }

  enum Access: String, Sendable {
    case none, readOnly, managed, managedRenewal
  }

  struct Failure {
    enum Kind: String {
      case requestDeadline, identityAttemptDeadline, responseEOF, pipeWrite, pipePoll, pipeEvent, invalidResult
      case rpc, transport, accountPolicyTimeout, workspaceRoutingTimeout, tokenUsageTimeout
      case http, authentication, cocoa, posix
    }

    let error: QuotaReadingError?
    let kind: Kind?
    var rpcCode: Int? = nil
    var httpStatus: Int? = nil
    var systemCode: Int? = nil

    init(_ error: QuotaReadingError?, kind: Kind? = nil) {
      self.error = error
      self.kind = kind
    }

    static func from(_ error: Error) -> Self {
      if let described = error as? any QuotaRefreshTraceFailure {
        return described.traceFailure
      }
      if let known = error as? QuotaReadingError { return Self(known) }
      let systemError = error as NSError
      var failure: Self
      switch systemError.domain {
      case NSCocoaErrorDomain: failure = Self(nil, kind: .cocoa)
      case NSPOSIXErrorDomain: failure = Self(nil, kind: .posix)
      default: return Self(nil)
      }
      failure.systemCode = systemError.code
      return failure
    }
  }

  @TaskLocal static var current: Self?

  private static let logger = Logger(subsystem: "ai.shenliyuan.switchgpt-sly", category: "quota-refresh")
  private let runID: UUID
  private let source: Source
  private let runStartedAt: ContinuousClock.Instant
  let accountSlot: Int
  private let sessionAttempt: Int
  private let access: Access

  init(source: Source) {
    self.init(runID: UUID(), source: source, runStartedAt: .now, accountSlot: 0, sessionAttempt: 0, access: .none)
  }

  private init(
    runID: UUID, source: Source, runStartedAt: ContinuousClock.Instant, accountSlot: Int,
    sessionAttempt: Int, access: Access
  ) {
    self.runID = runID
    self.source = source
    self.runStartedAt = runStartedAt
    self.accountSlot = accountSlot
    self.sessionAttempt = sessionAttempt
    self.access = access
  }

  func forAccount(_ slot: Int) -> Self {
    Self(runID: runID, source: source, runStartedAt: runStartedAt, accountSlot: slot, sessionAttempt: 0, access: .none)
  }

  func forSession(_ attempt: Int, access: Access) -> Self {
    Self(runID: runID, source: source, runStartedAt: runStartedAt, accountSlot: accountSlot,
         sessionAttempt: attempt, access: access)
  }

  func batchStarted(accounts: Int, parallelism: Int) {
    let fields = "accounts=\(accounts) parallelism=\(parallelism)"
    write(.batch, .started, fields: fields)
  }

  func batchFinished(updated: Int, failed: Int, partial: Int = 0) {
    let outcome: Outcome = failed > 0 && updated == 0 ? .failed
      : failed > 0 || partial > 0 ? .partial : .succeeded
    let elapsed = Self.milliseconds(runStartedAt.duration(to: .now))
    let fields = "updated=\(updated) failed=\(failed) partial=\(partial) elapsed_ms=\(elapsed)"
    write(.batch, outcome, fields: fields)
  }

  func processStopped(since start: ContinuousClock.Instant, status: Int32, signaled: Bool) {
    let elapsed = Self.milliseconds(start.duration(to: .now))
    let fields = "elapsed_ms=\(elapsed) status=\(status) signaled=\(signaled)"
    write(.stopProcess, .succeeded, fields: fields)
  }

  func ignoredFrames(_ stage: Stage, attempt: Int, malformed: Int, otherResponseID: Int) {
    guard malformed > 0 || otherResponseID > 0 else { return }
    let fields = "attempt=\(attempt) malformed_frames=\(malformed) other_response_ids=\(otherResponseID)"
    write(stage, .unavailable, fields: fields)
  }

  func event(
    _ stage: Stage, _ outcome: Outcome, since start: ContinuousClock.Instant? = nil,
    attempt: Int? = nil, budget: Duration? = nil, error: Error? = nil
  ) {
    var fields: [String] = []
    if let start { fields.append("elapsed_ms=\(Self.milliseconds(start.duration(to: .now)))") }
    if let attempt { fields.append("attempt=\(attempt)") }
    if let budget { fields.append("budget_ms=\(Self.milliseconds(budget))") }
    if let error {
      let failure = Failure.from(error)
      let code = failure.error.map { AccountReportError.safe($0).code } ?? "query_failed"
      fields.append("error=\(code)")
      if let kind = failure.kind { fields.append("reason=\(kind.rawValue)") }
      if let rpc = failure.rpcCode { fields.append("rpc_code=\(rpc)") }
      if let status = failure.httpStatus { fields.append("http_status=\(status)") }
      if let system = failure.systemCode { fields.append("system_code=\(system)") }
    }
    write(stage, outcome, fields: fields.joined(separator: " "))
  }

  func measure<T>(_ stage: Stage, attempt: Int? = nil, _ operation: () throws -> T) rethrows -> T {
    let start = ContinuousClock.now
    event(stage, .started, attempt: attempt)
    do {
      let result = try operation()
      event(stage, .succeeded, since: start, attempt: attempt)
      return result
    } catch {
      event(stage, .failed, since: start, attempt: attempt, error: error)
      throw error
    }
  }

  func measureAccount<T>(budget: Duration, _ operation: () async throws -> T) async rethrows -> T {
    let start = ContinuousClock.now
    event(.account, .started, budget: budget)
    do {
      let result = try await operation()
      event(.account, .succeeded, since: start)
      return result
    } catch {
      event(.account, .failed, since: start, error: error)
      throw error
    }
  }

  private func write(_ stage: Stage, _ outcome: Outcome, fields: String) {
    // Only generated IDs, fixed enums, safe error codes, and numeric fields reach this method.
    Self.logger.notice("run=\(runID.uuidString, privacy: .public) source=\(source.rawValue, privacy: .public) slot=\(accountSlot, privacy: .public) session=\(sessionAttempt, privacy: .public) access=\(access.rawValue, privacy: .public) stage=\(stage.rawValue, privacy: .public) outcome=\(outcome.rawValue, privacy: .public) \(fields, privacy: .public)")
  }

  private static func milliseconds(_ duration: Duration) -> Int64 {
    let parts = duration.components
    return parts.seconds * 1_000 + parts.attoseconds / 1_000_000_000_000_000
  }
}

protocol QuotaRefreshTraceFailure: Error {
  var traceFailure: QuotaRefreshTrace.Failure { get }
}
