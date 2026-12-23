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
            let request = withSessionLock { () -> Int in
                signInRequests += 1
                return signInRequests
            }
            return try await withGuestKey {
                try await signInWithGuestKey(walletType: walletType, request: request)
            }
        }
    }

    /// Signs out and signs in as a guest, unless a sign-out or sign-in was made since `request`.
    /// Call inside `withGuestKey(_:)`.
    private func signInWithGuestKey(walletType: WalletType, request: Int) async throws -> WalletActivationResult {
        let signIn = try withSessionLock { () -> SessionState in
            guard signInRequests == request else {
                throw OMSWalletError.sessionMissing()
            }
            let signIn = try beginSignIn()
            signIn.signerSlot = .guest
            return signIn
        }
        var signerCredentialId: String?
        do {
            let record: WalletCredentialSession.GuestRecord?
            do {
                record = try credentialSession.loadGuestRecord()
            } catch {
                throw OMSWalletError.storageError(message: "Guest account read failed.", underlyingError: error)
            }
            let (commitment, committedWith) = try await commitSignInVerifier(
                Self.deviceCommitRequest, in: signIn, keyInUse: &signerCredentialId
            )
            let (response, expiryBounds) = try await completeDeviceAuth(verifier: commitment.verifier)
            try recordAuthentication(
                response,
                expiryBounds: expiryBounds,
                auth: .guest,
                signedWith: committedWith,
                in: signIn
            )

            let result: WalletActivationResult
            if let storedWalletId = record?.walletIds[walletType.wireValue] {
                // Never a new wallet in its place: the guest's funds are in this one.
                do {
                    result = try await activate(.use(walletId: storedWalletId), in: signIn)
                } catch where isWalletUnreachableAnswer(error) {
                    throw guestWalletUnreachableError(error)
                }
            } else if let owned = try await walletsFromAuthResponse(response).first(where: { $0.type == walletType }) {
                result = try await activate(.use(walletId: owned.id), in: signIn)
            } else {
                result = try await activate(.create(walletType, reference: nil), in: signIn)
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
            abandonSignIn(signIn, signedWith: signerCredentialId)
            throw error
        }
    }

    /// Discards the guest account on this device: signs out a guest session or cancels a guest
    /// sign-in in progress, then deletes the guest key and the guest's saved wallet IDs. The guest
    /// wallet cannot be reached again afterwards, unless an account was linked to it. A session
    /// upgraded from a guest is kept: its key goes when that session ends.
    public func deleteGuestAccount() throws {
        try runOMSWalletOperation(.walletDeleteGuestAccount) {
            // Also cancels a guest sign-in still waiting for its turn.
            withSessionLock { signInRequests += 1 }
            // With the guest key in use and no wallet yet, a guest sign-in is still under way.
            let isGuestSignIn = withSessionLock { current.signerSlot == .guest && current.wallet == nil }
            if sessionAuth?.isGuest == true || isGuestSignIn {
                try clearSession()
            }
            do {
                // A session upgraded from a guest may still be waiting to be restored.
                let slot = withSessionLock { current.signerSlot }
                if slot != .guest, try !credentialSession.storedAccountUsesGuestKey() {
                    try credentialSession.clearGuestKey()
                }
                try credentialSession.deleteGuestRecord()
            } catch {
                throw OMSWalletError.storageError(message: "Guest account cleanup failed.", underlyingError: error)
            }
        }
    }

    private static var deviceCommitRequest: CommitVerifierRequest {
        CommitVerifierRequest(identityType: .device, authMode: .device, metadata: [:])
    }

    /// Signs in with the guest key, which must be the signer in use. The key signs in again
    /// whenever the credential ends, so a guest always gets the default lifetime.
    private func completeDeviceAuth(verifier: String) async throws -> (CompleteAuthResponse, SessionExpiryBounds?) {
        let (response, expiryBounds) = try await sendCompleteAuth(
            CompleteAuthRequest(
                identityType: .device,
                authMode: .device,
                verifier: verifier,
                answer: "",
                lifetime: WalletClient.defaultSessionLifetimeSeconds
            )
        )
        guard response.identity.type == .device else {
            throw OMSWalletError(code: .invalidResponse, message: "Guest sign-in returned a non-device identity")
        }
        return (response, expiryBounds)
    }

    /// Signs the guest in again with its key and binds the active wallet to the new sign-in, and
    /// with `bindingOwnedWallets` first every other wallet the guest identity owns (all pages of
    /// the sign-in's wallet list). Returns the IDs bound. A wallet WaaS answers is gone or no
    /// longer the guest's (7300, 7301) is left out, except the active one, which throws
    /// `guestWalletUnreachable`; any other failure throws, so a link never runs without a wallet
    /// the guest still owns. A wallet switched to meanwhile is the one bound and kept. The session
    /// continues with the new credential's expiry. Call inside `withGuestKey(_:)`.
    func refreshGuestSession(bindingOwnedWallets: Bool) async throws -> [String] {
        let (session, initialWalletId) = try withSessionLock { () -> (SessionState, String) in
            // Signing in would take the key back from a sign-in that upgraded it elsewhere.
            try requireStoredRecordLocked()
            return (current, try guestWalletIdLocked())
        }
        let commitment = try await authClient.commitVerifier(Self.deviceCommitRequest)
        let (response, expiryBounds) = try await completeDeviceAuth(verifier: commitment.verifier)
        try requireCurrentSession(session)
        guard OMSWalletSession.parseDate(response.credential.expiresAt) != nil else {
            throw OMSWalletError(code: .invalidResponse, message: "Auth response has an invalid credential expiresAt")
        }
        var bound: [String] = []
        func bindIfReachable(_ walletId: String) async throws {
            do {
                _ = try await authClient.useWallet(UseWalletRequest(walletId: walletId))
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
        var isApplied = false
        while !isApplied {
            let walletId = try withSessionLock { () -> String in
                try requireCurrentSession(session)
                return try guestWalletIdLocked()
            }
            let wallet: Wallet
            do {
                wallet = try await authClient.useWallet(UseWalletRequest(walletId: walletId)).wallet.sdkValue
            } catch {
                // A failure for a wallet switched away from says nothing about the one now active.
                if withSessionLock({ (try? guestWalletIdLocked()) != walletId && current === session }) {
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
            isApplied = try withSessionLock { () -> Bool in
                try requireCurrentSession(session)
                // The app switched wallets meanwhile: bind the one it switched to.
                guard try guestWalletIdLocked() == walletId, var signedIn = session.signedIn else {
                    return false
                }
                signedIn.expiresAt = response.credential.expiresAt
                signedIn.expiryBounds = expiryBounds
                signedIn.lastReadAt = currentDate()
                try persistSessionLocked(wallet: wallet, signedIn)
                commitLocked(signedIn, wallet: wallet, as: .expiryUpdated)
                return true
            }
        }
        // Switched away from before it could be bound: the link still has to carry it.
        if bindingOwnedWallets, !bound.contains(initialWalletId) {
            try await bindIfReachable(initialWalletId)
        }
        return bound
    }

    private func guestWalletIdLocked() throws -> String {
        guard sessionAuth?.isGuest == true, current.signerSlot == .guest,
              let walletId = current.wallet?.id else {
            throw OMSWalletError.sessionMissing()
        }
        return walletId
    }

    /// Runs `body`, a request that gives the guest of `session` another wallet, while no guest link
    /// is running, so that a link's list of the guest's wallets cannot miss it. Other sessions run it
    /// at once. `body` must not wait for `reauthenticateGuest()`.
    func withGuestWalletTurn<T>(in session: SessionState, _ body: () async throws -> T) async throws -> T {
        guard withSessionLock({ session.signedIn?.auth.isGuest == true }) else {
            return try await body()
        }
        return try await withGuestKey {
            try requireCurrentSession(session)
            return try await body()
        }
    }

    /// Runs `body` once no other guest sign-in or guest link is running. `body` must not wait for
    /// `reauthenticateGuest()`, which takes the same turn.
    func withGuestKey<T>(_ body: () async throws -> T) async throws -> T {
        try await guestKeyGate.run { try await body() }
    }

    /// The silent sign-in of the guest session `session`, started unless one is under way; `nil` for
    /// any other session. Call with the session lock held.
    func guestRenewalLocked(_ session: SessionState) -> Task<Bool, Never>? {
        guard current === session, session.signedIn?.auth.isGuest == true,
              session.signerSlot == .guest, session.wallet != nil else {
            return nil
        }
        if let renewal = session.guestRenewal {
            return renewal
        }
        let renewal = Task { [weak self] () -> Bool in
            guard let self else {
                return false
            }
            // Fails only when a sign-out or new sign-in cancelled the renewal.
            return (try? await self.withGuestKey {
                await self.renewGuestSession(session)
            }) ?? false
        }
        session.guestRenewal = renewal
        return renewal
    }

    /// Signs a guest session in again with its key, joining a renewal already under way. Returns
    /// whether the session continues.
    func reauthenticateGuest() async throws -> Bool {
        guard let renewal = withSessionLock({ guestRenewalLocked(current) }) else {
            return false
        }
        return try await renewal.sharedValue
    }

    /// Signs the guest in again, unless an upgrade whose answer was lost made its key the account's,
    /// which a guest sign-in would take back. Returns whether the session continues.
    private func renewWithGuestKey(_ session: SessionState) async -> Bool {
        if let upgrade = withSessionLock({ session.unsettledGuestUpgrade }) {
            do {
                if try await settleGuestUpgrade(upgrade) {
                    return true
                }
            } catch where isCredentialRejectedByServer(error) {
                // An upgraded key would have a fresh credential.
            } catch {
                // The upgrade stands when only binding the wallet failed afterwards.
                return withSessionLock { current === session && sessionAuth?.isGuest == false }
            }
        }
        return (try? await refreshGuestSession(bindingOwnedWallets: false)) != nil
    }

    /// A session that cannot continue ends before the next guest link can start, so this never ends
    /// a session that link made.
    private func renewGuestSession(_ session: SessionState) async -> Bool {
        // A link that ran first may have upgraded the guest, which leaves a fresh account session.
        let isUpgraded = withSessionLock { () -> Bool in
            current === session && sessionAuth?.isGuest == false
        }
        var continued = isUpgraded
        // A key that is gone or replaced would sign in as a new guest, who cannot reach this wallet.
        let keyMatches = withSessionLock { () -> Bool in
            guard current === session, let credentialId = session.signedIn?.signerCredentialId else {
                return false
            }
            return (try? sessionSignerMatchesLocked(credentialId)) == true
        }
        if !isUpgraded, keyMatches {
            continued = await renewWithGuestKey(session)
        }
        withSessionLock {
            guard current === session else {
                return
            }
            session.guestRenewal = nil
            let wasRejected = session.guestCredentialRejected
            session.guestCredentialRejected = false
            if !continued {
                endCredentialLocked(session, rejected: wasRejected)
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
