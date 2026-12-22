import Foundation

@available(macOS 12.0, iOS 15.0, *)
extension WalletClient {
    /// Initiates email-based OTP authentication by sending a one-time code to the given address.
    ///
    /// This method ensures a request-signing credential exists and stores the verifier state internally.
    /// After this call returns, present your OTP entry UI and pass the user's code to
    /// `completeEmailAuth(code:walletSelection:walletType:)`.
    ///
    /// - Parameters:
    ///   - email: The email address to send the one-time passcode to.
    ///   - sessionLifetimeSeconds: The requested credential lifetime. Must be from 1 through
    ///     15,552,000 seconds (180 days).
    /// - Throws: `OMSWalletError` with `validationError`, `requestFailed`, `httpError` or
    ///   `attestationVerificationFailed`.
    public func startEmailAuth(
        email: String,
        sessionLifetimeSeconds: UInt32 = WalletClient.defaultSessionLifetimeSeconds
    ) async throws {
        try await runOMSWalletOperation(.walletStartEmailAuth) {
            let validatedSessionLifetimeSeconds = try requireWaasSessionLifetimeSeconds(sessionLifetimeSeconds)
            try signOut()
            let authRevision = sessionRevisionSnapshot()

            do {
                let params = CommitVerifierRequest(
                    identityType: IdentityType.email,
                    authMode: AuthMode.otp,
                    metadata: [String : String] (),
                    handle: email
                )

                let response = try await SignedRequestAttempt.$createsKey.withValue(true) {
                    try await authClient.commitVerifier(params)
                }

                try withSessionLock {
                    try requireCurrentSessionRevisionLocked(authRevision)
                    verifier = response.verifier
                    challenge = response.challenge
                    pendingEmailAuth = PendingEmailAuth(
                        email: email,
                        sessionLifetimeSeconds: validatedSessionLifetimeSeconds,
                        signerCredentialId: try credentialSession.signer.credentialId()
                    )
                }
            } catch {
                clearSessionIfStillCurrent(authRevision)
                throw error
            }
        }
    }

    /// Completes the email OTP authentication flow.
    ///
    /// With `.automatic`, this selects the first existing wallet matching `walletType`,
    /// or creates one when none exists. With `.manual`, this verifies auth and returns
    /// a `PendingWalletSelection` so the app can select or create a wallet later.
    ///
    /// - Throws: `OMSWalletError` with `sessionMissing` without a `startEmailAuth(email:)`,
    ///   `codeIncorrect` or `codeExpired`.
    @discardableResult
    public func completeEmailAuth(
        code: String,
        walletSelection: WalletSelectionBehavior = .automatic,
        walletType: WalletType = WalletType.ethereum
    ) async throws -> CompleteAuthResult {
        try await runOMSWalletOperation(.walletCompleteEmailAuth) {
            guard let pendingEmailAuth else {
                throw OMSWalletError.noEmailSignInInProgress()
            }
            let authRevision = sessionRevisionSnapshot()
            let response: CompleteAuthResponse
            let expiryBounds: SessionExpiryBounds?
            do {
                (response, expiryBounds) = try await confirmEmailSignIn(
                    code: code,
                    sessionLifetimeSeconds: pendingEmailAuth.sessionLifetimeSeconds
                )
            } catch {
                // The answer may already be used when the response cannot be verified, so a retry
                // must restart sign-in. A wrong code keeps the attempt.
                if toOMSWalletError(error, operation: .walletCompleteEmailAuth).code == .attestationVerificationFailed {
                    clearSessionIfStillCurrent(authRevision)
                }
                throw emailCodeError(error, operation: .walletCompleteEmailAuth, startCall: "startEmailAuth(email:)")
            }
            return try await completeWalletAuth(
                response,
                expiryBounds: expiryBounds,
                walletType: walletType,
                walletSelection: walletSelection,
                sessionAuth: .email(OMSWalletEmailSessionAuth(email: response.email ?? pendingEmailAuth.email)),
                signerCredentialId: pendingEmailAuth.signerCredentialId,
                requiredSessionRevision: authRevision
            )
        }
    }

