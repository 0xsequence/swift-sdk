import Foundation

/// The result of asking WaaS for the active credential's current (sliding) expiry.
enum CredentialRefreshOutcome: @unchecked Sendable {
    /// The session expiry now matches the server's and lies in the future.
    case refreshed
    /// The server reported the credential gone or expired, or its expiry has already passed; the
    /// session has been ended.
    case ended
    /// The refresh failed for another reason (for example a network error); the session is kept.
    case unavailable(any Error)
    /// There was no session, or the session changed while the refresh was in flight.
    case superseded
}

extension SignedIn {
    /// The session a stored record describes; its expiry has not been read from WaaS yet.
    init(_ record: StorableCredentials) {
        self.init(
            expiresAt: record.expiresAt,
            auth: record.auth,
            expiryBounds: record.expiryBounds,
            signerCredentialId: record.signerCredentialId
        )
    }
}

@available(macOS 12.0, iOS 15.0, *)
extension WalletClient {
    /// Expiry and auth metadata for the active wallet session. Non-`nil` exactly when
    /// `activeWallet` is.
    public var session: OMSWalletSession? {
        retryDeferredRestore(throttled: true)
        return withSessionLock {
            current.snapshot?.session
        }
    }

    /// Restores the session stored in the keychain. A keychain that cannot be read (for example
    /// while the device is locked during a background launch) defers the restore instead of
    /// treating the session as absent: nothing is deleted and no expiry is reported, and the
    /// restore runs again once protected data may be available, or when the app next reads
    /// `activeWallet` or `session`. A deferred attempt passes the session it was deferred for and
    /// restores only while no sign-out or new sign-in has replaced it.
    func restoreStoredWalletSession(expected: SessionState? = nil) {
        // Under the session lock, so a sign-out or new sign-in cannot interleave with what the load
        // discards.
        let loaded = withSessionLock { () -> WalletCredentialSession.Load? in
            if let expected, current !== expected {
                return nil
            }
            let loaded = credentialSession.load(now: currentDate())
            switch loaded {
            case .ended(let record):
                current.phase = .choosingWallet(SignedIn(record), selection: nil)
                current.signerSlot = record.slot
                if let session = WalletSessionSnapshot(
                    wallet: record.wallet, expiresAt: record.expiresAt, auth: record.auth
                ) {
                    expireLocked(session)
                }
            case .usable(let record):
                current.signerSlot = record.slot
                var signedIn = SignedIn(record)
                // The load matched the signer's key to the stored record's credential.
                signedIn.signerCredentialId = try? signer.credentialId()
                // At init nobody observes yet; a deferred restore (after unlock) reaches observers.
                commitLocked(signedIn, wallet: record.wallet, as: .restored)
            case .absent, .locked:
                break
            }
            return loaded
        }
        switch loaded {
        case .locked:
            deferRestore(afterFailedRetry: expected != nil)
        case .usable:
            // The stored expiry may be stale: the server slides it forward with use.
            readSessionExpiryWhenActive()
        case .ended, .absent, nil:
            break
        }
    }

    /// Reads the session's expiry with `GetCredential` once the app is active, unless a read is
    /// already pending. The read extends a live session like any signed request, so it waits for
    /// the foreground: a background launch or an app extension is not user activity. A read that
    /// could not reach the wallet API keeps the session and is retried with backoff. Used after a
    /// restore and by the expiry timer.
    func readSessionExpiryWhenActive() {
        withSessionLock {
            let session = current
            guard session.snapshot != nil, session.sessionRead == nil else {
                return
            }
            let readBefore = session.signedIn?.lastReadAt
            let firstActivation = ForegroundActivation.wait(for: runWhenActive)
            session.sessionRead = Task { [weak self, runWhenActive, sleep] in
                var isActive = firstActivation
                var readBefore = readBefore
                var failures = 0
                while await isActive(), self?.isSessionReadDue(session, since: readBefore) == true {
                    // Ending the session cancels this task, which also ends its wait for the refresh.
                    guard case .unavailable? = await self?.refreshCredentialExpiry(), !Task.isCancelled else {
                        self?.withSessionLock { session.sessionRead = nil }
                        self?.expireSessionAfterRead(session)
                        return
                    }
                    failures += 1
                    readBefore = self?.withSessionLock { session.signedIn?.lastReadAt }
                    await sleep(Self.sessionExpiryRetryDelay(attempt: failures))
                    isActive = ForegroundActivation.wait(for: runWhenActive)
                }
                self?.withSessionLock { session.sessionRead = nil }
            }
        }
    }

