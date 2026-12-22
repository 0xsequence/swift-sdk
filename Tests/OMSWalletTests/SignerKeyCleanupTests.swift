import Foundation
import Security
import Testing
@testable import OMSWallet

// An app and its extensions can share the keychain, and with it the signing key stored under one
// application tag. A session that ends on its own in one process must not delete a key another
// process's newer sign-in stored under that tag.

/// Two signers for one tag, as an app and an extension sharing the keychain would have.
private struct SharedTag {
    let tag = "oms.test.\(UUID().uuidString)"
    let nonces = InMemoryKeychain()

    func signer() -> AppleKeychainP256CredentialSigner {
        AppleKeychainP256CredentialSigner(applicationTag: tag, nonceStorageKey: tag + ".nonce", keychain: nonces)
    }

    func cleanUp() {
        try? signer().clear()
    }
}

@Test func TestKeychainSignerDeletesItsOwnKeyAndKeepsTheSharedNonce() throws {
    let shared = SharedTag()
    defer { shared.cleanUp() }
    let signer = shared.signer()
    let credentialId = try signer.credentialId()
    let nonce = try signer.nextNonce()

    try signer.clear(ifCredentialId: credentialId.uppercased())

    #expect(try !signer.hasCredential())
    // A later key's nonces only need to keep increasing.
    #expect(try shared.nonces.string(forKey: shared.tag + ".nonce") == nonce)
}

@Test func TestKeychainSignerKeepsAKeyAnotherProcessStoredUnderTheSameTag() throws {
    let shared = SharedTag()
    defer { shared.cleanUp() }
    let app = shared.signer()
    let oldId = try app.credentialId()

    let extensionSigner = shared.signer()
    try extensionSigner.clear()
    let newId = try extensionSigner.credentialId()
    try app.clear(ifCredentialId: oldId)

    #expect(newId != oldId)
    #expect(try app.hasCredential())
    #expect(try shared.signer().credentialId() == newId)
}

@Test func TestKeychainSignerKeepsAKeyReplacedBetweenTheCheckAndTheDelete() throws {
    // The delete removes the item it checked, by reference, not whatever the tag holds by then.
    let shared = SharedTag()
    defer { shared.cleanUp() }
    let app = shared.signer()
    _ = try app.credentialId()
    let checkedKey = try #require(try app.storedKey())

    let extensionSigner = shared.signer()
    try extensionSigner.clear()
    let newId = try extensionSigner.credentialId()
    try AppleKeychainP256CredentialSigner.deleteKeyItem(checkedKey)

    #expect(try shared.signer().credentialId() == newId)
}

@Test @MainActor func TestServerRejectedCredentialKeepsAKeyAnotherProcessStored() async throws {
    let fixture = makeMockWalletClient()
    try seedSession(
        fixture,
        wallet: activeTestWallet("0x1111111111111111111111111111111111111111", id: "wallet-main")
    )
    var changes: [OMSWalletSessionChangeEvent] = []
    let observation = fixture.client.addSessionChangeObserver { changes.append($0) }
    defer { observation.cancel() }
    let session = fixture.client.current

    // While this session's request was in flight, another process signed in with a new key.
    fixture.signer.replaceKey(credentialId: "0xnewer-sign-in")
    fixture.client.endSessionRejectedByServer(session)
    for _ in 0..<40 where changes.last?.name != "expired" {
        try await Task.sleep(nanoseconds: 25_000_000)
    }

    #expect(changes.map(\.name) == ["expired"])
    #expect(fixture.client.session == nil)
    #expect(fixture.signer.hasStoredCredential)
    #expect(fixture.signer.clearCallCount == 0)
}

/// Another process sharing the keychain signs in: it replaces the key and writes its session.
private func signInAsAnotherProcess(_ fixture: MockWalletClientFixture) throws -> StorableCredentials {
    fixture.signer.replaceKey(credentialId: "0xnewer-sign-in")
    let record = StorableCredentials(
        wallet: activeTestWallet("0x2222222222222222222222222222222222222222", id: "wallet-newer"),
        signerCredentialId: "0xnewer-sign-in",
        alg: fixture.signer.alg,
        expiresAt: "2099-01-01T00:00:00Z",
        auth: .email(OMSWalletEmailSessionAuth(email: "newer@example.com")),
        expiryBounds: testExpiryBounds
    )
    try fixture.keychain.set(
        record.jsonString(),
        forKey: Constants.credentialsStorageKey(environment: fixture.environment, scope: fixture.projectId)
    )
    return record
}

enum RequestInFlight: CaseIterable {
    case walletActivation, expiryRead
}

