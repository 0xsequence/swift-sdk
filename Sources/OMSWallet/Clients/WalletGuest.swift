import Foundation

@available(macOS 12.0, iOS 15.0, *)
extension WalletClient {
    /// Signs in as a guest with a key kept on this device, without an email or OIDC account.
    ///
    /// The first guest sign-in for `walletType` creates the guest wallet; later sign-ins with the
    /// same device key reach the same wallet. The guest key and the guest's wallet IDs outlive
    /// `signOut()` of a guest session: only `deleteGuestAccount()` discards them. When the guest
    /// credential ends, the SDK signs in again with the guest key in the background; if that fails,
    /// the session expires like any other and the key stays.
    ///
    /// Link an account (`startEmailLink(email:)`, `linkOidcIdToken(idToken:issuer:audience:)` or
    /// `startOIDCRedirectLink(provider:)`) to upgrade the guest: the account takes over every guest
    /// wallet and becomes the session's identity.
    ///
    /// Throws `guestWalletUnreachable` when the wallet service answers that the guest wallet saved
    /// on this device is gone or no longer owned by the guest key. An account may own it already,
    /// so offer account sign-in first; `deleteGuestAccount()` starts a new guest. Any other failure
    /// reaching that wallet throws its usual request error and keeps the guest key and saved wallet
    /// IDs, so a retry reaches the same wallet.
    @discardableResult
    public func signInAsGuest(walletType: WalletType = WalletType.ethereum) async throws -> WalletActivationResult {
        try await runOMSWalletOperation(.walletSignInAsGuest) {
            try clearSession(clearOidcRedirectAuth: true)
            let revision = withSessionLock { () -> UInt64 in
                credentialSession.useSlot(.guest)
                return _sessionRevision
            }
            do {
                let record: WalletCredentialSession.GuestRecord?
                do {
                    record = try credentialSession.loadGuestRecord()
                } catch {
                    throw OMSWalletError.storageError(message: "Guest account read failed.", underlyingError: error)
                }
                let (response, expiryBounds, signerCredentialId) = try await authenticateGuest(createsKey: true)
                guard OMSWalletSession.parseDate(response.credential.expiresAt) != nil else {
                    throw OMSWalletError(code: .invalidResponse, message: "Auth response has an invalid credential expiresAt")
                }
                let metadata = SessionMetadata(
                    expiresAt: response.credential.expiresAt,
                    auth: .guest,
                    expiryBounds: expiryBounds
                )
                try withSessionLock {
                    try requireCurrentSessionRevisionLocked(revision)
                    try adoptSessionSignerLocked(signerCredentialId)
                    sessionExpiresAt = metadata.expiresAt
                    sessionAuth = metadata.auth
                    _sessionExpiryBounds = metadata.expiryBounds
                    _lastCredentialRefreshAt = currentDate()
                }

                let result: WalletActivationResult
                if let storedWalletId = record?.walletIds[walletType.wireValue] {
                    // Never a new wallet in its place: the guest's funds are in this one.
                    do {
                        result = try await useWallet(
                            walletId: storedWalletId,
                            sessionMetadata: metadata,
                            requiredSessionRevision: revision
                        )
                    } catch where isWalletUnreachableAnswer(error) {
                        throw guestWalletUnreachableError(error)
                    }
                } else if let owned = try await walletsFromAuthResponse(response).first(where: { $0.type == walletType }) {
                    result = try await useWallet(
                        walletId: owned.id,
                        sessionMetadata: metadata,
                        requiredSessionRevision: revision
                    )
                } else {
                    result = try await createWallet(
                        walletType: walletType,
                        sessionMetadata: metadata,
                        requiredSessionRevision: revision
                    )
                }

                var walletIds = record?.walletIds ?? [:]
                walletIds[walletType.wireValue] = result.wallet.id
                do {
                    try credentialSession.saveGuestRecord(WalletCredentialSession.GuestRecord(walletIds: walletIds))
                } catch {
                    throw OMSWalletError.storageError(message: "Guest account persistence failed.", underlyingError: error)
                }
                return result
            } catch {
                // The guest key stays: it is the guest's only way back to its wallet.
                clearSessionIfStillCurrent(revision)
                throw error
            }
        }
    }

    /// Discards the guest account on this device: signs out a guest session or cancels a guest
    /// sign-in in progress, then deletes the guest key and the guest's saved wallet IDs. The guest
    /// wallet cannot be reached again afterwards, unless an account was linked to it. A session
    /// upgraded from a guest is kept: its key goes when that session ends.
    public func deleteGuestAccount() throws {
        try runOMSWalletOperation(.walletDeleteGuestAccount) {
            // With the guest key in use and no wallet yet, a guest sign-in is still under way.
            if sessionAuth?.isGuest == true || (credentialSession.slot == .guest && activeWallet == nil) {
                try clearSession(clearOidcRedirectAuth: true)
            }
            do {
                // A session upgraded from a guest may still be waiting to be restored.
                if credentialSession.slot != .guest, try !credentialSession.storedAccountUsesGuestKey() {
                    try credentialSession.clearGuestKey()
                }
                try credentialSession.deleteGuestRecord()
            } catch {
                throw OMSWalletError.storageError(message: "Guest account cleanup failed.", underlyingError: error)
            }
        }
    }

