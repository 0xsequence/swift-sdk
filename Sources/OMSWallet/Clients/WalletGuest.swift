import Foundation

@available(macOS 12.0, iOS 15.0, *)
extension WalletClient {
    /// Signs in as a guest with a key kept on this device, without an email or OIDC account.
    ///
    /// The first guest sign-in for `walletType` creates the guest wallet; later sign-ins with the
    /// same device key reach the same wallet. The guest key and the guest's wallet IDs outlive
    /// `signOut()`: only `deleteGuestAccount()` discards them. When the guest credential ends, the
    /// SDK signs in again with the guest key in the background, so a guest session does not expire
    /// while the key is present.
    ///
    /// Link an account (`startEmailLink(email:)`, `linkOidcIdToken(idToken:issuer:audience:)` or
    /// `startOIDCRedirectLink(provider:)`) to upgrade the guest: the account takes over every guest
    /// wallet and becomes the session's identity.
    ///
    /// Throws `guestWalletUnreachable` when a guest wallet saved on this device no longer accepts
    /// the guest key, for example after an upgrade on this device: sign in with the linked account
    /// instead, or call `deleteGuestAccount()` to start a new guest.
    @discardableResult
    public func signInAsGuest(walletType: WalletType = WalletType.ethereum) async throws -> WalletActivationResult {
        try await runOMSWalletOperation(.walletSignInAsGuest) {
            try clearSession(clearOidcRedirectAuth: true)
            let revision = withSessionLock { () -> UInt64 in
                credentialSession.useSlot(.guest)
                installCredentialClients()
                return _sessionRevision
            }
            do {
                let record = credentialSession.loadGuestRecord()
                let (response, expiryBounds) = try await authenticateGuest()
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
                    } catch {
                        throw OMSWalletError(
                            code: .guestWalletUnreachable,
                            message: "The guest wallet is not reachable with this device key. If the guest was upgraded, sign in with the linked account; deleteGuestAccount starts a new guest.",
                            underlyingError: error
                        )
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

    /// Discards the guest account on this device: signs out a guest session, then deletes the guest
    /// key and the guest's saved wallet IDs. The guest wallet cannot be reached again afterwards,
    /// unless an account was linked to it. A session upgraded from a guest is kept: its key goes
    /// when that session ends.
    public func deleteGuestAccount() throws {
        try runOMSWalletOperation(.walletDeleteGuestAccount) {
            if sessionAuth?.isGuest == true || activePendingWalletSelection != nil {
                try clearSession(clearOidcRedirectAuth: true)
            }
            do {
                if credentialSession.slot != .guest {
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
    func authenticateGuest() async throws -> (CompleteAuthResponse, SessionExpiryBounds?) {
        let commitment = try await authClient.commitVerifier(
            CommitVerifierRequest(
                identityType: .device,
                authMode: .device,
                metadata: [:]
            )
        )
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
        return (response, expiryBounds)
    }

    /// Signs the guest in again with its key and binds `walletIds` to the new sign-in, the active
    /// wallet last. Returns the IDs bound; a wallet the guest no longer reaches is left out. The
    /// session continues with the new credential's expiry.
    func refreshGuestSession(walletIds: [String]) async throws -> [String] {
        let (revision, activeWalletId) = try withSessionLock { () -> (UInt64, String) in
            guard sessionAuth?.isGuest == true, credentialSession.slot == .guest,
                  let walletId = _activeWallet?.id else {
                throw OMSWalletError.sessionMissing()
            }
            return (_sessionRevision, walletId)
        }
        let (response, expiryBounds) = try await authenticateGuest()
        try requireCurrentSessionRevision(revision)
        guard OMSWalletSession.parseDate(response.credential.expiresAt) != nil else {
            throw OMSWalletError(code: .invalidResponse, message: "Auth response has an invalid credential expiresAt")
        }
        var bound: [String] = []
        for walletId in walletIds where walletId != activeWalletId {
            // Linked to another account since; only the active wallet must stay reachable.
            if (try? await signedClient.useWallet(UseWalletRequest(walletId: walletId))) != nil {
                bound.append(walletId)
            }
        }
        let wallet = try await signedClient.useWallet(UseWalletRequest(walletId: activeWalletId)).wallet.sdkValue
        let snapshot = try withSessionLock { () -> WalletSessionSnapshot? in
            try requireCurrentSessionRevisionLocked(revision)
            guard StorableCredentials.isValidStoredWallet(wallet), wallet.id == activeWalletId else {
                throw OMSWalletError(code: .invalidResponse, message: "Wallet response does not match the active wallet")
            }
            try credentialSession.persist(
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
            return currentSessionLocked()
        }
        if let snapshot {
            scheduleSessionExpiry(snapshot)
        }
        return bound + [activeWalletId]
    }

    /// Instead of ending a guest session whose credential ended (or is about to), signs the guest
    /// in again with its key in the background and returns `true`; `end` runs when that fails.
    /// Returns `false`, doing nothing, for any other session. Call with the session lock held.
    func divertGuestSessionEndLocked(revision: UInt64, end: @escaping @Sendable () -> Void) -> Bool {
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
        let task = Task { [weak self] () -> Bool in
            guard let self else {
                return false
            }
            let continued = await self.runGuestReauthentication(revision: revision)
            let isCurrent = self.withSessionLock { () -> Bool in
                guard self._sessionRevision == revision else {
                    return false
                }
                self._guestReauthentication = nil
                return true
            }
            if !continued, isCurrent {
                end?()
            }
            return continued
        }
        _guestReauthentication = task
    }

    private func runGuestReauthentication(revision: UInt64) async -> Bool {
        // A key that is gone or replaced would sign in as a new guest, who cannot reach this wallet.
        let keyMatches = withSessionLock { () -> Bool in
            guard _sessionRevision == revision, let credentialId = _sessionSignerCredentialId else {
                return false
            }
            return (try? sessionSignerMatchesLocked(credentialId)) == true
        }
        guard keyMatches, let walletId = withSessionLock({ _activeWallet?.id }) else {
            return false
        }
        do {
            _ = try await refreshGuestSession(walletIds: [walletId])
            return true
        } catch {
            return false
        }
    }
}
