import Foundation

/// The stored session and the two keys that can sign it. `lock` keeps each read of the record
/// together with what follows from it.
@available(macOS 12.0, iOS 15.0, *)
final class WalletCredentialSession: @unchecked Sendable {
    /// Which key signs the session. A guest has a key of its own that sign-in and sign-out leave
    /// alone: it is the guest's only way back to its wallet. Normal sign-ins use the main key.
    enum SignerSlot: String, Codable, Sendable {
        case main
        case guest
    }

    /// The guest's wallet ID per wallet type, kept until `deleteGuestAccount` or an upgrade.
    struct GuestRecord: Codable, Equatable {
        static let currentVersion = 1
        let version: Int
        let walletIds: [String: String]

        init(walletIds: [String: String]) {
            self.version = Self.currentVersion
            self.walletIds = walletIds
        }
    }

    private let keychain: any KeychainManaging
    private let credentialsStorageKey: String
    private let guestStorageKey: String
    private let mainSigner: any CredentialSigner
    private let guestSigner: any CredentialSigner
    private let lock = NSRecursiveLock()

    func signer(for slot: SignerSlot) -> any CredentialSigner {
        slot == .guest ? guestSigner : mainSigner
    }

    init(
        environment: OMSWalletEnvironment,
        projectId: String,
        keychain: any KeychainManaging = KeychainManager(),
        signerFactory: ((String, OMSWalletEnvironment, any KeychainManaging) -> any CredentialSigner)? = nil,
        guestSignerFactory: ((String, OMSWalletEnvironment, any KeychainManaging) -> any CredentialSigner)? = nil
    ) {
        self.keychain = keychain
        self.credentialsStorageKey = Constants.credentialsStorageKey(environment: environment, scope: projectId)
        self.guestStorageKey = Constants.guestStorageKey(environment: environment, scope: projectId)
        let makeSigner = signerFactory ?? Self.makeDefaultCredentialSigner
        let makeGuestSigner = guestSignerFactory ?? Self.makeDefaultGuestCredentialSigner
        self.mainSigner = makeSigner(projectId, environment, keychain)
        self.guestSigner = makeGuestSigner(projectId, environment, keychain)
    }

    /// What there is to restore.
    enum Load {
        /// No record, or one that cannot be used, which was discarded.
        case absent
        /// The keychain could not be read or written, for example while the device is locked. The
        /// record and keys are kept for a later attempt.
        case locked
        /// The session is over; its record stays as the sign-in hint.
        case ended(StorableCredentials)
        /// Its key is present.
        case usable(StorableCredentials)
    }

    /// The stored session record, or `nil` when there is none; one that cannot be decoded is
    /// discarded. Throws when the keychain cannot be read, for example while the device is locked,
    /// which says nothing about whether a record exists.
    func record() throws -> StorableCredentials? {
        try withLock {
            let json: String?
            do {
                json = try keychain.string(forKey: credentialsStorageKey)
            } catch {
                throw OMSWalletError.storageError(message: "Stored session read failed.")
            }
            guard let json else {
                return nil
            }
            guard let record = try? StorableCredentials.from(jsonString: json) else {
                discardRecordAndMainKey()
                return nil
            }
            return record
        }
    }

    /// Which sign-in the stored session is, or `nil` when there is none. Unlike `record()` it keeps
    /// what a restore would discard: that may be another sign-in's, and the main key with it.
    func storedOwner() throws -> RecordOwner? {
        try withLock {
            let json: String?
            do {
                json = try keychain.string(forKey: credentialsStorageKey)
            } catch {
                throw OMSWalletError.storageError(message: "Stored session read failed.")
            }
            return json.flatMap { try? RecordOwner.from(jsonString: $0) }
        }
    }

    /// Reads the stored session and settles what can be settled without WaaS, as of `now`.
    func load(now: Date) -> Load {
        withLock {
            do {
                try retireUnusableSignerKey(endedAt: now)
                guard let record = try record() else {
                    return .absent
                }
                guard let expiresAt = OMSWalletSession.parseDate(record.expiresAt) else {
                    discardRecordAndMainKey()
                    return .absent
                }
                // A passed expiry may have been extended on the server, so the restored session's
                // read decides, unless its lifetime cap has passed too. A guest's session is restored
                // even then: its key signs in again, and its record is its only way back.
                let isExpired = now >= expiresAt && !record.auth.isGuest
                if isExpired, record.expiryBounds?.hasPassed(at: now) == true {
                    return .ended(record)
                }
                let signer = signer(for: record.slot)
                guard try signer.hasCredential() else {
                    // Without its key, an expired session is one an earlier launch already ended.
                    guard !isExpired else {
                        return .ended(record)
                    }
                    _ = try? keychain.delete(forKey: credentialsStorageKey)
                    return .absent
                }
                guard try record.alg == signer.alg
                    && signer.credentialId().lowercased() == record.signerCredentialId.lowercased() else {
                    // The key is another sign-in's, so only the record goes.
                    try keychain.delete(forKey: credentialsStorageKey)
                    return .absent
                }
                return .usable(record)
            } catch {
                return .locked
            }
        }
    }

