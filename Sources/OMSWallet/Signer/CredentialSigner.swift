
@available(macOS 12.0, iOS 15.0, *)
protocol CredentialSigner: Sendable {
    var alg: SigningAlgorithm { get }

    func credentialId() throws -> String
    func nextNonce() throws -> String
    func sign(preimage: String) throws -> String
    func hasCredential() throws -> Bool
    /// The stored key's credential ID, or `nil` when there is no key. Never creates one.
    func storedCredentialId() throws -> String?
    /// Signs only with the key `credentialId`, never creating one; throws `SigningKeyUnavailable`
    /// when the stored key is not it.
    func sign(preimage: String, credentialId: String) throws -> String
    func clear() throws
    /// Deletes the key only while it is `credentialId`, for a session that ended on its own: a key
    /// another process or a newer sign-in stored meanwhile is kept.
    func clear(ifCredentialId credentialId: String) throws
    /// The credentials of stored keys this signer will not sign with (a software key on an iOS
    /// device, where session keys belong in the Secure Enclave).
    func unusableKeyCredentialIds() throws -> [String]
    /// Deletes the keys `unusableKeyCredentialIds` reports.
    func deleteUnusableKeys() throws
}

/// The key a request is to be signed with is no longer the stored one.
struct SigningKeyUnavailable: Error {}

@available(macOS 12.0, iOS 15.0, *)
extension CredentialSigner {
    /// The key's credential ID, or `nil` when there is no key or it cannot be read.
    var credentialIdIfPresent: String? {
        (try? storedCredentialId()) ?? nil
    }

    /// For a signer whose key no other process can remove between the check and its use.
    func storedCredentialId() throws -> String? {
        try hasCredential() ? try credentialId() : nil
    }

    func sign(preimage: String, credentialId: String) throws -> String {
        guard try storedCredentialId()?.lowercased() == credentialId.lowercased() else {
            throw SigningKeyUnavailable()
        }
        return try sign(preimage: preimage)
    }

    /// For a signer whose key no other process can replace: compares the key, then clears it.
    func clear(ifCredentialId credentialId: String) throws {
        guard try hasCredential(), try self.credentialId().lowercased() == credentialId.lowercased() else {
            return
        }
        try clear()
    }

    /// For a signer that can use every key it stores.
    func unusableKeyCredentialIds() throws -> [String] {
        []
    }

    func deleteUnusableKeys() throws {}
}