@Test(arguments: RequestInFlight.allCases)
func TestSignInElsewhereDuringARequestKeepsItsStoredSession(_ request: RequestInFlight) async throws {
    let fixture = makeMockWalletClient(currentDate: { Date(timeIntervalSince1970: 1_767_225_601) })
    switch request {
    case .walletActivation:
        // A session just signed in, so no response starts a background read that would notice.
        try await startTestEmailSignIn(fixture)
        let signedIn = testWallet(id: "wallet-main", address: "0x1111111111111111111111111111111111111111")
        try fixture.transport.enqueueSignIn(signedIn)
        try fixture.transport.enqueue(UseWalletResponse(wallet: signedIn), for: WaasAPI.UseWallet.urlPath)
        _ = try await fixture.client.completeEmailAuth(code: "123456")
    case .expiryRead:
        // The read is made by a call on a locally expired session.
        try seedSession(
            fixture,
            wallet: activeTestWallet("0x1111111111111111111111111111111111111111", id: "wallet-main"),
            expiresAt: "2026-01-01T00:00:00Z"
        )
    }
    let path = request == .expiryRead ? WaasAPI.GetCredential.urlPath : WaasAPI.UseWallet.urlPath
    if request == .expiryRead {
        try fixture.transport.enqueue(credentialResponse(expiresAt: "2026-01-11T00:00:00Z"), for: path)
    } else {
        try fixture.transport.enqueue(
            UseWalletResponse(wallet: testWallet(id: "wallet-other", address: "0x1111111111111111111111111111111111111111")),
            for: path
        )
    }
    let held = fixture.transport.holdNextResponse(for: path)
    let client = fixture.client
    let call = Task {
        switch request {
        case .walletActivation:
            _ = try await client.useWallet(walletId: "wallet-other")
        case .expiryRead:
            _ = try await client.signMessage(network: .polygon, message: "hello")
        }
    }
    await held.waitForRequest()

    let newer = try signInAsAnotherProcess(fixture)
    fixture.signer.resetClearCallCount()
    held.open()
    let error = await #expect(throws: OMSWalletError.self) { try await call.value }

    #expect(error?.code == .sessionMissing)
    let stored = try #require(try fixture.storedCredentials())
    #expect(stored.signerCredentialId == newer.signerCredentialId)
    #expect(stored.wallet == newer.wallet)
    #expect(stored.expiresAt == newer.expiresAt)
    #expect(fixture.client.session == nil)
    #expect(fixture.signer.clearCallCount == 0)
}

@Test func TestRestoreDiscardsARecordWhoseKeyWasReplacedAndKeepsTheKey() throws {
    let signer = MockCredentialSigner()
    let fixture = makeMockWalletClient(
        signer: signer,
        storedCredentials: StorableCredentials(
            wallet: activeTestWallet("0x1111111111111111111111111111111111111111", id: "wallet-older"),
            signerCredentialId: "0xolder-sign-in",
            alg: signer.alg,
            expiresAt: "2099-01-01T00:00:00Z",
            auth: .email(OMSWalletEmailSessionAuth(email: "user@example.com")),
            expiryBounds: testExpiryBounds
        )
    )

    #expect(fixture.client.session == nil)
    #expect(try fixture.storedCredentials() == nil)
    #expect(signer.hasStoredCredential)
    #expect(signer.clearCallCount == 0)
}

/// Stores what another process writes when it does not know its session's lifetime cap, which this
/// client cannot restore.
func storeRecordWithoutCap(_ fixture: MockWalletClientFixture) throws -> String {
    let record = try StorableCredentials(
        wallet: activeTestWallet("0x2222222222222222222222222222222222222222", id: "wallet-theirs"),
        signerCredentialId: fixture.signer.credentialId(),
        alg: fixture.signer.alg,
        expiresAt: "2099-01-01T00:00:00Z",
        auth: .email(OMSWalletEmailSessionAuth(email: "other@example.com"))
    ).jsonString()
    _ = try fixture.keychain.set(record, forKey: recordStorageKey(fixture))
    return record
}

func storedRecordString(_ fixture: MockWalletClientFixture) throws -> String? {
    try fixture.keychain.string(forKey: recordStorageKey(fixture))
}

private func recordStorageKey(_ fixture: MockWalletClientFixture) -> String {
    Constants.credentialsStorageKey(environment: fixture.environment, scope: fixture.projectId)
}

@Test func TestSessionEndedByAReplacedKeyLeavesTheOtherSignInsUnrestorableRecord() async throws {
    let fixture = makeMockWalletClient()
    try seedSession(fixture, wallet: activeTestWallet("0x1111111111111111111111111111111111111111", id: "wallet-main"))
    fixture.signer.replaceKey(credentialId: "0xnewer-sign-in")
    let theirs = try storeRecordWithoutCap(fixture)

    await #expect(throws: OMSWalletError.self) {
        try await fixture.client.signMessage(network: .polygon, message: "message")
    }

    #expect(fixture.client.session == nil)
    #expect(fixture.signer.hasStoredCredential)
    #expect(try storedRecordString(fixture) == theirs)
}