    /// On an iOS device session keys must be in the Secure Enclave; a software key saved before
    /// cannot be moved there. A stored session signed by one ends now and must sign in again: its
    /// record is kept as the sign-in hint with its expiry set to `endedAt`, so this and later
    /// launches replay it as expired, and the key is deleted. The record is rewritten first, so a
    /// failed delete never leaves an unexpired session without its key.
    private func retireUnusableSignerKey(endedAt: Date) throws {
        let unusable = Set(try mainSigner.unusableKeyCredentialIds().map { $0.lowercased() })
        guard !unusable.isEmpty else {
            return
        }
        if let record = try record(), record.slot == .main,
           unusable.contains(record.signerCredentialId.lowercased()) {
            let ended = record.expiring(at: ISO8601DateFormatter().string(from: endedAt))
            try keychain.set(ended.jsonString(), forKey: credentialsStorageKey)
        }
        try mainSigner.deleteUnusableKeys()
    }

    func persist(
        wallet: Wallet,
        expiresAt: String,
        auth: OMSWalletSessionAuth,
        expiryBounds: SessionExpiryBounds?,
        slot: SignerSlot
    ) throws {
        try withLock {
            let signer = signer(for: slot)
            let credentials = StorableCredentials(
                wallet: wallet,
                signerCredentialId: try signer.credentialId(),
                alg: signer.alg,
                expiresAt: expiresAt,
                auth: auth,
                expiryBounds: expiryBounds,
                signerSlot: slot
            )

            try keychain.set(credentials.jsonString(), forKey: credentialsStorageKey)
        }
    }

    /// Deletes the signer's key for a session that ended on its own, keeping the record as the
    /// sign-in hint. Only a key that is still `credentialId` is deleted: another process sharing the keychain may already hold a newer sign-in's key under
    /// the same tag. A guest's key is kept unless `clearGuestKey` (the guest was upgraded to a linked
    /// account, whose session it signed).
    func clearSignerKeepingCredentials(
        ifCredentialId credentialId: String?,
        slot: SignerSlot,
        clearGuestKey: Bool = false
    ) throws {
        try withLock {
            if let credentialId, slot == .main || clearGuestKey {
                try signer(for: slot).clear(ifCredentialId: credentialId)
            }
        }
    }

    /// Deletes what a failed sign-in left: the stored session and, unless it is a guest's, the key
    /// `credentialId` it went on with (`nil` when it never had one). A session another sign-in
    /// sharing the keychain stored since stays, as does a key that replaced it.
    func discardSignIn(signedWith credentialId: String?, slot: SignerSlot) throws {
        try withLock {
            if let stored = try storedOwner(),
               stored.signerCredentialId.lowercased() != credentialId?.lowercased() {
                return
            }
            if slot == .main, let credentialId {
                try mainSigner.clear(ifCredentialId: credentialId)
            }
            try keychain.delete(forKey: credentialsStorageKey)
        }
    }

    /// Deletes the main key and the stored session. The guest key is deleted only with
    /// `clearGuestKey`.
    func clear(clearGuestKey: Bool = false) throws {
        try withLock {
            try mainSigner.clear()
            if clearGuestKey {
                try guestSigner.clear()
            }
            try keychain.delete(forKey: credentialsStorageKey)
        }
    }

    /// Whether the stored session is an account's, signed by the guest key. Throws when the keychain
    /// cannot be read.
    func storedAccountUsesGuestKey() throws -> Bool {
        guard let record = try record() else {
            return false
        }
        return record.slot == .guest && !record.auth.isGuest
    }

    /// Deletes the guest key, for `deleteGuestAccount`.
    func clearGuestKey() throws {
        try withLock {
            try guestSigner.clear()
        }
    }

    /// The saved guest record, or `nil` when there is none or its content is not one. Throws when
    /// the keychain cannot be read.
    func loadGuestRecord() throws -> GuestRecord? {
        try withLock {
            let json: String?
            do {
                json = try keychain.string(forKey: guestStorageKey)
            } catch KeychainManager.KeychainError.unexpectedData {
                return nil
            }
            guard let json,
                  let record = try? WebRPCJSON.makeDecoder().decode(GuestRecord.self, from: Data(json.utf8)),
                  record.version == GuestRecord.currentVersion else {
                return nil
            }
            return record
        }
    }

    func saveGuestRecord(_ record: GuestRecord) throws {
        try withLock {
            let data = try WebRPCJSON.makeEncoder().encode(record)
            try keychain.set(String(decoding: data, as: UTF8.self), forKey: guestStorageKey)
        }
    }

    func deleteGuestRecord() throws {
        try withLock {
            _ = try keychain.delete(forKey: guestStorageKey)
        }
    }

    /// Discards an unreadable record and the main key. The guest key is never deleted here: the
    /// record may not have been the guest's, and the guest key is its only way back to its wallet.
    private func discardRecordAndMainKey() {
        _ = try? mainSigner.clear()
        _ = try? keychain.delete(forKey: credentialsStorageKey)
    }

    private func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer {
            lock.unlock()
        }
        return try body()
    }

    private static func makeDefaultGuestCredentialSigner(
        projectId: String,
        environment: OMSWalletEnvironment,
        keychain: any KeychainManaging
    ) -> any CredentialSigner {
        AppleKeychainP256CredentialSigner(
            applicationTag: Constants.guestCredentialApplicationTag(environment: environment, scope: projectId),
            nonceStorageKey: Constants.guestCredentialNonceStorageKey(environment: environment, scope: projectId),
            keychain: keychain
        )
    }

    private static func makeDefaultCredentialSigner(
        projectId: String,
        environment: OMSWalletEnvironment,
        keychain: any KeychainManaging
    ) -> any CredentialSigner {
        AppleKeychainP256CredentialSigner(
            applicationTag: Constants.credentialApplicationTag(environment: environment, scope: projectId),
            nonceStorageKey: Constants.credentialNonceStorageKey(environment: environment, scope: projectId),
            keychain: keychain
        )
    }
}