    /// Signs in with an OIDC ID token.
    ///
    /// With `.automatic`, this selects the first existing wallet matching `walletType`,
    /// or creates one when none exists. With `.manual`, this verifies auth and returns
    /// a `PendingWalletSelection` so the app can select or create a wallet later. An ID token works
    /// once: get a fresh one for each sign-in or link attempt.
    ///
    /// - Throws: `OMSWalletError` with `validationError`, `requestFailed`, `httpError` or
    ///   `attestationVerificationFailed`.
    @discardableResult
    public func signInWithOidcIdToken(
        idToken: String,
        issuer: String,
        audience: String,
        walletType: WalletType = WalletType.ethereum,
        walletSelection: WalletSelectionBehavior = .automatic,
        sessionLifetimeSeconds: UInt32 = WalletClient.defaultSessionLifetimeSeconds,
        provider: String? = nil,
        providerLabel: String? = nil
    ) async throws -> CompleteAuthResult {
        try await runOMSWalletOperation(.walletSignInWithOidcIdToken) {
            let validatedSessionLifetimeSeconds = try requireWaasSessionLifetimeSeconds(sessionLifetimeSeconds)
            try clearSession(clearOidcRedirectAuth: true)
            let authRevision = sessionRevisionSnapshot()

            do {
                let expiresAt = try OidcIdToken.expiresAtEpochSeconds(idToken)
                let response = try await SignedRequestAttempt.$createsKey.withValue(true) {
                    try await authClient.commitVerifier(
                        CommitVerifierRequest(
                            identityType: .oidc,
                            authMode: .idToken,
                            metadata: [
                                "iss": issuer,
                                "aud": audience,
                                "exp": String(expiresAt)
                            ],
                            handle: OidcIdToken.handleHash(idToken)
                        )
                    )
                }

                // The key the sign-in goes on with. A superseded one fails its revision check later.
                let signerCredentialId = try withSessionLock {
                    _sessionRevision == authRevision ? try credentialSession.signer.credentialId() : nil
                }
                let (auth, expiryBounds) = try await confirmOidcIdTokenSignIn(
                    idToken: idToken,
                    verifier: response.verifier,
                    sessionLifetimeSeconds: validatedSessionLifetimeSeconds
                )
                return try await completeWalletAuth(
                    auth,
                    expiryBounds: expiryBounds,
                    walletType: walletType,
                    walletSelection: walletSelection,
                    sessionAuth: oidcIdTokenSessionAuth(
                        issuer: issuer,
                        provider: provider,
                        providerLabel: providerLabel,
                        response: auth
                    ),
                    signerCredentialId: signerCredentialId,
                    requiredSessionRevision: authRevision
                )
            } catch let error as CancellationError {
                throw error
            } catch {
                clearSessionIfStillCurrent(authRevision)
                throw error
            }
        }
    }