    /// A read that succeeded since `readBefore` (a wallet call's) has already applied the expiry.
    private func isSessionReadDue(_ session: SessionState, since readBefore: Date?) -> Bool {
        withSessionLock {
            current === session && session.snapshot != nil && session.signedIn?.lastReadAt == readBefore
        }
    }

    private func expireSessionAfterRead(_ session: SessionState) {
        withSessionLock {
            guard current === session, let snapshot = session.snapshot else {
                return
            }
            expireSessionFromTimer(snapshot)
        }
    }

    func isSessionExpired(_ session: WalletSessionSnapshot) -> Bool {
        currentDate() >= session.expiryDate
    }

    /// Waits for the keychain to become readable, then restores again. Only one wait is pending at a
    /// time; a sign-out or new sign-in cancels it.
    private func deferRestore(afterFailedRetry: Bool) {
        let session = withSessionLock { () -> SessionState? in
            guard case .signedOut = current.phase else {
                return nil
            }
            current.phase = .restoring(cancelWait: nil)
            return current
        }
        guard let session else {
            return
        }
        // Right after a failed retry the keychain is not checked again at once, so a keychain that
        // keeps failing while protected data is available is not retried in a loop.
        let cancel = runWhenProtectedDataAvailable(!afterFailedRetry) { [weak self] in
            self?.retryDeferredRestore()
        }
        let isWaiting = withSessionLock { () -> Bool in
            guard current === session, case .restoring = session.phase else {
                return false
            }
            session.phase = .restoring(cancelWait: cancel)
            return true
        }
        if !isWaiting {
            cancel()
        }
    }

    /// Retries a deferred restore. The first of several triggers claims it; `throttled` (a session
    /// read) retries at most once a second.
    func retryDeferredRestore(throttled: Bool = false) {
        let session = withSessionLock { () -> SessionState? in
            guard case .restoring(let cancelWait) = current.phase else {
                return nil
            }
            let now = Date()
            if throttled, let last = lastDeferredRestoreAttempt, now.timeIntervalSince(last) < 1 {
                return nil
            }
            lastDeferredRestoreAttempt = now
            current.phase = .signedOut(expired: nil)
            cancelWait?()
            return current
        }
        guard let session else {
            return
        }
        restoreStoredWalletSession(expected: session)
    }

    func expireSession(_ session: WalletSessionSnapshot) {
        withSessionLock {
            _ = expireLocked(session)
        }
    }

    func currentSessionSnapshot() -> WalletSessionSnapshot? {
        withSessionLock {
            current.snapshot
        }
    }

    /// Ends the session as expired when its local expiry has passed; returns whether it did.
    func expireCurrentSessionIfNeeded() -> Bool {
        withSessionLock {
            guard let session = current.snapshot, isSessionExpired(session) else {
                return false
            }
            // A guest signs in again in the background; the call goes on and joins it if WaaS
            // refuses the credential.
            return endOrRenewLocked(current, rejected: false) == nil
        }
    }

    /// Ends `session` because its credential expired, or because WaaS `rejected` it. A guest signs
    /// in again with its key instead, and ends only when that fails; that renewal is returned. Call
    /// with the session lock held.
    private func endOrRenewLocked(_ session: SessionState, rejected: Bool) -> Task<Bool, Never>? {
        guard let renewal = guestRenewalLocked(session) else {
            endCredentialLocked(session, rejected: rejected)
            return nil
        }
        // The renewal may have started because the session expired, which would not report this.
        if rejected {
            session.guestCredentialRejected = true
        }
        return renewal
    }

    /// Ends `session` if it is current and its credential expired or was `rejected`.
    func endCredentialLocked(_ session: SessionState, rejected: Bool) {
        guard current === session, let snapshot = session.snapshot,
              rejected || isSessionExpired(snapshot) else {
            return
        }
        expireLocked(snapshot).rejectedByServer = rejected
    }

