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

@available(macOS 12.0, iOS 15.0, *)
extension WalletClient {
    /// Expiry and auth metadata for the active wallet session. Non-`nil` exactly when
    /// `activeWallet` is.
    public var session: OMSWalletSession? {
        retryDeferredRestore(throttled: true)
        return withSessionLock {
            currentSessionLocked()?.session
        }
    }

    /// Restores the session stored in the keychain. A keychain that cannot be read (for example
    /// while the device is locked during a background launch) defers the restore instead of
    /// treating the session as absent: nothing is deleted and no expiry is reported, and the
    /// restore runs again once protected data may be available, or when the app next reads
    /// `activeWallet` or `session`. A deferred attempt passes `expectedRevision` and restores only
    /// while no sign-out or new sign-in has happened since the restore was deferred.
    func restoreStoredWalletSession(expectedRevision: UInt64? = nil) {
        // On an iOS device a session signed by a software key ends now, as expired, and is
        // restored below like any expired session without its key (`retireUnusableSignerKey`).
        let retired = withSessionLock { () -> Bool? in
            guard isExpectedRevisionLocked(expectedRevision) else {
                return nil
            }
            return credentialSession.retireUnusableSignerKey(endedAt: currentDate())
        }
        switch retired {
        case nil:
            return
        case false:
            deferRestore(afterFailedRetry: expectedRevision != nil)
            return
        case true:
            break
        }
        let storedWallet: WalletCredentialSession.WalletMetadata
        switch credentialSession.storedSession() {
        case .none:
            return
        case .unavailable:
            deferRestore(afterFailedRetry: expectedRevision != nil)
            return
        case .stored(let stored):
            storedWallet = stored
        }

        guard let storedSession = WalletSessionSnapshot(
            wallet: storedWallet.wallet,
            expiresAt: storedWallet.expiresAt,
            auth: storedWallet.auth
        ) else {
            // An unreadable expiry is treated as expired; restore() discards the stored session.
            withSessionLock {
                if isExpectedRevisionLocked(expectedRevision) {
                    _ = credentialSession.restore()
                }
            }
            return
        }
        // A passed expiry may have been extended on the server, so the restored session's read
        // decides, unless its lifetime cap has passed too. Without its signing key, an earlier
        // launch already ended it (keeping the record as the sign-in hint), so it is replayed as
        // expired again. A key that cannot be read is not missing: the restore waits instead.
        // A guest's session is restored even when it expired: its key signs in again
        // (`reauthenticateGuest`), and its record is the guest's only way back to its wallet.
        if isSessionExpired(storedSession), !storedWallet.auth.isGuest {
            guard storedWallet.expiryBounds?.hasPassed(at: currentDate()) != true else {
                expireStoredSession(
                    storedSession,
                    stored: storedWallet,
                    expectedRevision: expectedRevision
                )
                return
            }
            switch credentialSession.signerKey(slot: storedWallet.signerSlot) {
            case .unavailable:
                deferRestore(afterFailedRetry: expectedRevision != nil)
                return
            case .missing:
                expireStoredSession(
                    storedSession,
                    stored: storedWallet,
                    expectedRevision: expectedRevision
                )
                return
            case .present:
                break
            }
        }
        // Under the session lock, so a sign-out or new sign-in cannot interleave with the cleanup
        // of a record that does not match the signer's key.
        let restoration = withSessionLock { () -> WalletCredentialSession.Restoration? in
            guard isExpectedRevisionLocked(expectedRevision) else {
                return nil
            }
            let slotBefore = credentialSession.slot
            let restoration = credentialSession.restore()
            // A restored guest session signs with the guest key: the clients built at init hold
            // the main key, which WaaS does not know for this session.
            if credentialSession.slot != slotBefore {
                installCredentialClients()
            }
            return restoration
        }
        let restoredWallet: WalletCredentialSession.WalletMetadata
        switch restoration {
        case nil, .discarded:
            return
        case .unavailable:
            deferRestore(afterFailedRetry: expectedRevision != nil)
            return
        case .restored(let restored):
            restoredWallet = restored
        }

        let isCommitted = withSessionLock { () -> Bool in
            guard isExpectedRevisionLocked(expectedRevision) else {
                return false
            }
            activeWallet = restoredWallet.wallet
            sessionExpiresAt = restoredWallet.expiresAt
            sessionAuth = restoredWallet.auth
            return true
        }
        guard isCommitted else {
            return
        }
        withSessionLock {
            _sessionExpiryBounds = restoredWallet.expiryBounds
            // `restore()` matched the signer's key to the stored record's credential.
            _sessionSignerCredentialId = try? credentialSession.signer.credentialId()
            // At init nobody observes yet; a deferred restore (after unlock) reaches observers.
            publishSessionChangeLocked(.restored)
        }
        if let snapshot = currentSessionSnapshot() {
            scheduleSessionExpiry(snapshot)
            // The stored expiry may be stale: the server slides it forward with use.
            readSessionExpiryWhenActive()
        }
    }

    /// Reads the session's expiry with `GetCredential` once the app is active, unless a read is
    /// already pending. The read extends a live session like any signed request, so it waits for
    /// the foreground: a background launch or an app extension is not user activity. Used after a
    /// restore and by the expiry timer.
    func readSessionExpiryWhenActive() {
        let request = withSessionLock { () -> (revision: UInt64, readBefore: Date?)? in
            guard currentSessionLocked() != nil, !_sessionReadPending else {
                return nil
            }
            _sessionReadPending = true
            return (_sessionRevision, _lastCredentialRefreshAt)
        }
        if let request {
            readSessionExpiryWhenActive(revision: request.revision, readBefore: request.readBefore)
        }
    }

