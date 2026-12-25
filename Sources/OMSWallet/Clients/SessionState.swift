import Foundation

/// The client's session, from a sign-out or the start of a sign-in until the next one or the
/// session's end. Each of those replaces the object, so what belonged to the old session goes with
/// it, and `===` answers whether a request or a result is still for the current one. Its fields are
/// read and written under the session lock.
@available(macOS 12.0, iOS 15.0, *)
final class SessionState: @unchecked Sendable {
    enum Phase {
        /// `expired` is the change that ended the last session, for observers added later.
        case signedOut(expired: OMSWalletSessionChangeEvent?)
        /// The stored session waits for the keychain to become readable.
        case restoring(cancelWait: ForegroundActivation.Cancel?)
        /// An email sign-in waits for its code.
        case signingIn(PendingEmailAuth)
        /// Authenticated with no wallet active yet; `selection` while the app chooses one.
        case choosingWallet(SignedIn, selection: PendingWalletSelectionSession?)
        case active(SignedIn, Wallet)
    }

    var phase: Phase
    /// Which key signs this session's requests.
    var signerSlot = WalletCredentialSession.SignerSlot.main
    /// Set when the session ended because WaaS rejected its credential.
    var rejectedByServer = false
    var expiryTask: Task<Void, Never>?
    /// The session read while it waits, runs or retries, so the timer and a restore never start a
    /// second one. Separate from `expiryTask`: the read may wait for the foreground for good, and
    /// the lifetime cap still ends the session meanwhile.
    var sessionRead: Task<Void, Never>?
    /// The in-flight `getCredential` refresh, shared by its concurrent callers.
    var credentialRefresh: Task<CredentialRefreshOutcome, Never>?
    /// The silent guest sign-in in flight, shared by every caller that needs it.
    var guestRenewal: Task<Bool, Never>?
    /// WaaS rejected the guest credential while the guest signs in again.
    var guestCredentialRejected = false
    /// A guest upgrade sent to WaaS whose outcome is not known yet.
    var unsettledGuestUpgrade: UnsettledGuestUpgrade?
    /// The email link `startEmailLink` started, until `completeEmailLink` uses it.
    var pendingEmailLink: PendingEmailLink?
    /// The redirect whose callback is signing in, while it does.
    var completingRedirect: PendingOIDCRedirectAuth?

    init(_ phase: Phase = .signedOut(expired: nil)) {
        self.phase = phase
    }

    var signedIn: SignedIn? {
        switch phase {
        case .choosingWallet(let signedIn, _), .active(let signedIn, _):
            return signedIn
        case .signedOut, .restoring, .signingIn:
            return nil
        }
    }

    var wallet: Wallet? {
        guard case .active(_, let wallet) = phase else {
            return nil
        }
        return wallet
    }

    var pendingSelection: PendingWalletSelectionSession? {
        guard case .choosingWallet(_, let selection) = phase else {
            return nil
        }
        return selection
    }

    var pendingEmail: PendingEmailAuth? {
        guard case .signingIn(let pending) = phase else {
            return nil
        }
        return pending
    }

    /// The wallet session apps see: `nil` unless a wallet is active.
    var snapshot: WalletSessionSnapshot? {
        guard case .active(let signedIn, let wallet) = phase else {
            return nil
        }
        return WalletSessionSnapshot(wallet: wallet, expiresAt: signedIn.expiresAt, auth: signedIn.auth)
    }

    /// Stops the waits and tasks started for this session.
    func retire() {
        expiryTask?.cancel()
        sessionRead?.cancel()
        guestRenewal?.cancel()
        if case .restoring(let cancelWait) = phase {
            cancelWait?()
        }
    }
}