    /// Throws, after ending this client's session, when the keychain no longer holds the key the
    /// active session signed in with: `sessionExpired` when it ended as expired, `sessionMissing`
    /// when another sign-in replaced it (see `endSessionWithReplacedSignerLocked`). Nothing is sent
    /// with the other key.
    func requireSessionSignerMatches() throws {
        let ended = try withSessionLock { () -> SessionChange? in
            guard let session = current.snapshot, let credentialId = current.signedIn?.signerCredentialId,
                  !(try sessionSignerMatchesLocked(credentialId)) else {
                return nil
            }
            return endSessionWithReplacedSignerLocked(session, credentialId: credentialId)
        }
        switch ended {
        case nil:
            return
        case .expired:
            throw OMSWalletError.sessionExpired()
        default:
            throw OMSWalletError.sessionMissing()
        }
    }

    /// Ends a session whose signer no longer holds its key, and returns how it ended: expired when
    /// it ended on its own (its stored record is still its own while the signer holds no key, after
    /// an expiry or a rejection elsewhere) or its expiry had passed, otherwise signed out (another
    /// sign-in replaced its key).
    @discardableResult
    private func endSessionWithReplacedSignerLocked(
        _ session: WalletSessionSnapshot,
        credentialId: String
    ) -> SessionChange {
        let now = currentDate()
        let keyIsGone = (try? signer.hasCredential()) == false
        let recordIsOwn = (try? credentialSession.storedOwner())?.signerCredentialId.lowercased()
            == credentialId.lowercased()
        let change: SessionChange
        if (keyIsGone && recordIsOwn) || now >= session.expiryDate {
            // It ended when that was found, unless its expiry passed first.
            let expiredAt = now < session.expiryDate ? ISO8601DateFormatter().string(from: now) : session.expiresAt
            change = .expired(
                OMSWalletExpiredSession(wallet: session.wallet, session: session.session, expiredAt: expiredAt)
            )
        } else {
            change = .signedOut
        }
        replaceSessionLocked(reporting: change)
        return change
    }

    /// Whether the signer still holds the key with `credentialId`. Checks for a key first, because
    /// reading the credential ID of a missing key would create one.
    func sessionSignerMatchesLocked(_ credentialId: String) throws -> Bool {
        let signer = self.signer
        guard try signer.hasCredential() else {
            return false
        }
        return try signer.credentialId().lowercased() == credentialId.lowercased()
    }

    /// How `session` ended: expired or signed out. Also `signedOut` when the signer no longer holds
    /// `credentialId`, because another sign-in sharing the keychain replaced it.
    func sessionEnd(of session: SessionState?, signingWith credentialId: String?) -> SessionEndedBeforeSending? {
        let end = withSessionLock { () -> SessionEndedBeforeSending? in
            guard current !== session else {
                return nil
            }
            if case .signedOut(.some) = current.phase {
                return .expired
            }
            return .signedOut
        }
        if let end {
            return end
        }
        // A key that cannot be read is left for signing to report.
        guard let credentialId, let matches = try? withSessionLock({ try sessionSignerMatchesLocked(credentialId) }) else {
            return nil
        }
        return matches ? nil : .signedOut
    }

    /// Schedules the expiry timer for `session` at its expiry.
    func scheduleSessionExpiry(_ session: WalletSessionSnapshot) {
        let delay = max(0, session.expiryDate.timeIntervalSince(currentDate()))
        // A far-future expiry (for example a bad server value) must not overflow the conversion.
        let sleepSeconds = delay.isFinite
            ? min(delay, Self.sessionExpiryMaxTimerDelaySeconds)
            : Self.sessionExpiryMaxTimerDelaySeconds
        let sleep = self.sleep
        withSessionLock {
            guard isCurrentSessionSnapshotLocked(session) else {
                return
            }
            current.expiryTask?.cancel()
            // Created and stored under the lock: with no delay the task can run at once, and the
            // timer handler, which takes this lock, must not reschedule before this one is stored.
            current.expiryTask = Task { [weak self] in
                if sleepSeconds > 0 {
                    await sleep(sleepSeconds)
                }
                guard !Task.isCancelled else {
                    return
                }
                self?.handleSessionExpiryTimer(session)
            }
        }
    }

    static func sessionExpiryRetryDelay(attempt: Int) -> TimeInterval {
        let exponent = Double(min(max(attempt - 1, 0), 16))
        return min(sessionExpiryRetryBaseSeconds * pow(2, exponent), sessionExpiryRetryMaxSeconds)
    }

