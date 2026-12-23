import Foundation
import Testing
@testable import OMSWallet

// An auth call that a newer sign-in or a sign-out overtook must leave what came after it alone.

private let newerWallet = testWallet(id: "wallet-newer", address: "0x1111111111111111111111111111111111111111")
private let requestFailure = WebRPCTransportError(message: "The network connection was lost.")

private func enqueueIdTokenSignIn(_ fixture: MockWalletClientFixture, wallet: WaasWallet) throws {
    try fixture.transport.enqueueCommit(verifier: "newer-verifier", challenge: "newer-challenge")
    try fixture.transport.enqueueSignIn(wallet)
    try fixture.transport.enqueue(UseWalletResponse(wallet: wallet), for: WaasAPI.UseWallet.urlPath)
}

private func signInWithIdToken(_ client: WalletClient) async throws {
    _ = try await client.signInWithOidcIdToken(
        idToken: try fakeOidcIdToken(),
        issuer: "https://accounts.google.com",
        audience: "demo-web-client-id"
    )
}

@Test func TestSupersededIdTokenSignInDoesNotEndTheNewerSession() async throws {
    let fixture = makeMockWalletClient()
    let client = fixture.client
    try fixture.transport.enqueueCommit(verifier: "first-verifier", challenge: "first-challenge")
    fixture.transport.enqueueTransportError(requestFailure, for: WaasAPI.CompleteAuth.urlPath)
    let committed = fixture.transport.holdNextResponse(for: WaasAPI.CommitVerifier.urlPath)
    let completion = fixture.transport.holdNextResponse(for: WaasAPI.CompleteAuth.urlPath)
    let first = Task { try await signInWithIdToken(client) }
    await committed.waitForRequest()
    // A real signer has its key once it signed the commit; requests queue by that key.
    _ = try fixture.signer.credentialId()
    committed.open()
    await completion.waitForRequest()

    try enqueueIdTokenSignIn(fixture, wallet: newerWallet)
    // Each sign-in has a new key, so its requests do not wait behind the held one.
    fixture.signer.replaceKey(credentialId: "0xnewer-credential")
    try await signInWithIdToken(client)
    completion.open()
    await #expect(throws: OMSWalletError.self) { try await first.value }

    #expect(client.activeWallet?.id == "wallet-newer")
    #expect(client.session != nil)
    #expect(try fixture.storedCredentials()?.wallet.id == "wallet-newer")
    #expect(fixture.signer.hasStoredCredential)
}

@Test func TestFailingEmailStartDoesNotEndANewerSignIn() async throws {
    let fixture = makeMockWalletClient()
    let client = fixture.client
    fixture.transport.enqueueTransportError(requestFailure, for: WaasAPI.CommitVerifier.urlPath)
    try enqueueIdTokenSignIn(fixture, wallet: newerWallet)
    let held = fixture.transport.holdNextResponse(for: WaasAPI.CommitVerifier.urlPath)
    let first = Task { try await client.startEmailAuth(email: "first@example.com") }
    await held.waitForRequest()

    let newer = Task { try await signInWithIdToken(client) }
    // The newer sign-in has started: its request waits behind the held one.
    while !client.signedRequestGate.hasWaiters {
        await Task.yield()
    }
    held.open()
    await #expect(throws: OMSWalletError.self) { try await first.value }
    try await newer.value

    #expect(client.activeWallet?.id == "wallet-newer")
    #expect(client.session != nil)
}

@Test func TestEmailStartAnsweredAfterSignOutLeavesNoSignInPending() async throws {
    let fixture = makeMockWalletClient()
    let client = fixture.client
    try fixture.transport.enqueueCommit(verifier: "verifier", challenge: "challenge")
    let held = fixture.transport.holdNextResponse(for: WaasAPI.CommitVerifier.urlPath)
    let start = Task { try await client.startEmailAuth(email: "user@example.com") }
    await held.waitForRequest()

    try client.signOut()
    held.open()
    let startError = await #expect(throws: OMSWalletError.self) { try await start.value }
    #expect(startError?.code == .sessionMissing)

    let error = await #expect(throws: OMSWalletError.self) {
        _ = try await client.completeEmailAuth(code: "123456")
    }
    #expect(error?.code == .sessionMissing)
    #expect(fixture.transport.requestCount(for: WaasAPI.CompleteAuth.urlPath) == 0)
}