    /// Ending the session cancels the wait, so an app extension or a launch that never becomes
    /// active does not keep the observer registered. A read that succeeded since `readBefore` (for
    /// example a wallet call's) has already applied the expiry, so this one is skipped.
    private func readSessionExpiryWhenActive(revision: UInt64, readBefore: Date?) {
        let cancel = runWhenActive { [weak self] in
            guard let self, self.activeWalletSessionRevision() == revision else {
                return
            }
            guard self.withSessionLock({ self._lastCredentialRefreshAt == readBefore }) else {
                self.finishSessionRead(revision: revision)
                return
            }
            Task { [weak self] in
                await self?.readSessionExpiry(revision: revision)
            }
        }
        storeSessionReadCancel(cancel, revision: revision)
    }

    /// A read that could not reach the wallet API keeps the session and is retried with backoff,
    /// each time once the app is active, so a session read offline is settled soon after the
    /// network returns.
    private func readSessionExpiry(revision: UInt64) async {
        if case .unavailable = await refreshCredentialExpiry() {
            retrySessionRead(revision: revision)
            return
        }
        finishSessionRead(revision: revision)
        guard activeWalletSessionRevision() == revision,
              let current = currentSessionSnapshot(),
              isSessionExpired(current) else {
            return
        }
        expireSessionFromTimer(current)
    }

    private func retrySessionRead(revision: UInt64) {
        let retry = withSessionLock { () -> (delay: TimeInterval, readBefore: Date?)? in
            guard _sessionRevision == revision, currentSessionLocked() != nil else {
                return nil
            }
            _sessionReadRetryAttempt += 1
            return (Self.sessionExpiryRetryDelay(attempt: _sessionReadRetryAttempt), _lastCredentialRefreshAt)
        }
        guard let retry else {
            return
        }
        let sleep = self.sleep
        let task = Task { [weak self] in
            await sleep(retry.delay)
            guard !Task.isCancelled else {
                return
            }
            self?.readSessionExpiryWhenActive(revision: revision, readBefore: retry.readBefore)
        }
        storeSessionReadCancel({ task.cancel() }, revision: revision)
    }

    private func finishSessionRead(revision: UInt64) {
        withSessionLock {
            guard _sessionRevision == revision else {
                return
            }
            _sessionReadPending = false
            _sessionReadRetryAttempt = 0
            _cancelSessionRead = nil
        }
    }

    private func storeSessionReadCancel(_ cancel: @escaping ForegroundActivation.Cancel, revision: UInt64) {
        let isCurrent = withSessionLock {
            guard _sessionRevision == revision else {
                return false
            }
            _cancelSessionRead = cancel
            return true
        }
        if !isCurrent {
            cancel()
        }
    }

    func isSessionExpired(_ session: WalletSessionSnapshot) -> Bool {
        currentDate() >= session.expiryDate
    }

    /// Whether a deferred restore (`expected` set) still belongs to the current session revision.
    private func isExpectedRevisionLocked(_ expected: UInt64?) -> Bool {
        expected.map { $0 == _sessionRevision } ?? true
    }

    /// Waits for the keychain to become readable, then restores again. Only one wait is pending at a
    /// time; a sign-out or new sign-in cancels it (`clearSession`).
    private func deferRestore(afterFailedRetry: Bool) {
        let revision = withSessionLock { () -> UInt64? in
            guard !_restoreDeferred else {
                return nil
            }
            _restoreDeferred = true
            return _sessionRevision
        }
        guard let revision else {
            return
        }
        // Right after a failed retry the keychain is not checked again at once, so a keychain that
        // keeps failing while protected data is available is not retried in a loop.
        let cancel = runWhenProtectedDataAvailable(!afterFailedRetry) { [weak self] in
            self?.retryDeferredRestore()
        }
        let isCurrent = withSessionLock { () -> Bool in
            guard _restoreDeferred, _sessionRevision == revision else {
                return false
            }
            _cancelDeferredRestore = cancel
            return true
        }
        if !isCurrent {
            cancel()
        }
    }

    /// Retries a deferred restore. The first of several triggers claims it; `throttled` (a session
    /// read) retries at most once a second.
    func retryDeferredRestore(throttled: Bool = false) {
        let revision = withSessionLock { () -> UInt64? in
            guard _restoreDeferred else {
                return nil
            }
            let now = Date()
            if throttled, let last = _lastDeferredRestoreAttempt, now.timeIntervalSince(last) < 1 {
                return nil
            }
            _lastDeferredRestoreAttempt = now
            _restoreDeferred = false
            _cancelDeferredRestore?()
            _cancelDeferredRestore = nil
            return _sessionRevision
        }
        guard let revision else {
            return
        }
        restoreStoredWalletSession(expectedRevision: revision)
    }

    private func expireStoredSession(
        _ session: WalletSessionSnapshot,
        stored: WalletCredentialSession.WalletMetadata,
        expectedRevision: UInt64? = nil
    ) {
        withSessionLock {
            guard isExpectedRevisionLocked(expectedRevision) else {
                return
            }
            // Only a session upgraded from a guest ends here with the guest key, which then goes.
            try? credentialSession.clearSignerKeepingCredentials(
                ifCredentialId: stored.signerCredentialId,
                slot: stored.signerSlot,
                clearGuestKey: true
            )
            installCredentialClients()
            publishExpiredLocked(session)
        }
    }