    /// At local expiry, ends a session whose lifetime cap has passed, or whose expiry cannot be
    /// read, and otherwise reads its expiry once the app is active: WaaS may have extended it.
    private func handleSessionExpiryTimer(_ session: WalletSessionSnapshot) {
        enum Step {
            case superseded
            case notExpired
            case end
            case read
        }
        let step = withSessionLock { () -> Step in
            guard isCurrentSessionSnapshotLocked(session) else {
                return .superseded
            }
            guard isSessionExpired(session) else {
                return .notExpired
            }
            if current.signedIn?.expiryBounds?.hasPassed(at: currentDate()) == true {
                return .end
            }
            return .read
        }
        switch step {
        case .superseded:
            return
        case .notExpired:
            scheduleSessionExpiry(session)
        case .end:
            expireSessionFromTimer(session)
        case .read:
            readSessionExpiryWhenActive()
        }
    }

    private func expireSessionFromTimer(_ session: WalletSessionSnapshot) {
        withSessionLock {
            guard isCurrentSessionSnapshotLocked(session), isSessionExpired(session) else {
                return
            }
            _ = endOrRenewLocked(current, rejected: false)
        }
    }

    /// Before an operation uses a locally expired session, asks the server whether it extended
    /// the expiry. An extended session continues; an ended session throws `sessionExpired`; an
    /// unreachable server throws its error and keeps the session. A session past its lifetime cap
    /// ends without a request.
    func refreshLocallyExpiredSession() async throws {
        guard let session = currentSessionSnapshot(), isSessionExpired(session) else {
            return
        }
        // A guest's key signs in again instead of asking whether WaaS extended the credential.
        if session.auth.isGuest {
            // A renewal that fails ends the session.
            if try await reauthenticateGuest() {
                return
            }
            throw OMSWalletError.sessionExpired()
        }
        if withSessionLock({ current.signedIn?.expiryBounds?.hasPassed(at: currentDate()) == true }) {
            expireSessionFromTimer(session)
            throw OMSWalletError.sessionExpired()
        }
        // A missing or replaced signer key ends the session without a request (see
        // `endSessionWithReplacedSignerLocked`): as expired here, since the expiry passed.
        switch await refreshCredentialExpiry() {
        case .refreshed, .superseded:
            return
        case .ended:
            throw OMSWalletError.sessionExpired()
        case .unavailable(let error):
            throw error
        }
    }

    /// Fetches the active credential's current expiry with `getCredential` and applies it to the
    /// session. Concurrent callers for the same session share one request, and a result is
    /// applied only while the session it was requested for is still current. A session whose
    /// signer key is missing or was replaced elsewhere ends without a request (see `endSessionWithReplacedSignerLocked`), as
    /// `ended` when it ended as expired.
    func refreshCredentialExpiry() async -> CredentialRefreshOutcome {
        enum Start {
            case task(Task<CredentialRefreshOutcome, Never>)
            case outcome(CredentialRefreshOutcome)
        }
        let start = withSessionLock { () -> Start in
            if let inFlight = current.credentialRefresh {
                return .task(inFlight)
            }
            // Checked before anything else touches the session: ending it as expired would also
            // delete the keychain key, which now belongs to the session that replaced it. A keychain
            // error leaves the check to the request, which then fails.
            if let session = current.snapshot,
               let credentialId = current.signedIn?.signerCredentialId,
               (try? sessionSignerMatchesLocked(credentialId)) == false {
                if case .expired = endSessionWithReplacedSignerLocked(session, credentialId: credentialId) {
                    return .outcome(.ended)
                }
                return .outcome(.superseded)
            }
            guard current.snapshot != nil else {
                return .outcome(.superseded)
            }
            let session = current
            let client = signedClient
            let task = Task { [weak self] () -> CredentialRefreshOutcome in
                let outcome: CredentialRefreshOutcome
                do {
                    let response = try await client.getCredential()
                    outcome = self?.applyRefreshedCredentialExpiry(
                        response.credential.expiresAt,
                        of: session
                    ) ?? .superseded
                } catch {
                    outcome = self?.handleCredentialRefreshFailure(error, of: session) ?? .superseded
                }
                self?.withSessionLock {
                    session.credentialRefresh = nil
                }
                return outcome
            }
            session.credentialRefresh = task
            return .task(task)
        }
        switch start {
        case .task(let task):
            do {
                return try await task.sharedValue
            } catch {
                return .unavailable(error)
            }
        case .outcome(let outcome):
            return outcome
        }
    }