@Test func TestRepeatingACompletedEmailSignInKeepsTheSession() async throws {
    let fixture = makeMockWalletClient()
    let client = fixture.client
    try await startTestEmailSignIn(fixture)
    try fixture.transport.enqueueSignIn(newerWallet)
    try fixture.transport.enqueue(UseWalletResponse(wallet: newerWallet), for: WaasAPI.UseWallet.urlPath)
    _ = try await client.completeEmailAuth(code: "123456")
    // An answer that cannot be verified ends an attempt still pending.
    fixture.transport.enqueueTransportError(
        WebRPCTransportError(message: WalletImportAttestationError.transportPrefix + "no document"),
        for: WaasAPI.CompleteAuth.urlPath
    )

    let error = await #expect(throws: OMSWalletError.self) {
        _ = try await client.completeEmailAuth(code: "123456")
    }

    #expect(error?.code == .sessionMissing)
    #expect(client.session != nil)
    #expect(client.activeWallet?.id == "wallet-newer")
    #expect(fixture.transport.requestCount(for: WaasAPI.CompleteAuth.urlPath) == 1)
}

enum ReplacedDuringCompleteAuth: CaseIterable {
    case email, idToken, guest
}

@Test(arguments: ReplacedDuringCompleteAuth.allCases)
func TestSignInWhoseKeyIsReplacedDuringCompleteAuthKeepsTheNewerKey(_ method: ReplacedDuringCompleteAuth) async throws {
    let fixture = makeMockWalletClient()
    let client = fixture.client
    let signer = method == .guest ? fixture.guestSigner : fixture.signer
    let wallet = testWallet(id: "wallet-older", address: "0x2222222222222222222222222222222222222222")
    try fixture.transport.enqueueCommit(verifier: "verifier", challenge: "challenge")
    if method == .guest {
        try fixture.transport.enqueue(
            completeAuthResponse(identity: Identity(type: .device, sub: "device:key"), wallets: [wallet], email: nil),
            for: WaasAPI.CompleteAuth.urlPath
        )
        try fixture.transport.enqueue(UseWalletResponse(wallet: wallet), for: WaasAPI.UseWallet.urlPath)
    } else {
        try fixture.transport.enqueueSignIn(wallet)
    }
    let completion = fixture.transport.holdNextResponse(for: WaasAPI.CompleteAuth.urlPath)
    let signIn = Task {
        switch method {
        case .email:
            try await client.startEmailAuth(email: "user@example.com")
            try await client.completeEmailAuth(code: "123456")
        case .idToken:
            try await signInWithIdToken(client)
        case .guest:
            try await client.signInAsGuest()
        }
    }
    await completion.waitForRequest()

    // Another process sharing the keychain signs in.
    signer.replaceKey(credentialId: "0xnewer-sign-in")
    completion.open()

    let error = await #expect(throws: OMSWalletError.self) { try await signIn.value }
    #expect(error?.code == .sessionMissing)
    #expect(client.session == nil)
    #expect(try fixture.storedCredentials() == nil)
    #expect(try signer.credentialId() == "0xnewer-sign-in")
    #expect(signer.hasStoredCredential)
    #expect(fixture.transport.requestCount(for: WaasAPI.UseWallet.urlPath) == 0)
}

/// What another process sharing the keychain did while the first request was in flight.
enum OtherProcess: CaseIterable, Sendable {
    case idle, replacedTheKey, storedARecordWithoutACap
}

@Test(arguments: [SignInMethod.email, .idToken], OtherProcess.allCases)
func TestSignInWhoseFirstRequestFailsDeletesOnlyItsOwnKey(_ method: SignInMethod, _ other: OtherProcess) async throws {
    let fixture = makeMockWalletClient()
    let client = fixture.client
    fixture.transport.enqueueTransportError(requestFailure, for: WaasAPI.CommitVerifier.urlPath)
    let held = fixture.transport.holdNextResponse(for: WaasAPI.CommitVerifier.urlPath)
    let signIn = Task {
        if method == .email {
            try await client.startEmailAuth(email: "user@example.com")
        } else {
            try await signInWithIdToken(client)
        }
    }
    await held.waitForRequest()
    if other != .idle {
        fixture.signer.replaceKey(credentialId: "0xnewer-sign-in")
    }
    let theirs = other == .storedARecordWithoutACap ? try storeRecordWithoutCap(fixture) : nil
    held.open()

    await #expect(throws: OMSWalletError.self) { try await signIn.value }
    #expect(fixture.signer.hasStoredCredential == (other != .idle))
    #expect(try storedRecordString(fixture) == theirs)
}

