import Foundation

/// The signer and its slot are only touched under `lock`; everything else is immutable.
@available(macOS 12.0, iOS 15.0, *)
final class WalletCredentialSession: @unchecked Sendable {
    struct WalletMetadata {
        let wallet: Wallet
        let expiresAt: String
        let auth: OMSWalletSessionAuth
        /// `nil` when the record has no readable bounds.
        let expiryBounds: SessionExpiryBounds?
        /// The credential the session signed in with.
        let signerCredentialId: String
        /// Which key signs the session.
        let signerSlot: SignerSlot
    }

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
    private let mainSignerFactory: () -> any CredentialSigner
    private let guestSignerFactory: () -> any CredentialSigner
    private let lock = NSRecursiveLock()
    private var currentSigner: any CredentialSigner
    private var currentSlot = SignerSlot.main

    var signer: any CredentialSigner {
        withLock { currentSigner }
    }

    /// The slot whose key signs requests now.
    var slot: SignerSlot {
        withLock { currentSlot }
    }

    private func signerFactory() -> any CredentialSigner {
        currentSlot == .guest ? guestSignerFactory() : mainSignerFactory()
    }

    private func signerFactory(for slot: SignerSlot) -> any CredentialSigner {
        slot == .guest ? guestSignerFactory() : mainSignerFactory()
    }

    /// Makes `slot`'s key the one that signs requests made from now on.
    func useSlot(_ slot: SignerSlot) {
        withLock {
            currentSlot = slot
            currentSigner = signerFactory()
        }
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
        let factory = { makeSigner(projectId, environment, keychain) }
        let makeGuestSigner = guestSignerFactory ?? Self.makeDefaultGuestCredentialSigner
        self.mainSignerFactory = factory
        self.guestSignerFactory = { makeGuestSigner(projectId, environment, keychain) }
        self.currentSigner = factory()
    }

    /// The stored session record. `.unavailable` means the keychain could not be read, for example
    /// while the device is locked; it says nothing about whether a record exists.
    enum StoredSession {
        case none
        case unavailable
        case stored(WalletMetadata)
    }

    /// Whether the signer holds its key. `.unavailable` means the keychain could not be read.
    enum SignerKey {
        case present
        case missing
        case unavailable
    }

    enum Restoration {
        case restored(WalletMetadata)
        /// Nothing to restore, or a record that cannot be used, which was discarded.
        case discarded
        /// The keychain could not be read; nothing was changed.
        case unavailable
    }

    func storedSession() -> StoredSession {
        withLock {
            switch loadCredentials() {
            case .none:
                return .none
            case .unavailable:
                return .unavailable
            case .stored(let credentials):
                return .stored(WalletMetadata(
                    wallet: credentials.wallet,
                    expiresAt: credentials.expiresAt,
                    auth: credentials.auth,
                    expiryBounds: credentials.expiryBounds,
                    signerCredentialId: credentials.signerCredentialId,
                    signerSlot: credentials.slot
                ))
            }
        }
    }

    /// Whether `slot`'s signer holds a key, without restoring or deleting anything. Expiry clears
    /// the key but keeps the record. A failed lookup is `.unavailable`, never `.missing`.
    func signerKey(slot: SignerSlot = .main) -> SignerKey {
        withLock {
            do {
                return try signerFactory(for: slot).hasCredential() ? .present : .missing
            } catch {
                return .unavailable
            }
        }
    }

    /// On an iOS device session keys must be in the Secure Enclave; a software key saved before
    /// cannot be moved there. A stored session signed by one ends now and must sign in again: its
    /// record is kept as the sign-in hint with its expiry set to `endedAt`, so this and later
    /// launches replay it as expired, and the key is deleted. The record is rewritten first, so a
    /// failed delete never leaves an unexpired session without its key. Returns `false` when the
    /// keychain could not be read or written.
    func retireUnusableSignerKey(endedAt: Date) -> Bool {
        withLock {
            do {
                let signer = mainSignerFactory()
                let unusable = Set(try signer.unusableKeyCredentialIds().map { $0.lowercased() })
                guard !unusable.isEmpty else {
                    return true
                }
                switch loadCredentials() {
                case .unavailable:
                    return false
                case .stored(let credentials) where credentials.slot == .main
                    && unusable.contains(credentials.signerCredentialId.lowercased()):
                    let ended = credentials.expiring(at: ISO8601DateFormatter().string(from: endedAt))
                    try keychain.set(ended.jsonString(), forKey: credentialsStorageKey)
                case .none, .stored:
                    break
                }
                try signer.deleteUnusableKeys()
                currentSigner = signerFactory()
                return true
            } catch {
                return false
            }
        }
    }

    func restore() -> Restoration {
        withLock {
            restoreLocked()
        }
    }