/// What authentication established about the session.
struct SignedIn {
    var expiresAt: String
    var auth: OMSWalletSessionAuth
    /// From the sign-in that created the session; `nil` when unknown (a sign-in whose credential
    /// expiry was not after its send).
    var expiryBounds: SessionExpiryBounds?
    /// The key the session signed in with; `nil` when it could not be read. Another process sharing
    /// the keychain can sign in again and replace the key, so operations compare it first
    /// (`requireSessionSignerMatches`).
    var signerCredentialId: String?
    /// When the request that last gave the expiry completed: the sign-in, or the last successful
    /// `GetCredential`. `nil` after a restore until a read succeeds.
    var lastReadAt: Date?
}

// MARK: - Changes of the session

/// The only writers of the current session. All of them run under the session lock.
@available(macOS 12.0, iOS 15.0, *)
extension WalletClient {
    /// The key that signs the current session's requests.
    var signer: any CredentialSigner {
        credentialSession.signer(for: withSessionLock { current.signerSlot })
    }

    /// Throws unless what work started in `session` produced still applies: it is the current
    /// session and, while a redirect callback completes in it, the stored redirect is still that
    /// callback's. Another process sharing the store may have started a redirect of its own.
    func requireCurrentSession(_ session: SessionState) throws {
        try withSessionLock {
            if let redirect = session.completingRedirect {
                guard let stored = try oidcRedirectAuthStore.load(),
                      stored.flowIdentifier == redirect.flowIdentifier,
                      stored.isConsumed else {
                    throw OIDCRedirectAuthError.staleFlow
                }
            }
            guard current === session else {
                throw OMSWalletError.sessionMissing()
            }
        }
    }

    /// Records a sign-in's authentication. `signedIn.signerCredentialId` is the key `CompleteAuth`
    /// was sent with: when another process replaced it meanwhile, the sign-in ends and the newer
    /// key is kept.
    func authenticateLocked(_ signedIn: SignedIn) throws {
        guard let credentialId = signedIn.signerCredentialId, try sessionSignerMatchesLocked(credentialId) else {
            replaceSessionLocked(reporting: .signedOut)
            throw OMSWalletError.sessionMissing()
        }
        // A redirect callback can sign in while a restore still waits for the keychain.
        if case .restoring(let cancelWait) = current.phase {
            cancelWait?()
        }
        current.phase = .choosingWallet(signedIn, selection: nil)
    }

    /// Writes the record of the current session. When another sign-in sharing the keychain replaced
    /// the key or the record, or signed out, this client's session ends instead, and nothing is
    /// written.
    func persistSessionLocked(wallet: Wallet, _ signedIn: SignedIn) throws {
        try requireSessionSignerMatches()
        // A sign-in that has no wallet yet.
        if let credentialId = current.signedIn?.signerCredentialId, !(try sessionSignerMatchesLocked(credentialId)) {
            replaceSessionLocked(reporting: .signedOut)
            throw OMSWalletError.sessionMissing()
        }
        try requireStoredRecordLocked()
        try credentialSession.persist(
            wallet: wallet,
            expiresAt: signedIn.expiresAt,
            auth: signedIn.auth,
            expiryBounds: signedIn.expiryBounds,
            slot: current.signerSlot
        )
    }

    /// Ends the session of an active wallet whose stored record was deleted or is now another
    /// sign-in's, so that nothing recreates or overwrites it.
    func requireStoredRecordLocked() throws {
        guard case .active(let signedIn, _) = current.phase, let credentialId = signedIn.signerCredentialId else {
            return
        }
        if let record = try credentialSession.storedOwner(),
           record.signerCredentialId.lowercased() == credentialId.lowercased(),
           record.slot == current.signerSlot,
           record.auth == signedIn.auth {
            return
        }
        replaceSessionLocked(reporting: .signedOut)
        throw OMSWalletError.sessionMissing()
    }

    /// Makes `wallet` active with `signedIn`, restarts the expiry timer for it and publishes the
    /// change; with no `change` the caller publishes it later.
    func commitLocked(_ signedIn: SignedIn, wallet: Wallet, as change: SessionChange?) {
        current.phase = .active(signedIn, wallet)
        scheduleSessionExpiry()
        if let change {
            publishLocked(change)
        }
    }