    /// Signs in with the guest key, which must be the signer in use. The key signs in again whenever
    /// the credential ends, so a guest always gets the default lifetime.
    /// Also returns the key `CompleteAuth` was sent with.
    func authenticateGuest(
        createsKey: Bool = false
    ) async throws -> (CompleteAuthResponse, SessionExpiryBounds?, signerCredentialId: String?) {
        let commitment = try await SignedRequestAttempt.$createsKey.withValue(createsKey) {
            try await authClient.commitVerifier(
                CommitVerifierRequest(
                    identityType: .device,
                    authMode: .device,
                    metadata: [:]
                )
            )
        }
        let signerCredentialId = credentialSession.signer.credentialIdIfPresent
        let (response, expiryBounds) = try await sendCompleteAuth(
            CompleteAuthRequest(
                identityType: .device,
                authMode: .device,
                verifier: commitment.verifier,
                answer: "",
                lifetime: WalletClient.defaultSessionLifetimeSeconds
            )
        )
        guard response.identity.type == .device else {
            throw OMSWalletError(code: .invalidResponse, message: "Guest sign-in returned a non-device identity")
        }
        return (response, expiryBounds, signerCredentialId)
    }

    /// Signs the guest in again with its key and binds the active wallet to the new sign-in, and
    /// with `bindingOwnedWallets` first every other wallet the guest identity owns (all pages of
    /// the sign-in's wallet list). Returns the IDs bound. A wallet WaaS answers is gone or no
    /// longer the guest's (7300, 7301) is left out, except the active one, which throws
    /// `guestWalletUnreachable`; any other failure throws, so a link never runs without a wallet
    /// the guest still owns. A wallet switched to meanwhile is the one bound and kept. The session
    /// continues with the new credential's expiry. Call inside `withGuestKey(_:)`.
    func refreshGuestSession(bindingOwnedWallets: Bool) async throws -> [String] {
        let (revision, initialWalletId) = try withSessionLock { () -> (UInt64, String) in
            (_sessionRevision, try guestWalletIdLocked())
        }
        let (response, expiryBounds, _) = try await authenticateGuest()
        try requireCurrentSessionRevision(revision)
        guard OMSWalletSession.parseDate(response.credential.expiresAt) != nil else {
            throw OMSWalletError(code: .invalidResponse, message: "Auth response has an invalid credential expiresAt")
        }
        var bound: [String] = []
        func bindIfReachable(_ walletId: String) async throws {
            do {
                _ = try await signedClient.useWallet(UseWalletRequest(walletId: walletId))
                bound.append(walletId)
            } catch where isWalletUnreachableAnswer(error) {
                // Gone, or linked to another account since: the guest cannot carry it over.
            }
        }
        if bindingOwnedWallets {
            for wallet in try await walletsFromAuthResponse(response)
            where wallet.id != initialWalletId && !bound.contains(wallet.id) {
                try await bindIfReachable(wallet.id)
            }
        }
        var snapshot: WalletSessionSnapshot?
        var isApplied = false
        while !isApplied {
            let walletId = try withSessionLock { () -> String in
                try requireCurrentSessionRevisionLocked(revision)
                return try guestWalletIdLocked()
            }
            let wallet: Wallet
            do {
                wallet = try await signedClient.useWallet(UseWalletRequest(walletId: walletId)).wallet.sdkValue
            } catch {
                // A failure for a wallet switched away from says nothing about the one now active.
                if withSessionLock({ (try? guestWalletIdLocked()) != walletId && _sessionRevision == revision }) {
                    continue
                }
                throw isWalletUnreachableAnswer(error) ? guestWalletUnreachableError(error) : error
            }
            guard StorableCredentials.isValidStoredWallet(wallet), wallet.id == walletId else {
                throw OMSWalletError(code: .invalidResponse, message: "Wallet response does not match the active wallet")
            }
            if !bound.contains(walletId) {
                bound.append(walletId)
            }
            (isApplied, snapshot) = try withSessionLock { () -> (Bool, WalletSessionSnapshot?) in
                try requireCurrentSessionRevisionLocked(revision)
                // The app switched wallets meanwhile: bind the one it switched to.
                guard try guestWalletIdLocked() == walletId else {
                    return (false, nil)
                }
                try persistSessionLocked(
                    wallet: wallet,
                    expiresAt: response.credential.expiresAt,
                    auth: .guest,
                    expiryBounds: expiryBounds
                )
                _activeWallet = wallet
                sessionExpiresAt = response.credential.expiresAt
                _sessionExpiryBounds = expiryBounds
                _lastCredentialRefreshAt = currentDate()
                publishSessionChangeLocked(.expiryUpdated)
                return (true, currentSessionLocked())
            }
        }
        if let snapshot {
            scheduleSessionExpiry(snapshot)
        }
        // Switched away from before it could be bound: the link still has to carry it.
        if bindingOwnedWallets, !bound.contains(initialWalletId) {
            try await bindIfReachable(initialWalletId)
        }
        return bound
    }