    private func applyRefreshedCredentialExpiry(
        _ expiresAt: String,
        of session: SessionState
    ) -> CredentialRefreshOutcome {
        guard OMSWalletSession.parseDate(expiresAt) != nil else {
            return .unavailable(
                OMSWalletError(code: .invalidResponse, message: "Credential response has an invalid expiresAt")
            )
        }
        return withSessionLock { () -> CredentialRefreshOutcome in
            guard current === session,
                  let wallet = current.wallet,
                  var signedIn = current.signedIn,
                  let snapshot = WalletSessionSnapshot(wallet: wallet, expiresAt: expiresAt, auth: signedIn.auth) else {
                return .superseded
            }
            signedIn.expiresAt = expiresAt
            // The in-memory session follows the server even if the keychain write fails; a stale
            // stored expiry only means the next launch refreshes again.
            try? persistSessionLocked(wallet: wallet, signedIn)
            guard current === session else {
                return .superseded
            }
            signedIn.lastReadAt = currentDate()
            guard !isSessionExpired(snapshot) else {
                // The server's expiry has already passed by the local clock; end it as local
                // expiry does rather than refreshing again. A guest signs in again instead.
                current.phase = .active(signedIn, wallet)
                return endOrRenewLocked(session, rejected: false) == nil ? .ended : .superseded
            }
            commitLocked(signedIn, wallet: wallet, as: .expiryUpdated)
            return .refreshed
        }
    }

    private func handleCredentialRefreshFailure(
        _ error: any Error,
        of session: SessionState
    ) -> CredentialRefreshOutcome {
        // `GetCredential` involves no wallet, so `Unauthorized` (7207) from it can only mean the
        // credential was revoked.
        let isCredentialRevoked = (error as? WebRPCError)?.code == WebRPCErrorKind.unauthorized.code
        if isCredentialRejectedByServer(error) || isCredentialRevoked {
            // For 7202 and 7203, `SessionCredentialTransport` has normally ended the session already.
            endSessionRejectedByServer(session)
            return withSessionLock { session.rejectedByServer } ? .ended : .superseded
        }
        return .unavailable(error)
    }

    /// Starts a background expiry refresh when the last one (or sign-in) is at least
    /// `credentialRefreshIntervalSeconds` old.
    func refreshCredentialExpiryInBackgroundIfStale() {
        let isStale = withSessionLock { () -> Bool in
            guard current.snapshot != nil else {
                return false
            }
            guard let lastRefresh = current.signedIn?.lastReadAt else {
                return true
            }
            return currentDate().timeIntervalSince(lastRefresh) >= Self.credentialRefreshIntervalSeconds
        }
        guard isStale else {
            return
        }
        Task { [weak self] in
            _ = await self?.refreshCredentialExpiry()
        }
    }

    /// The current session while a wallet is active, or `nil` (for example during sign-in, before a
    /// wallet is activated).
    func activeSession() -> SessionState? {
        withSessionLock { current.snapshot == nil ? nil : current }
    }

    /// Called by `SessionCredentialTransport` for every response to a request signed with the
    /// session credential while `session` was active.
    func handleSessionCredentialResponse(_ response: WebRPCHTTPResponse, path: String, session: SessionState) {
        guard (200...299).contains(response.statusCode) else {
            let error = WaasGenerated.decodeWebRPCError(statusCode: response.statusCode, data: response.body)
            if isCredentialRejectedByServer(error) {
                endSessionRejectedByServer(session)
            } else if error.code == WebRPCErrorKind.unauthorized.code, path != WaasAPI.GetCredential.urlPath {
                // A wallet call's 7207 may mean no access to that wallet or a revoked credential.
                // `GetCredential` tells them apart: it ends a revoked session and only refreshes
                // the expiry otherwise. It joins a read already in flight.
                Task { [weak self] in
                    _ = await self?.refreshCredentialExpiry()
                }
            }
            return
        }
        if path != WaasAPI.GetCredential.urlPath {
            refreshCredentialExpiryInBackgroundIfStale()
        }
    }

    /// Ends `session` as local expiry does when the server reported its credential gone or
    /// expired, unless a newer sign-in or sign-out already replaced it.
    func endSessionRejectedByServer(_ session: SessionState) {
        withSessionLock {
            _ = endOrRenewLocked(session, rejected: true)
        }
    }