    // How each end treats what is stored, before it replaces the session:
    //
    //   end                 stored record   signing keys                             reported
    //   sign-out            deleted         the main key; the guest key if upgraded  signed out
    //   failed sign-in      its own only    its own, unless a guest's                signed out
    //   expiry, rejection   kept            the session's own; a guest key if        expired
    //                                       upgraded
    //   replaced elsewhere  left            left                                     expired or
    //                                                                                signed out
    //
    // A guest's own key is otherwise never deleted: it is the guest's only way back to its wallet.

    /// Signs out. A sign-out that cannot be stored throws and leaves the session as it was.
    func signOutLocked() throws {
        try credentialSession.clear(clearGuestKey: current.signerSlot == .guest && isUpgradedGuestLocked)
        replaceSessionLocked(reporting: .signedOut)
    }

    /// Ends a sign-in that failed, unless a newer sign-in or sign-out already replaced it.
    /// `credentialId` is the key the attempt went on with, `nil` before it had one.
    func abandonSignIn(_ session: SessionState, signedWith credentialId: String?) {
        try? withSessionLock {
            try requireCurrentSession(session)
            try credentialSession.discardSignIn(signedWith: credentialId, slot: session.signerSlot)
            replaceSessionLocked(reporting: .signedOut)
        }
    }

    /// Ends a session that expired or whose credential WaaS rejected, reporting `session`. Returns
    /// the state that ended.
    @discardableResult
    func expireLocked(_ session: WalletSessionSnapshot) -> SessionState {
        try? credentialSession.clearSignerKeepingCredentials(
            ifCredentialId: current.signedIn?.signerCredentialId,
            slot: current.signerSlot,
            clearGuestKey: isUpgradedGuestLocked
        )
        return replaceSessionLocked(reporting: .expired(expiredSessionLocked(session)))
    }

    /// `session` as reported expired: at its expiry, or now when it ended before that.
    func expiredSessionLocked(_ session: WalletSessionSnapshot) -> OMSWalletExpiredSession {
        let now = currentDate()
        let expiredAt = now < session.expiryDate ? ISO8601DateFormatter().string(from: now) : session.expiresAt
        return OMSWalletExpiredSession(wallet: session.wallet, session: session.session, expiredAt: expiredAt)
    }

    /// The one way a session ends. Returns the state that ended.
    @discardableResult
    func replaceSessionLocked(reporting change: SessionChange) -> SessionState {
        let ended = current
        current = SessionState()
        ended.retire()
        publishLocked(change)
        return ended
    }

    private var isUpgradedGuestLocked: Bool {
        current.signedIn.map { !$0.auth.isGuest } ?? false
    }

    // MARK: - Change events

    /// Publishes a change of `activeWallet` or `session` to the observers registered now. Every
    /// change except `expired` is published only when they differ from the last published ones.
    /// Call it once the change is complete; observers run later on the main actor.
    func publishLocked(_ change: SessionChange) {
        let wallet = current.wallet
        let session = current.snapshot?.session
        let previous = publishedState
        var expiredSession: OMSWalletExpiredSession?
        if case .expired(let expired) = change, wallet == nil {
            expiredSession = expired
        }
        guard expiredSession != nil || previous.wallet != wallet || previous.session != session else {
            return
        }
        publishedState = (wallet, session)

        let event: OMSWalletSessionChangeEvent
        if let expiredSession {
            event = .expired(expiredSession)
            current.phase = .signedOut(expired: event)
        } else if let wallet, let session {
            switch change {
            case .restored:
                event = .restored(wallet: wallet, session: session)
            case .expiryUpdated:
                event = .expiryUpdated(wallet: wallet, session: session)
            case .signedIn:
                event = .signedIn(wallet: wallet, session: session)
            case .activation, .signedOut, .expired:
                event = previous.wallet == nil
                    ? .signedIn(wallet: wallet, session: session)
                    : .walletChanged(wallet: wallet, session: session)
            }
        } else {
            event = .signedOut
        }
        deliverLocked(event, to: sessionChangeObservers)
    }
}
