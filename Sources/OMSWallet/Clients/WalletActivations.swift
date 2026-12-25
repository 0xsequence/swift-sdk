import Foundation

@available(macOS 12.0, iOS 15.0, *)
extension WalletClient {
    /// Stores `wallet` with `session` and makes it the active wallet, ending a pending selection.
    func commitWallet(
        _ wallet: Wallet,
        to session: SessionState
    ) throws {
        guard StorableCredentials.isValidStoredWallet(wallet) else {
            throw OMSWalletError(
                code: .invalidResponse,
                message: "Wallet response has an unsupported wallet type or key origin"
            )
        }
        try withSessionLock {
            try requireCurrentSession(session)
            guard var signedIn = session.signedIn else {
                throw OMSWalletError.sessionMissing()
            }
            try persistSessionLocked(wallet: wallet, signedIn)
            // The credential `persist` just recorded with the wallet.
            signedIn.signerCredentialId = try? signer.credentialId()
            // Activating another wallet is not an expiry read: a restored session not read yet
            // stays unread, so the expiry timer keeps the restore-time bound.
            commitLocked(signedIn, wallet: wallet, as: .activation)
        }
    }

    func pendingWalletSelection(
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

    func beginPendingWalletSelection(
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
        let (state, signedIn) = withSessionLock {
            (current, current.pendingSelection?.id == selectionSession.id ? current.signedIn : nil)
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
                expireSession(state, reporting: selectionSessionState)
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
            let session = try await sessionForActivation()
            return try await withGuestWalletTurn(in: session) {
                try await activate(.claim(walletId: walletId), in: session)
            }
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
            let session = try await sessionForActivation()
            return try await withGuestWalletTurn(in: session) {
                try await activate(.create(walletType, reference: reference), in: session)
            }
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
            wallet = try await authClient.useWallet(UseWalletRequest(walletId: walletId)).wallet.sdkValue
        case .create(let walletType, let reference):
            wallet = try await reportingUnconfirmedOutcome(
                "WaaS may have created the wallet. Call listWallets() before creating another, "
                    + "or sign in again if this happened during sign-in."
            ) {
                try await authClient.createWallet(
                    CreateWalletRequest(networkFamily: walletType.waasNetworkFamily, reference: reference)
                ).wallet.sdkValue
            }
        case .claim(let walletId):
            wallet = try await reportingUnconfirmedOutcome(
                "WaaS may have claimed the wallet. Call listWallets() before claiming it again, "
                    + "or sign in again if this happened during sign-in."
            ) {
                try await authClient.claimWallet(ClaimWalletRequest(walletId: walletId)).wallet.sdkValue
            }
        }
        try commitWallet(wallet, to: session)
        return WalletActivationResult(wallet: wallet)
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
            let response = try await authClient.listWallets(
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