    func expireSession(_ session: WalletSessionSnapshot) {
        withSessionLock {
            clearActiveSessionForExpiryLocked()
            publishExpiredLocked(session)
        }
    }

    func currentSessionSnapshot() -> WalletSessionSnapshot? {
        withSessionLock {
            currentSessionLocked()
        }
    }

    func currentSessionLocked() -> WalletSessionSnapshot? {
        guard let activeWallet = _activeWallet, let sessionAuth else {
            return nil
        }

        return WalletSessionSnapshot(
            wallet: activeWallet,
            expiresAt: sessionExpiresAt,
            auth: sessionAuth
        )
    }

    /// Ends the session as expired when its local expiry has passed; returns whether it did.
    func expireCurrentSessionIfNeeded() -> Bool {
        withSessionLock {
            guard let currentSession = currentSessionLocked(),
                  isSessionExpired(currentSession) else {
                return false
            }
            // A guest signs in again in the background; the call goes on and joins it if WaaS
            // refuses the credential.
            if divertGuestSessionEndLocked(revision: _sessionRevision, end: { [weak self] in
                self?.endExpiredSession(currentSession)
            }) {
                return false
            }
            clearActiveSessionForExpiryLocked()
            publishExpiredLocked(currentSession)
            return true
        }
    }

    private func clearActiveSessionForExpiryLocked() {
        let sessionCredentialId = _sessionSignerCredentialId ?? activePendingWalletSelection?.signerCredentialId
        _sessionRevision += 1
        _sessionSignerCredentialId = nil
        _lastCredentialRefreshAt = nil
        _sessionExpiryBounds = nil
        sessionExpiryTask?.cancel()
        sessionExpiryTask = nil
        _cancelSessionRead?()
        _cancelSessionRead = nil
        _sessionReadPending = false
        _sessionReadRetryAttempt = 0
        activePendingWalletSelection = nil
        // A guest's key outlives its session; one upgraded from a guest goes with it.
        try? credentialSession.clearSignerKeepingCredentials(
            ifCredentialId: sessionCredentialId,
            clearGuestKey: sessionAuth.map { !$0.isGuest } ?? false
        )
        activeWallet = nil
        verifier = ""
        challenge = ""
        pendingEmailAuth = nil
        sessionExpiresAt = nil
        sessionAuth = nil
        installCredentialClients()
    }

