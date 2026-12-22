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

            var signerCredentialId: String?

            do {
                let params = CommitVerifierRequest(
                    identityType: IdentityType.email,
                    authMode: AuthMode.otp,
                    metadata: [String : String] (),
                    handle: email
                )

                let (response, committedWith) = try await commitSignInVerifier(
                    params, in: signIn, keyInUse: &signerCredentialId
                )
                try withSessionLock {
                    try requireCurrentSession(signIn)
                    signIn.phase = .signingIn(PendingEmailAuth(
                        verifier: response.verifier,
                        challenge: response.challenge,
                        email: email,
                        sessionLifetimeSeconds: validatedSessionLifetimeSeconds,
                        signerCredentialId: committedWith
                    ))
                }
            } catch {
                abandonSignIn(signIn, signedWith: signerCredentialId)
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
                let (commitment, _) = try await commitSignInVerifier(
                    idTokenCommitRequest(idToken, issuer: issuer, audience: audience, expiresAt: expiresAt),
                    in: signIn,
                    keyInUse: &signerCredentialId
                )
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

    func builtInOidcProvider(for issuer: String) -> (name: String?, label: String?) {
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

    func nonEmpty(_ value: String?) -> String? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else {
            return nil
        }
        return value
    }

    /// A sign-in's first request, which creates the signing key when there is none. Also returns the
    /// key the sign-in goes on with, which `keyInUse` names even when the request fails, so that a
    /// failed sign-in deletes only its own. A sign-in superseded meanwhile stops here.
    func commitSignInVerifier(
        _ request: CommitVerifierRequest,
        in session: SessionState,
        keyInUse: inout String?
    ) async throws -> (CommitVerifierResponse, signerCredentialId: String) {
        keyInUse = try withSessionLock {
            try requireCurrentSession(session)
            // A key that cannot be created is left for signing to report.
            return try? signer.credentialId()
        }
        let response = try await SignedRequestAttempt.$createsKey.withValue(true) {
            try await authClient.commitVerifier(request)
        }
        return try withSessionLock {
            try requireCurrentSession(session)
            let signerCredentialId = try keyInUse ?? signer.credentialId()
            keyInUse = signerCredentialId
            return (response, signerCredentialId)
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

    func completeWalletAuth(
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

    private func claimableWalletsFromAuthResponse(_ response: CompleteAuthResponse) throws -> [Wallet] {
        try (response.claimable ?? []).map { try $0.sdkValue }
    }
}

@available(macOS 12.0, iOS 15.0, *)
func requireWaasSessionLifetimeSeconds(_ sessionLifetimeSeconds: UInt32) throws -> UInt32 {
    let maxSessionLifetimeSeconds = WalletClient.maxSessionLifetimeSeconds
    guard sessionLifetimeSeconds >= 1 && sessionLifetimeSeconds <= maxSessionLifetimeSeconds else {
        throw OMSWalletError(
            code: .validationError,
            message: "sessionLifetimeSeconds must be an integer between 1 and \(maxSessionLifetimeSeconds)"
        )
    }
    return sessionLifetimeSeconds
}