enum SignInMethod: CaseIterable {
    case email, idToken, redirect, guest
}

@Test(arguments: SignInMethod.allCases)
func TestSignInOvertakenAsItStartsFails(_ method: SignInMethod) async throws {
    let fixture = makeMockWalletClient()
    let client = fixture.client
    try fixture.transport.enqueueCommit(verifier: "verifier", challenge: "challenge")
    try fixture.transport.enqueueSignIn(newerWallet)
    let held = fixture.transport.holdNextResponse(for: WaasAPI.CommitVerifier.urlPath)

    let signIn = Task {
        switch method {
        case .email:
            try await client.startEmailAuth(email: "user@example.com")
        case .idToken:
            try await signInWithIdToken(client)
        case .redirect:
            _ = try await client.startOIDCRedirectAuth(
                provider: OMSRelayOIDCProviders.google, omsRelayReturnURI: "myapp://auth/callback"
            )
        case .guest:
            try await client.signInAsGuest()
        }
    }
    await held.waitForRequest()
    // A sign-out arrives while this start is in flight.
    try client.signOut()
    held.open()

    let error = await #expect(throws: OMSWalletError.self) { try await signIn.value }
    #expect(error?.code == .sessionMissing)
    #expect(client.session == nil)
    #expect(try fixture.storedCredentials() == nil)
    #expect(fixture.oidcRedirectAuthStore.pending == nil)
    await #expect(throws: OMSWalletError.self) { try await client.completeEmailAuth(code: "123456") }
}

@Test(arguments: SignInMethod.allCases)
func TestFailedSignInKeepsWhatAnotherProcessStored(_ method: SignInMethod) async throws {
    let fixture = makeMockWalletClient(oidcNonceGenerator: { "nonce-123" })
    let client = fixture.client
    try fixture.transport.enqueueCommit(verifier: "verifier", challenge: "challenge")
    let completion = fixture.transport.holdNextResponse(for: WaasAPI.CompleteAuth.urlPath)
    // An answer that cannot be verified ends the attempt of every method.
    fixture.transport.enqueueTransportError(
        WebRPCTransportError(message: WalletImportAttestationError.transportPrefix + "no document"),
        for: WaasAPI.CompleteAuth.urlPath
    )
    var redirectCallback = ""
    if method == .redirect {
        let started = try await client.startOIDCRedirectAuth(provider: testOIDCProvider)
        redirectCallback = "omsclientswiftdemo://auth/callback?code=auth-code&state=\(try oidcState(started))"
    }
    let signIn = Task { [redirectCallback] in
        switch method {
        case .email:
            try await client.startEmailAuth(email: "user@example.com")
            _ = try await client.completeEmailAuth(code: "123456")
        case .idToken:
            try await signInWithIdToken(client)
        case .redirect:
            _ = try await client.handleOIDCRedirectCallback(redirectCallback)
        case .guest:
            _ = try await client.signInAsGuest()
        }
    }
    await completion.waitForRequest()

    // Another process sharing the keychain signs in to an account.
    fixture.signer.replaceKey(credentialId: "0xnewer-sign-in")
    let newer = StorableCredentials(
        wallet: activeTestWallet("0x1111111111111111111111111111111111111111", id: "wallet-newer"),
        signerCredentialId: "0xnewer-sign-in",
        alg: fixture.signer.alg,
        expiresAt: "2099-01-01T00:00:00Z",
        auth: .email(OMSWalletEmailSessionAuth(email: "newer@example.com")),
        expiryBounds: testExpiryBounds
    )
    try fixture.keychain.set(
        try newer.jsonString(),
        forKey: Constants.credentialsStorageKey(environment: fixture.environment, scope: fixture.projectId)
    )
    completion.open()

    await #expect(throws: OMSWalletError.self) { try await signIn.value }
    #expect(client.session == nil)
    #expect(try fixture.storedCredentials()?.signerCredentialId == "0xnewer-sign-in")
    #expect(fixture.signer.hasStoredCredential)
}