    private func restoreLocked() -> Restoration {
        let credentials: StorableCredentials
        switch loadCredentials() {
        case .none:
            return .discarded
        case .unavailable:
            return .unavailable
        case .stored(let stored):
            credentials = stored
        }

        // The caller decided, on its clock, that the session may still be active; an unreadable
        // expiry is discarded.
        guard OMSWalletSession.parseDate(credentials.expiresAt) != nil else {
            clearStoredSession()
            return .discarded
        }

        let candidateSigner = signerFactory(for: credentials.slot)
        do {
            guard try candidateSigner.hasCredential() else {
                _ = try? keychain.delete(forKey: credentialsStorageKey)
                currentSigner = signerFactory()
                return .discarded
            }

            if try signerMatchesStoredCredential(candidateSigner, credentials: credentials) {
                currentSlot = credentials.slot
                currentSigner = candidateSigner
                return .restored(WalletMetadata(
                    wallet: credentials.wallet,
                    expiresAt: credentials.expiresAt,
                    auth: credentials.auth,
                    expiryBounds: credentials.expiryBounds,
                    signerCredentialId: credentials.signerCredentialId,
                    signerSlot: credentials.slot
                ))
            }

            // A guest key that does not match the record is a newer guest's: it is never deleted.
            if credentials.slot == .main {
                try candidateSigner.clear()
            }
            try keychain.delete(forKey: credentialsStorageKey)
        } catch {
            // A keychain that cannot be read or written now (for example while the device is
            // locked) keeps the record and key for a later attempt.
            currentSigner = signerFactory()
            return .unavailable
        }

        currentSigner = signerFactory()
        return .discarded
    }

    func persist(
        wallet: Wallet,
        expiresAt: String,
        auth: OMSWalletSessionAuth,
        expiryBounds: SessionExpiryBounds?
    ) throws {
        try withLock {
            let credentials = StorableCredentials(
                wallet: wallet,
                signerCredentialId: try currentSigner.credentialId(),
                alg: currentSigner.alg,
                expiresAt: expiresAt,
                auth: auth,
                expiryBounds: expiryBounds,
                signerSlot: currentSlot
            )

            try keychain.set(credentials.jsonString(), forKey: credentialsStorageKey)
        }
    }

    /// Deletes the signer's key for a session that ended on its own, keeping the record as the
    /// sign-in hint, and returns to the main key. Only a key that is still `credentialId` is
    /// deleted: another process sharing the keychain may already hold a newer sign-in's key under
    /// the same tag. A guest's key is kept unless `clearGuestKey` (the guest was upgraded to a linked
    /// account, whose session it signed).
    func clearSignerKeepingCredentials(
        ifCredentialId credentialId: String?,
        slot: SignerSlot? = nil,
        clearGuestKey: Bool = false
    ) throws {
        try withLock {
            let slot = slot ?? currentSlot
            if let credentialId, slot == .main || clearGuestKey {
                try signerFactory(for: slot).clear(ifCredentialId: credentialId)
            }
            currentSlot = .main
            currentSigner = signerFactory()
        }
    }

    /// Deletes the main key and the stored session, and returns to the main key. The guest key is
    /// deleted only with `clearGuestKey`.
    func clear(clearGuestKey: Bool = false) throws {
        try withLock {
            try mainSignerFactory().clear()
            if clearGuestKey {
                try guestSignerFactory().clear()
            }
            try keychain.delete(forKey: credentialsStorageKey)
            currentSlot = .main
            currentSigner = signerFactory()
        }
    }

    /// Whether the stored session is an account's, signed by the guest key. Throws when the keychain
    /// cannot be read.
    func storedAccountUsesGuestKey() throws -> Bool {
        switch storedSession() {
        case .none:
            return false
        case .unavailable:
            throw OMSWalletError.storageError(message: "Stored session read failed.")
        case .stored(let stored):
            return stored.signerSlot == .guest && !stored.auth.isGuest
        }
    }

    /// Deletes the guest key, for `deleteGuestAccount`.
    func clearGuestKey() throws {
        try withLock {
            try guestSignerFactory().clear()
            currentSigner = signerFactory()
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

    private enum LoadedCredentials {
        case none
        case unavailable
        case stored(StorableCredentials)
    }

    private func loadCredentials() -> LoadedCredentials {
        let credentialsJson: String?
        do {
            credentialsJson = try keychain.string(forKey: credentialsStorageKey)
        } catch {
            return .unavailable
        }
        guard let credentialsJson else {
            return .none
        }
        do {
            return .stored(try StorableCredentials.from(jsonString: credentialsJson))
        } catch {
            clearStoredSession()
            return .none
        }
    }

    private func signerMatchesStoredCredential(
        _ signer: any CredentialSigner,
        credentials: StorableCredentials
    ) throws -> Bool {
        if credentials.alg != signer.alg {
            return false
        }

        return try signer.credentialId().lowercased() == credentials.signerCredentialId.lowercased()
    }

    /// Discards an unreadable record and the main key. The guest key is never deleted here: the
    /// record may not have been the guest's, and the guest key is its only way back to its wallet.
    private func clearStoredSession() {
        _ = try? mainSignerFactory().clear()
        _ = try? keychain.delete(forKey: credentialsStorageKey)
        currentSigner = signerFactory()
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
