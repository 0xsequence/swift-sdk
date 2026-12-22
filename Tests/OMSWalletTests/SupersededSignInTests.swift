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
