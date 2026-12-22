import Foundation

@available(macOS 12.0, iOS 15.0, *)
extension WalletClient {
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
            return try await startRedirect(
                provider,
                walletType: walletType,
                walletSelection: walletSelection,
                sessionLifetimeSeconds: sessionLifetimeSeconds,
                loginHint: loginHint,
                authorizeParams: authorizeParams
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
            return try await startRedirect(
                relayConfiguration(provider),
                returnURI: omsRelayReturnURI,
                walletType: walletType,
                walletSelection: walletSelection,
                sessionLifetimeSeconds: sessionLifetimeSeconds,
                loginHint: loginHint
            )
        }
    }

    /// Starts a redirect sign-in, or with `linkWalletIds` a redirect that links the provider
    /// account to those wallets, keeping the session. With `returnURI` the provider redirects to
    /// the OMS relay, which returns to the app there.
    func startRedirect(
        _ provider: CustomOIDCProviderConfiguration,
        returnURI: String? = nil,
        walletType: WalletType,
        walletSelection: WalletSelectionBehavior? = nil,
        sessionLifetimeSeconds: UInt32? = nil,
        loginHint: String?,
        authorizeParams: [String: String] = [:],
        linkWalletIds: [String]? = nil
    ) async throws -> StartOIDCRedirectAuthResult {
        let providerRedirectURI = provider.providerRedirectURI
        let requestedSessionLifetimeSeconds = try sessionLifetimeSeconds.map(requireWaasSessionLifetimeSeconds)
        let isLink = linkWalletIds != nil
        let previousSessionEmail = isLink ? nil : reauthenticationSessionEmail()
        let signIn = try isLink ? withSessionLock { current } : beginSignIn()
        var pendingAuth: PendingOIDCRedirectAuth?
        var startedWith: String?

        do {
            let signerCredentialId = try signer.credentialId()
            startedWith = signerCredentialId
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
                redirectUri: returnURI
            )

            var pending = PendingOIDCRedirectAuth(
                verifier: response.verifier,
                challenge: response.challenge,
                nonce: nonce,
                authMode: authMode,
                redirectUri: returnURI ?? providerRedirectURI,
                issuer: provider.issuer,
                provider: provider.provider ?? builtInOidcProvider(for: provider.issuer).name,
                providerLabel: provider.providerLabel ?? builtInOidcProvider(for: provider.issuer).label,
                authorizationScope: self.projectId,
                walletType: walletType,
                walletSelection: walletSelection,
                sessionLifetimeSeconds: requestedSessionLifetimeSeconds,
                signerCredentialId: signerCredentialId,
                signerKeyType: signer.alg
            )
            pending.identityType = provider.providerType == .oauth2 ? .oauth2 : nil
            pending.linkWalletIds = linkWalletIds
            pendingAuth = pending
            do {
                try saveNewPendingOIDCRedirectAuth(
                    pending,
                    requiredSession: signIn
                )
            } catch let error as OMSWalletError {
                throw error
            } catch {
                throw OMSWalletError.storageError(
                    message: "OIDC redirect auth state persistence failed.",
                    underlyingError: error
                )
            }

            try requireCurrentSession(signIn)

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
            try requireCurrentSession(signIn)

            return StartOIDCRedirectAuthResult(authorizationURL: authorizationURL)
        } catch {
            if let pendingAuth {
                clearPendingOIDCRedirectAuthBestEffort(pendingAuth)
            }
            if !isLink {
                abandonSignIn(signIn, signedWith: startedWith)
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
            let pending: PendingOIDCRedirectAuth
            let callback: OIDCCallbackParams
            switch try matchRedirectCallback(callbackURL, operation: .walletHandleOIDCRedirectCallback) {
            case .unrelated:
                return .notOIDCRedirectCallback
            case .noPendingRedirect:
                return .noPendingAuth
            case .answers(let redirect, let params):
                // A link redirect is finished by `handleOIDCRedirectLinkCallback(_:)`.
                guard redirect.linkWalletIds == nil else {
                    return .notOIDCRedirectCallback
                }
                (pending, callback) = (redirect, params)
            }
            guard try takeRedirect(pending, operation: .walletHandleOIDCRedirectCallback) else {
                return .noPendingAuth
            }
            let callbackSession = withSessionLock { () -> SessionState in
                current.completingRedirect = pending
                return current
            }
            defer {
                // In this order: the record goes only once nothing checks the session against it.
                withSessionLock { callbackSession.completingRedirect = nil }
                clearPendingOIDCRedirectAuthBestEffort(pending)
            }

            let result: CompleteAuthResult
            do {
                let code = try authorizationCode(in: callback)
                try withSessionLock {
                    try requireCurrentSession(callbackSession)
                    try requireActiveCredential()
                    try requireRedirectSigner(pending)
                }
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
                    requiredSession: callbackSession
                )
            } catch {
                abandonSignIn(callbackSession, signedWith: pending.signerCredentialId)
                throw error
            }

            return .completed(result)
        }
    }

    /// What an incoming link is to the pending redirect.
    enum RedirectCallbackMatch {
        case unrelated
        case noPendingRedirect
        case answers(PendingOIDCRedirectAuth, OIDCCallbackParams)
    }

    func matchRedirectCallback(
        _ callbackURL: String?,
        operation: OMSWalletOperation
    ) throws -> RedirectCallbackMatch {
        guard let callbackURL = callbackURL?.trimmingCharacters(in: .whitespacesAndNewlines),
              !callbackURL.isEmpty else {
            return .unrelated
        }
        let callback = OIDCRedirectAuth.parseCallbackURL(callbackURL)
        guard callback.hasOidcResponse else {
            return .unrelated
        }
        let loaded: PendingOIDCRedirectAuth?
        do {
            loaded = try loadPendingOIDCRedirectAuth()
        } catch {
            throw OMSWalletError.storageError(
                message: "OIDC redirect auth state restore failed.",
                operation: operation,
                underlyingError: error
            )
        }
        guard let pending = loaded else {
            return .noPendingRedirect
        }
        guard OIDCRedirectAuth.matchesRedirectURI(callbackURL: callbackURL, redirectURI: pending.redirectUri),
              let state = callback.state,
              (try? OIDCRedirectAuth.validateState(state, pending: pending)) != nil else {
            return .unrelated
        }
        return .answers(pending, callback)
    }

    /// Takes the pending redirect, so that it completes only once; `false` when it already was.
    func takeRedirect(_ pending: PendingOIDCRedirectAuth, operation: OMSWalletOperation) throws -> Bool {
        do {
            return try consumeOIDCRedirectAuth(pending)
        } catch {
            throw OMSWalletError.storageError(
                message: "OIDC redirect auth state consumption failed.",
                operation: operation,
                underlyingError: error
            )
        }
    }

    /// The authorization code a callback carries, or the error the provider answered with.
    func authorizationCode(in callback: OIDCCallbackParams) throws -> String {
        if let error = callback.error {
            throw oidcProviderError(error, description: callback.errorDescription)
        }
        guard let code = callback.code else {
            throw OIDCRedirectAuthError.missingCode
        }
        return code
    }

    /// The redirect's verifier is bound to the key that committed it.
    func requireRedirectSigner(_ pending: PendingOIDCRedirectAuth) throws {
        let signerCredentialId = try signer.credentialId()
        guard signerCredentialId.lowercased() == pending.signerCredentialId.lowercased(),
              pending.signerKeyType == signer.alg else {
            throw OIDCRedirectAuthError.signerMismatch
        }
    }

    private func loginHintForProvider(
        _ provider: CustomOIDCProviderConfiguration,
        loginHint: String?
    ) -> String? {
        provider.issuer == "https://accounts.google.com" ? loginHint : nil
    }

    func relayConfiguration(_ provider: OMSRelayOIDCProvider) -> CustomOIDCProviderConfiguration {
        let api = environment.walletApiUrl.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return provider.configuration(providerRedirectURI: "\(api)/auth/waas/callback/\(provider.relayPathComponent)")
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
                    provider: pending.provider ?? builtInOidcProvider(for: resolvedIssuer).name,
                    providerLabel: pending.providerLabel ?? builtInOidcProvider(for: resolvedIssuer).label,
                    email: response.email
                )
            )
        }
        return .oidc(
            OMSWalletOidcSessionAuth(
                flow: .redirect,
                issuer: resolvedIssuer,
                provider: pending.provider ?? builtInOidcProvider(for: resolvedIssuer).name,
                providerLabel: pending.providerLabel ?? builtInOidcProvider(for: resolvedIssuer).label,
                email: response.email
            )
        )
    }

    func saveNewPendingOIDCRedirectAuth(
        _ pending: PendingOIDCRedirectAuth,
        requiredSession: SessionState
    ) throws {
        try withSessionLock {
            try requireCurrentSession(requiredSession)
            try oidcRedirectAuthStore.save(pending)
        }
    }

    func loadPendingOIDCRedirectAuth() throws -> PendingOIDCRedirectAuth? {
        try withSessionLock { try oidcRedirectAuthStore.load() }
    }

    func consumeOIDCRedirectAuth(_ pending: PendingOIDCRedirectAuth) throws -> Bool {
        try withSessionLock {
            let flowIdentifier = pending.flowIdentifier
            guard let current = try oidcRedirectAuthStore.load(),
                  current.flowIdentifier == flowIdentifier,
                  !current.isConsumed else {
                return false
            }
            try oidcRedirectAuthStore.save(current.markingConsumed())
            return true
        }
    }

    func clearPendingOIDCRedirectAuthBestEffort(_ pending: PendingOIDCRedirectAuth) {
        try? withSessionLock {
            guard let current = try oidcRedirectAuthStore.load(),
                  current.flowIdentifier == pending.flowIdentifier else {
                return
            }
            try oidcRedirectAuthStore.clear()
        }
    }
}
