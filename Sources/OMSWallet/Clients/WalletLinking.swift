import Foundation

@available(macOS 12.0, iOS 15.0, *)
extension WalletClient {
    /// The identities linked to the active wallet. Every linked identity has full owner rights on
    /// it.
    public func listAccounts() async throws -> [LinkedAccount] {
        try await runSessionOperation(.walletListAccounts) {
            let walletId = try await requireActiveWalletId()
            try requireActiveCredential()
            var accounts: [LinkedAccount] = []
            var cursor: String?
            repeat {
                let response = try await signedClient.listAccounts(
                    WaasGenerated.ListAccountsRequest(
                        walletId: walletId,
                        page: cursor.map { Page(cursor: $0).waasValue }
                    )
                )
                guard try await requireActiveWalletId() == walletId else {
                    throw OMSWalletError(code: .sessionMissing, message: "Active wallet session changed")
                }
                accounts += response.accounts.map(\.sdkValue)
                cursor = nonEmptyCursor(response.page?.cursor)
            } while cursor != nil
            return accounts
        }
    }

    /// Sends a one-time code to `email` to link it to the active wallet. Pass the code to
    /// `completeEmailLink(code:)`.
    ///
    /// Linking needs a sign-in less than 10 minutes old; otherwise the call throws
    /// `stepUpRequired`: sign in again, then link. A guest is signed in again with its key
    /// automatically.
    public func startEmailLink(email: String) async throws {
        try await runSessionOperation(.walletStartEmailLink) {
            _ = try await requireActiveWalletId()
            try requireActiveCredential()
            withSessionLock { _pendingEmailLink = nil }
            let walletIds = try await linkWalletIds()
            let revision = sessionRevisionSnapshot()
            let response = try await authClient.commitVerifier(
                CommitVerifierRequest(
                    identityType: .email,
                    authMode: .otp,
                    metadata: [:],
                    handle: email,
                    purpose: .link
                )
            )
            try withSessionLock {
                try requireCurrentSessionRevisionLocked(revision)
                _pendingEmailLink = PendingEmailLink(
                    verifier: response.verifier,
                    challenge: response.challenge,
                    walletIds: walletIds,
                    email: email,
                    revision: revision
                )
            }
        }
    }

    /// Links the email `startEmailLink(email:)` sent the code to.
    ///
    /// The signed-in identity stays signed in, except for a guest: linking upgrades the guest, so
    /// the email becomes the session's identity and takes over every guest wallet. A wrong code
    /// keeps the attempt for another try.
    ///
    /// If an upgrade's answer is lost, for example to a dropped connection, the SDK checks whether
    /// it went through and finishes it, or does so when the link is tried again. If only selecting
    /// the wallet afterwards fails, this throws but the session is already the account's: call
    /// `useWallet(walletId:)` with the active wallet's ID.
    public func completeEmailLink(code: String) async throws {
        try await runSessionOperation(.walletCompleteEmailLink) {
            guard let attempt = withSessionLock({ () -> PendingEmailLink? in
                guard let attempt = _pendingEmailLink, attempt.revision == _sessionRevision else {
                    return nil
                }
                return attempt
            }) else {
                throw OMSWalletError(code: .sessionMissing, message: "No email link in progress. Call startEmailLink(email:) first.")
            }
            _ = try await requireActiveWalletId()
            try requireActiveCredential()
            // The same answer as email sign-in: WaaS checks sha256(challenge + code).
            let answer = RequestUtils.hashEmailAuthAnswer(challenge: attempt.challenge, code: code)
            do {
                try await linkAccount(
                    walletIds: attempt.walletIds,
                    identityType: .email,
                    authMode: .otp,
                    verifier: attempt.verifier,
                    answer: answer,
                    operation: .walletCompleteEmailLink
                ) { response in
                    .email(OMSWalletEmailSessionAuth(email: response.email ?? attempt.email))
                }
            } catch {
                let code = toOMSWalletError(error, operation: .walletCompleteEmailLink).code
                if code == .authCommitmentConsumed || code == .attestationVerificationFailed {
                    clearPendingEmailLink(attempt)
                }
                throw emailCodeError(error, operation: .walletCompleteEmailLink, startCall: "startEmailLink(email:)")
            }
            clearPendingEmailLink(attempt)
        }
    }