    /// Starts OIDC authorization-code redirect authentication.
    ///
    /// Open the returned `authorizationURL` in a browser or `ASWebAuthenticationSession`.
    /// After the provider redirects back to the configured provider redirect URI, pass the callback URL to
    /// `handleOIDCRedirectCallback(_:walletSelection:sessionLifetimeSeconds:)`.
    ///
    /// - Throws: `OMSWalletError` with `validationError`, `requestFailed`, `httpError`,
    ///   `attestationVerificationFailed` or `storageError`.
    public func startOIDCRedirectAuth(
        provider: CustomOIDCProviderConfiguration,
        walletType: WalletType = WalletType.ethereum,
        walletSelection: WalletSelectionBehavior? = nil,
        sessionLifetimeSeconds: UInt32? = nil,
        loginHint: String? = nil,
        authorizeParams: [String: String] = [:]
    ) async throws -> StartOIDCRedirectAuthResult {
        try await runOMSWalletOperation(.walletStartOIDCRedirectAuth) {
            guard !provider.providerRedirectURI.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw OIDCRedirectAuthError.missingProviderRedirectURI
            }
            return try await startOIDCRedirectAuth(
                provider: provider.resolvedConfiguration,
                providerRedirectURI: provider.providerRedirectURI,
                expectedCallbackURI: provider.providerRedirectURI,
                stateRedirectURI: nil,
                walletType: walletType,
                loginHint: loginHint,
                authorizeParams: authorizeParams,
                walletSelection: walletSelection,
                sessionLifetimeSeconds: sessionLifetimeSeconds,
                linkWalletIds: nil
            )
        }
    }

    /// Starts OIDC authorization-code redirect authentication through the built-in OMS relay for
    /// the fixed Google and Apple provider values. Open the returned `authorizationURL`, then pass
    /// the callback URL to `handleOIDCRedirectCallback(_:)`. Throws as the custom-provider overload
    /// does.
    public func startOIDCRedirectAuth(
        provider: OMSRelayOIDCProvider,
        omsRelayReturnURI: String,
        walletType: WalletType = WalletType.ethereum,
        walletSelection: WalletSelectionBehavior? = nil,
        sessionLifetimeSeconds: UInt32? = nil,
        loginHint: String? = nil
    ) async throws -> StartOIDCRedirectAuthResult {
        try await runOMSWalletOperation(.walletStartOIDCRedirectAuth) {
            guard !omsRelayReturnURI.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw OIDCRedirectAuthError.missingOMSRelayReturnURI
            }
            let providerRedirectURI = derivedRelayRedirectURI(for: provider.relayPathComponent)
            return try await startOIDCRedirectAuth(
                provider: provider.resolvedConfiguration,
                providerRedirectURI: providerRedirectURI,
                expectedCallbackURI: omsRelayReturnURI,
                stateRedirectURI: omsRelayReturnURI,
                walletType: walletType,
                loginHint: loginHint,
                authorizeParams: [:],
                walletSelection: walletSelection,
                sessionLifetimeSeconds: sessionLifetimeSeconds,
                linkWalletIds: nil
            )
        }
    }

    /// Starts a redirect sign-in, or with `linkWalletIds` a redirect that links the provider
    /// account to those wallets, keeping the session.
    func startOIDCRedirectAuth(
        provider: ResolvedOIDCProviderConfiguration,
        providerRedirectURI: String,
        expectedCallbackURI: String,
        stateRedirectURI: String?,
        walletType: WalletType,
        loginHint: String?,
        authorizeParams: [String: String],
        walletSelection: WalletSelectionBehavior?,
        sessionLifetimeSeconds: UInt32?,
        linkWalletIds: [String]?
    ) async throws -> StartOIDCRedirectAuthResult {
        let requestedSessionLifetimeSeconds = try sessionLifetimeSeconds.map(requireWaasSessionLifetimeSeconds)
        let isLink = linkWalletIds != nil
        let previousSessionEmail = isLink ? nil : reauthenticationSessionEmail()
        if !isLink {
            try clearSession(clearOidcRedirectAuth: true)
        }
        let authRevision = sessionRevisionSnapshot()
        var pendingAuth: PendingOIDCRedirectAuth?

        do {
            let signerCredentialId = try credentialSession.signer.credentialId()
            let authMode = provider.authMode
            let response = try await authClient.commitVerifier(
                CommitVerifierRequest(
                    identityType: provider.providerType.waasValue,
                    authMode: authMode.waasAuthMode,
                    metadata: [
                        "iss": provider.issuer,
                        "aud": provider.clientID,
                        "redirect_uri": providerRedirectURI
                    ],
                    purpose: isLink ? .link : nil
                )
            )
            let nonce = try oidcNonceGenerator()
            let state = try OIDCRedirectAuth.encodeState(
                nonce: nonce,
                scope: projectId,
                redirectUri: stateRedirectURI
            )

            if !isLink {
                verifier = response.verifier
                challenge = response.challenge
            }
            var pending = PendingOIDCRedirectAuth(
                verifier: response.verifier,
                challenge: response.challenge,
                nonce: nonce,
                authMode: authMode,
                redirectUri: expectedCallbackURI,
                issuer: provider.issuer,
                provider: provider.provider ?? builtInOidcProvider(for: provider.issuer),
                providerLabel: provider.providerLabel ?? builtInOidcProviderLabel(for: provider.issuer),
                authorizationScope: self.projectId,
                walletType: walletType,
                walletSelection: walletSelection,
                sessionLifetimeSeconds: requestedSessionLifetimeSeconds,
                signerCredentialId: signerCredentialId,
                signerKeyType: credentialSession.signer.alg
            )
            pending.identityType = provider.providerType == .oauth2 ? .oauth2 : nil
            pending.linkWalletIds = linkWalletIds
            pendingAuth = pending
            do {
                try saveNewPendingOIDCRedirectAuth(
                    pending,
                    requiredSessionRevision: authRevision
                )
            } catch let error as OMSWalletError {
                throw error
            } catch {
                throw OMSWalletError.storageError(
                    message: "OIDC redirect auth state persistence failed.",
                    underlyingError: error
                )
            }

            try requireCurrentSessionRevision(authRevision)

            let authorizationURL = try OIDCRedirectAuth.buildAuthorizationURL(
                provider: provider,
                redirectURI: providerRedirectURI,
                state: state,
                challenge: response.challenge,
                loginHint: loginHintForProvider(
                    provider,
                    loginHint: loginHint ?? previousSessionEmail
                ),
                authMode: authMode,
                authorizeParams: provider.authorizeParams.merging(authorizeParams) { _, new in new }
            )
            try requireCurrentSessionRevision(authRevision)

            return StartOIDCRedirectAuthResult(authorizationURL: authorizationURL)
        } catch {
            if let pendingAuth {
                clearPendingOIDCRedirectAuthBestEffort(pendingAuth)
            }
            if !isLink {
                _ = try? clearSession(
                    clearOidcRedirectAuth: false,
                    requiredSessionRevision: authRevision
                )
            }
            throw error
        }
    }

    /// Safely handles an incoming OIDC authorization-code redirect callback.
    ///
    /// This method is idempotent and safe to call for every incoming app link. Unrelated links
    /// return `.notOIDCRedirectCallback`, callbacks with no pending or already consumed flow return
    /// `.noPendingAuth`, and successful auth returns `.completed`. Lost flow ownership throws a
    /// normalized error, and a sign-in the user cancelled at the provider throws `signInCancelled`.
    public func handleOIDCRedirectCallback(
        _ callbackURL: String?,
        walletSelection: WalletSelectionBehavior? = nil,
        sessionLifetimeSeconds: UInt32? = nil
    ) async throws -> OIDCRedirectAuthResult {
        try await runOMSWalletOperation(.walletHandleOIDCRedirectCallback) {
            guard let callbackURL = callbackURL?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !callbackURL.isEmpty else {
                return .notOIDCRedirectCallback
            }

            let callback = OIDCRedirectAuth.parseCallbackURL(callbackURL)
            guard callback.hasOidcResponse else {
                return .notOIDCRedirectCallback
            }

            let pending: PendingOIDCRedirectAuth
            do {
                guard let loaded = try loadPendingOIDCRedirectAuth() else {
                    return .noPendingAuth
                }
                pending = loaded
            } catch {
                throw OMSWalletError.storageError(
                    message: "OIDC redirect auth state restore failed.",
                    operation: .walletHandleOIDCRedirectCallback,
                    underlyingError: error
                )
            }

            guard OIDCRedirectAuth.matchesRedirectURI(
                callbackURL: callbackURL,
                redirectURI: pending.redirectUri
            ) else {
                return .notOIDCRedirectCallback
            }

            guard let state = callback.state,
                  (try? OIDCRedirectAuth.validateState(state, pending: pending)) != nil else {
                return .notOIDCRedirectCallback
            }
            // A link redirect is finished by `handleOIDCRedirectLinkCallback(_:)`.
            guard pending.linkWalletIds == nil else {
                return .notOIDCRedirectCallback
            }
            let consumed: Bool
            do {
                consumed = try consumeOIDCRedirectAuth(pending)
            } catch {
                throw OMSWalletError.storageError(
                    message: "OIDC redirect auth state consumption failed.",
                    operation: .walletHandleOIDCRedirectCallback,
                    underlyingError: error
                )
            }
            guard consumed else {
                return .noPendingAuth
            }
            let callbackSessionRevision = sessionRevisionSnapshot()

            let result: CompleteAuthResult
            do {
                if let error = callback.error {
                    throw oidcProviderError(error, description: callback.errorDescription)
                }
                guard let code = callback.code else {
                    throw OIDCRedirectAuthError.missingCode
                }

                try restorePendingOIDCRedirectAuth(
                    pending,
                    requiredSessionRevision: callbackSessionRevision
                )
                let resolvedWalletSelection = walletSelection ?? pending.walletSelection ?? .automatic
                let resolvedSessionLifetimeSeconds = try requireWaasSessionLifetimeSeconds(
                    sessionLifetimeSeconds ?? pending.sessionLifetimeSeconds ?? WalletClient.defaultSessionLifetimeSeconds
                )
                let (response, expiryBounds) = try await sendCompleteAuth(
                    CompleteAuthRequest(
                        identityType: pending.waasIdentityType,
                        authMode: pending.authMode.waasAuthMode,
                        verifier: pending.verifier,
                        answer: code,
                        lifetime: resolvedSessionLifetimeSeconds
                    )
                )
                result = try await completeWalletAuth(
                    response,
                    expiryBounds: expiryBounds,
                    walletType: pending.walletType,
                    walletSelection: resolvedWalletSelection,
                    sessionAuth: oidcRedirectSessionAuth(
                        pending: pending,
                        response: response
                    ),
                    signerCredentialId: pending.signerCredentialId,
                    requiredSessionRevision: callbackSessionRevision,
                    oidcRedirectAuthOwnership: pending
                )
            } catch let error as CancellationError {
                try? withOIDCRedirectAuthOwnership(pending) {
                    _ = try clearSession(
                        clearOidcRedirectAuth: false,
                        requiredSessionRevision: callbackSessionRevision
                    )
                }
                clearPendingOIDCRedirectAuthBestEffort(pending)
                throw error
            } catch {
                let failure = toOMSWalletError(error, operation: .walletHandleOIDCRedirectCallback)
                try? withOIDCRedirectAuthOwnership(pending) {
                    _ = try clearSession(
                        clearOidcRedirectAuth: false,
                        requiredSessionRevision: callbackSessionRevision
                    )
                }
                clearPendingOIDCRedirectAuthBestEffort(pending)
                throw failure
            }

            clearPendingOIDCRedirectAuthBestEffort(pending)
            return .completed(result)
        }
    }

    private func restorePendingOIDCRedirectAuth(
        _ pending: PendingOIDCRedirectAuth,
        requiredSessionRevision: UInt64
    ) throws {
        try withOIDCRedirectAuthOwnership(pending) {
            try withSessionLock {
                try requireCurrentSessionRevisionLocked(requiredSessionRevision)
                try requireActiveCredential()
                let signerCredentialId = try credentialSession.signer.credentialId()
                guard signerCredentialId.lowercased() == pending.signerCredentialId.lowercased(),
                      pending.signerKeyType == credentialSession.signer.alg else {
                    throw OIDCRedirectAuthError.signerMismatch
                }

                verifier = pending.verifier
                challenge = pending.challenge
            }
        }
    }

    private func loginHintForProvider(
        _ provider: ResolvedOIDCProviderConfiguration,
        loginHint: String?
    ) -> String? {
        provider.issuer == "https://accounts.google.com" ? loginHint : nil
    }

    func derivedRelayRedirectURI(for relayProvider: String) -> String {
        return "\(environment.walletApiUrl.trimmingCharacters(in: CharacterSet(charactersIn: "/")))/auth/waas/callback/\(relayProvider)"
    }

    func oidcIdTokenSessionAuth(
        issuer: String,
        provider: String?,
        providerLabel: String?,
        response: CompleteAuthResponse
    ) -> OMSWalletSessionAuth {
        let resolvedIssuer = nonEmpty(response.identity.iss) ?? issuer
        return .oidc(
            OMSWalletOidcSessionAuth(
                flow: .idToken,
                issuer: resolvedIssuer,
                provider: provider ?? builtInOidcProvider(for: resolvedIssuer),
                providerLabel: providerLabel ?? builtInOidcProviderLabel(for: resolvedIssuer),
                email: response.email
            )
        )
    }

    func oidcRedirectSessionAuth(
        pending: PendingOIDCRedirectAuth,
        response: CompleteAuthResponse
    ) -> OMSWalletSessionAuth {
        let resolvedIssuer = nonEmpty(response.identity.iss) ?? pending.issuer
        if pending.identityType == .oauth2 {
            return .oauth2(
                OMSWalletOAuth2SessionAuth(
                    issuer: resolvedIssuer,
                    provider: pending.provider ?? builtInOidcProvider(for: resolvedIssuer),
                    providerLabel: pending.providerLabel ?? builtInOidcProviderLabel(for: resolvedIssuer),
                    email: response.email
                )
            )
        }
        return .oidc(
            OMSWalletOidcSessionAuth(
                flow: .redirect,
                issuer: resolvedIssuer,
                provider: pending.provider ?? builtInOidcProvider(for: resolvedIssuer),
                providerLabel: pending.providerLabel ?? builtInOidcProviderLabel(for: resolvedIssuer),
                email: response.email
            )
        )
    }

    private func builtInOidcProvider(for issuer: String) -> String? {
        switch issuer {
        case "https://accounts.google.com":
            return "google"
        case "https://appleid.apple.com":
            return "apple"
        case CustomOIDCProviderConfiguration.xIssuer:
            return "x"
        default:
            return nil
        }
    }

    private func builtInOidcProviderLabel(for issuer: String) -> String? {
        switch issuer {
        case "https://accounts.google.com":
            return "Google"
        case "https://appleid.apple.com":
            return "Apple"
        case CustomOIDCProviderConfiguration.xIssuer:
            return "X"
        default:
            return nil
        }
    }

    private func nonEmpty(_ value: String?) -> String? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else {
            return nil
        }
        return value
    }

    func confirmEmailSignIn(
        code: String,
        sessionLifetimeSeconds: UInt32
    ) async throws -> (CompleteAuthResponse, SessionExpiryBounds?) {
        guard !verifier.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !challenge.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw OMSWalletError.noEmailSignInInProgress()
        }

        let answer = RequestUtils.hashEmailAuthAnswer(challenge: challenge, code: code)

        let params = CompleteAuthRequest(
            identityType: IdentityType.email,
            authMode: AuthMode.otp,
            verifier: verifier,
            answer: answer,
            lifetime: sessionLifetimeSeconds
        )

        return try await sendCompleteAuth(params)
    }

    private func confirmOidcIdTokenSignIn(
        idToken: String,
        verifier: String,
        sessionLifetimeSeconds: UInt32
    ) async throws -> (CompleteAuthResponse, SessionExpiryBounds?) {
        let params = CompleteAuthRequest(
            identityType: IdentityType.oidc,
            authMode: AuthMode.idToken,
            verifier: verifier,
            answer: idToken,
            lifetime: sessionLifetimeSeconds
        )

        return try await sendCompleteAuth(params)
    }

    /// Sends `CompleteAuth` and derives the session's expiry bounds from the exchange (`nil` when
    /// the response's expiry is unreadable or not after the send).
    func sendCompleteAuth(
        _ request: CompleteAuthRequest
    ) async throws -> (CompleteAuthResponse, SessionExpiryBounds?) {
        // Taken before the request waits for in-flight signed requests, so it is never later than
        // the send.
        let sentAt = currentDate()
        let response = try await authClient.completeAuth(request)
        let expiryBounds = request.lifetime.flatMap {
            SessionExpiryBounds(
                signInSentAt: sentAt,
                expiresAt: response.credential.expiresAt,
                requestedLifetimeSeconds: $0
            )
        }
        return (response, expiryBounds)
    }

    private func completeWalletAuth(
        _ response: CompleteAuthResponse,
        expiryBounds: SessionExpiryBounds?,
        walletType: WalletType,
        walletSelection: WalletSelectionBehavior,
        sessionAuth: OMSWalletSessionAuth,
        signerCredentialId: String?,
        requiredSessionRevision: UInt64,
        oidcRedirectAuthOwnership: PendingOIDCRedirectAuth? = nil
    ) async throws -> CompleteAuthResult {
        guard OMSWalletSession.parseDate(response.credential.expiresAt) != nil else {
            // The redirect callback's caller clears its own session on failure.
            if oidcRedirectAuthOwnership == nil {
                clearSessionIfStillCurrent(requiredSessionRevision)
            }
            throw OMSWalletError(code: .invalidResponse, message: "Auth response has an invalid credential expiresAt")
        }
        let sessionMetadata = SessionMetadata(
            expiresAt: response.credential.expiresAt,
            auth: sessionAuth,
            expiryBounds: expiryBounds
        )
        try withOptionalOIDCRedirectAuthOwnership(oidcRedirectAuthOwnership) {
            try requireCurrentSessionRevision(requiredSessionRevision)
            activePendingWalletSelection = nil
            try withSessionLock {
                try requireCurrentSessionRevisionLocked(requiredSessionRevision)
                // The answer used up the attempt.
                self.verifier = ""
                self.challenge = ""
                self.pendingEmailAuth = nil
                try self.adoptSessionSignerLocked(signerCredentialId)
                self.sessionExpiresAt = sessionMetadata.expiresAt
                self.sessionAuth = sessionMetadata.auth
                self._sessionExpiryBounds = sessionMetadata.expiryBounds
                // Sign-in counts as a credential read, for the 6-hour background refresh.
                self._lastCredentialRefreshAt = self.currentDate()
            }
        }

        let (wallets, claimableWallets) = try await signOutOnFailure(
            unlessOwnedBy: oidcRedirectAuthOwnership,
            requiredSessionRevision: requiredSessionRevision
        ) {
            (
                try await walletsFromAuthResponse(response),
                try claimableWalletsFromAuthResponse(response)
            )
        }
        try withOptionalOIDCRedirectAuthOwnership(oidcRedirectAuthOwnership) {
            try requireCurrentSessionRevision(requiredSessionRevision)
        }

        let candidateWallets = wallets.filter { $0.type == walletType }
        let candidateClaimableWallets = claimableWallets.filter { $0.type == walletType }
        guard walletSelection == .automatic else {
            let pendingSelectionSession = try withOptionalOIDCRedirectAuthOwnership(
                oidcRedirectAuthOwnership
            ) {
                try beginPendingWalletSelection(
                    walletType: walletType,
                    sessionMetadata: sessionMetadata,
                    signerCredentialId: signerCredentialId
                )
            }
            return .walletSelection(
                pendingWalletSelection(
                    walletType: walletType,
                    wallets: candidateWallets,
                    claimableWallets: candidateClaimableWallets,
                    credential: response.credential.walletCredential,
                    selectionSession: pendingSelectionSession
                )
            )
        }

        // Owned wallets win; otherwise claim a wallet preallocated for this user, else create one.
        let claimedWalletId = candidateWallets.isEmpty ? candidateClaimableWallets.first?.id : nil
        let activated = try await signOutOnFailure(
            unlessOwnedBy: oidcRedirectAuthOwnership,
            requiredSessionRevision: requiredSessionRevision
        ) {
            if let selectedWallet = candidateWallets.first {
                return try await useWallet(
                    walletId: selectedWallet.id,
                    sessionMetadata: sessionMetadata,
                    requiredSessionRevision: requiredSessionRevision,
                    oidcRedirectAuthOwnership: oidcRedirectAuthOwnership
                )
            }
            if let claimedWalletId {
                return try await claimWallet(
                    walletId: claimedWalletId,
                    sessionMetadata: sessionMetadata,
                    requiredSessionRevision: requiredSessionRevision,
                    oidcRedirectAuthOwnership: oidcRedirectAuthOwnership
                )
            }
            return try await createWallet(
                walletType: walletType,
                sessionMetadata: sessionMetadata,
                requiredSessionRevision: requiredSessionRevision,
                oidcRedirectAuthOwnership: oidcRedirectAuthOwnership
            )
        }

        return .walletSelected(
            wallet: activated.wallet,
            wallets: candidateWallets.isEmpty ? wallets + [activated.wallet] : wallets,
            claimableWallets: claimableWallets.filter { $0.id != claimedWalletId },
            credential: response.credential.walletCredential
        )
    }

    private func withOptionalOIDCRedirectAuthOwnership<T>(
        _ pending: PendingOIDCRedirectAuth?,
        _ body: () throws -> T
    ) throws -> T {
        if let pending {
            return try withOIDCRedirectAuthOwnership(pending, body)
        }
        return try body()
    }

    private func pendingWalletSelection(
        walletType: WalletType,
        wallets: [Wallet],
        claimableWallets: [Wallet],
        credential: WalletCredential,
        selectionSession: PendingWalletSelectionSession
    ) -> PendingWalletSelection {
        PendingWalletSelection(
            walletType: walletType,
            wallets: wallets,
            claimableWallets: claimableWallets,
            credential: credential,
            selectWalletAction: { walletId in
                try self.requireActivePendingWalletSelection(selectionSession)
                let selectionRevision = self.sessionRevisionSnapshot()
                return try await self.useWallet(
                    walletId: walletId,
                    sessionMetadata: selectionSession.metadata,
                    requiredSessionRevision: selectionRevision
                )
            },
            createAndSelectWalletAction: { reference in
                try self.requireActivePendingWalletSelection(selectionSession)
                let selectionRevision = self.sessionRevisionSnapshot()
                return try await self.createWallet(
                    walletType: walletType,
                    reference: reference,
                    sessionMetadata: selectionSession.metadata,
                    requiredSessionRevision: selectionRevision
                )
            },
            claimAndSelectWalletAction: { walletId in
                try self.requireActivePendingWalletSelection(selectionSession)
                let selectionRevision = self.sessionRevisionSnapshot()
                return try await self.claimWallet(
                    walletId: walletId,
                    sessionMetadata: selectionSession.metadata,
                    requiredSessionRevision: selectionRevision
                )
            }
        )
    }

    private func beginPendingWalletSelection(
        walletType: WalletType,
        sessionMetadata: SessionMetadata,
        signerCredentialId: String?
    ) throws -> PendingWalletSelectionSession {
        guard let signerCredentialId else {
            throw OMSWalletError.sessionMissing()
        }
        let selectionSession = PendingWalletSelectionSession(
            id: UUID(),
            signerCredentialId: signerCredentialId,
            signerKeyType: credentialSession.signer.alg,
            walletType: walletType,
            metadata: sessionMetadata
        )
        activePendingWalletSelection = selectionSession
        return selectionSession
    }

    func requireActivePendingWalletSelection(
        _ selectionSession: PendingWalletSelectionSession
    ) throws {
        guard activePendingWalletSelection?.id == selectionSession.id else {
            throw OMSWalletError.walletSelectionStale()
        }
        if let selectionSessionState = WalletSessionSnapshot(
            wallet: nil,
            expiresAt: selectionSession.metadata.expiresAt,
            auth: selectionSession.metadata.auth
        ) {
            guard !isSessionExpired(selectionSessionState) else {
                expireSession(selectionSessionState)
                throw OMSWalletError.sessionExpired()
            }
        }
        try requireActiveCredential()
        let signerCredentialId = try credentialSession.signer.credentialId()
        guard signerCredentialId.lowercased() == selectionSession.signerCredentialId.lowercased(),
              credentialSession.signer.alg == selectionSession.signerKeyType else {
            throw OMSWalletError.walletSelectionStale()
        }
    }

    /// Signs out when `operation` fails, except during an OIDC redirect callback (`ownership`
    /// non-`nil`), whose caller clears the session itself.
    private func signOutOnFailure<T>(
        unlessOwnedBy ownership: PendingOIDCRedirectAuth?,
        requiredSessionRevision: UInt64,
        _ operation: () async throws -> T
    ) async throws -> T {
        guard ownership == nil else {
            return try await operation()
        }
        do {
            return try await operation()
        } catch let error as CancellationError {
            throw error
        } catch {
            clearSessionIfStillCurrent(requiredSessionRevision)
            throw error
        }
    }

    /// Clears the session after a failed auth attempt, unless a newer sign-in or sign-out has
    /// already replaced the session this attempt started from.
    func clearSessionIfStillCurrent(_ requiredSessionRevision: UInt64) {
        _ = try? clearSession(clearOidcRedirectAuth: true, requiredSessionRevision: requiredSessionRevision)
    }

    /// Activates an existing wallet by its wallet ID and persists the wallet and signer metadata to
    /// the keychain.
    @discardableResult
    public func useWallet(walletId: String) async throws -> WalletActivationResult {
        try await runSessionOperation(.walletUseWallet) {
            try await requireWalletSelectionOrActiveSession()
            try requireActiveCredential()
            let activationRevision = sessionRevisionSnapshot()
            return try await useWallet(
                walletId: walletId,
                sessionMetadata: try currentSessionMetadata(),
                requiredSessionRevision: activationRevision
            )
        }
    }

    /// Claims a wallet preallocated for the signed-in user and activates it, persisting the wallet
    /// and signer metadata to the keychain.
    ///
    /// Claimable wallets are listed in `CompleteAuthResult.claimableWallets` and
    /// `PendingWalletSelection.claimableWallets`. Call this after sign-in returns
    /// `.walletSelection` to complete the selection with a claimed wallet, or with an active
    /// session to switch to the claimed wallet. Automatic wallet selection already claims a wallet
    /// of the requested type when the user owns none. The wallet service answers a wallet that is
    /// not claimable by the caller (not allocated to their verified email, or already claimed) with
    /// `AccountNotFound`, surfaced as `.requestFailed` with the upstream wallet service error.
    ///
    /// - Parameter walletId: The ID of a claimable wallet.
    @discardableResult
    public func claimWallet(walletId: String) async throws -> WalletActivationResult {
        try await runSessionOperation(.walletClaimWallet) {
            try await requireWalletSelectionOrActiveSession()
            try requireActiveCredential()
            let activationRevision = sessionRevisionSnapshot()
            return try await claimWallet(
                walletId: walletId,
                sessionMetadata: try currentSessionMetadata(),
                requiredSessionRevision: activationRevision
            )
        }
    }

    /// Creates a new wallet of the specified type for the authenticated user and persists
    /// the wallet and signer metadata to the keychain.
    ///
    /// Call this after `completeEmailAuth(code:walletSelection:walletType:)` returns
    /// `.walletSelection`, or when an authenticated session already exists.
    ///
    /// - Parameter walletType: The wallet type to create: `.ethereum` (default), `.solana`, or `.tron`.
    @discardableResult
    public func createWallet(
        walletType: WalletType = WalletType.ethereum,
        reference: String? = nil
    ) async throws -> WalletActivationResult {
        try await runSessionOperation(.walletCreateWallet) {
            try await requireWalletSelectionOrActiveSession()
            try requireActiveCredential()
            let activationRevision = sessionRevisionSnapshot()
            return try await createWallet(
                walletType: walletType,
                reference: reference,
                sessionMetadata: try currentSessionMetadata(),
                requiredSessionRevision: activationRevision
            )
        }
    }

    /// Lists all wallets available to the authenticated credential.
    public func listWallets() async throws -> [Wallet] {
        try await runSessionOperation(.walletListWallets) {
            try await requireWalletSelectionOrActiveSession()
            try requireActiveCredential()
            return try await listWallets(startingAt: nil)
        }
    }

    func createWallet(
        walletType: WalletType,
        reference: String? = nil,
        sessionMetadata: SessionMetadata,
        requiredSessionRevision: UInt64,
        oidcRedirectAuthOwnership: PendingOIDCRedirectAuth? = nil
    ) async throws -> WalletActivationResult {
        let params = CreateWalletRequest(
            networkFamily: walletType.waasNetworkFamily,
            reference: reference
        )

        let response: CreateWalletResponse
        do {
            response = try await signedClient.createWallet(params)
        } catch {
            throw WalletOutcomeUnconfirmedError.wrapping(error, action: "created")
        }
        let wallet = try response.wallet.sdkValue
        try createSequenceWallet(
            wallet: wallet,
            sessionMetadata: sessionMetadata,
            requiredSessionRevision: requiredSessionRevision,
            oidcRedirectAuthOwnership: oidcRedirectAuthOwnership
        )

        return WalletActivationResult(wallet: wallet)
    }

    /// Loads an existing wallet by ID for the authenticated user and persists
    /// its address and signer metadata to the keychain.
    ///
    /// Called internally by auth completion when the user already has
    /// a wallet on their account.
    ///
    /// - Parameter walletId: The ID of the wallet to load.
    func useWallet(
        walletId: String,
        sessionMetadata: SessionMetadata,
        requiredSessionRevision: UInt64,
        oidcRedirectAuthOwnership: PendingOIDCRedirectAuth? = nil
    ) async throws -> WalletActivationResult {
        let params = UseWalletRequest(
            walletId: walletId
        )

        let response = try await signedClient.useWallet(params)
        let wallet = try response.wallet.sdkValue
        try createSequenceWallet(
            wallet: wallet,
            sessionMetadata: sessionMetadata,
            requiredSessionRevision: requiredSessionRevision,
            oidcRedirectAuthOwnership: oidcRedirectAuthOwnership
        )

        return WalletActivationResult(wallet: wallet)
    }

    /// Claims a preallocated wallet and activates it the same way `createWallet` activates a
    /// created wallet. WaaS grants the caller's credential access to the claimed wallet.
    private func claimWallet(
        walletId: String,
        sessionMetadata: SessionMetadata,
        requiredSessionRevision: UInt64,
        oidcRedirectAuthOwnership: PendingOIDCRedirectAuth? = nil
    ) async throws -> WalletActivationResult {
        let response: ClaimWalletResponse
        do {
            response = try await signedClient.claimWallet(ClaimWalletRequest(walletId: walletId))
        } catch {
            throw WalletOutcomeUnconfirmedError.wrapping(error, action: "claimed")
        }
        let wallet = try response.wallet.sdkValue
        try createSequenceWallet(
            wallet: wallet,
            sessionMetadata: sessionMetadata,
            requiredSessionRevision: requiredSessionRevision,
            oidcRedirectAuthOwnership: oidcRedirectAuthOwnership
        )

        return WalletActivationResult(wallet: wallet)
    }

    private func claimableWalletsFromAuthResponse(_ response: CompleteAuthResponse) throws -> [Wallet] {
        try (response.claimable ?? []).map { try $0.sdkValue }
    }

    func walletsFromAuthResponse(_ response: CompleteAuthResponse) async throws -> [Wallet] {
        var wallets = try response.wallets.map { try $0.sdkValue }
        if let cursor = nonEmptyCursor(response.page?.cursor) {
            wallets += try await listWallets(startingAt: cursor)
        }
        return wallets
    }

    func listWallets(startingAt initialCursor: String?) async throws -> [Wallet] {
        var wallets: [Wallet] = []
        var cursor = initialCursor

        repeat {
            let response = try await signedClient.listWallets(
                ListWalletsRequest(
                    page: cursor.map { Page(cursor: $0).waasValue }
                )
            )
            wallets += try response.wallets.map { try $0.sdkValue }
            cursor = nonEmptyCursor(response.page?.cursor)
        } while cursor != nil

        return wallets
    }

    func nonEmptyCursor(_ cursor: String?) -> String? {
        guard let cursor = cursor?.trimmingCharacters(in: .whitespacesAndNewlines), !cursor.isEmpty else {
            return nil
        }
        return cursor
    }

}

@available(macOS 12.0, iOS 15.0, *)
private func requireWaasSessionLifetimeSeconds(_ sessionLifetimeSeconds: UInt32) throws -> UInt32 {
    let maxSessionLifetimeSeconds = WalletClient.maxSessionLifetimeSeconds
    guard sessionLifetimeSeconds >= 1 && sessionLifetimeSeconds <= maxSessionLifetimeSeconds else {
        throw OMSWalletError(
            code: .validationError,
            message: "sessionLifetimeSeconds must be an integer between 1 and \(maxSessionLifetimeSeconds)"
        )
    }
    return sessionLifetimeSeconds
}