    private func guestWalletIdLocked() throws -> String {
        guard sessionAuth?.isGuest == true, credentialSession.slot == .guest,
              let walletId = _activeWallet?.id else {
            throw OMSWalletError.sessionMissing()
        }
        return walletId
    }

    /// Runs `body` once no other guest sign-in or guest link is running. `body` must not wait for
    /// `reauthenticateGuest()`, which takes the same turn.
    func withGuestKey<T>(_ body: () async throws -> T) async throws -> T {
        try await guestKeyGate.run { try await body() }
    }

    /// Instead of ending a guest session whose credential ended (or is about to), signs the guest
    /// in again with its key in the background and returns `true`; `end` runs when that fails.
    /// Returns `false`, doing nothing, for any other session. Call with the session lock held.
    func divertGuestSessionEndLocked(revision: UInt64, end: (@Sendable () -> Void)?) -> Bool {
        guard _sessionRevision == revision,
              sessionAuth?.isGuest == true,
              credentialSession.slot == .guest,
              _activeWallet != nil else {
            return false
        }
        if _guestReauthentication == nil {
            startGuestReauthenticationLocked(revision: revision, end: end)
        }
        return true
    }

    /// Signs a guest session in again with its key, joining an attempt already under way. Returns
    /// whether the session continues.
    func reauthenticateGuest() async -> Bool {
        let attempt = withSessionLock { () -> Task<Bool, Never>? in
            guard sessionAuth?.isGuest == true, credentialSession.slot == .guest, _activeWallet != nil else {
                return nil
            }
            if _guestReauthentication == nil {
                startGuestReauthenticationLocked(revision: _sessionRevision, end: nil)
            }
            return _guestReauthentication
        }
        guard let attempt else {
            return false
        }
        return await attempt.value
    }

    private func startGuestReauthenticationLocked(revision: UInt64, end: (@Sendable () -> Void)?) {
        _guestReauthentication = Task { [weak self] () -> Bool in
            guard let self else {
                return false
            }
            // Fails only when a sign-out or new sign-in cancelled the attempt.
            return (try? await self.withGuestKey {
                await self.runGuestReauthentication(revision: revision, end: end)
            }) ?? false
        }
    }

    /// `end` runs before the next guest link can start, so it never ends a session that link made.
    private func runGuestReauthentication(revision: UInt64, end: (@Sendable () -> Void)?) async -> Bool {
        // A link that ran first may have upgraded the guest, which leaves a fresh account session.
        let isUpgraded = withSessionLock { () -> Bool in
            _sessionRevision == revision && sessionAuth?.isGuest == false
        }
        var continued = isUpgraded
        // A key that is gone or replaced would sign in as a new guest, who cannot reach this wallet.
        let keyMatches = withSessionLock { () -> Bool in
            guard _sessionRevision == revision, let credentialId = _sessionSignerCredentialId else {
                return false
            }
            return (try? sessionSignerMatchesLocked(credentialId)) == true
        }
        if !isUpgraded, keyMatches {
            continued = (try? await refreshGuestSession(bindingOwnedWallets: false)) != nil
        }
        let (isCurrent, wasRejected) = withSessionLock { () -> (Bool, Bool) in
            guard _sessionRevision == revision else {
                return (false, false)
            }
            _guestReauthentication = nil
            let wasRejected = _guestCredentialRejectedRevision == revision
            _guestCredentialRejectedRevision = nil
            return (true, wasRejected)
        }
        if !continued, isCurrent {
            if wasRejected {
                endSessionRejectedByServerWithoutGuestReauth(revision: revision)
            } else {
                end?()
            }
        }
        return continued
    }
}

@available(macOS 12.0, iOS 15.0, *)
func guestWalletUnreachableError(_ error: any Error) -> OMSWalletError {
    OMSWalletError(
        code: .guestWalletUnreachable,
        message: "The guest wallet is not reachable with this device key. If the guest was upgraded, sign in with the linked account; deleteGuestAccount starts a new guest.",
        underlyingError: error
    )
}

/// Whether WaaS answered that the caller's identity cannot reach a wallet: `WalletNotFound` (7300),
/// or `AccountNotFound` (7301) when the identity no longer owns it.
@available(macOS 12.0, iOS 15.0, *)
func isWalletUnreachableAnswer(_ error: any Error) -> Bool {
    guard let upstream = toOMSWalletError(error, operation: .walletUseWallet).upstreamError,
          upstream.service == .waas else {
        return false
    }
    return upstream.code == "7300" || upstream.code == "7301"
}