    /// Links the identity of an app-provided OIDC ID token to the active wallet.
    ///
    /// The signed-in identity stays signed in, except for a guest, whom linking upgrades (see
    /// `completeEmailLink(code:)`). `provider` and `providerLabel` name the provider in the
    /// upgraded guest's session auth. An ID token works once: get a fresh one for each sign-in or
    /// link attempt.
    public func linkOidcIdToken(
        idToken: String,
        issuer: String,
        audience: String,
        provider: String? = nil,
        providerLabel: String? = nil
    ) async throws {
        try await runSessionOperation(.walletLinkOidcIdToken) {
            _ = try await requireActiveWalletId()
            try requireActiveCredential()
            let expiresAt = try OidcIdToken.expiresAtEpochSeconds(idToken)
            let walletIds = try await linkWalletIds()
            let revision = sessionRevisionSnapshot()
            let commitment = try await authClient.commitVerifier(
                CommitVerifierRequest(
                    identityType: .oidc,
                    authMode: .idToken,
                    metadata: [
                        "iss": issuer,
                        "aud": audience,
                        "exp": String(expiresAt)
                    ],
                    handle: OidcIdToken.handleHash(idToken),
                    purpose: .link
                )
            )
            try requireCurrentSessionRevision(revision)
            try await linkAccount(
                walletIds: walletIds,
                identityType: .oidc,
                authMode: .idToken,
                verifier: commitment.verifier,
                answer: idToken,
                operation: .walletLinkOidcIdToken
            ) { response in
                self.oidcIdTokenSessionAuth(
                    issuer: issuer,
                    provider: provider,
                    providerLabel: providerLabel,
                    response: response
                )
            }
        }
    }