    /// Throws, after ending this client's session, when the keychain no longer holds the key the
    /// active session signed in with: `sessionExpired` when it ended as expired, `sessionMissing`
    /// when another sign-in replaced it (see `endSessionWithReplacedSignerLocked`). Nothing is sent
    /// with the other key.
    func requireSessionSignerMatches() throws {
        let ended = try withSessionLock { () -> SessionChange? in
            guard let session = currentSessionLocked(), let credentialId = _sessionSignerCredentialId,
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

    /// Ends a session whose signer no longer holds its key, in memory only (the keychain key and
    /// record are already gone or belong to a newer session), and publishes how it ended: expired
    /// when it ended on its own (its stored record is still its own while the signer holds no key,
    /// after an expiry or a rejection elsewhere) or its expiry had passed, otherwise signed out
    /// (another sign-in replaced its key).
    @discardableResult
    private func endSessionWithReplacedSignerLocked(
        _ session: WalletSessionSnapshot,
        credentialId: String
    ) -> SessionChange {
        let now = currentDate()
        let keyIsGone = (try? credentialSession.signer.hasCredential()) == false
        var recordIsOwn = false
        if case .stored(let stored) = credentialSession.storedSession() {
            recordIsOwn = stored.signerCredentialId.lowercased() == credentialId.lowercased()
        }
        clearSessionWithReplacedSignerLocked()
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
        publishSessionChangeLocked(change)
        return change
    }

    /// Whether the signer still holds the key with `credentialId`. Checks for a key first, because
    /// reading the credential ID of a missing key would create one.
    func sessionSignerMatchesLocked(_ credentialId: String) throws -> Bool {
        let signer = credentialSession.signer
        guard try signer.hasCredential() else {
            return false
        }
        return try signer.credentialId().lowercased() == credentialId.lowercased()
    }

    /// How the session of `revision` ended: expired or signed out. Also `signedOut` when the signer
    /// no longer holds `credentialId`, because another sign-in sharing the keychain replaced it.
    func sessionEnd(since revision: UInt64, signingWith credentialId: String?) -> SessionEndedBeforeSending? {
        let end = withSessionLock { () -> SessionEndedBeforeSending? in
            guard _sessionRevision != revision else {
                return nil
            }
            return _latestExpiredChange == nil ? .signedOut : .expired
        }
        if let end {
            return end
        }
        // A key that cannot be read is left for signing to report.
        guard let credentialId, let matches = try? sessionSignerMatchesLocked(credentialId) else {
            return nil
        }
        return matches ? nil : .signedOut
    }

    /// Writes the record of this client's session. When the signer no longer holds the key the
    /// session signed in with, another sign-in sharing the keychain wrote its own record: this
    /// client's session ends instead, and nothing is written.
    func persistSessionLocked(
        wallet: Wallet,
        expiresAt: String,
        auth: OMSWalletSessionAuth,
        expiryBounds: SessionExpiryBounds?
    ) throws {
        try requireSessionSignerMatches()
        // A sign-in that has no wallet yet.
        if let credentialId = _sessionSignerCredentialId, !(try sessionSignerMatchesLocked(credentialId)) {
            clearSessionWithReplacedSignerLocked()
            throw OMSWalletError.sessionMissing()
        }
        try credentialSession.persist(
            wallet: wallet,
            expiresAt: expiresAt,
            auth: auth,
            expiryBounds: expiryBounds
        )
    }

    /// Ends this client's session in memory only. The keychain key and stored record are left
    /// alone: they belong to the session that replaced this one, or are already gone.
    private func clearSessionWithReplacedSignerLocked() {
        _sessionRevision += 1
        _sessionSignerCredentialId = nil
        _lastCredentialRefreshAt = nil
        _sessionExpiryBounds = nil
        sessionExpiryTask?.cancel()
        sessionExpiryTask = nil
        _cancelSessionRead?()
        _cancelSessionRead = nil
        _sessionReadPending = false
        _sessionReadRetryAttempt = 0
        activePendingWalletSelection = nil
        activeWallet = nil
        sessionExpiresAt = nil
        sessionAuth = nil
        if credentialSession.slot == .guest {
            credentialSession.useSlot(.main)
            installCredentialClients()
        }
    }

    /// Publishes that `session` expired at its expiry.
    private func publishExpiredLocked(_ session: WalletSessionSnapshot) {
        publishSessionChangeLocked(
            .expired(OMSWalletExpiredSession(wallet: session.wallet, session: session.session, expiredAt: session.expiresAt))
        )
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
            sessionExpiryTask?.cancel()
            // Created and stored under the lock: with no delay the task can run at once, and the
            // timer handler, which takes this lock, must not reschedule before this one is stored.
            sessionExpiryTask = Task { [weak self] in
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
            if _sessionExpiryBounds?.hasPassed(at: currentDate()) == true {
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
            if divertGuestSessionEndLocked(revision: _sessionRevision, end: { [weak self] in
                self?.endExpiredSession(session)
            }) {
                return
            }
            clearActiveSessionForExpiryLocked()
            publishExpiredLocked(session)
        }
    }

    /// Ends `session` as expired while it is still current and expired, without signing a guest in
    /// again: for a guest whose silent sign-in failed.
    func endExpiredSession(_ session: WalletSessionSnapshot) {
        withSessionLock {
            guard isCurrentSessionSnapshotLocked(session), isSessionExpired(session) else {
                return
            }
            clearActiveSessionForExpiryLocked()
            publishExpiredLocked(session)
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
            if await reauthenticateGuest() {
                return
            }
            endExpiredSession(session)
            throw OMSWalletError.sessionExpired()
        }
        if withSessionLock({ _sessionExpiryBounds?.hasPassed(at: currentDate()) == true }) {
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
            if let inFlight = _credentialRefresh, inFlight.revision == _sessionRevision {
                return .task(inFlight.task)
            }
            // Checked before anything else touches the session: ending it as expired would also
            // delete the keychain key, which now belongs to the session that replaced it. A keychain
            // error leaves the check to the request, which then fails.
            if let session = currentSessionLocked(),
               let credentialId = _sessionSignerCredentialId,
               (try? sessionSignerMatchesLocked(credentialId)) == false {
                if case .expired = endSessionWithReplacedSignerLocked(session, credentialId: credentialId) {
                    return .outcome(.ended)
                }
                return .outcome(.superseded)
            }
            guard currentSessionLocked() != nil else {
                return .outcome(.superseded)
            }
            let id = UUID()
            let revision = _sessionRevision
            let client = signedClient
            let task = Task { [weak self] () -> CredentialRefreshOutcome in
                let outcome: CredentialRefreshOutcome
                do {
                    let response = try await client.getCredential()
                    outcome = self?.applyRefreshedCredentialExpiry(
                        response.credential.expiresAt,
                        revision: revision
                    ) ?? .superseded
                } catch {
                    outcome = self?.handleCredentialRefreshFailure(error, revision: revision) ?? .superseded
                }
                self?.finishCredentialRefresh(id)
                return outcome
            }
            _credentialRefresh = (id, revision, task)
            return .task(task)
        }
        switch start {
        case .task(let task):
            return await task.value
        case .outcome(let outcome):
            return outcome
        }
    }

    private func finishCredentialRefresh(_ id: UUID) {
        withSessionLock {
            if _credentialRefresh?.id == id {
                _credentialRefresh = nil
            }
        }
    }

    private func applyRefreshedCredentialExpiry(
        _ expiresAt: String,
        revision: UInt64
    ) -> CredentialRefreshOutcome {
        guard OMSWalletSession.parseDate(expiresAt) != nil else {
            return .unavailable(
                OMSWalletError(code: .invalidResponse, message: "Credential response has an invalid expiresAt")
            )
        }
        enum Applied {
            case superseded
            case extended(WalletSessionSnapshot)
            case expired
        }
        let applied = withSessionLock { () -> Applied in
            guard _sessionRevision == revision,
                  let wallet = _activeWallet,
                  let auth = sessionAuth,
                  let session = WalletSessionSnapshot(wallet: wallet, expiresAt: expiresAt, auth: auth) else {
                return .superseded
            }
            // The in-memory session follows the server even if the keychain write fails; a stale
            // stored expiry only means the next launch refreshes again.
            try? persistSessionLocked(
                wallet: wallet,
                expiresAt: expiresAt,
                auth: auth,
                expiryBounds: _sessionExpiryBounds
            )
            guard _sessionRevision == revision else {
                return .superseded
            }
            sessionExpiresAt = expiresAt
            _lastCredentialRefreshAt = currentDate()
            guard !isSessionExpired(session) else {
                // The server's expiry has already passed by the local clock; end it as local
                // expiry does rather than refreshing again. A guest signs in again instead.
                if divertGuestSessionEndLocked(revision: revision, end: { [weak self] in
                    self?.endExpiredSession(session)
                }) {
                    return .superseded
                }
                clearActiveSessionForExpiryLocked()
                publishExpiredLocked(session)
                return .expired
            }
            publishSessionChangeLocked(.expiryUpdated)
            return .extended(session)
        }
        switch applied {
        case .superseded:
            return .superseded
        case .extended(let session):
            scheduleSessionExpiry(session)
            return .refreshed
        case .expired:
            return .ended
        }
    }

    private func handleCredentialRefreshFailure(
        _ error: any Error,
        revision: UInt64
    ) -> CredentialRefreshOutcome {
        // `GetCredential` involves no wallet, so `Unauthorized` (7207) from it can only mean the
        // credential was revoked.
        let isCredentialRevoked = (error as? WebRPCError)?.code == WebRPCErrorKind.unauthorized.code
        if isCredentialRejectedByServer(error) || isCredentialRevoked {
            // For 7202 and 7203, `SessionCredentialTransport` has normally ended the session already.
            endSessionRejectedByServer(revision: revision)
            return wasSessionRejectedByServer(revision) ? .ended : .superseded
        }
        return .unavailable(error)
    }

    /// Starts a background expiry refresh when the last one (or sign-in) is at least
    /// `credentialRefreshIntervalSeconds` old.
    func refreshCredentialExpiryInBackgroundIfStale() {
        let isStale = withSessionLock { () -> Bool in
            guard currentSessionLocked() != nil else {
                return false
            }
            guard let lastRefresh = _lastCredentialRefreshAt else {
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

    /// The session revision while a wallet session is active, or `nil` (for example during
    /// sign-in, before a wallet is activated).
    func activeWalletSessionRevision() -> UInt64? {
        withSessionLock { currentSessionLocked() == nil ? nil : _sessionRevision }
    }

    /// Called by `SessionCredentialTransport` for every response to a request signed with the
    /// session credential while `revision` was active.
    func handleSessionCredentialResponse(_ response: WebRPCHTTPResponse, path: String, revision: UInt64) {
        guard (200...299).contains(response.statusCode) else {
            let error = WaasGenerated.decodeWebRPCError(statusCode: response.statusCode, data: response.body)
            if isCredentialRejectedByServer(error) {
                endSessionRejectedByServer(revision: revision)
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

    /// Ends the session as local expiry does when the server reported its credential gone or
    /// expired, unless a newer sign-in or sign-out already replaced it.
    func endSessionRejectedByServer(revision: UInt64) {
        withSessionLock {
            guard _sessionRevision == revision, currentSessionLocked() != nil else {
                return
            }
            if divertGuestSessionEndLocked(revision: revision, end: nil) {
                // The sign-in under way may have been started by local expiry, which does not
                // report a rejection.
                _guestCredentialRejectedRevision = revision
                return
            }
            endSessionRejectedByServerWithoutGuestReauth(revision: revision)
        }
    }

    func endSessionRejectedByServerWithoutGuestReauth(revision: UInt64) {
        withSessionLock {
            guard _sessionRevision == revision, let session = currentSessionLocked() else {
                return
            }
            clearActiveSessionForExpiryLocked()
            _serverRejectedSessionRevision = revision
            publishExpiredLocked(session)
        }
    }

    func wasSessionRejectedByServer(_ revision: UInt64) -> Bool {
        withSessionLock { _serverRejectedSessionRevision == revision }
    }

    /// Runs an operation that uses the active wallet session's credential. When WaaS rejected that
    /// credential as gone (7202) or expired (7203), `SessionCredentialTransport` has ended the
    /// session, and the operation throws `sessionExpired`, except that status polling after a
    /// submitted transaction rethrows `transactionStatusLookupFailed` with its `txnId`.
    func runSessionOperation<T>(
        _ operation: OMSWalletOperation,
        _ body: () async throws -> T
    ) async throws -> T {
        let sessionRevision = activeWalletSessionRevision()
        do {
            return try await runOMSWalletOperation(operation, body)
        } catch let error as OMSWalletError {
            // A guest whose credential WaaS refused signs in again: the call fails with WaaS's
            // answer once that finished, and a retry uses the new credential.
            if isCredentialRejectedByServer(error), let guestReauthentication = withSessionLock({ _guestReauthentication }) {
                _ = await guestReauthentication.value
            }
            guard let sessionRevision,
                  isCredentialRejectedByServer(error),
                  wasSessionRejectedByServer(sessionRevision) else {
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
        return currentSessionLocked() == session
    }

    func reauthenticationSessionEmail() -> String? {
        withSessionLock {
            if let email = currentSessionLocked()?.auth.email {
                return email
            }
            if case .expired(let expired) = _latestExpiredChange {
                return expired.session.auth.email
            }
            return nil
        }
    }

    func currentSessionMetadata() throws -> SessionMetadata {
        try withSessionLock {
            guard let metadata = currentSessionMetadataLocked() else {
                throw OMSWalletError.sessionMissing()
            }
            return metadata
        }
    }

    func currentSessionMetadataLocked() -> SessionMetadata? {
        guard let sessionAuth, let sessionExpiresAt else {
            return nil
        }
        return SessionMetadata(expiresAt: sessionExpiresAt, auth: sessionAuth, expiryBounds: _sessionExpiryBounds)
    }

    /// Clears the wallet session from the device keychain.
    ///
    /// After calling this, any attempt to restore the session on the next launch will fail and the
    /// user will need to sign in again via `startEmailAuth(email:sessionLifetimeSeconds:)`.
    /// Navigate to your sign-in screen after calling this. Throws `storageError` when the keychain
    /// cannot be changed; the session then stays active.
    public func signOut() throws {
        try runOMSWalletOperation(.walletSignOut) {
            _ = try clearSession(clearOidcRedirectAuth: true)
        }
    }

    @discardableResult
    func clearSession(
        clearOidcRedirectAuth: Bool,
        requiredSessionRevision: UInt64? = nil
    ) throws -> Bool {
        let clearState = {
            do {
                return try self.withSessionLock {
                    if let requiredSessionRevision,
                       self._sessionRevision != requiredSessionRevision {
                        return false
                    }
                    // The guest key outlives a guest session: it is the guest's only way back in.
                    // Once the guest was upgraded it is an ordinary session key, and goes with it.
                    let clearGuestKey = self.credentialSession.slot == .guest
                        && self.sessionAuth.map { !$0.isGuest } == true
                    // Before any state changes: a sign-out that fails leaves the session as it was,
                    // with its expiry timer.
                    try self.credentialSession.clear(clearGuestKey: clearGuestKey)
                    self._sessionRevision += 1
                    self._sessionSignerCredentialId = nil
                    self._lastCredentialRefreshAt = nil
                    self._sessionExpiryBounds = nil
                    // A sign-out or new sign-in makes an earlier expiry old news, whether or not a
                    // change is published.
                    self._latestExpiredChange = nil
                    self.sessionExpiryTask?.cancel()
                    self.sessionExpiryTask = nil
                    self._cancelSessionRead?()
                    self._cancelSessionRead = nil
                    self._sessionReadPending = false
                    self._sessionReadRetryAttempt = 0
                    self._restoreDeferred = false
                    self._cancelDeferredRestore?()
                    self._cancelDeferredRestore = nil
                    self.activePendingWalletSelection = nil
                    self._guestReauthentication?.cancel()
                    self._guestReauthentication = nil
                    self._pendingEmailLink = nil
                    self.activeWallet = nil
                    self.verifier = ""
                    self.challenge = ""
                    self.pendingEmailAuth = nil
                    self.sessionExpiresAt = nil
                    self.sessionAuth = nil
                    self.installCredentialClients()
                    self.publishSessionChangeLocked(.signedOut)
                    return true
                }
            } catch {
                throw OMSWalletError.storageError(
                    message: "Wallet session cleanup failed.",
                    underlyingError: error
                )
            }
        }
        guard clearOidcRedirectAuth else {
            return try clearState()
        }
        return try withOIDCRedirectAuthProjectLock {
            guard try clearState() else {
                return false
            }
            do {
                try oidcRedirectAuthStore.clear()
            } catch {
                throw OMSWalletError.storageError(
                    message: "OIDC redirect auth state cleanup failed.",
                    underlyingError: error
                )
            }
            return true
        }
    }

    /// Returns display metadata for a remote credential before the owner approves access.
    public func inspectRemoteCredential(credentialId: String) async throws -> RemoteCredentialMetadata {
        try await runOMSWalletOperation(.walletInspectRemoteCredential) {
            guard !credentialId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw OMSWalletError(code: .validationError, message: "credentialId is required")
            }
            return try await publicClient.inspectCredential(
                InspectCredentialRequest(scope: projectId, credentialId: credentialId)
            ).metadata.sdkValue
        }
    }

    /// Authorizes owner-approved EVM smart-session grants for a remote credential. Omit `sessionId`
    /// to create a session; pass an existing session ID to replace that session's grants and
    /// requested expiry without changing its signer. The wallet service caps the effective expiry
    /// at the remote credential's expiry.
    public func authorizeRemoteAccess(
        credentialId: String,
        network: Network,
        grants: [SmartSessionGrant],
        expiresAt: String,
        sessionId: String? = nil
    ) async throws -> AuthorizedRemoteAccess {
        try await runSessionOperation(.walletAuthorizeRemoteAccess) {
            try requireGrantAddressChecksums(grants)
            let walletId = try await requireActiveWalletId()
            try requireActiveCredential()
            try await requireActiveWalletType(.ethereum)
            let entries = try validateSmartSessionGrants(grants)
            let response = try await signedClient.authorizeRemoteAccess(
                AuthorizeRemoteAccessRequest(
                    credentialId: credentialId,
                    walletId: walletId,
                    grants: Grants(entries: entries),
                    expiry: expiresAt,
                    chainId: network.waasChainId,
                    sessionId: sessionId
                )
            )
            try await requireSameActiveWalletSession(walletId)
            return AuthorizedRemoteAccess(
                walletId: walletId,
                sessionId: response.sessionId,
                expiresAt: response.expiry
            )
        }
    }

    /// Returns all wallet access grants, following the service's cursors automatically.
    public func listAccess(
        pageSize: UInt32? = nil,
        type: AccessGrantType? = nil
    ) async throws -> [AccessGrant] {
        try await runOMSWalletOperation(.walletListAccess) {
            var grants: [AccessGrant] = []
            for try await response in listAccessPages(pageSize: pageSize, type: type) {
                grants += response.grants
            }
            return grants
        }
    }

    /// Returns credential-access pages for this wallet until the wallet service stops returning a
    /// cursor.
    public func listAccessPages(pageSize: UInt32? = nil, type: AccessGrantType? = nil) -> ListAccessPages {
        ListAccessPages(client: self, pageSize: pageSize, type: type)
    }

    /// Returns one credential-access page for this wallet.
    public func listAccessPage(
        pageSize: UInt32? = nil,
        cursor: String? = nil,
        type: AccessGrantType? = nil
    ) async throws -> AccessGrantPage {
        try await runSessionOperation(.walletListAccessPage) {
            let walletId = try await requireActiveWalletId()
            try requireActiveCredential()
            let response = try await signedClient.listAccess(
                ListAccessRequest(
                    walletId: walletId,
                    page: accessPage(pageSize: pageSize, cursor: cursor)?.waasValue,
                    type: type?.waasValue
                )
            )
            let grants = response.credentials.compactMap(\.sdkValue)
            guard grants.count == response.credentials.count else {
                throw DecodingError.dataCorrupted(
                    DecodingError.Context(codingPath: [], debugDescription: "Access response contains an invalid credential")
                )
            }
            return AccessGrantPage(grants: grants, page: response.page?.sdkValue)
        }
    }

    /// Returns one owner-visible remote session and verifies that it belongs to the selected wallet.
    public func getRemoteAccessSession(sessionId: String) async throws -> RemoteAccessSession {
        try await runSessionOperation(.walletGetRemoteAccessSession) {
            guard !sessionId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw OMSWalletError(code: .validationError, message: "sessionId is required")
            }
            let walletId = try await requireActiveWalletId()
            try requireActiveCredential()
            let response = try await signedClient.getSession(GetSessionRequest(sessionId: sessionId))
            try await requireSameActiveWalletSession(walletId)
            guard let session = response.session.sdkValue, session.walletId == walletId else {
                throw DecodingError.dataCorrupted(
                    DecodingError.Context(codingPath: [], debugDescription: "Session does not belong to the active wallet")
                )
            }
            return session
        }
    }

    /// Returns the current usage for each bounded grant in an owner-visible remote session.
    public func getRemoteAccessSessionUsage(
        sessionId: String,
        network: Network
    ) async throws -> [SmartSessionGrantUsage] {
        try await runSessionOperation(.walletGetRemoteAccessSessionUsage) {
            guard !sessionId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw OMSWalletError(code: .validationError, message: "sessionId is required")
            }
            let walletId = try await requireActiveWalletId()
            try requireActiveCredential()
            let response = try await signedClient.getSessionUsage(
                GetSessionUsageRequest(sessionId: sessionId, network: network.waasChainId)
            )
            try await requireSameActiveWalletSession(walletId)
            return try response.entries.map { entry in
                guard let grant = entry.grant.sdkValue,
                      entry.used.map(isCanonicalUnsignedDecimal) ?? true,
                      entry.window?.used.map(isCanonicalUnsignedDecimal) ?? true else {
                    throw DecodingError.dataCorrupted(
                        DecodingError.Context(codingPath: [], debugDescription: "Session usage contains an invalid grant")
                    )
                }
                return SmartSessionGrantUsage(
                    grant: grant,
                    used: entry.used,
                    uses: entry.uses,
                    window: entry.window.map {
                        SmartSessionWindowUsage(index: $0.index, uses: $0.uses, used: $0.used)
                    }
                )
            }
        }
    }

    public func getIdToken(ttlSeconds: UInt32? = nil, customClaims: [String: JSONValue]? = nil) async throws -> String {
        try await runSessionOperation(.walletGetIdToken) {
            let walletId = try await requireActiveWalletId()
            try requireActiveCredential()
            let params = GetIDTokenRequest(
                walletId: walletId,
                ttlSeconds: ttlSeconds,
                customClaims: customClaims?.waasValues
            )

            let response = try await signedClient.getIdToken(params)
            return response.idToken
        }
    }

    /// Revokes one access grant from the selected wallet. Use `listAccess()` or
    /// `listAccessPage(pageSize:cursor:type:)` first to retrieve the direct or remote grant. Omit
    /// `sessionId` for a direct grant; for a remote grant, pass its session ID to revoke exactly
    /// that session.
    ///
    /// - Parameter credentialId: The unique identifier of the credential to revoke.
    /// - Parameter sessionId: The required session identifier for a remote grant, or `nil` for a
    ///   direct grant.
    public func revokeAccess(credentialId: String, sessionId: String? = nil) async throws {
        try await runSessionOperation(.walletRevokeAccess) {
            let walletId = try await requireActiveWalletId()
            try requireActiveCredential()
            // A guest wallet's only direct binding is the guest key's own; revoking it loses the
            // wallet, since WaaS locks the key out until its record expires.
            if sessionId == nil, sessionAuth?.isGuest == true {
                throw OMSWalletError(
                    code: .validationError,
                    message: "A guest cannot revoke its own access: the guest wallet would be lost. Use signOut to keep it or deleteGuestAccount to discard it."
                )
            }
            let params = RevokeAccessRequest(
                targetCredentialId: credentialId,
                walletId: walletId,
                sessionId: sessionId
            )

            _ = try await signedClient.revokeAccess(params)
        }
    }

    private func accessPage(pageSize: UInt32?, cursor: String?) -> Page? {
        if pageSize == nil && cursor == nil {
            return nil
        }

        return Page(limit: pageSize, cursor: cursor)
    }

    private func requireSameActiveWalletSession(_ expectedWalletId: String) async throws {
        guard try await requireActiveWalletId() == expectedWalletId else {
            throw OMSWalletError(code: .sessionMissing, message: "Active wallet session changed")
        }
        try requireActiveCredential()
    }

    private func requireGrantAddressChecksums(_ grants: [SmartSessionGrant]) throws {
        for (index, grant) in grants.enumerated() {
            let field = "grants[\(index)]"
            switch grant {
            case .nativeTransfer(let to, _):
                for (recipient, address) in (to ?? []).enumerated() {
                    try requireAddressChecksum(address, field: "\(field).to[\(recipient)]")
                }
            case .erc20Transfer(let token, let to, _, _):
                try requireAddressChecksum(token, field: "\(field).token")
                if let to {
                    try requireAddressChecksum(to, field: "\(field).to")
                }
            case .contractCall(let to, _, let params):
                try requireAddressChecksum(to, field: "\(field).to")
                for (position, param) in (params ?? []).enumerated() where param.type == "address" {
                    try requireAddressChecksum(param.value, field: "\(field).params[\(position)].value")
                }
            case .typedDataSign, .unknown:
                break
            }
        }
    }

    /// Checks the shape of each grant only; WaaS enforces the rules (limits, constraint types,
    /// domain pins) and answers a grant it refuses with `InvalidRequest`.
    private func validateSmartSessionGrants(_ grants: [SmartSessionGrant]) throws -> [WaasGenerated.Grant] {
        guard !grants.isEmpty else {
            throw OMSWalletError(code: .validationError, message: "At least one grant is required")
        }
        return try grants.map { grant in
            switch grant {
            case .nativeTransfer(let to, let limit):
                guard to.map({ !$0.isEmpty && $0.allSatisfy(isEthereumAddressValue) }) ?? true,
                      isCanonicalUnsignedDecimal(limit) else {
                    throw OMSWalletError(code: .validationError, message: "Invalid native transfer grant")
                }
            case .erc20Transfer(let token, let to, let limit, _):
                guard isEthereumAddressValue(token),
                      to.map(isEthereumAddressValue) ?? true,
                      isCanonicalUnsignedDecimal(limit) else {
                    throw OMSWalletError(code: .validationError, message: "Invalid ERC-20 transfer grant")
                }
            case .contractCall(let to, let signature, _):
                guard isEthereumAddressValue(to), !signature.trimmingCharacters(in: .whitespaces).isEmpty else {
                    throw OMSWalletError(code: .validationError, message: "Invalid contract call grant")
                }
            case .typedDataSign(let typedDataSign):
                guard case .object = typedDataSign.types, !typedDataSign.primaryType.isEmpty else {
                    throw OMSWalletError(code: .validationError, message: "Invalid typed data grant")
                }
            case .unknown(let kind):
                throw OMSWalletError(code: .validationError, message: "Unsupported grant kind: \(kind)")
            }
            guard let waasValue = grant.waasValue else {
                throw OMSWalletError(code: .validationError, message: "Unsupported grant")
            }
            return waasValue
        }
    }
}

private extension AccessGrantType {
    var waasValue: WaasGenerated.CredentialType {
        switch self {
        case .direct: .direct
        case .remote: .remote
        }
    }
}

@available(macOS 12.0, iOS 15.0, *)
public struct ListAccessPages: AsyncSequence {
    public typealias Element = AccessGrantPage

    private let client: WalletClient
    private let pageSize: UInt32?
    private let type: AccessGrantType?

    fileprivate init(client: WalletClient, pageSize: UInt32?, type: AccessGrantType?) {
        self.client = client
        self.pageSize = pageSize
        self.type = type
    }

    public func makeAsyncIterator() -> AsyncIterator {
        AsyncIterator(client: client, pageSize: pageSize, type: type)
    }

    public struct AsyncIterator: AsyncIteratorProtocol {
        private let client: WalletClient
        private let pageSize: UInt32?
        private let type: AccessGrantType?
        private var cursor: String?
        private var hasStarted = false

        fileprivate init(client: WalletClient, pageSize: UInt32?, type: AccessGrantType?) {
            self.client = client
            self.pageSize = pageSize
            self.type = type
        }

        public mutating func next() async throws -> AccessGrantPage? {
            try await runOMSWalletOperation(.walletListAccessPages) {
                if hasStarted && cursor == nil {
                    return nil
                }

                let response = try await client.listAccessPage(
                    pageSize: pageSize,
                    cursor: cursor,
                    type: type
                )
                hasStarted = true
                cursor = client.nonEmptyCursor(response.page?.cursor)
                return response
            }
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