    /// Runs an operation that uses the active wallet session's credential. When WaaS rejected that
    /// credential as gone (7202) or expired (7203), `SessionCredentialTransport` has ended the
    /// session, and the operation throws `sessionExpired`, except that status polling after a
    /// submitted transaction rethrows `transactionStatusLookupFailed` with its `txnId`.
    func runSessionOperation<T>(
        _ operation: OMSWalletOperation,
        _ body: () async throws -> T
    ) async throws -> T {
        let session = activeSession()
        do {
            return try await runOMSWalletOperation(operation, body)
        } catch let error as OMSWalletError {
            // A guest whose credential WaaS refused signs in again: the call fails with WaaS's
            // answer once that finished, and a retry uses the new credential.
            if isCredentialRejectedByServer(error),
               let renewal = withSessionLock({ current.guestRenewal }) {
                _ = await renewal.value
            }
            guard let session,
                  isCredentialRejectedByServer(error),
                  withSessionLock({ session.rejectedByServer }) else {
                throw error
            }
            // WaaS rejects the credential before Execute runs, so a first Execute it rejected sent
            // nothing and is reported as session expired. A rejected resend, and status polling
            // after a submitted transaction, keep their txnId; observers still learn that the
            // session ended.
            if error.code == .transactionStatusLookupFailed || error.code == .transactionExecutionUnconfirmed {
                throw error
            }
            throw OMSWalletError(
                code: .sessionExpired,
                message: OMSWalletError.sessionExpired().localizedDescription,
                operation: operation,
                underlyingError: error
            )
        }
    }

    private func isCurrentSessionSnapshotLocked(_ session: WalletSessionSnapshot) -> Bool {
        guard session.wallet != nil else {
            return false
        }
        return current.snapshot == session
    }

    func reauthenticationSessionEmail() -> String? {
        withSessionLock {
            if let email = current.snapshot?.auth.email {
                return email
            }
            if case .signedOut(.expired(let expired)?) = current.phase {
                return expired.session.auth.email
            }
            return nil
        }
    }

    /// Clears the wallet session from the device keychain.
    ///
    /// After calling this, any attempt to restore the session on the next launch will fail and the
    /// user will need to sign in again via `startEmailAuth(email:sessionLifetimeSeconds:)`.
    /// Navigate to your sign-in screen after calling this. Throws `storageError` when the keychain
    /// cannot be changed; the session then stays active.
    public func signOut() throws {
        try runOMSWalletOperation(.walletSignOut) {
            _ = try clearSession()
        }
    }

    /// Signs out and returns the session of the sign-in that starts now, taken in the same step, so
    /// that only one of two overlapping starts is current.
    func beginSignIn() throws -> SessionState {
        try clearSession()
    }

    /// Signs out, including a pending redirect, and returns the session that follows.
    @discardableResult
    func clearSession() throws -> SessionState {
        try withSessionLock {
            do {
                try signOutLocked()
            } catch {
                throw OMSWalletError.storageError(
                    message: "Wallet session cleanup failed.",
                    underlyingError: error
                )
            }
            let session = current
            do {
                try oidcRedirectAuthStore.clear()
            } catch {
                throw OMSWalletError.storageError(
                    message: "OIDC redirect auth state cleanup failed.",
                    underlyingError: error
                )
            }
            return session
        }
    }
}

/// Whether WaaS rejected the request's credential as not found (7202) or expired (7203).
/// `Unauthorized` (7207) is deliberately excluded: it is not specific to the credential (a wallet
/// call returns it, for example, when the credential has no access to that wallet). The exception
/// is `GetCredential`, which involves no wallet: `handleCredentialRefreshFailure` ends the session
/// for a 7207 from it, since that can only mean the credential was revoked.
func isCredentialRejectedByServer(_ error: any Error) -> Bool {
    let rejectedCodes = [WebRPCErrorKind.keyNotFound.code, WebRPCErrorKind.keyExpired.code]
    if let webRPCError = error as? WebRPCError {
        return rejectedCodes.contains(webRPCError.code)
    }
    guard let upstreamError = (error as? OMSWalletError)?.upstreamError,
          upstreamError.service == .waas,
          let code = upstreamError.code.flatMap(Int.init) else {
        return false
    }
    return rejectedCodes.contains(code)
}