    /// Starts a redirect that links the provider account to the active wallet. Open the returned
    /// URL, then pass the callback URL to `handleOIDCRedirectLinkCallback(_:)`;
    /// `handleOIDCRedirectCallback(_:walletSelection:sessionLifetimeSeconds:)` ignores it.
    public func startOIDCRedirectLink(
        provider: CustomOIDCProviderConfiguration,
        loginHint: String? = nil,
        authorizeParams: [String: String] = [:]
    ) async throws -> StartOIDCRedirectAuthResult {
        try await runSessionOperation(.walletStartOIDCRedirectLink) {
            guard !provider.providerRedirectURI.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw OIDCRedirectAuthError.missingProviderRedirectURI
            }
            _ = try await requireActiveWalletId()
            try requireActiveCredential()
            guard let walletType = activeWallet?.type else {
                throw OMSWalletError.sessionMissing()
            }
            let walletIds = try await linkWalletIds()
            return try await startOIDCRedirectAuth(
                provider: provider.resolvedConfiguration,
                providerRedirectURI: provider.providerRedirectURI,
                expectedCallbackURI: provider.providerRedirectURI,
                stateRedirectURI: nil,
                walletType: walletType,
                loginHint: loginHint,
                authorizeParams: authorizeParams,
                walletSelection: nil,
                sessionLifetimeSeconds: nil,
                linkWalletIds: walletIds
            )
        }
    }

    /// Starts a redirect that links a Google or Apple account to the active wallet through the
    /// built-in OMS relay. Finish it with `handleOIDCRedirectLinkCallback(_:)`.
    public func startOIDCRedirectLink(
        provider: OMSRelayOIDCProvider,
        omsRelayReturnURI: String,
        loginHint: String? = nil
    ) async throws -> StartOIDCRedirectAuthResult {
        try await runSessionOperation(.walletStartOIDCRedirectLink) {
            guard !omsRelayReturnURI.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw OIDCRedirectAuthError.missingOMSRelayReturnURI
            }
            _ = try await requireActiveWalletId()
            try requireActiveCredential()
            guard let walletType = activeWallet?.type else {
                throw OMSWalletError.sessionMissing()
            }
            let walletIds = try await linkWalletIds()
            return try await startOIDCRedirectAuth(
                provider: provider.resolvedConfiguration,
                providerRedirectURI: derivedRelayRedirectURI(for: provider.relayPathComponent),
                expectedCallbackURI: omsRelayReturnURI,
                stateRedirectURI: omsRelayReturnURI,
                walletType: walletType,
                loginHint: loginHint,
                authorizeParams: [:],
                walletSelection: nil,
                sessionLifetimeSeconds: nil,
                linkWalletIds: walletIds
            )
        }
    }

    /// Completes a redirect `startOIDCRedirectLink` started. Returns `false`, doing nothing, when
    /// the URL is not that redirect's callback; safe to call for every incoming link.
    ///
    /// The signed-in identity stays signed in, except for a guest, whom linking upgrades (see
    /// `completeEmailLink(code:)`).
    @discardableResult
    public func handleOIDCRedirectLinkCallback(_ callbackURL: String?) async throws -> Bool {
        try await runSessionOperation(.walletHandleOIDCRedirectLinkCallback) {
            guard let callbackURL = callbackURL?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !callbackURL.isEmpty else {
                return false
            }
            let callback = OIDCRedirectAuth.parseCallbackURL(callbackURL)
            guard callback.hasOidcResponse else {
                return false
            }
            let loaded: PendingOIDCRedirectAuth?
            do {
                loaded = try loadPendingOIDCRedirectAuth()
            } catch {
                throw OMSWalletError.storageError(
                    message: "OIDC redirect auth state restore failed.",
                    operation: .walletHandleOIDCRedirectLinkCallback,
                    underlyingError: error
                )
            }
            guard let pending = loaded,
                  let walletIds = pending.linkWalletIds,
                  OIDCRedirectAuth.matchesRedirectURI(callbackURL: callbackURL, redirectURI: pending.redirectUri),
                  let state = callback.state,
                  (try? OIDCRedirectAuth.validateState(state, pending: pending)) != nil else {
                return false
            }
            let consumed: Bool
            do {
                consumed = try consumeOIDCRedirectAuth(pending)
            } catch {
                throw OMSWalletError.storageError(
                    message: "OIDC redirect auth state consumption failed.",
                    operation: .walletHandleOIDCRedirectLinkCallback,
                    underlyingError: error
                )
            }
            guard consumed else {
                throw OMSWalletError(code: .sessionMissing, message: "No pending OIDC redirect link found")
            }
            defer { clearPendingOIDCRedirectAuthBestEffort(pending) }

            if let error = callback.error {
                throw oidcProviderError(error, description: callback.errorDescription)
            }
            guard let code = callback.code else {
                throw OIDCRedirectAuthError.missingCode
            }
            let activeWalletId = try await requireActiveWalletId()
            try requireActiveCredential()
            guard walletIds.contains(activeWalletId) else {
                throw OMSWalletError(code: .sessionMissing, message: "The active wallet changed since the link started")
            }
            // The verifier is bound to the key that committed it.
            let signerCredentialId = try credentialSession.signer.credentialId()
            guard signerCredentialId.lowercased() == pending.signerCredentialId.lowercased(),
                  pending.signerKeyType == credentialSession.signer.alg else {
                throw OIDCRedirectAuthError.signerMismatch
            }
            try await linkAccount(
                walletIds: walletIds,
                identityType: pending.waasIdentityType,
                authMode: pending.authMode.waasAuthMode,
                verifier: pending.verifier,
                answer: code,
                operation: .walletHandleOIDCRedirectLinkCallback
            ) { response in
                self.oidcRedirectSessionAuth(pending: pending, response: response)
            }
            return true
        }
    }

    /// Removes an identity's access to the active wallet. The signed-in identity cannot unlink
    /// itself, and a guest cannot unlink anyone. Sign-ins of that identity already under way keep
    /// their access until they end; revoke them with `listAccess()` and
    /// `revokeAccess(credentialId:sessionId:)`.
    public func unlinkAccount(identity: OMSWalletIdentity) async throws {
        try await runSessionOperation(.walletUnlinkAccount) {
            let waasIdentity = try identity.waasValue
            let walletId = try await requireActiveWalletId()
            try requireActiveCredential()
            _ = try await signedClient.unlinkAccount(
                WaasGenerated.UnlinkAccountRequest(walletId: walletId, identity: waasIdentity)
            )
        }
    }

    private func clearPendingEmailLink(_ attempt: PendingEmailLink) {
        withSessionLock {
            if _pendingEmailLink?.verifier == attempt.verifier {
                _pendingEmailLink = nil
            }
        }
    }

    /// The wallets a link adds the account to: the active wallet, or for a guest every wallet the
    /// guest identity owns, after signing in again so the link passes WaaS's step-up check.
    private func linkWalletIds() async throws -> [String] {
        guard sessionAuth?.isGuest == true else {
            return [try await requireActiveWalletId()]
        }
        _ = try await requireActiveWalletId()
        let revision = sessionRevisionSnapshot()
        return try await withGuestKey {
            try requireCurrentSessionRevision(revision)
            if let unsettled = unsettledGuestUpgrade() {
                _ = try await settleGuestUpgrade(unsettled)
            }
            guard sessionAuth?.isGuest == true else {
                return [walletId]
            }
            return try await refreshGuestSession(bindingOwnedWallets: true)
        }
    }

    /// Links the verified account to `walletIds`. A guest's session switches to that account,
    /// which replaces the guest on its wallets; the guest key keeps signing the session.
    private func linkAccount(
        walletIds: [String],
        identityType: IdentityType,
        authMode: AuthMode,
        verifier: String,
        answer: String,
        operation: OMSWalletOperation,
        sessionAuth sessionAuthOf: @escaping @Sendable (CompleteAuthResponse) -> OMSWalletSessionAuth
    ) async throws {
        if sessionAuth?.isGuest == true {
            let revision = sessionRevisionSnapshot()
            let isLinked = try await withGuestKey { () -> Bool in
                try requireCurrentSessionRevision(revision)
                if let unsettled = unsettledGuestUpgrade(), try await settleGuestUpgrade(unsettled) {
                    // Only the upgrade's own retry is done; a new proof is still to be linked.
                    return unsettled.verifier == verifier
                }
                guard sessionAuth?.isGuest == true else {
                    return false
                }
                let upgrade = UnsettledGuestUpgrade(
                    revision: revision,
                    identityType: identityType,
                    verifier: verifier,
                    sessionAuthOf: sessionAuthOf
                )
                try await upgradeGuest(
                    upgrade,
                    walletIds: walletIds,
                    authMode: authMode,
                    answer: answer,
                    operation: operation
                )
                return true
            }
            if isLinked {
                return
            }
        }
        _ = try await authClient.linkAccount(
            WaasGenerated.LinkAccountRequest(
                walletIds: walletIds,
                identityType: identityType,
                authMode: authMode,
                verifier: verifier,
                answer: answer
            )
        )
    }

    /// Moves the guest's wallets, session and key to the verified account.
    private func upgradeGuest(
        _ upgrade: UnsettledGuestUpgrade,
        walletIds: [String],
        authMode: AuthMode,
        answer: String,
        operation: OMSWalletOperation
    ) async throws {
        do {
            try await linkAndSwitch(upgrade, walletIds: walletIds, authMode: authMode, answer: answer, operation: operation)
        } catch {
            // A guest sign-in after the upgrade would take the key back from the account.
            guard sessionAuth?.isGuest == true else {
                throw error
            }
            // Neither refusal burns an attempt. `Unauthorized` means a guest sign-in since the
            // link started left a wallet unbound.
            let refusal = toOMSWalletError(error, operation: operation)
            let isUnauthorized = refusal.upstreamError?.service == .waas
                && refusal.upstreamError?.code == String(WebRPCErrorKind.unauthorized.code)
            guard refusal.code == .stepUpRequired || isUnauthorized else {
                throw error
            }
            try await linkAndSwitch(
                upgrade,
                walletIds: try await refreshGuestSession(bindingOwnedWallets: true),
                authMode: authMode,
                answer: answer,
                operation: operation
            )
        }
    }

    private func linkAndSwitch(
        _ upgrade: UnsettledGuestUpgrade,
        walletIds: [String],
        authMode: AuthMode,
        answer: String,
        operation: OMSWalletOperation
    ) async throws {
        var upgrade = upgrade
        upgrade.sentAt = currentDate()
        // Unsettled until WaaS definitely refuses it or the account session is saved.
        try withSessionLock {
            try requireCurrentSessionRevisionLocked(upgrade.revision)
            _unsettledGuestUpgrade = upgrade
        }
        let sendRecord = RequestSendRecord()
        let response: CompleteAuthResponse
        do {
            response = try await RequestSendRecord.$current.withValue(sendRecord) {
                try await authClient.linkAndSwitchAccount(
                    WaasGenerated.LinkAndSwitchAccountRequest(
                        walletIds: walletIds,
                        identityType: upgrade.identityType,
                        authMode: authMode,
                        verifier: upgrade.verifier,
                        answer: answer,
                        lifetime: WalletClient.defaultSessionLifetimeSeconds
                    )
                )
            }
        } catch {
            try requireCurrentSessionRevision(upgrade.revision)
            // WaaS may have committed it: no answer, a 5xx, an answer not proven to be WaaS's, or
            // a commitment an earlier attempt used.
            let answered = (error as? WebRPCError).flatMap { $0.code >= 0 ? $0 : nil }
            let isRefused = sendRecord.failedBeforeSending || answered.map {
                $0.code != WebRPCErrorKind.commitmentConsumed.code && $0.status < 500
            } == true
            if isRefused {
                withSessionLock { _unsettledGuestUpgrade = nil }
                throw error
            }
            // An answer that failed attestation fails the call; the next attempt asks WaaS again.
            if toOMSWalletError(error, operation: operation).code != .attestationVerificationFailed,
               (try? await settleGuestUpgrade(upgrade)) == true {
                return
            }
            throw error
        }
        try requireCurrentSessionRevision(upgrade.revision)
        try await finishGuestUpgrade(upgrade, response: response, isWalletBound: false)
    }

    private func unsettledGuestUpgrade() -> UnsettledGuestUpgrade? {
        withSessionLock {
            _unsettledGuestUpgrade.flatMap { $0.revision == _sessionRevision ? $0 : nil }
        }
    }

    /// Asks WaaS whose key signs this session, after an upgrade whose answer was lost, and finishes
    /// the upgrade if it is the account's. Returns whether it is. The requests are attested like
    /// the upgrade itself: believing a false answer would end with the guest key deleted.
    private func settleGuestUpgrade(_ upgrade: UnsettledGuestUpgrade) async throws -> Bool {
        let walletId = self.walletId
        _ = try await authClient.useWallet(UseWalletRequest(walletId: walletId))
        var caller: WaasGenerated.Account?
        var cursor: String?
        repeat {
            let page = try await authClient.listAccounts(
                WaasGenerated.ListAccountsRequest(
                    walletId: walletId,
                    page: cursor.map { Page(cursor: $0).waasValue }
                )
            )
            caller = page.accounts.first { $0.isCaller }
            cursor = nonEmptyCursor(page.page?.cursor)
        } while caller == nil && cursor != nil
        try requireCurrentSessionRevision(upgrade.revision)
        if caller?.identity.type == .device {
            withSessionLock { _unsettledGuestUpgrade = nil }
            return false
        }
        guard let caller, caller.identity.type.wireValue == upgrade.identityType.wireValue else {
            throw OMSWalletError(code: .invalidResponse, message: "ListAccounts response does not name the linked account")
        }
        let credential = try await authClient.getCredential().credential
        try await finishGuestUpgrade(
            upgrade,
            response: CompleteAuthResponse(
                identity: caller.identity,
                wallets: [],
                email: caller.email,
                credential: credential
            ),
            isWalletBound: self.walletId == walletId
        )
        return true
    }

    /// Makes the session the account's. WaaS has switched the key, so nothing here undoes that.
    private func finishGuestUpgrade(
        _ upgrade: UnsettledGuestUpgrade,
        response: CompleteAuthResponse,
        isWalletBound: Bool
    ) async throws {
        let expiresAt = response.credential.expiresAt
        guard OMSWalletSession.parseDate(expiresAt) != nil else {
            throw OMSWalletError(code: .invalidResponse, message: "Auth response has an invalid credential expiresAt")
        }
        let auth = upgrade.sessionAuthOf(response)
        let expiryBounds = SessionExpiryBounds(
            signInSentAt: upgrade.sentAt,
            expiresAt: expiresAt,
            requestedLifetimeSeconds: WalletClient.defaultSessionLifetimeSeconds
        )
        // Saved before the wallet is bound, so a launch after a crash does not restore a guest.
        let snapshot = try withSessionLock { () -> WalletSessionSnapshot? in
            try requireCurrentSessionRevisionLocked(upgrade.revision)
            guard let wallet = _activeWallet else {
                throw OMSWalletError.sessionMissing()
            }
            try credentialSession.persist(
                wallet: wallet,
                expiresAt: expiresAt,
                auth: auth,
                expiryBounds: expiryBounds
            )
            sessionExpiresAt = expiresAt
            sessionAuth = auth
            _sessionExpiryBounds = expiryBounds
            _lastCredentialRefreshAt = currentDate()
            _unsettledGuestUpgrade = nil
            return currentSessionLocked()
        }
        if let snapshot {
            scheduleSessionExpiry(snapshot)
        }
        // The upgrade stands; a stale guest record only points at wallets the key no longer reaches.
        try? credentialSession.deleteGuestRecord()
        defer {
            withSessionLock {
                if _sessionRevision == upgrade.revision {
                    publishSessionChangeLocked(.signedIn)
                }
            }
        }
        // The switch leaves the session's wallet bindings dormant.
        if !isWalletBound {
            try await bindWalletAfterUpgrade(revision: upgrade.revision)
        }
    }

    private func bindWalletAfterUpgrade(revision: UInt64) async throws {
        var backoff: [TimeInterval] = [0.5, 1.5]
        while true {
            try requireCurrentSessionRevision(revision)
            do {
                _ = try await signedClient.useWallet(UseWalletRequest(walletId: walletId))
                return
            } catch {
                guard !backoff.isEmpty, toOMSWalletError(error, operation: .walletUseWallet).retryable == true else {
                    throw error
                }
                await executeResendDelay(backoff.removeFirst())
            }
        }
    }
}

/// A `LinkAndSwitchAccount` that may have upgraded the guest session of `revision`.
struct UnsettledGuestUpgrade: Sendable {
    let revision: UInt64
    let identityType: WaasGenerated.IdentityType
    let verifier: String
    let sessionAuthOf: @Sendable (WaasGenerated.CompleteAuthResponse) -> OMSWalletSessionAuth
    /// When the request was last sent.
    var sentAt = Date.distantPast
}
