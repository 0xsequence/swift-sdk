import Foundation

/// What an import started from; it must still hold when the imported wallet is activated.
private enum WalletImportStart {
    case activeWallet(id: String)
    case pendingSelection(PendingWalletSelectionSession)
}

@available(macOS 12.0, iOS 15.0, *)
extension WalletClient {
    /// Imports and activates an Ethereum, Solana, or Tron private key.
    ///
    /// The plaintext key is sealed locally to an attested wallet service enclave key; only the
    /// ciphertext leaves the device, through the attesting client.
    @discardableResult
    public func importWallet(
        privateKey: WalletImportPrivateKey,
        reference: String? = nil
    ) async throws -> WalletActivationResult {
        try await runSessionOperation(.walletImportWallet) {
            let (session, start) = try await walletImportStart(for: privateKey.walletType)
            try WalletImportValidation.validateReference(reference)
            var plaintext = try WalletImportValidation.plaintext(privateKey)
            defer { plaintext.resetBytes(in: plaintext.indices) }

            // Post-quantum X-Wing where CryptoKit has it (iOS 26, macOS 26); P-256 below. The suite
            // is chosen by the OS alone, never by a server answer, so nothing can downgrade it.
            let cipherSuite: WalletImportCipherSuite
            if #available(iOS 26.0, macOS 26.0, *) {
                cipherSuite = .mlkem768X25519Sha256Aes256Gcm
            } else {
                cipherSuite = .p256Sha256Aes256Gcm
            }
            let recipient = try await getWalletImportRecipientKeyUnchecked(cipherSuite: cipherSuite)
            guard let recipientPublicKey = Data(base64Encoded: recipient.publicKey) else {
                throw OMSWalletError(code: .validationError, message: "recipient publicKey must be canonical base64")
            }
            let sealed: (encapsulatedKey: Data, ciphertext: Data)
            if #available(iOS 26.0, macOS 26.0, *) {
                sealed = try XWingHPKE.seal(recipientPublicKey: recipientPublicKey, plaintext: plaintext)
            } else {
                sealed = try P256HPKE.seal(recipientPublicKey: recipientPublicKey, plaintext: plaintext)
            }
            let wallet = try await withGuestWalletTurn(in: session) {
                try await requestImportWallet(
                    walletType: privateKey.walletType,
                    keyMaterial: EncryptedWalletImportKeyMaterial(
                        keyId: recipient.keyId,
                        cipherSuite: recipient.cipherSuite,
                        encapsulatedKey: sealed.encapsulatedKey.base64EncodedString(),
                        ciphertext: sealed.ciphertext.base64EncodedString()
                    ),
                    reference: reference
                )
            }
            try await requireWalletImportStart(start, in: session)
            try commitWallet(wallet, to: session)
            return WalletActivationResult(wallet: wallet)
        }
    }

    /// Fetches an attested recipient key for advanced wallet-import encryption flows.
    public func getWalletImportRecipientKey(
        cipherSuite: WalletImportCipherSuite
    ) async throws -> WalletImportRecipientKey {
        try await runSessionOperation(.walletGetImportRecipientKey) {
            try await requireWalletSelectionOrActiveSession()
            try requireActiveCredential()
            let recipient = try await getWalletImportRecipientKeyUnchecked(cipherSuite: cipherSuite)
            try await requireWalletSelectionOrActiveSession()
            return recipient
        }
    }

    /// Imports and activates key material encrypted by the caller for an attested wallet service
    /// recipient key.
    @discardableResult
    public func importEncryptedWallet(
        walletType: WalletType,
        keyMaterial: EncryptedWalletImportKeyMaterial,
        reference: String? = nil
    ) async throws -> WalletActivationResult {
        try await runSessionOperation(.walletImportEncryptedWallet) {
            let (session, start) = try await walletImportStart(for: walletType)
            try WalletImportValidation.validateReference(reference)
            let wallet = try await withGuestWalletTurn(in: session) {
                try await requestImportWallet(
                    walletType: walletType,
                    keyMaterial: keyMaterial,
                    reference: reference
                )
            }
            try await requireWalletImportStart(start, in: session)
            try commitWallet(wallet, to: session)
            return WalletActivationResult(wallet: wallet)
        }
    }

    private func getWalletImportRecipientKeyUnchecked(
        cipherSuite: WalletImportCipherSuite
    ) async throws -> WalletImportRecipientKey {
        let response = try await authClient.getRecipientKey(
            GetRecipientKeyRequest(purpose: .walletImport, suite: cipherSuite.waasValue)
        )
        guard !response.keyId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !response.publicKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw OMSWalletError(code: .invalidResponse, message: "Wallet import recipient-key response is incomplete")
        }
        return WalletImportRecipientKey(
            keyId: response.keyId,
            cipherSuite: cipherSuite,
            publicKey: try WalletImportValidation.canonicalBase64(response.publicKey, field: "recipient publicKey")
        )
    }

    private func requestImportWallet(
        walletType: WalletType,
        keyMaterial: EncryptedWalletImportKeyMaterial,
        reference: String?
    ) async throws -> Wallet {
        guard !keyMaterial.keyId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw OMSWalletError(code: .validationError, message: "keyMaterial.keyId is required")
        }
        let encapsulatedKey = try WalletImportValidation.canonicalBase64(
            keyMaterial.encapsulatedKey,
            field: "keyMaterial.encapsulatedKey"
        )
        let ciphertext = try WalletImportValidation.canonicalBase64(
            keyMaterial.ciphertext,
            field: "keyMaterial.ciphertext"
        )
        return try await reportingUnconfirmedOutcome(
            "WaaS may have imported the wallet. Call listWallets() before importing it again, "
                + "or sign in again if this happened during sign-in."
        ) {
            let response = try await authClient.importWallet(
                ImportWalletRequest(
                    networkFamily: walletType.waasNetworkFamily,
                    format: .privateKey,
                    keyMaterial: HPKEPayload(
                        keyId: keyMaterial.keyId,
                        suite: keyMaterial.cipherSuite.waasValue,
                        encapsulatedKey: Data(base64Encoded: encapsulatedKey)!,
                        ciphertext: Data(base64Encoded: ciphertext)!
                    ),
                    reference: reference
                )
            )
            let wallet = try response.wallet.sdkValue
            guard wallet.type == walletType else {
                throw OMSWalletError(code: .invalidResponse, message: "Imported wallet network family does not match the request")
            }
            return wallet
        }
    }

    private func walletImportStart(
        for walletType: WalletType
    ) async throws -> (SessionState, WalletImportStart) {
        if let pending = activePendingWalletSelection {
            try requireActivePendingWalletSelection(pending)
            guard pending.walletType == walletType else {
                throw OMSWalletError(
                    code: .validationError,
                    message: "Pending wallet selection requires a \(pending.walletType.wireValue) wallet"
                )
            }
            return (withSessionLock { current }, .pendingSelection(pending))
        }

        try await requireWalletSelectionOrActiveSession()
        try requireActiveCredential()
        let walletId = try await requireActiveWalletId()
        return (withSessionLock { current }, .activeWallet(id: walletId))
    }

    private func requireWalletImportStart(
        _ start: WalletImportStart,
        in session: SessionState
    ) async throws {
        try requireCurrentSession(session)
        switch start {
        case .activeWallet(let id):
            guard try await requireActiveWalletId() == id else {
                throw OMSWalletError(code: .sessionMissing, message: "Active wallet session changed")
            }
        case .pendingSelection(let selection):
            try requireActivePendingWalletSelection(selection)
        }
    }
}
