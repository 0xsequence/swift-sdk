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
            let signIn = try runOMSWalletOperation(.walletSignOut) { try beginSignIn() }

            do {
                let params = CommitVerifierRequest(
                    identityType: IdentityType.email,
                    authMode: AuthMode.otp,
                    metadata: [String : String] (),
                    handle: email
                )

                let (response, signerCredentialId) = try await commitSignInVerifier(params, in: signIn)
                try withSessionLock {
                    try requireCurrentSession(signIn)
                    signIn.phase = .signingIn(PendingEmailAuth(
                        verifier: response.verifier,
                        challenge: response.challenge,
                        email: email,
                        sessionLifetimeSeconds: validatedSessionLifetimeSeconds,
                        signerCredentialId: signerCredentialId
                    ))
                }
            } catch {
                abandonSignIn(signIn, signedWith: nil)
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
            let (signIn, pending) = withSessionLock { (current, current.pendingEmail) }
            guard let pending,
                  !pending.verifier.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !pending.challenge.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw OMSWalletError.noEmailSignInInProgress()
            }
            let response: CompleteAuthResponse
            let expiryBounds: SessionExpiryBounds?
            do {
                (response, expiryBounds) = try await sendCompleteAuth(
                    CompleteAuthRequest(
                        identityType: .email,
                        authMode: .otp,
                        verifier: pending.verifier,
                        answer: RequestUtils.hashEmailAuthAnswer(challenge: pending.challenge, code: code),
                        lifetime: pending.sessionLifetimeSeconds
                    )
                )
            } catch {
                // The answer may already be used when the response cannot be verified, so a retry
                // must restart sign-in. A wrong code keeps the attempt.
                if toOMSWalletError(error, operation: .walletCompleteEmailAuth).code == .attestationVerificationFailed {
                    abandonSignIn(signIn, signedWith: pending.signerCredentialId)
                }
                throw emailCodeError(error, operation: .walletCompleteEmailAuth, startCall: "startEmailAuth(email:)")
            }
            return try await completeWalletAuth(
                response,
                expiryBounds: expiryBounds,
                walletType: walletType,
                walletSelection: walletSelection,
                sessionAuth: .email(OMSWalletEmailSessionAuth(email: response.email ?? pending.email)),
                signerCredentialId: pending.signerCredentialId,
                requiredSession: signIn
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
            let signIn = try beginSignIn()
            var signerCredentialId: String?

            do {
                let expiresAt = try OidcIdToken.expiresAtEpochSeconds(idToken)
                let (commitment, committedWith) = try await commitSignInVerifier(
                    idTokenCommitRequest(idToken, issuer: issuer, audience: audience, expiresAt: expiresAt),
                    in: signIn
                )
                signerCredentialId = committedWith
                let (auth, expiryBounds) = try await sendCompleteAuth(
                    CompleteAuthRequest(
                        identityType: .oidc,
                        authMode: .idToken,
                        verifier: commitment.verifier,
                        answer: idToken,
                        lifetime: validatedSessionLifetimeSeconds
                    )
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
                    requiredSession: signIn
                )
            } catch let error as CancellationError {
                throw error
            } catch {
                abandonSignIn(signIn, signedWith: signerCredentialId)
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
                provider: provider ?? builtInOidcProvider(for: resolvedIssuer).name,
                providerLabel: providerLabel ?? builtInOidcProvider(for: resolvedIssuer).label,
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

    private func builtInOidcProvider(for issuer: String) -> (name: String?, label: String?) {
        switch issuer {
        case "https://accounts.google.com":
            return ("google", "Google")
        case "https://appleid.apple.com":
            return ("apple", "Apple")
        case CustomOIDCProviderConfiguration.xIssuer:
            return ("x", "X")
        default:
            return (nil, nil)
        }
    }

    private func nonEmpty(_ value: String?) -> String? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else {
            return nil
        }
        return value
    }

    /// A sign-in's first request, which creates the signing key when there is none. Also returns
    /// the key the sign-in goes on with; a sign-in superseded meanwhile stops here.
    func commitSignInVerifier(
        _ request: CommitVerifierRequest,
        in session: SessionState
    ) async throws -> (CommitVerifierResponse, signerCredentialId: String) {
        let response = try await SignedRequestAttempt.$createsKey.withValue(true) {
            try await authClient.commitVerifier(request)
        }
        return try withSessionLock {
            try requireCurrentSession(session)
            return (response, try signer.credentialId())
        }
    }

    /// The request that commits an ID token, to sign in with it or with `purpose` `.link` to link
    /// its identity.
    func idTokenCommitRequest(
        _ idToken: String,
        issuer: String,
        audience: String,
        expiresAt: Int64,
        purpose: WaasGenerated.AuthPurpose? = nil
    ) -> CommitVerifierRequest {
        CommitVerifierRequest(
            identityType: .oidc,
            authMode: .idToken,
            metadata: [
                "iss": issuer,
                "aud": audience,
                "exp": String(expiresAt)
            ],
            handle: OidcIdToken.handleHash(idToken),
            purpose: purpose
        )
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

    /// Records in `session` the authentication a sign-in's `CompleteAuth` answer established.
    func recordAuthentication(
        _ response: CompleteAuthResponse,
        expiryBounds: SessionExpiryBounds?,
        auth: OMSWalletSessionAuth,
        signedWith signerCredentialId: String?,
        in session: SessionState
    ) throws {
        guard OMSWalletSession.parseDate(response.credential.expiresAt) != nil else {
            abandonSignIn(session, signedWith: signerCredentialId)
            throw OMSWalletError(code: .invalidResponse, message: "Auth response has an invalid credential expiresAt")
        }
        try withSessionLock {
            try requireCurrentSession(session)
            // Sign-in counts as a credential read, for the 6-hour background refresh.
            try authenticateLocked(SignedIn(
                expiresAt: response.credential.expiresAt,
                auth: auth,
                expiryBounds: expiryBounds,
                signerCredentialId: signerCredentialId,
                lastReadAt: currentDate()
            ))
        }
    }

    private func completeWalletAuth(
        _ response: CompleteAuthResponse,
        expiryBounds: SessionExpiryBounds?,
        walletType: WalletType,
        walletSelection: WalletSelectionBehavior,
        sessionAuth: OMSWalletSessionAuth,
        signerCredentialId: String?,
        requiredSession: SessionState
    ) async throws -> CompleteAuthResult {
        try recordAuthentication(
            response,
            expiryBounds: expiryBounds,
            auth: sessionAuth,
            signedWith: signerCredentialId,
            in: requiredSession
        )

        let (wallets, claimableWallets) = try await abandonOnFailure(requiredSession, signedWith: signerCredentialId) {
            (
                try await walletsFromAuthResponse(response),
                try claimableWalletsFromAuthResponse(response)
            )
        }
        try requireCurrentSession(requiredSession)

        let candidateWallets = wallets.filter { $0.type == walletType }
        let candidateClaimableWallets = claimableWallets.filter { $0.type == walletType }
        guard walletSelection == .automatic else {
            let pendingSelectionSession = try beginPendingWalletSelection(
                walletType: walletType,
                signerCredentialId: signerCredentialId,
                requiredSession: requiredSession
            )
            return .walletSelection(
                pendingWalletSelection(
                    walletType: walletType,
                    wallets: candidateWallets,
                    claimableWallets: candidateClaimableWallets,
                    credential: response.credential.walletCredential,
                    selectionSession: pendingSelectionSession,
                    session: requiredSession
                )
            )
        }

        // Owned wallets win; otherwise claim a wallet preallocated for this user, else create one.
        let claimedWalletId = candidateWallets.isEmpty ? candidateClaimableWallets.first?.id : nil
        let activation: WalletActivation
        if let owned = candidateWallets.first {
            activation = .use(walletId: owned.id)
        } else if let claimedWalletId {
            activation = .claim(walletId: claimedWalletId)
        } else {
            activation = .create(walletType, reference: nil)
        }
        let activated = try await abandonOnFailure(requiredSession, signedWith: signerCredentialId) {
            try await activate(activation, in: requiredSession)
        }

        return .walletSelected(
            wallet: activated.wallet,
            wallets: candidateWallets.isEmpty ? wallets + [activated.wallet] : wallets,
            claimableWallets: claimableWallets.filter { $0.id != claimedWalletId },
            credential: response.credential.walletCredential
        )
    }


    private func pendingWalletSelection(
        walletType: WalletType,
        wallets: [Wallet],
        claimableWallets: [Wallet],
        credential: WalletCredential,
        selectionSession: PendingWalletSelectionSession,
        session: SessionState
    ) -> PendingWalletSelection {
        PendingWalletSelection(
            walletType: walletType,
            wallets: wallets,
            claimableWallets: claimableWallets,
            credential: credential,
            activate: { activation in
                try self.requireActivePendingWalletSelection(selectionSession)
                return try await self.activate(activation, in: session)
            }
        )
    }

    private func beginPendingWalletSelection(
        walletType: WalletType,
        signerCredentialId: String?,
        requiredSession: SessionState
    ) throws -> PendingWalletSelectionSession {
        guard let signerCredentialId else {
            throw OMSWalletError.sessionMissing()
        }
        let selectionSession = PendingWalletSelectionSession(
            id: UUID(),
            signerCredentialId: signerCredentialId,
            signerKeyType: signer.alg,
            walletType: walletType
        )
        try withSessionLock {
            try requireCurrentSession(requiredSession)
            guard let signedIn = requiredSession.signedIn else {
                throw OMSWalletError.sessionMissing()
            }
            requiredSession.phase = .choosingWallet(signedIn, selection: selectionSession)
        }
        return selectionSession
    }

    func requireActivePendingWalletSelection(
        _ selectionSession: PendingWalletSelectionSession
    ) throws {
        let signedIn = withSessionLock {
            current.pendingSelection?.id == selectionSession.id ? current.signedIn : nil
        }
        guard let signedIn else {
            throw OMSWalletError.walletSelectionStale()
        }
        if let selectionSessionState = WalletSessionSnapshot(
            wallet: nil,
            expiresAt: signedIn.expiresAt,
            auth: signedIn.auth
        ) {
            guard !isSessionExpired(selectionSessionState) else {
                expireSession(selectionSessionState)
                throw OMSWalletError.sessionExpired()
            }
        }
        try requireActiveCredential()
        let signerCredentialId = try signer.credentialId()
        guard signerCredentialId.lowercased() == selectionSession.signerCredentialId.lowercased(),
              signer.alg == selectionSession.signerKeyType else {
            throw OMSWalletError.walletSelectionStale()
        }
    }

    /// Ends the sign-in when `operation` fails, except by being cancelled.
    private func abandonOnFailure<T>(
        _ session: SessionState,
        signedWith credentialId: String?,
        _ operation: () async throws -> T
    ) async throws -> T {
        do {
            return try await operation()
        } catch let error as CancellationError {
            throw error
        } catch {
            abandonSignIn(session, signedWith: credentialId)
            throw error
        }
    }

    /// Activates an existing wallet by its wallet ID and persists the wallet and signer metadata to
    /// the keychain.
    @discardableResult
    public func useWallet(walletId: String) async throws -> WalletActivationResult {
        try await runSessionOperation(.walletUseWallet) {
            try await activate(.use(walletId: walletId), in: try await sessionForActivation())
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
            try await activate(.claim(walletId: walletId), in: try await sessionForActivation())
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
            try await activate(.create(walletType, reference: reference), in: try await sessionForActivation())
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

    /// The authenticated session a wallet can be activated in, with its credential usable.
    private func sessionForActivation() async throws -> SessionState {
        try await requireWalletSelectionOrActiveSession()
        try requireActiveCredential()
        return try withSessionLock {
            guard current.signedIn != nil else {
                throw OMSWalletError.sessionMissing()
            }
            return current
        }
    }

    /// Asks WaaS for the wallet and makes it the active wallet of `session`. Creating or claiming
    /// without a confirmed answer is reported as such, so it is not blindly repeated.
    func activate(
        _ activation: WalletActivation,
        in session: SessionState
    ) async throws -> WalletActivationResult {
        let wallet: Wallet
        switch activation {
        case .use(let walletId):
            wallet = try await signedClient.useWallet(UseWalletRequest(walletId: walletId)).wallet.sdkValue
        case .create(let walletType, let reference):
            let response: CreateWalletResponse
            do {
                response = try await signedClient.createWallet(
                    CreateWalletRequest(networkFamily: walletType.waasNetworkFamily, reference: reference)
                )
            } catch {
                throw WalletOutcomeUnconfirmedError.wrapping(error, action: "created")
            }
            wallet = try response.wallet.sdkValue
        case .claim(let walletId):
            let response: ClaimWalletResponse
            do {
                response = try await signedClient.claimWallet(ClaimWalletRequest(walletId: walletId))
            } catch {
                throw WalletOutcomeUnconfirmedError.wrapping(error, action: "claimed")
            }
            wallet = try response.wallet.sdkValue
        }
        try commitWallet(wallet, to: session)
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
