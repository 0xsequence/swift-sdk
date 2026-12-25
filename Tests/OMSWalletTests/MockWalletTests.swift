import Foundation
import Security
import Testing
@testable import OMSWallet

private func isEmailAuth(_ auth: OMSWalletSessionAuth?, email: String? = "user@example.com") -> Bool {
    guard case .email(let emailAuth) = auth else {
        return false
    }
    return emailAuth.email == email
}

private func isOidcAuth(
    _ auth: OMSWalletSessionAuth?,
    flow: OMSWalletOidcSessionAuthFlow,
    issuer: String = "https://accounts.google.com",
    provider: String? = "google",
    providerLabel: String? = "Google",
    email: String? = "user@example.com"
) -> Bool {
    guard case .oidc(let oidcAuth) = auth else {
        return false
    }
    return oidcAuth.flow == flow
        && oidcAuth.issuer == issuer
        && oidcAuth.provider == provider
        && oidcAuth.providerLabel == providerLabel
        && oidcAuth.email == email
}

@Test func TestWalletCompleteEmailAuthManualReturnsPendingWalletSelection() async throws {
    let fixture = makeMockWalletClient()
    let availableWallet = testWallet(id: "wallet-1", address: "0x1111111111111111111111111111111111111111")
    let otherTypeWallet = testWallet(
        id: "wallet-2",
        type: .solana,
        address: "0x2222222222222222222222222222222222222222"
    )
    try fixture.transport.enqueueCommit(
        verifier: "default-lifetime-verifier",
        loginHint: "user@example.com",
        challenge: "default-lifetime-challenge"
    )
    try fixture.transport.enqueue(
        completeAuthResponse(wallets: [availableWallet, otherTypeWallet]),
        for: WaasAPI.CompleteAuth.urlPath
    )

    try await fixture.client.startEmailAuth(email: "user@example.com")
    let result = try await fixture.client.completeEmailAuth(
        code: "123456",
        walletSelection: .manual
    )

    switch result {
    case .walletSelection(let pendingSelection):
        #expect(pendingSelection.walletType == .ethereum)
        #expect(pendingSelection.wallets.map(\.id) == [availableWallet.id])
        #expect(pendingSelection.credential.credentialId == testCredential.credentialId)
    case .walletSelected:
        #expect(Bool(false))
    }

    let request = try fixture.transport.decodedRequest(
        CompleteAuthRequest.self,
        for: WaasAPI.CompleteAuth.urlPath
    )
    #expect(request.verifier == "default-lifetime-verifier")
    #expect(request.lifetime == 15_552_000)
    #expect(fixture.client.walletId == "")
    #expect(fixture.client.activeWallet?.address == nil)
    #expect(fixture.client.session == nil)
    #expect(fixture.transport.requestCount(for: WaasAPI.UseWallet.urlPath) == 0)
    #expect(fixture.transport.requestCount(for: WaasAPI.CreateWallet.urlPath) == 0)
}

@Test func TestWalletCompleteEmailAuthAutomaticSelectsFirstMatchingWallet() async throws {
    let fixture = makeMockWalletClient()
    try await startTestEmailSignIn(fixture)
    let firstWallet = testWallet(id: "wallet-1", address: "0x1111111111111111111111111111111111111111")
    let secondWallet = testWallet(id: "wallet-2", address: "0x2222222222222222222222222222222222222222")
    let otherTypeWallet = testWallet(
        id: "wallet-3",
        type: .solana,
        address: "0x3333333333333333333333333333333333333333"
    )
    try fixture.transport.enqueue(
        completeAuthResponse(wallets: [firstWallet, secondWallet, otherTypeWallet]),
        for: WaasAPI.CompleteAuth.urlPath
    )
    try fixture.transport.enqueue(
        UseWalletResponse(wallet: firstWallet),
        for: WaasAPI.UseWallet.urlPath
    )

    let result = try await fixture.client.completeEmailAuth(code: "123456")
    guard case .walletSelected(let wallet, let wallets, _, _) = result else {
        #expect(Bool(false))
        return
    }

    let useWalletRequest = try fixture.transport.decodedRequest(
        UseWalletRequest.self,
        for: WaasAPI.UseWallet.urlPath
    )
    let storedCredentials = try fixture.storedCredentials()

    #expect(wallet.id == firstWallet.id)
    #expect(wallets.map(\.id) == [firstWallet.id, secondWallet.id, otherTypeWallet.id])
    #expect(useWalletRequest.walletId == firstWallet.id)
    #expect(fixture.client.walletId == firstWallet.id)
    #expect(fixture.client.activeWallet?.address == firstWallet.address)
    #expect(fixture.client.session != nil)
    #expect(storedCredentials?.wallet.id == firstWallet.id)
    #expect(storedCredentials?.wallet.address == firstWallet.address)
    #expect(isEmailAuth(storedCredentials?.auth))
}

@Test func TestWalletAuthBindsSessionToLocalSignerAcrossProtectedCallsAndRestore() async throws {
    let fixture = makeMockWalletClient()
    try await startTestEmailSignIn(fixture)
    let wallet = testWallet(id: "wallet-local-signer", address: "0x1111111111111111111111111111111111111111")
    let serverCredential = WaasCredentialInfo(
        credentialId: "server-credential-id",
        type: .direct,
        expiresAt: "2099-01-01T00:00:00Z",
        isCaller: true
    )
    let localSignerCredentialId = try fixture.signer.credentialId()
    #expect(serverCredential.credentialId != localSignerCredentialId)

    try fixture.transport.enqueueSignIn(wallet, credential: serverCredential)
    try fixture.transport.enqueue(
        ListWalletsResponse(wallets: [wallet], page: nil),
        for: WaasAPI.ListWallets.urlPath
    )

    _ = try await fixture.client.completeEmailAuth(code: "123456")
    let activeWallets = try await fixture.client.listWallets()

    let restoredFixture = makeMockWalletClient(
        environment: fixture.environment,
        projectId: fixture.projectId,
        keychain: fixture.keychain,
        signer: fixture.signer
    )
    try restoredFixture.transport.enqueue(
        ListWalletsResponse(wallets: [wallet], page: nil),
        for: WaasAPI.ListWallets.urlPath
    )
    let restoredWallets = try await restoredFixture.client.listWallets()

    #expect(activeWallets.map(\.id) == [wallet.id])
    #expect(restoredFixture.client.session != nil)
    #expect(restoredFixture.client.activeWallet?.address == wallet.address)
    #expect(restoredWallets.map(\.id) == [wallet.id])
}

@Test func TestWalletCompleteEmailAuthUsesSessionLifetimeFromStart() async throws {
    let fixture = makeMockWalletClient()
    let wallet = testWallet(id: "wallet-custom-lifetime", address: "0x1111111111111111111111111111111111111111")
    try fixture.transport.enqueueCommit(
        verifier: "custom-lifetime-verifier",
        loginHint: "user@example.com",
        challenge: "custom-lifetime-challenge"
    )
    try fixture.transport.enqueueSignIn(wallet, email: nil)

    try await fixture.client.startEmailAuth(email: "user@example.com", sessionLifetimeSeconds: 15_552_000)
    _ = try await fixture.client.completeEmailAuth(code: "123456")
    let completeAuthRequest = try fixture.transport.decodedRequest(
        CompleteAuthRequest.self,
        for: WaasAPI.CompleteAuth.urlPath
    )

    #expect(completeAuthRequest.lifetime == 15_552_000)
    #expect(isEmailAuth(fixture.client.session?.auth))
}

enum SessionLifetimeEntryPoint: CaseIterable, CustomTestStringConvertible {
    case startEmailAuth
    case signInWithOidcIdToken
    case startOIDCRedirectAuth
    case handleOIDCRedirectCallback

    var testDescription: String { "\(self)" }

    var operation: OMSWalletOperation {
        switch self {
        case .startEmailAuth: .walletStartEmailAuth
        case .signInWithOidcIdToken: .walletSignInWithOidcIdToken
        case .startOIDCRedirectAuth: .walletStartOIDCRedirectAuth
        case .handleOIDCRedirectCallback: .walletHandleOIDCRedirectCallback
        }
    }
}

@Test(arguments: SessionLifetimeEntryPoint.allCases, [UInt32(0), UInt32(15_552_001)])
func TestWalletAuthEntryPointsRejectInvalidSessionLifetimeBeforeRequestOrSignOut(
    _ entryPoint: SessionLifetimeEntryPoint,
    sessionLifetimeSeconds: UInt32
) async throws {
    #expect(WalletClient.defaultSessionLifetimeSeconds == 15_552_000)
    #expect(WalletClient.maxSessionLifetimeSeconds == 15_552_000)

    let fixture = makeMockWalletClient(oidcNonceGenerator: { "nonce-123" })
    let provider = testOIDCProvider
    var started: StartOIDCRedirectAuthResult?
    if entryPoint == .handleOIDCRedirectCallback {
        try fixture.transport.enqueueCommit(
            verifier: "oidc-verifier-123",
            loginHint: "user@example.com",
            challenge: "pkce-challenge"
        )
        started = try await fixture.client.startOIDCRedirectAuth(provider: provider)
    }
    let wallet = testWallet(id: "wallet-existing", address: "0x1111111111111111111111111111111111111111")
    try seedSession(fixture, wallet: activeTestWallet(wallet.address, id: wallet.id))

    do {
        switch entryPoint {
        case .startEmailAuth:
            try await fixture.client.startEmailAuth(
                email: "user@example.com",
                sessionLifetimeSeconds: sessionLifetimeSeconds
            )
        case .signInWithOidcIdToken:
            _ = try await fixture.client.signInWithOidcIdToken(
                idToken: try fakeOidcIdToken(),
                issuer: "https://accounts.google.com",
                audience: "demo-web-client-id",
                sessionLifetimeSeconds: sessionLifetimeSeconds
            )
        case .startOIDCRedirectAuth:
            _ = try await fixture.client.startOIDCRedirectAuth(
                provider: provider,
                sessionLifetimeSeconds: sessionLifetimeSeconds
            )
        case .handleOIDCRedirectCallback:
            let state = try oidcState(try #require(started))
            _ = try await fixture.client.handleOIDCRedirectCallback(
                "omsclientswiftdemo://auth/callback?code=auth-code&state=\(state)",
                sessionLifetimeSeconds: sessionLifetimeSeconds
            )
        }
        Issue.record("Expected a validation error")
    } catch let error as OMSWalletError {
        #expect(error.code == .validationError)
        #expect(error.operation == entryPoint.operation)
        #expect(error.localizedDescription == "sessionLifetimeSeconds must be an integer between 1 and 15552000")
    }

    let expectedCommitVerifierCount = entryPoint == .handleOIDCRedirectCallback ? 1 : 0
    #expect(fixture.transport.requestCount(for: WaasAPI.CommitVerifier.urlPath) == expectedCommitVerifierCount)
    #expect(fixture.transport.requestCount(for: WaasAPI.CompleteAuth.urlPath) == 0)
    if entryPoint != .handleOIDCRedirectCallback {
        // Start-style entry points validate before touching the current session. The callback
        // has already consumed its pending flow, so its failure path clears the session.
        #expect(fixture.client.walletId == wallet.id)
        #expect(fixture.client.activeWallet?.address == wallet.address)
    }
    if entryPoint == .startOIDCRedirectAuth {
        #expect(fixture.oidcRedirectAuthStore.pending == nil)
    }
}

@Test func TestWalletStartingEmailAuthAgainReplacesPendingSessionLifetime() async throws {
    let fixture = makeMockWalletClient()
    let wallet = testWallet(id: "wallet-restarted-auth", address: "0x1111111111111111111111111111111111111111")
    try fixture.transport.enqueueCommit(
        verifier: "first-verifier",
        loginHint: "first@example.com",
        challenge: "first-challenge"
    )
    try fixture.transport.enqueueCommit(
        verifier: "second-verifier",
        loginHint: "second@example.com",
        challenge: "second-challenge"
    )
    try fixture.transport.enqueueSignIn(wallet)

    try await fixture.client.startEmailAuth(email: "first@example.com", sessionLifetimeSeconds: 30)
    try await fixture.client.startEmailAuth(email: "second@example.com", sessionLifetimeSeconds: 60)
    _ = try await fixture.client.completeEmailAuth(code: "123456")

    let completeAuthRequest = try fixture.transport.decodedRequest(
        CompleteAuthRequest.self,
        for: WaasAPI.CompleteAuth.urlPath
    )
    #expect(completeAuthRequest.verifier == "second-verifier")
    #expect(completeAuthRequest.lifetime == 60)
}

@Test func TestWalletSignOutClearsPendingEmailAuthAttempt() async throws {
    let fixture = makeMockWalletClient()
    try fixture.transport.enqueueCommit(
        verifier: "pending-verifier",
        loginHint: "user@example.com",
        challenge: "pending-challenge"
    )

    try await fixture.client.startEmailAuth(email: "user@example.com", sessionLifetimeSeconds: 30)
    try fixture.client.signOut()

    do {
        _ = try await fixture.client.completeEmailAuth(code: "123456")
        #expect(Bool(false))
    } catch let error as OMSWalletError {
        #expect(error.code == .sessionMissing)
        #expect(error.operation == .walletCompleteEmailAuth)
    } catch {
        #expect(Bool(false))
    }

    #expect(fixture.transport.requestCount(for: WaasAPI.CompleteAuth.urlPath) == 0)
}

@Test @MainActor func TestWalletOperationExpiresSessionRetainsMetadataAndNotifiesObservers() async throws {
    let expiresAt = "2026-01-01T00:00:00Z"
    var now = Date(timeIntervalSince1970: 1_767_225_599)
    let fixture = makeMockWalletClient(currentDate: { now })
    try await startTestEmailSignIn(fixture)
    let wallet = testWallet(id: "wallet-expiring", address: "0x1111111111111111111111111111111111111111")
    let credential = WaasCredentialInfo(
        credentialId: "0xcredential",
        type: .direct,
        expiresAt: expiresAt,
        isCaller: true
    )
    try fixture.transport.enqueueSignIn(wallet, credential: credential)

    _ = try await fixture.client.completeEmailAuth(code: "123456")
    var changes: [OMSWalletSessionChangeEvent] = []
    var secondChanges: [OMSWalletSessionChangeEvent] = []
    var canceledChanges: [OMSWalletSessionChangeEvent] = []
    let observation = fixture.client.addSessionChangeObserver { event in
        #expect(Thread.isMainThread)
        changes.append(event)
    }
    defer { observation.cancel() }
    let secondObservation = fixture.client.addSessionChangeObserver { event in
        secondChanges.append(event)
    }
    defer { secondObservation.cancel() }
    let canceledObservation = fixture.client.addSessionChangeObserver { event in
        canceledChanges.append(event)
    }
    canceledObservation.cancel()
    // WaaS confirms the credential expired.
    fixture.transport.enqueueRawHTTPError(
        statusCode: 400,
        body: Data(#"{"error":"KeyExpired","code":7203,"msg":"key expired","status":400}"#.utf8),
        for: WaasAPI.GetCredential.urlPath
    )

    now = Date(timeIntervalSince1970: 1_767_225_601)
    do {
        _ = try await fixture.client.signMessage(network: .polygon, message: "hello")
        Issue.record("Expected expired wallet session error")
    } catch let error as OMSWalletError {
        #expect(error.code == .sessionExpired)
        #expect(error.operation == .walletSignMessage)
    }
    let expired = try await waitForExpiredSession { changes.last?.expiredSession }
    _ = try await waitForExpiredSession { secondChanges.last?.expiredSession }

    let storedCredentials = try fixture.storedCredentials()
    #expect(changes.map(\.name) == ["expired"])
    #expect(expired?.wallet?.address == wallet.address)
    #expect(expired?.session.expiresAt == expiresAt)
    #expect(isEmailAuth(expired?.session.auth))
    #expect(expired?.expiredAt == expiresAt)
    #expect(secondChanges == changes)
    #expect(canceledChanges.isEmpty)
    #expect(fixture.client.session == nil)
    #expect(storedCredentials?.wallet.id == wallet.id)
    #expect(storedCredentials?.wallet.address == wallet.address)
    #expect(storedCredentials?.expiresAt == expiresAt)
    #expect(isEmailAuth(storedCredentials?.auth))
    #expect(fixture.signer.clearCallCount == 1)
    #expect(fixture.transport.requestCount(for: WaasAPI.GetCredential.urlPath) == 1)
    #expect(fixture.transport.requestCount(for: WaasAPI.SignMessage.urlPath) == 0)
}

@Test @MainActor func TestWalletRestoredExpiredSessionIsInactiveAndReplaysObserver() async throws {
    let storedCredentials = StorableCredentials(
        wallet: activeTestWallet("0x1111111111111111111111111111111111111111", id: "wallet-expired"),
        signerCredentialId: "0xmock-credential",
        alg: .ecdsaP256Sha256,
        expiresAt: "2026-01-01T00:00:00Z",
        auth: .email(OMSWalletEmailSessionAuth(email: "user@example.com")),
        // The expiry is the lifetime cap, so nothing can have extended it.
        expiryBounds: SessionExpiryBounds(ceilingEpochSeconds: 1_767_225_600)!
    )
    let fixture = makeMockWalletClient(
        currentDate: { Date(timeIntervalSince1970: 1_767_225_600 + 60) },
        storedCredentials: storedCredentials
    )
    var changes: [OMSWalletSessionChangeEvent] = []

    let observation = fixture.client.addSessionChangeObserver { event in
        changes.append(event)
    }
    defer { observation.cancel() }
    let replayedEvent = try await waitForExpiredSession { changes.last?.expiredSession }
    #expect(changes.map(\.name) == ["expired"])

    #expect(fixture.client.session == nil)
    #expect(replayedEvent?.wallet?.address == storedCredentials.wallet.address)
    #expect(isEmailAuth(replayedEvent?.session.auth))
    #expect(replayedEvent?.expiredAt == "2026-01-01T00:00:00Z")
    #expect(try fixture.storedCredentials()?.wallet.id == storedCredentials.wallet.id)
    #expect(fixture.signer.clearCallCount == 1)
    #expect(fixture.transport.requestCount(for: WaasAPI.GetCredential.urlPath) == 0)
}

@Test func TestWalletCredentialSessionPurgesInvalidStoredAuthMetadata() throws {
    let environment = testEnvironment
    let projectId = "project-invalid-session"
    let keychain = InMemoryKeychain()
    let signer = MockCredentialSigner()
    let credentials = StorableCredentials(
        wallet: activeTestWallet("0x1111111111111111111111111111111111111111", id: "wallet-id"),
        signerCredentialId: "0xmock-credential",
        alg: .ecdsaP256Sha256,
        expiresAt: "2099-01-01T00:00:00Z",
        auth: .email(OMSWalletEmailSessionAuth(email: "user@example.com")),
        expiryBounds: testExpiryBounds
    )
    var stored = try #require(
        JSONSerialization.jsonObject(with: Data(credentials.jsonString().utf8)) as? [String: Any]
    )
    var auth = try #require(stored["auth"] as? [String: Any])
    auth.removeValue(forKey: "email")
    stored["auth"] = auth
    let invalidJson = String(
        data: try JSONSerialization.data(withJSONObject: stored),
        encoding: .utf8
    )!
    let storageKey = Constants.credentialsStorageKey(environment: environment, scope: projectId)
    try keychain.set(invalidJson, forKey: storageKey)

    let session = WalletCredentialSession(
        environment: environment,
        projectId: projectId,
        keychain: keychain,
        signerFactory: { _, _, _ in signer },
        guestSignerFactory: { _, _, _ in MockCredentialSigner() }
    )

    guard case .absent = session.load(now: Date()) else {
        Issue.record("Expected the invalid record to be discarded")
        return
    }
    #expect(try keychain.string(forKey: storageKey) == nil)
    #expect(signer.clearCallCount == 1)
}

@Test @MainActor func TestWalletSessionExpiredReplayClearsOnNewAuthFlow() async throws {
    let storedCredentials = StorableCredentials(
        wallet: activeTestWallet("0x1111111111111111111111111111111111111111", id: "wallet-expired"),
        signerCredentialId: "0xmock-credential",
        alg: .ecdsaP256Sha256,
        expiresAt: "2026-01-01T00:00:00Z",
        auth: .email(OMSWalletEmailSessionAuth(email: "user@example.com")),
        // The expiry is the lifetime cap, so nothing can have extended it.
        expiryBounds: SessionExpiryBounds(ceilingEpochSeconds: 1_767_225_600)!
    )
    let fixture = makeMockWalletClient(
        currentDate: { Date(timeIntervalSince1970: 1_767_225_600 + 60) },
        storedCredentials: storedCredentials
    )
    var changes: [OMSWalletSessionChangeEvent] = []
    let expiredObservation = fixture.client.addSessionChangeObserver { event in
        changes.append(event)
    }
    let initialReplay = try await waitForExpiredSession { changes.last?.expiredSession }
    expiredObservation.cancel()
    #expect(initialReplay?.wallet?.address == storedCredentials.wallet.address)

    try fixture.transport.enqueueCommit(
        verifier: "new-verifier",
        loginHint: "new@example.com",
        challenge: "new-challenge"
    )
    try await fixture.client.startEmailAuth(email: "new@example.com")

    var laterChanges: [OMSWalletSessionChangeEvent] = []
    let replayObservation = fixture.client.addSessionChangeObserver { event in
        laterChanges.append(event)
    }
    defer { replayObservation.cancel() }
    try await Task.sleep(nanoseconds: 100_000_000)
    // Starting a sign-in changed nothing visible (no wallet was active), yet the replay is gone.
    #expect(laterChanges.isEmpty)
}

@MainActor
private func waitForExpiredSession(
    _ expired: () -> OMSWalletExpiredSession?,
    attempts: Int = 40
) async throws -> OMSWalletExpiredSession? {
    for _ in 0..<attempts {
        if let expired = expired() {
            return expired
        }
        try await Task.sleep(nanoseconds: 50_000_000)
    }
    return expired()
}

@Test @MainActor func TestWalletSessionExpiryTimerFiresAfterDelayAndNotifiesObserver() async throws {
    // The credential expires at 1_767_225_600. Start shortly before expiry so the expiry timer
    // gets a positive delay; an expiry already in the past would fire it immediately.
    let now = LockedBox(Date(timeIntervalSince1970: 1_767_225_599.8))
    let fixture = makeMockWalletClient(
        currentDate: { now.withValue { $0 } }
    )
    try await startTestEmailSignIn(fixture)
    let wallet = testWallet(id: "wallet-expired-timer", address: "0x2222222222222222222222222222222222222222")
    let credential = WaasCredentialInfo(
        credentialId: "0xcredential",
        type: .direct,
        expiresAt: "2026-01-01T00:00:00Z",
        isCaller: true
    )
    try fixture.transport.enqueueSignIn(wallet, credential: credential)
    fixture.transport.enqueueRawHTTPError(
        statusCode: 400,
        body: Data(#"{"error":"KeyExpired","code":7203,"msg":"key expired","status":400}"#.utf8),
        for: WaasAPI.GetCredential.urlPath
    )

    var changes: [OMSWalletSessionChangeEvent] = []
    let observation = fixture.client.addSessionChangeObserver { event in
        changes.append(event)
    }
    defer { observation.cancel() }

    _ = try await fixture.client.completeEmailAuth(code: "123456")
    try await Task.sleep(nanoseconds: 50_000_000)
    #expect(fixture.client.session?.expiresAt == "2026-01-01T00:00:00Z")
    #expect(fixture.client.activeWallet?.address == wallet.address)
    #expect(changes.map(\.name) == ["signedIn"])

    // The timer asks the server once the expiry has passed.
    now.withValue { $0 = Date(timeIntervalSince1970: 1_767_225_601) }
    let expiredEvent = try await waitForExpiredSession { changes.last?.expiredSession }

    #expect(changes.map(\.name) == ["signedIn", "expired"])
    #expect(expiredEvent?.wallet?.address == wallet.address)
    #expect(isEmailAuth(expiredEvent?.session.auth))
    #expect(fixture.client.session == nil)
    #expect(fixture.client.activeWallet == nil)
    #expect(try fixture.storedCredentials()?.wallet.id == wallet.id)
}

@Test @MainActor func TestWalletFailedSignOutKeepsTheSessionAndItsExpiryTimer() async throws {
    let now = LockedBox(Date(timeIntervalSince1970: 1_767_225_599.5))
    let fixture = makeMockWalletClient(
        currentDate: { now.withValue { $0 } }
    )
    try await startTestEmailSignIn(fixture)
    let wallet = testWallet(id: "wallet-sign-out", address: "0x2222222222222222222222222222222222222222")
    let credential = WaasCredentialInfo(
        credentialId: "0xcredential",
        type: .direct,
        expiresAt: "2026-01-01T00:00:00Z",
        isCaller: true
    )
    try fixture.transport.enqueueSignIn(wallet, credential: credential)
    fixture.transport.enqueueRawHTTPError(
        statusCode: 400,
        body: Data(#"{"error":"KeyExpired","code":7203,"msg":"key expired","status":400}"#.utf8),
        for: WaasAPI.GetCredential.urlPath
    )

    var changes: [OMSWalletSessionChangeEvent] = []
    let observation = fixture.client.addSessionChangeObserver { event in
        changes.append(event)
    }
    defer { observation.cancel() }

    _ = try await fixture.client.completeEmailAuth(code: "123456")

    fixture.signer.isLocked = true
    #expect(throws: OMSWalletError.self) { try fixture.client.signOut() }
    fixture.signer.isLocked = false
    #expect(fixture.client.activeWallet?.id == wallet.id)

    fixture.oidcRedirectAuthStore.cannotClear = true
    #expect(throws: OMSWalletError.self) { try fixture.client.signOut() }
    fixture.oidcRedirectAuthStore.cannotClear = false
    #expect(fixture.client.activeWallet?.id == wallet.id)

    now.withValue { $0 = Date(timeIntervalSince1970: 1_767_225_601) }
    let expiredEvent = try await waitForExpiredSession { changes.last?.expiredSession }

    #expect(expiredEvent?.wallet?.id == wallet.id)
    #expect(changes.map(\.name) == ["signedIn", "expired"])
    #expect(fixture.client.session == nil)
}

@Test func TestWalletCompleteEmailAuthFetchesPaginatedWallets() async throws {
    let fixture = makeMockWalletClient()
    try await startTestEmailSignIn(fixture)
    let firstWallet = testWallet(id: "wallet-1", address: "0x1111111111111111111111111111111111111111")
    let secondWallet = testWallet(id: "wallet-2", address: "0x2222222222222222222222222222222222222222")
    let thirdWallet = testWallet(id: "wallet-3", address: "0x3333333333333333333333333333333333333333")
    try fixture.transport.enqueue(
        completeAuthResponse(wallets: [firstWallet], page: WaasPage(cursor: "cursor-1")),
        for: WaasAPI.CompleteAuth.urlPath
    )
    try fixture.transport.enqueue(
        ListWalletsResponse(wallets: [secondWallet], page: WaasPage(cursor: " cursor-2 ")),
        for: WaasAPI.ListWallets.urlPath
    )
    try fixture.transport.enqueue(
        ListWalletsResponse(wallets: [thirdWallet], page: WaasPage(cursor: " ")),
        for: WaasAPI.ListWallets.urlPath
    )

    let result = try await fixture.client.completeEmailAuth(
        code: "123456",
        walletSelection: .manual
    )
    let listWalletsRequests = try fixture.transport.decodedRequests(
        ListWalletsRequest.self,
        for: WaasAPI.ListWallets.urlPath
    )

    guard case .walletSelection(let pendingSelection) = result else {
        Issue.record("Expected pending wallet selection")
        return
    }
    #expect(pendingSelection.wallets.map(\.id) == [firstWallet.id, secondWallet.id, thirdWallet.id])
    #expect(listWalletsRequests.count == 2)
    #expect(listWalletsRequests[0].page?.cursor == "cursor-1")
    #expect(listWalletsRequests[1].page?.cursor == "cursor-2")
}

@Test func TestPendingWalletSelectionSelectsAndCreatesWallets() async throws {
    let selectFixture = makeMockWalletClient()
    try await startTestEmailSignIn(selectFixture)
    let firstWallet = testWallet(id: "wallet-1", address: "0x1111111111111111111111111111111111111111")
    let selectedWallet = testWallet(id: "wallet-2", address: "0x2222222222222222222222222222222222222222")
    try selectFixture.transport.enqueue(
        completeAuthResponse(wallets: [firstWallet, selectedWallet]),
        for: WaasAPI.CompleteAuth.urlPath
    )
    try selectFixture.transport.enqueue(
        UseWalletResponse(wallet: selectedWallet),
        for: WaasAPI.UseWallet.urlPath
    )

    let result = try await selectFixture.client.completeEmailAuth(
        code: "123456",
        walletSelection: .manual
    )
    guard case .walletSelection(let pendingSelection) = result else {
        #expect(Bool(false))
        return
    }

    do {
        _ = try await pendingSelection.selectWallet(walletId: "wallet-missing")
        #expect(Bool(false))
    } catch let error as OMSWalletError {
        #expect(error.code == .walletSelectionUnavailable)
        #expect(error.operation == .pendingWalletSelectionSelectWallet)
    } catch {
        #expect(Bool(false))
    }

    let selected = try await pendingSelection.selectWallet(walletId: selectedWallet.id)
    let useWalletRequest = try selectFixture.transport.decodedRequest(
        UseWalletRequest.self,
        for: WaasAPI.UseWallet.urlPath
    )

    #expect(selected.wallet.id == selectedWallet.id)
    #expect(useWalletRequest.walletId == selectedWallet.id)

    do {
        _ = try await pendingSelection.createAndSelectWallet(reference: "after-select")
        #expect(Bool(false))
    } catch let error as OMSWalletError {
        #expect(error.code == .walletSelectionStale)
        #expect(error.operation == .pendingWalletSelectionCreateAndSelectWallet)
    } catch {
        #expect(Bool(false))
    }
    #expect(selectFixture.transport.requestCount(for: WaasAPI.CreateWallet.urlPath) == 0)

    let createFixture = makeMockWalletClient()
    try await startTestEmailSignIn(createFixture)
    let createdWallet = testWallet(id: "wallet-3", address: "0x3333333333333333333333333333333333333333")
    try createFixture.transport.enqueue(
        completeAuthResponse(wallets: []),
        for: WaasAPI.CompleteAuth.urlPath
    )
    try createFixture.transport.enqueue(
        CreateWalletResponse(wallet: createdWallet),
        for: WaasAPI.CreateWallet.urlPath
    )

    let createResult = try await createFixture.client.completeEmailAuth(
        code: "123456",
        walletSelection: .manual
    )
    guard case .walletSelection(let createPendingSelection) = createResult else {
        #expect(Bool(false))
        return
    }

    let created = try await createPendingSelection.createAndSelectWallet(reference: "reference-1")
    let createWalletRequest = try createFixture.transport.decodedRequest(
        CreateWalletRequest.self,
        for: WaasAPI.CreateWallet.urlPath
    )

    #expect(created.wallet.id == createdWallet.id)
    #expect(createWalletRequest.type == nil)
    #expect(createWalletRequest.networkFamily == .evm)
    #expect(createWalletRequest.reference == "reference-1")
}

@Test func TestPendingWalletSelectionIsStaleOnceTheClientActivatesAWalletItself() async throws {
    let fixture = makeMockWalletClient()
    try await startTestEmailSignIn(fixture)
    let wallet = testWallet(id: "wallet-1", address: "0x1111111111111111111111111111111111111111")
    try fixture.transport.enqueue(completeAuthResponse(wallets: [wallet]), for: WaasAPI.CompleteAuth.urlPath)
    try fixture.transport.enqueue(UseWalletResponse(wallet: wallet), for: WaasAPI.UseWallet.urlPath)

    let result = try await fixture.client.completeEmailAuth(code: "123456", walletSelection: .manual)
    guard case .walletSelection(let pendingSelection) = result else {
        #expect(Bool(false))
        return
    }
    try await fixture.client.useWallet(walletId: wallet.id)

    let selecting = await #expect(throws: OMSWalletError.self) {
        _ = try await pendingSelection.selectWallet(walletId: wallet.id)
    }
    let creating = await #expect(throws: OMSWalletError.self) {
        _ = try await pendingSelection.createAndSelectWallet()
    }

    #expect(selecting?.code == .walletSelectionStale)
    #expect(creating?.code == .walletSelectionStale)
    #expect(fixture.transport.requestCount(for: WaasAPI.UseWallet.urlPath) == 1)
    #expect(fixture.transport.requestCount(for: WaasAPI.CreateWallet.urlPath) == 0)
    #expect(fixture.client.activeWallet?.id == wallet.id)
}

@Test func TestStalePendingWalletSelectionCannotCreateWalletAfterNewAuth() async throws {
    let fixture = makeMockWalletClient()
    try await startTestEmailSignIn(fixture)
    let staleCreatedWallet = testWallet(id: "wallet-stale", address: "0x1111111111111111111111111111111111111111")
    try fixture.transport.enqueue(
        completeAuthResponse(wallets: [], email: "first@example.com"),
        for: WaasAPI.CompleteAuth.urlPath
    )

    let firstResult = try await fixture.client.completeEmailAuth(
        code: "123456",
        walletSelection: .manual
    )
    guard case .walletSelection(let stalePendingSelection) = firstResult else {
        #expect(Bool(false))
        return
    }

    try fixture.transport.enqueueCommit(
        verifier: "second-verifier",
        loginHint: "second@example.com",
        challenge: "second-challenge"
    )
    try await fixture.client.startEmailAuth(email: "second@example.com")
    _ = try fixture.signer.credentialId()
    try fixture.transport.enqueue(
        completeAuthResponse(wallets: [], email: "second@example.com"),
        for: WaasAPI.CompleteAuth.urlPath
    )

    let secondResult = try await fixture.client.completeEmailAuth(
        code: "654321",
        walletSelection: .manual
    )
    guard case .walletSelection = secondResult else {
        #expect(Bool(false))
        return
    }

    try fixture.transport.enqueue(
        CreateWalletResponse(wallet: staleCreatedWallet),
        for: WaasAPI.CreateWallet.urlPath
    )

    do {
        _ = try await stalePendingSelection.createAndSelectWallet(reference: "stale")
        #expect(Bool(false), "Stale pending wallet selection should not create and select a wallet after a newer auth flow")
    } catch let error as OMSWalletError {
        #expect(error.code == .walletSelectionStale)
        #expect(error.operation == .pendingWalletSelectionCreateAndSelectWallet)
        #expect(fixture.transport.requestCount(for: WaasAPI.CreateWallet.urlPath) == 0)
        #expect(fixture.client.walletId == "")
        #expect(fixture.client.activeWallet?.address == nil)
        #expect(try fixture.storedCredentials() == nil)
    } catch {
        #expect(Bool(false))
    }

    let storedCredentials = try fixture.storedCredentials()
    #expect(storedCredentials?.auth.email != "first@example.com")
}

@Test func TestWalletPublicUseCreateAndListWalletsUseVerifiedSession() async throws {
    let fixture = makeMockWalletClient()
    try await startTestEmailSignIn(fixture)
    let existingWallet = testWallet(id: "wallet-1", address: "0x1111111111111111111111111111111111111111")
    let listedWallet = testWallet(id: "wallet-2", address: "0x2222222222222222222222222222222222222222")
    let createdWallet = testWallet(id: "wallet-3", address: "0x3333333333333333333333333333333333333333")
    try fixture.transport.enqueue(
        completeAuthResponse(wallets: []),
        for: WaasAPI.CompleteAuth.urlPath
    )
    try fixture.transport.enqueue(
        ListWalletsResponse(wallets: [existingWallet], page: WaasPage(cursor: "next")),
        for: WaasAPI.ListWallets.urlPath
    )
    try fixture.transport.enqueue(
        ListWalletsResponse(wallets: [listedWallet], page: nil),
        for: WaasAPI.ListWallets.urlPath
    )
    try fixture.transport.enqueue(
        UseWalletResponse(wallet: existingWallet),
        for: WaasAPI.UseWallet.urlPath
    )
    try fixture.transport.enqueue(
        CreateWalletResponse(wallet: createdWallet),
        for: WaasAPI.CreateWallet.urlPath
    )

    _ = try await fixture.client.completeEmailAuth(code: "123456", walletSelection: .manual)
    let listedWallets = try await fixture.client.listWallets()
    let usedWallet = try await fixture.client.useWallet(walletId: existingWallet.id)
    let created = try await fixture.client.createWallet(
        walletType: .ethereum,
        reference: "reference-1"
    )

    let listWalletsRequests = try fixture.transport.decodedRequests(
        ListWalletsRequest.self,
        for: WaasAPI.ListWallets.urlPath
    )
    let useWalletRequest = try fixture.transport.decodedRequest(
        UseWalletRequest.self,
        for: WaasAPI.UseWallet.urlPath
    )
    let createWalletRequest = try fixture.transport.decodedRequest(
        CreateWalletRequest.self,
        for: WaasAPI.CreateWallet.urlPath
    )

    #expect(listedWallets.map(\.id) == [existingWallet.id, listedWallet.id])
    #expect(listWalletsRequests.count == 2)
    #expect(listWalletsRequests[0].page == nil)
    #expect(listWalletsRequests[1].page?.cursor == "next")
    #expect(useWalletRequest.walletId == existingWallet.id)
    #expect(usedWallet.wallet.id == existingWallet.id)
    #expect(createWalletRequest.type == nil)
    #expect(createWalletRequest.networkFamily == .evm)
    #expect(createWalletRequest.reference == "reference-1")
    #expect(created.wallet.id == createdWallet.id)
    #expect(fixture.client.walletId == createdWallet.id)
    #expect(fixture.client.activeWallet?.address == createdWallet.address)
    #expect(isEmailAuth(fixture.client.session?.auth))
}

@Test func TestWalletCompleteEmailAuthSignsOutWhenActivationFails() async throws {
    let fixture = makeMockWalletClient()
    try await startTestEmailSignIn(fixture)
    let existingWallet = testWallet(id: "wallet-1", address: "0x1111111111111111111111111111111111111111")
    try fixture.transport.enqueue(
        completeAuthResponse(wallets: [existingWallet]),
        for: WaasAPI.CompleteAuth.urlPath
    )
    fixture.transport.enqueueHTTPError(
        statusCode: 500,
        errorCode: WebRPCErrorKind.internalError.code,
        message: "activation failed",
        for: WaasAPI.UseWallet.urlPath
    )

    do {
        _ = try await fixture.client.completeEmailAuth(code: "123456")
        #expect(Bool(false))
    } catch let error as OMSWalletError {
        #expect(error.code == .requestFailed)
        #expect(error.operation == .walletCompleteEmailAuth)
        #expect(error.status == 500)
    } catch {
        #expect(Bool(false))
    }

    #expect(fixture.client.walletId == "")
    #expect(fixture.client.activeWallet?.address == nil)
    await expectNoEmailSignInInProgress(fixture)
    #expect(fixture.client.session == nil)
    #expect(fixture.signer.clearCallCount == 1)
    #expect(fixture.signer.hasStoredCredential == false)
    #expect(try fixture.storedCredentials() == nil)
}

@Test func TestWalletSignInWithOidcIdTokenCommitsCompletesAndResolvesWallet() async throws {
    let fixture = makeMockWalletClient()
    let idToken = try fakeOidcIdToken()
    let selectedWallet = testWallet(id: "wallet-def", address: "0xdef0000000000000000000000000000000000000")
    try fixture.transport.enqueueCommit(
        verifier: "oidc-verifier-123",
        loginHint: "user@example.com",
        challenge: ""
    )
    try fixture.transport.enqueue(
        completeAuthResponse(
            identity: Identity(
                type: .oidc,
                iss: "https://accounts.google.com",
                sub: "google-sub-123"
            ),
            wallets: [selectedWallet],
            email: "user@example.com"
        ),
        for: WaasAPI.CompleteAuth.urlPath
    )
    try fixture.transport.enqueue(
        UseWalletResponse(wallet: selectedWallet),
        for: WaasAPI.UseWallet.urlPath
    )

    let result = try await fixture.client.signInWithOidcIdToken(
        idToken: idToken,
        issuer: "https://accounts.google.com",
        audience: "demo-web-client-id"
    )
    guard case .walletSelected(let wallet, _, _, _) = result else {
        #expect(Bool(false))
        return
    }

    let commitRequest = try fixture.transport.decodedRequest(
        CommitVerifierRequest.self,
        for: WaasAPI.CommitVerifier.urlPath
    )
    let completeAuthRequest = try fixture.transport.decodedRequest(
        CompleteAuthRequest.self,
        for: WaasAPI.CompleteAuth.urlPath
    )
    let useWalletRequest = try fixture.transport.decodedRequest(
        UseWalletRequest.self,
        for: WaasAPI.UseWallet.urlPath
    )
    let storedCredentials = try fixture.storedCredentials()

    #expect(commitRequest.identityType == .oidc)
    #expect(commitRequest.authMode == .idToken)
    #expect(commitRequest.metadata == [
        "iss": "https://accounts.google.com",
        "aud": "demo-web-client-id",
        "exp": "1910000100"
    ])
    #expect(commitRequest.handle == expectedOidcHandleHash(idToken))
    #expect(completeAuthRequest.identityType == .oidc)
    #expect(completeAuthRequest.authMode == .idToken)
    #expect(completeAuthRequest.verifier == "oidc-verifier-123")
    #expect(completeAuthRequest.answer == idToken)
    #expect(completeAuthRequest.lifetime == 15_552_000)
    #expect(useWalletRequest.walletId == selectedWallet.id)
    #expect(wallet.id == selectedWallet.id)
    #expect(fixture.client.walletId == selectedWallet.id)
    #expect(fixture.client.activeWallet?.address == selectedWallet.address)
    #expect(isOidcAuth(fixture.client.session?.auth, flow: .idToken))
    #expect(isOidcAuth(storedCredentials?.auth, flow: .idToken))
}

@Test func TestWalletSignInWithOidcIdTokenCanReturnManualWalletSelection() async throws {
    let fixture = makeMockWalletClient()
    let availableWallet = testWallet(id: "wallet-def", address: "0xdef0000000000000000000000000000000000000")
    try fixture.transport.enqueueCommit(
        verifier: "oidc-verifier-123",
        loginHint: "user@example.com",
        challenge: ""
    )
    try fixture.transport.enqueue(
        completeAuthResponse(
            identity: Identity(type: .oidc, iss: "https://issuer.example", sub: "oidc-sub-123"),
            wallets: [availableWallet],
            email: "user@example.com"
        ),
        for: WaasAPI.CompleteAuth.urlPath
    )

    let result = try await fixture.client.signInWithOidcIdToken(
        idToken: try fakeOidcIdToken(),
        issuer: "https://issuer.example",
        audience: "demo-web-client-id",
        walletSelection: .manual
    )
    guard case .walletSelection(let pendingSelection) = result else {
        #expect(Bool(false))
        return
    }

    #expect(pendingSelection.walletType == .ethereum)
    #expect(pendingSelection.wallets.map(\.id) == [availableWallet.id])
    #expect(pendingSelection.credential.credentialId == testCredential.credentialId)
    #expect(fixture.client.walletId == "")
    #expect(fixture.client.activeWallet?.address == nil)
    #expect(fixture.client.session == nil)
    #expect(try fixture.storedCredentials() == nil)
    #expect(fixture.transport.requestCount(for: WaasAPI.UseWallet.urlPath) == 0)
    #expect(fixture.transport.requestCount(for: WaasAPI.CreateWallet.urlPath) == 0)
}

@Test func TestWalletSignInWithOidcIdTokenStoresCustomProviderMetadata() async throws {
    let fixture = makeMockWalletClient()
    let selectedWallet = testWallet(id: "wallet-custom-oidc", address: "0xc057000000000000000000000000000000000000")
    try fixture.transport.enqueueCommit(
        verifier: "oidc-verifier-123",
        loginHint: "user@example.com",
        challenge: ""
    )
    try fixture.transport.enqueue(
        completeAuthResponse(
            identity: Identity(type: .oidc, iss: "https://issuer.example", sub: "oidc-sub-123"),
            wallets: [selectedWallet],
            email: "user@example.com"
        ),
        for: WaasAPI.CompleteAuth.urlPath
    )
    try fixture.transport.enqueue(
        UseWalletResponse(wallet: selectedWallet),
        for: WaasAPI.UseWallet.urlPath
    )

    _ = try await fixture.client.signInWithOidcIdToken(
        idToken: try fakeOidcIdToken(),
        issuer: "https://issuer.example",
        audience: "custom-client-id",
        provider: "custom",
        providerLabel: "Custom"
    )
    let storedCredentials = try fixture.storedCredentials()

    #expect(isOidcAuth(
        fixture.client.session?.auth,
        flow: .idToken,
        issuer: "https://issuer.example",
        provider: "custom",
        providerLabel: "Custom"
    ))
    #expect(isOidcAuth(
        storedCredentials?.auth,
        flow: .idToken,
        issuer: "https://issuer.example",
        provider: "custom",
        providerLabel: "Custom"
    ))
}

@Test func TestWalletSignInWithOidcIdTokenClearsPendingRedirectAuth() async throws {
    let fixture = makeMockWalletClient()
    try fixture.oidcRedirectAuthStore.save(
        PendingOIDCRedirectAuth(
            verifier: "stale-verifier",
            challenge: "stale-challenge",
            nonce: "stale-nonce",
            authMode: .authCodePKCE,
            redirectUri: "omsclientswiftdemo://auth/callback",
            issuer: "https://issuer.example",
            provider: nil,
            providerLabel: nil,
            authorizationScope: fixture.projectId,
            walletType: .ethereum,
            walletSelection: nil,
            sessionLifetimeSeconds: nil,
            signerCredentialId: "0xmock-credential",
            signerKeyType: .ecdsaP256Sha256
        )
    )
    let selectedWallet = testWallet(id: "wallet-def", address: "0xdef0000000000000000000000000000000000000")
    try fixture.transport.enqueueCommit(
        verifier: "oidc-verifier-123",
        loginHint: "user@example.com",
        challenge: ""
    )
    try fixture.transport.enqueue(
        completeAuthResponse(
            identity: Identity(type: .oidc, iss: "https://accounts.google.com", sub: "google-sub-123"),
            wallets: [selectedWallet]
        ),
        for: WaasAPI.CompleteAuth.urlPath
    )
    try fixture.transport.enqueue(
        UseWalletResponse(wallet: selectedWallet),
        for: WaasAPI.UseWallet.urlPath
    )

    _ = try await fixture.client.signInWithOidcIdToken(
        idToken: try fakeOidcIdToken(),
        issuer: "https://accounts.google.com",
        audience: "demo-web-client-id"
    )

    #expect(fixture.oidcRedirectAuthStore.pending == nil)
}

@Test func TestWalletSignInWithOidcIdTokenSignsOutWhenCompleteAuthFails() async throws {
    let fixture = makeMockWalletClient()
    try fixture.transport.enqueueCommit(
        verifier: "oidc-verifier-123",
        loginHint: "user@example.com",
        challenge: ""
    )
    fixture.transport.enqueueHTTPError(
        statusCode: 500,
        errorCode: WebRPCErrorKind.identityProviderError.code,
        message: "identity provider error",
        for: WaasAPI.CompleteAuth.urlPath
    )

    do {
        _ = try await fixture.client.signInWithOidcIdToken(
            idToken: try fakeOidcIdToken(),
            issuer: "https://accounts.google.com",
            audience: "demo-web-client-id"
        )
        #expect(Bool(false))
    } catch let error as OMSWalletError {
        #expect(error.code == .requestFailed)
        #expect(error.operation == .walletSignInWithOidcIdToken)
        #expect(error.status == 500)
    } catch {
        #expect(Bool(false))
    }

    #expect(fixture.client.walletId == "")
    #expect(fixture.client.activeWallet?.address == nil)
    await expectNoEmailSignInInProgress(fixture)
    #expect(fixture.client.session == nil)
    #expect(fixture.signer.hasStoredCredential == false)
    #expect(try fixture.storedCredentials() == nil)
}

@Test func TestWalletStartOIDCRedirectAuthCustomGoogleProviderUsesProviderRedirectURI() async throws {
    let fixture = makeMockWalletClient(oidcNonceGenerator: { "nonce-123" })
    try fixture.transport.enqueueCommit(verifier: "oidc-verifier-123", challenge: "pkce-challenge")
    let provider = CustomOIDCProviderConfiguration(
        issuer: "https://accounts.google.com",
        clientID: "913882656162-7l4ofa0ou2hqo90umlkenhdop1f5inba.apps.googleusercontent.com",
        authorizationURL: "https://accounts.google.com/o/oauth2/v2/auth",
        providerRedirectURI: "myapp://google/callback",
        provider: "google",
        providerLabel: "Google",
        scopes: ["openid", "email"]
    )

    let result = try await fixture.client.startOIDCRedirectAuth(
        provider: provider,
        loginHint: "user@example.com"
    )
    let request = try fixture.transport.decodedRequest(
        CommitVerifierRequest.self,
        for: WaasAPI.CommitVerifier.urlPath
    )
    let query = queryParams(result.authorizationURL)
    let decodedState = try decodedOidcState(#require(query["state"]))

    #expect(request.metadata["redirect_uri"] == "myapp://google/callback")
    #expect(query["redirect_uri"] == "myapp://google/callback")
    #expect(query["login_hint"] == "user@example.com")
    #expect(decodedState["redirect_uri"] == nil)
    #expect(fixture.oidcRedirectAuthStore.pending?.redirectUri == "myapp://google/callback")
}

@Test func TestWalletStartOIDCRedirectAuthCommitsVerifierBuildsAuthorizationURLAndStoresPendingAuth() async throws {
    let fixture = makeMockWalletClient(oidcNonceGenerator: { "nonce-123" })
    try fixture.transport.enqueueCommit(
        verifier: "oidc-verifier-123",
        loginHint: "user@example.com",
        challenge: "pkce-challenge"
    )
    let provider = CustomOIDCProviderConfiguration(
        issuer: "https://issuer.example",
        clientID: "client-123",
        authorizationURL: "https://issuer.example/oauth/authorize",
        providerRedirectURI: "https://provider.example/callback",
        authorizeParams: ["prompt": "consent"]
    )
    let result = try await fixture.client.startOIDCRedirectAuth(
        provider: provider,
        authorizeParams: ["prompt": "select_account", "audience": "wallet"]
    )
    let request = try fixture.transport.decodedRequest(
        CommitVerifierRequest.self,
        for: WaasAPI.CommitVerifier.urlPath
    )
    let query = queryParams(result.authorizationURL)
    let state = try #require(query["state"])
    let decodedState = try decodedOidcState(state)

    #expect(request.identityType == .oidc)
    #expect(request.authMode == .authCodePkce)
    #expect(request.metadata["iss"] == "https://issuer.example")
    #expect(request.metadata["aud"] == "client-123")
    #expect(request.metadata["redirect_uri"] == "https://provider.example/callback")
    #expect(uriOriginAndPath(result.authorizationURL) == "https://issuer.example/oauth/authorize")
    #expect(query["client_id"] == "client-123")
    #expect(query["redirect_uri"] == "https://provider.example/callback")
    #expect(query["response_type"] == "code")
    #expect(query["scope"] == nil)
    #expect(!state.isEmpty)
    #expect(query["code_challenge"] == "pkce-challenge")
    #expect(query["code_challenge_method"] == "S256")
    #expect(query["login_hint"] == nil)
    #expect(query["prompt"] == "select_account")
    #expect(query["audience"] == "wallet")
    #expect(decodedState["nonce"] as? String == "nonce-123")
    #expect(decodedState["scope"] as? String == fixture.projectId)
    #expect(decodedState["redirect_uri"] == nil)
    #expect(fixture.oidcRedirectAuthStore.pending?.verifier == "oidc-verifier-123")
    #expect(fixture.oidcRedirectAuthStore.pending?.challenge == "pkce-challenge")
    #expect(fixture.oidcRedirectAuthStore.pending?.nonce == "nonce-123")
    #expect(fixture.oidcRedirectAuthStore.pending?.authMode == .authCodePKCE)
    #expect(fixture.oidcRedirectAuthStore.pending?.redirectUri == "https://provider.example/callback")
    #expect(fixture.oidcRedirectAuthStore.pending?.walletType == .ethereum)
    #expect(fixture.oidcRedirectAuthStore.pending?.walletSelection == nil)
    #expect(fixture.oidcRedirectAuthStore.pending?.sessionLifetimeSeconds == nil)
    #expect(fixture.oidcRedirectAuthStore.pending?.signerCredentialId == "0xmock-credential")
    #expect(fixture.oidcRedirectAuthStore.pending?.signerKeyType == .ecdsaP256Sha256)
}

@Test func TestWalletStartOidcRedirectAuthUsesAppleDefaultsThroughRelay() async throws {
    let fixture = makeMockWalletClient(oidcNonceGenerator: { "nonce-123" })
    try fixture.transport.enqueueCommit(verifier: "oidc-verifier-123", challenge: "pkce-challenge")

    let result = try await fixture.client.startOIDCRedirectAuth(
        provider: OMSRelayOIDCProviders.apple,
        omsRelayReturnURI: "omsclientswiftdemo://auth/callback",
        loginHint: "ignored@example.com"
    )
    let request = try fixture.transport.decodedRequest(
        CommitVerifierRequest.self,
        for: WaasAPI.CommitVerifier.urlPath
    )
    let query = queryParams(result.authorizationURL)
    let decodedState = try decodedOidcState(#require(query["state"]))

    #expect(request.identityType == .oidc)
    #expect(request.authMode == .authCodePkce)
    #expect(request.metadata["iss"] == "https://appleid.apple.com")
    #expect(request.metadata["aud"] == "service.oms.polygon.technology")
    #expect(request.metadata["redirect_uri"] == "https://wallet.example.test/auth/waas/callback/apple")
    #expect(uriOriginAndPath(result.authorizationURL) == "https://appleid.apple.com/auth/authorize")
    #expect(query["client_id"] == "service.oms.polygon.technology")
    #expect(query["redirect_uri"] == "https://wallet.example.test/auth/waas/callback/apple")
    #expect(query["response_type"] == "code")
    #expect(query["response_mode"] == "form_post")
    #expect(query["scope"] == "openid email")
    #expect(query["code_challenge"] == "pkce-challenge")
    #expect(query["code_challenge_method"] == "S256")
    #expect(query["login_hint"] == nil)
    #expect(decodedState["redirect_uri"] as? String == "omsclientswiftdemo://auth/callback")
    #expect(fixture.oidcRedirectAuthStore.pending?.authMode == .authCodePKCE)
    #expect(fixture.oidcRedirectAuthStore.pending?.redirectUri == "omsclientswiftdemo://auth/callback")
}

@Test func TestWalletStartOidcRedirectAuthUsesDerivedRelayForHelperProvider() async throws {
    let fixture = makeMockWalletClient(oidcNonceGenerator: { "nonce-123" })
    try fixture.transport.enqueueCommit(verifier: "oidc-verifier-123", challenge: "pkce-challenge")

    let result = try await fixture.client.startOIDCRedirectAuth(
        provider: OMSRelayOIDCProviders.google,
        omsRelayReturnURI: "omsclientswiftdemo://auth/callback"
    )
    let request = try fixture.transport.decodedRequest(
        CommitVerifierRequest.self,
        for: WaasAPI.CommitVerifier.urlPath
    )
    let query = queryParams(result.authorizationURL)
    let decodedState = try decodedOidcState(#require(query["state"]))

    #expect(request.identityType == .oidc)
    #expect(request.authMode == .authCodePkce)
    #expect(request.metadata["iss"] == "https://accounts.google.com")
    #expect(request.metadata["aud"] == "913882656162-7l4ofa0ou2hqo90umlkenhdop1f5inba.apps.googleusercontent.com")
    #expect(request.metadata["redirect_uri"] == "https://wallet.example.test/auth/waas/callback/google")
    #expect(query["redirect_uri"] == "https://wallet.example.test/auth/waas/callback/google")
    #expect(decodedState["redirect_uri"] as? String == "omsclientswiftdemo://auth/callback")
    #expect(fixture.oidcRedirectAuthStore.pending?.redirectUri == "omsclientswiftdemo://auth/callback")
}

@Test func TestWalletStartOidcRedirectAuthUsesStoredEmailAsGoogleLoginHint() async throws {
    let storedCredentials = StorableCredentials(
        wallet: activeTestWallet("0x1111111111111111111111111111111111111111", id: "wallet-google"),
        signerCredentialId: "0xmock-credential",
        alg: .ecdsaP256Sha256,
        expiresAt: "2099-01-01T00:00:00Z",
        auth: .oidc(
            OMSWalletOidcSessionAuth(
                flow: .redirect,
                issuer: "https://accounts.google.com",
                provider: "google",
                providerLabel: "Google",
                email: "last@example.com"
            )
        ),
        expiryBounds: testExpiryBounds
    )
    let fixture = makeMockWalletClient(
        oidcNonceGenerator: { "nonce-123" },
        currentDate: { Date(timeIntervalSince1970: 1_767_225_599) },
        storedCredentials: storedCredentials
    )
    try fixture.transport.enqueueCommit(verifier: "oidc-verifier-123", challenge: "pkce-challenge")

    let result = try await fixture.client.startOIDCRedirectAuth(
        provider: OMSRelayOIDCProviders.google,
        omsRelayReturnURI: "omsclientswiftdemo://auth/callback"
    )
    let query = queryParams(result.authorizationURL)
    let decodedState = try decodedOidcState(#require(query["state"]))

    #expect(query["redirect_uri"] == "https://wallet.example.test/auth/waas/callback/google")
    #expect(decodedState["redirect_uri"] as? String == "omsclientswiftdemo://auth/callback")
    #expect(query["login_hint"] == "last@example.com")
    #expect(try fixture.storedCredentials() == nil)
}

@Test func TestWalletOidcRedirectAuthCodeModeOmitsPkceAndUsesPendingAuthMode() async throws {
    let fixture = makeMockWalletClient(oidcNonceGenerator: { "nonce-123" })
    let selectedWallet = testWallet(id: "wallet-auth-code", address: "0xa7c0de0000000000000000000000000000000000")
    try fixture.transport.enqueueCommit(verifier: "oidc-verifier-123", challenge: "pkce-challenge")
    try fixture.transport.enqueue(
        completeAuthResponse(
            identity: Identity(type: .oidc, iss: "https://issuer.example", sub: "oidc-sub-123"),
            wallets: [selectedWallet]
        ),
        for: WaasAPI.CompleteAuth.urlPath
    )
    try fixture.transport.enqueue(
        UseWalletResponse(wallet: selectedWallet),
        for: WaasAPI.UseWallet.urlPath
    )
    let provider = CustomOIDCProviderConfiguration(
        issuer: "https://issuer.example",
        clientID: "client-123",
        authorizationURL: "https://issuer.example/oauth/authorize",
        providerRedirectURI: "omsclientswiftdemo://auth/callback",
        scopes: [],
        authorizeParams: [
            "scope": "openid email",
            "code_challenge": "manual-challenge",
            "code_challenge_method": "plain"
        ],
        authMode: .authCode
    )

    let started = try await fixture.client.startOIDCRedirectAuth(
        provider: provider
    )
    let query = queryParams(started.authorizationURL)
    let commitRequest = try fixture.transport.decodedRequest(
        CommitVerifierRequest.self,
        for: WaasAPI.CommitVerifier.urlPath
    )

    #expect(commitRequest.authMode == .authCode)
    #expect(query["scope"] == nil)
    #expect(query["code_challenge"] == nil)
    #expect(query["code_challenge_method"] == nil)
    #expect(fixture.oidcRedirectAuthStore.pending?.authMode == .authCode)

    let result = try await fixture.client.handleOIDCRedirectCallback(
        "omsclientswiftdemo://auth/callback?code=auth-code&state=\(try oidcState(started))"
    )
    guard case .completed(.walletSelected(let wallet, _, _, _)) = result else {
        #expect(Bool(false))
        return
    }
    let completeAuthRequest = try fixture.transport.decodedRequest(
        CompleteAuthRequest.self,
        for: WaasAPI.CompleteAuth.urlPath
    )

    #expect(completeAuthRequest.authMode == .authCode)
    #expect(completeAuthRequest.lifetime == 15_552_000)
    #expect(wallet.id == selectedWallet.id)
}

@Test func TestWalletHandleOidcRedirectCallbackCompletesAuthActivatesWalletAndClearsPendingAuth() async throws {
    let fixture = makeMockWalletClient(oidcNonceGenerator: { "nonce-123" })
    let selectedWallet = testWallet(id: "wallet-def", address: "0xdef0000000000000000000000000000000000000")
    let secondWallet = testWallet(id: "wallet-ghi", address: "0x0b10000000000000000000000000000000000000")
    try fixture.transport.enqueueCommit(
        verifier: "oidc-verifier-123",
        loginHint: "user@example.com",
        challenge: "pkce-challenge"
    )
    try fixture.transport.enqueue(
        completeAuthResponse(
            identity: Identity(type: .oidc, iss: "https://issuer.example", sub: "oidc-sub-123"),
            wallets: [selectedWallet, secondWallet]
        ),
        for: WaasAPI.CompleteAuth.urlPath
    )
    try fixture.transport.enqueue(
        UseWalletResponse(wallet: selectedWallet),
        for: WaasAPI.UseWallet.urlPath
    )
    let started = try await fixture.client.startOIDCRedirectAuth(
        provider: testOIDCProvider
    )

    let result = try await fixture.client.handleOIDCRedirectCallback(
        "omsclientswiftdemo://auth/callback?code=auth-code&state=\(try oidcState(started))&scope=openid"
    )
    guard case .completed(.walletSelected(let wallet, let wallets, _, let credential)) = result else {
        #expect(Bool(false))
        return
    }
    let completeAuthRequest = try fixture.transport.decodedRequest(
        CompleteAuthRequest.self,
        for: WaasAPI.CompleteAuth.urlPath
    )
    let useWalletRequest = try fixture.transport.decodedRequest(
        UseWalletRequest.self,
        for: WaasAPI.UseWallet.urlPath
    )
    let storedCredentials = try fixture.storedCredentials()

    #expect(completeAuthRequest.identityType == .oidc)
    #expect(completeAuthRequest.authMode == .authCodePkce)
    #expect(completeAuthRequest.verifier == "oidc-verifier-123")
    #expect(completeAuthRequest.answer == "auth-code")
    #expect(completeAuthRequest.lifetime == 15_552_000)
    #expect(useWalletRequest.walletId == selectedWallet.id)
    #expect(wallet.address == "0xdef0000000000000000000000000000000000000")
    #expect(wallets.map(\.id) == [selectedWallet.id, secondWallet.id])
    #expect(credential.credentialId == testCredential.credentialId)
    #expect(fixture.client.activeWallet?.address == "0xdef0000000000000000000000000000000000000")
    #expect(fixture.client.walletId == "wallet-def")
    #expect(fixture.oidcRedirectAuthStore.pending == nil)
    #expect(storedCredentials?.wallet.id == "wallet-def")
    #expect(storedCredentials?.wallet.address == "0xdef0000000000000000000000000000000000000")
    #expect(
        isOidcAuth(
            storedCredentials?.auth,
            flow: .redirect,
            issuer: "https://issuer.example",
            provider: nil,
            providerLabel: nil
        )
    )
}

@Test func TestWalletHandleOidcRedirectCallbackCompletesAuthFromFragmentResponseMode() async throws {
    let fixture = makeMockWalletClient(oidcNonceGenerator: { "nonce-123" })
    let selectedWallet = testWallet(id: "wallet-fragment", address: "0xf4a6000000000000000000000000000000000000")
    try fixture.transport.enqueueCommit(
        verifier: "oidc-verifier-123",
        loginHint: "user@example.com",
        challenge: "pkce-challenge"
    )
    try fixture.transport.enqueue(
        completeAuthResponse(
            identity: Identity(type: .oidc, iss: "https://issuer.example", sub: "oidc-sub-123"),
            wallets: [selectedWallet]
        ),
        for: WaasAPI.CompleteAuth.urlPath
    )
    try fixture.transport.enqueue(
        UseWalletResponse(wallet: selectedWallet),
        for: WaasAPI.UseWallet.urlPath
    )
    let started = try await fixture.client.startOIDCRedirectAuth(
        provider: testOIDCProvider,
        authorizeParams: ["response_mode": "fragment"]
    )

    #expect(queryParams(started.authorizationURL)["response_mode"] == "fragment")
    let result = try await fixture.client.handleOIDCRedirectCallback(
        "omsclientswiftdemo://auth/callback#code=fragment-code&state=\(try oidcState(started))&scope=openid"
    )
    guard case .completed(.walletSelected(let wallet, _, _, _)) = result else {
        #expect(Bool(false))
        return
    }
    let completeAuthRequest = try fixture.transport.decodedRequest(
        CompleteAuthRequest.self,
        for: WaasAPI.CompleteAuth.urlPath
    )

    #expect(completeAuthRequest.answer == "fragment-code")
    #expect(wallet.id == selectedWallet.id)
    #expect(fixture.client.walletId == selectedWallet.id)
    #expect(fixture.oidcRedirectAuthStore.pending == nil)
}

@Test func TestWalletHandleOidcRedirectCallbackCanReturnPendingWalletSelectionWithoutActivatingWallet() async throws {
    let fixture = makeMockWalletClient(oidcNonceGenerator: { "nonce-123" })
    let selectedWallet = testWallet(id: "wallet-def", address: "0xdef0000000000000000000000000000000000000")
    let otherTypeWallet = testWallet(
        id: "wallet-other",
        type: .solana,
        address: "0x07e4000000000000000000000000000000000000"
    )
    try fixture.transport.enqueueCommit(
        verifier: "oidc-verifier-123",
        loginHint: "user@example.com",
        challenge: "pkce-challenge"
    )
    try fixture.transport.enqueue(
        completeAuthResponse(
            identity: Identity(type: .oidc, iss: "https://issuer.example", sub: "oidc-sub-123"),
            wallets: [selectedWallet, otherTypeWallet]
        ),
        for: WaasAPI.CompleteAuth.urlPath
    )
    let started = try await fixture.client.startOIDCRedirectAuth(
        provider: testOIDCProvider
    )

    let result = try await fixture.client.handleOIDCRedirectCallback(
        "omsclientswiftdemo://auth/callback?code=auth-code&state=\(try oidcState(started))",
        walletSelection: .manual
    )

    guard case .completed(.walletSelection(let pendingSelection)) = result else {
        #expect(Bool(false))
        return
    }
    #expect(pendingSelection.walletType == .ethereum)
    #expect(pendingSelection.wallets.map(\.id) == ["wallet-def"])
    #expect(pendingSelection.credential.credentialId == testCredential.credentialId)
    #expect(fixture.client.walletId == "")
    #expect(fixture.client.activeWallet?.address == nil)
    #expect(fixture.client.session == nil)
    #expect(fixture.oidcRedirectAuthStore.pending == nil)
    #expect(fixture.transport.requestCount(for: WaasAPI.UseWallet.urlPath) == 0)
    #expect(try fixture.storedCredentials() == nil)
}

@Test func TestWalletHandleOidcRedirectCallbackUsesPendingCompletionPreferences() async throws {
    let fixture = makeMockWalletClient(oidcNonceGenerator: { "nonce-123" })
    let selectedWallet = testWallet(id: "wallet-def", address: "0xdef0000000000000000000000000000000000000")
    let otherTypeWallet = testWallet(
        id: "wallet-other",
        type: .solana,
        address: "0x07e4000000000000000000000000000000000000"
    )
    try fixture.transport.enqueueCommit(
        verifier: "oidc-verifier-123",
        loginHint: "user@example.com",
        challenge: "pkce-challenge"
    )
    try fixture.transport.enqueue(
        completeAuthResponse(
            identity: Identity(type: .oidc, iss: "https://issuer.example", sub: "oidc-sub-123"),
            wallets: [selectedWallet, otherTypeWallet]
        ),
        for: WaasAPI.CompleteAuth.urlPath
    )
    let started = try await fixture.client.startOIDCRedirectAuth(
        provider: testOIDCProvider,
        walletSelection: .manual,
        sessionLifetimeSeconds: 120
    )

    #expect(fixture.oidcRedirectAuthStore.pending?.walletSelection == .manual)
    #expect(fixture.oidcRedirectAuthStore.pending?.sessionLifetimeSeconds == 120)
    let result = try await fixture.client.handleOIDCRedirectCallback(
        "omsclientswiftdemo://auth/callback?code=auth-code&state=\(try oidcState(started))"
    )

    guard case .completed(.walletSelection(let pendingSelection)) = result else {
        #expect(Bool(false))
        return
    }
    let completeAuthRequest = try fixture.transport.decodedRequest(
        CompleteAuthRequest.self,
        for: WaasAPI.CompleteAuth.urlPath
    )

    #expect(completeAuthRequest.lifetime == 120)
    #expect(pendingSelection.wallets.map(\.id) == ["wallet-def"])
    #expect(fixture.transport.requestCount(for: WaasAPI.UseWallet.urlPath) == 0)
    #expect(fixture.oidcRedirectAuthStore.pending == nil)
}

@Test func TestWalletHandleOidcRedirectCallbackOverridesPendingCompletionPreferences() async throws {
    let fixture = makeMockWalletClient(oidcNonceGenerator: { "nonce-123" })
    let selectedWallet = testWallet(id: "wallet-def", address: "0xdef0000000000000000000000000000000000000")
    try fixture.transport.enqueueCommit(
        verifier: "oidc-verifier-123",
        loginHint: "user@example.com",
        challenge: "pkce-challenge"
    )
    try fixture.transport.enqueue(
        completeAuthResponse(
            identity: Identity(type: .oidc, iss: "https://issuer.example", sub: "oidc-sub-123"),
            wallets: [selectedWallet]
        ),
        for: WaasAPI.CompleteAuth.urlPath
    )
    try fixture.transport.enqueue(
        UseWalletResponse(wallet: selectedWallet),
        for: WaasAPI.UseWallet.urlPath
    )
    let started = try await fixture.client.startOIDCRedirectAuth(
        provider: testOIDCProvider,
        walletSelection: .manual,
        sessionLifetimeSeconds: 120
    )

    let result = try await fixture.client.handleOIDCRedirectCallback(
        "omsclientswiftdemo://auth/callback?code=auth-code&state=\(try oidcState(started))",
        walletSelection: .automatic,
        sessionLifetimeSeconds: 300
    )
    guard case .completed(.walletSelected(let wallet, _, _, _)) = result else {
        #expect(Bool(false))
        return
    }
    let completeAuthRequest = try fixture.transport.decodedRequest(
        CompleteAuthRequest.self,
        for: WaasAPI.CompleteAuth.urlPath
    )

    #expect(completeAuthRequest.lifetime == 300)
    #expect(wallet.id == selectedWallet.id)
    #expect(fixture.transport.requestCount(for: WaasAPI.UseWallet.urlPath) == 1)
    #expect(fixture.oidcRedirectAuthStore.pending == nil)
}

/// Follows an ignored callback with the real one and checks it still completes sign-in, which
/// fails if the ignored callback consumed or cleared the pending redirect.
private func expectRealOidcCallbackStillCompletes(
    fixture: MockWalletClientFixture,
    started: StartOIDCRedirectAuthResult
) async throws {
    let selectedWallet = testWallet(id: "wallet-oidc", address: "0x0dc0000000000000000000000000000000000000")
    try fixture.transport.enqueue(
        completeAuthResponse(
            identity: Identity(type: .oidc, iss: "https://issuer.example", sub: "oidc-sub-123"),
            wallets: [selectedWallet]
        ),
        for: WaasAPI.CompleteAuth.urlPath
    )
    try fixture.transport.enqueue(
        UseWalletResponse(wallet: selectedWallet),
        for: WaasAPI.UseWallet.urlPath
    )

    let result = try await fixture.client.handleOIDCRedirectCallback(
        "omsclientswiftdemo://auth/callback?code=auth-code&state=\(try oidcState(started))"
    )

    guard case .completed(.walletSelected(let wallet, _, _, _)) = result else {
        Issue.record("Expected the real OIDC callback to complete, got \(result)")
        return
    }
    #expect(wallet.id == selectedWallet.id)
    #expect(fixture.client.activeWallet?.id == selectedWallet.id)
    #expect(fixture.transport.requestCount(for: WaasAPI.CompleteAuth.urlPath) == 1)
    #expect(fixture.oidcRedirectAuthStore.pending == nil)
}

@Test func TestWalletHandleOidcRedirectCallbackIgnoresUnrelatedCallbackWithoutClearingPendingAuth() async throws {
    let fixture = makeMockWalletClient(oidcNonceGenerator: { "nonce-123" })
    try fixture.transport.enqueueCommit(
        verifier: "oidc-verifier-123",
        loginHint: "user@example.com",
        challenge: "pkce-challenge"
    )
    let started = try await fixture.client.startOIDCRedirectAuth(
        provider: testOIDCProvider
    )

    let result = try await fixture.client.handleOIDCRedirectCallback(
        "otherapp://auth/callback?code=auth-code&state=\(try oidcState(started))"
    )

    guard case .notOIDCRedirectCallback = result else {
        #expect(Bool(false))
        return
    }
    #expect(fixture.oidcRedirectAuthStore.pending?.verifier == "oidc-verifier-123")
    #expect(fixture.oidcRedirectAuthStore.pending?.isConsumed == false)
    #expect(fixture.transport.requestCount(for: WaasAPI.CompleteAuth.urlPath) == 0)

    try await expectRealOidcCallbackStillCompletes(fixture: fixture, started: started)
}

@Test func TestWalletHandleOidcRedirectCallbackIgnoresInvalidStateWithoutClearingPendingAuth() async throws {
    let fixture = makeMockWalletClient(oidcNonceGenerator: { "nonce-123" })
    try fixture.transport.enqueueCommit(
        verifier: "oidc-verifier-123",
        loginHint: "user@example.com",
        challenge: "pkce-challenge"
    )
    let started = try await fixture.client.startOIDCRedirectAuth(
        provider: testOIDCProvider
    )

    let result = try await fixture.client.handleOIDCRedirectCallback(
        "omsclientswiftdemo://auth/callback?code=auth-code&state=not-base64"
    )

    guard case .notOIDCRedirectCallback = result else {
        #expect(Bool(false))
        return
    }
    #expect(fixture.oidcRedirectAuthStore.pending?.verifier == "oidc-verifier-123")
    #expect(fixture.oidcRedirectAuthStore.pending?.isConsumed == false)
    #expect(fixture.transport.requestCount(for: WaasAPI.CompleteAuth.urlPath) == 0)

    try await expectRealOidcCallbackStillCompletes(fixture: fixture, started: started)
}

@Test func TestWalletHandleOIDCRedirectCallbackReturnsNoPendingAuth() async throws {
    let fixture = makeMockWalletClient()

    let result = try await fixture.client.handleOIDCRedirectCallback(
        "omsclientswiftdemo://auth/callback?code=auth-code&state=state"
    )

    guard case .noPendingAuth = result else {
        Issue.record("Expected no pending OIDC auth")
        return
    }
}

@Test func TestWalletHandleOidcRedirectCallbackConsumesPendingAuthWhenCancelled() async throws {
    let fixture = makeMockWalletClient(oidcNonceGenerator: { "nonce-123" })
    let selectedWallet = testWallet(id: "wallet-def", address: "0xdef0000000000000000000000000000000000000")
    try fixture.transport.enqueueCommit(
        verifier: "oidc-verifier-123",
        loginHint: "user@example.com",
        challenge: "pkce-challenge"
    )
    try fixture.transport.enqueue(
        completeAuthResponse(
            identity: Identity(type: .oidc, iss: "https://issuer.example", sub: "oidc-sub-123"),
            wallets: [selectedWallet]
        ),
        for: WaasAPI.CompleteAuth.urlPath
    )
    fixture.transport.enqueueCancellation(for: WaasAPI.UseWallet.urlPath)
    let started = try await fixture.client.startOIDCRedirectAuth(
        provider: testOIDCProvider
    )

    do {
        _ = try await fixture.client.handleOIDCRedirectCallback(
            "omsclientswiftdemo://auth/callback?code=auth-code&state=\(try oidcState(started))"
        )
        #expect(Bool(false))
        return
    } catch is CancellationError {
    } catch {
        #expect(Bool(false))
    }
    #expect(fixture.oidcRedirectAuthStore.pending == nil)
    #expect(fixture.client.walletId == "")
    #expect(fixture.client.activeWallet?.address == nil)
    #expect(fixture.signer.clearCallCount == 2)
    #expect(fixture.signer.hasStoredCredential == false)
}

@Test func TestWalletHandleOidcRedirectCallbackStopsWhenAnotherRedirectReplacesItsRecord() async throws {
    let fixture = makeMockWalletClient(oidcNonceGenerator: { "nonce-123" })
    let wallet = testWallet(id: "wallet-def", address: "0xdef0000000000000000000000000000000000000")
    try fixture.transport.enqueueCommit(verifier: "oidc-verifier-123", challenge: "pkce-challenge")
    try fixture.transport.enqueue(completeAuthResponse(wallets: [wallet]), for: WaasAPI.CompleteAuth.urlPath)
    let started = try await fixture.client.startOIDCRedirectAuth(provider: testOIDCProvider)
    let callbackURL = "omsclientswiftdemo://auth/callback?code=auth-code&state=\(try oidcState(started))"
    let held = fixture.transport.holdNextResponse(for: WaasAPI.CompleteAuth.urlPath)
    let client = fixture.client
    let callback = Task { try await client.handleOIDCRedirectCallback(callbackURL) }
    await held.waitForRequest()

    // Another process sharing the store starts its own redirect.
    let own = try #require(fixture.oidcRedirectAuthStore.pending)
    let newer = PendingOIDCRedirectAuth(
        verifier: "newer-verifier",
        challenge: own.challenge,
        nonce: own.nonce,
        authMode: own.authMode,
        redirectUri: own.redirectUri,
        issuer: own.issuer,
        provider: own.provider,
        providerLabel: own.providerLabel,
        authorizationScope: own.authorizationScope,
        walletType: own.walletType,
        walletSelection: own.walletSelection,
        sessionLifetimeSeconds: own.sessionLifetimeSeconds,
        signerCredentialId: own.signerCredentialId,
        signerKeyType: own.signerKeyType
    )
    try fixture.oidcRedirectAuthStore.save(newer)
    held.open()

    let error = await #expect(throws: OMSWalletError.self) { _ = try await callback.value }
    #expect(error?.localizedDescription.contains("OIDC redirect auth flow is stale.") == true)
    #expect(error?.operation == .walletHandleOIDCRedirectCallback)
    #expect(fixture.transport.requestCount(for: WaasAPI.UseWallet.urlPath) == 0)
    #expect(fixture.client.activeWallet == nil)
    #expect(try fixture.storedCredentials() == nil)
    #expect(fixture.oidcRedirectAuthStore.pending?.verifier == "newer-verifier")
    #expect(fixture.signer.hasStoredCredential)
}

@Test func TestWalletHandleOIDCRedirectCallbackThrowsAndClearsPendingAuthForProviderError() async throws {
    let fixture = makeMockWalletClient(oidcNonceGenerator: { "nonce-123" })
    try fixture.transport.enqueueCommit(
        verifier: "oidc-verifier-123",
        loginHint: "user@example.com",
        challenge: "pkce-challenge"
    )
    let started = try await fixture.client.startOIDCRedirectAuth(
        provider: testOIDCProvider
    )

    do {
        _ = try await fixture.client.handleOIDCRedirectCallback(
            "omsclientswiftdemo://auth/callback?error=access_denied&error_description=User%20cancelled&state=\(try oidcState(started))"
        )
        Issue.record("Expected provider error")
    } catch let error as OMSWalletError {
        #expect(error.code == .signInCancelled)
        #expect(error.operation == .walletHandleOIDCRedirectCallback)
        #expect(error.localizedDescription == "The sign-in was cancelled.")
    }
    #expect(fixture.client.walletId == "")
    #expect(fixture.client.activeWallet?.address == nil)
    #expect(fixture.oidcRedirectAuthStore.pending == nil)
}

@Test func TestWalletHandleOIDCRedirectCallbackThrowsNormalizedBackendError() async throws {
    let fixture = makeMockWalletClient(oidcNonceGenerator: { "nonce-123" })
    try fixture.transport.enqueueCommit(verifier: "oidc-verifier-123", challenge: "pkce-challenge")
    fixture.transport.enqueueHTTPError(
        statusCode: 500,
        errorCode: WebRPCErrorKind.identityProviderError.code,
        message: "identity provider error",
        for: WaasAPI.CompleteAuth.urlPath
    )
    let started = try await fixture.client.startOIDCRedirectAuth(
        provider: testOIDCProvider
    )

    do {
        _ = try await fixture.client.handleOIDCRedirectCallback(
            "omsclientswiftdemo://auth/callback?code=auth-code&state=\(try oidcState(started))"
        )
        Issue.record("Expected backend error")
    } catch let error as OMSWalletError {
        #expect(error.code == .requestFailed)
        #expect(error.operation == .walletHandleOIDCRedirectCallback)
        #expect(error.status == 500)
        #expect(error.upstreamError?.service == .waas)
    }

    #expect(fixture.oidcRedirectAuthStore.pending == nil)
}

@Test func TestWalletPublicMethodsRequireActiveWalletBeforeUsingWalletState() async throws {
    let fixture = makeMockWalletClient()

    await expectNoAuthenticatedWalletSession {
        try await fixture.client.listAccess()
    }
    await expectNoAuthenticatedWalletSession {
        try await fixture.client.listAccessPage()
    }
    await expectNoAuthenticatedWalletSession {
        var iterator = fixture.client.listAccessPages().makeAsyncIterator()
        _ = try await iterator.next()
    }
    await expectNoAuthenticatedWalletSession {
        try await fixture.client.getIdToken()
    }
    await expectNoAuthenticatedWalletSession {
        try await fixture.client.revokeAccess(credentialId: "credential-1")
    }
    await expectNoAuthenticatedWalletSession {
        try await fixture.client.signMessage(network: .amoy, message: "hello")
    }
    await expectNoAuthenticatedWalletSession {
        try await fixture.client.signTypedData(network: .amoy, typedData: .object([:]))
    }
    await expectNoAuthenticatedWalletSession {
        try await fixture.client.sendTransaction(
            network: .amoy,
            to: "0xabc",
            value: "0"
        )
    }
    await expectNoAuthenticatedWalletSession {
        try await fixture.client.sendTransaction(
            network: .amoy,
            request: SendTransactionRequest(to: "0xabc", value: "0")
        )
    }
    await expectNoAuthenticatedWalletSession {
        try await fixture.client.callContract(
            network: .amoy,
            contractAddress: "0xcontract",
            method: "mint",
            args: nil
        )
    }

    let blockedPaths = [
        WaasAPI.ListAccess.urlPath,
        WaasAPI.GetIDToken.urlPath,
        WaasAPI.RevokeAccess.urlPath,
        WaasAPI.SignMessage.urlPath,
        WaasAPI.SignTypedData.urlPath,
        WaasAPI.PrepareEthereumTransaction.urlPath,
        WaasAPI.PrepareEthereumContractCall.urlPath
    ]
    for path in blockedPaths {
        #expect(fixture.transport.requestCount(for: path) == 0)
    }

    let feeSelectorFixture = makeMockWalletClient()
    await expectNoAuthenticatedWalletSession {
        try await feeSelectorFixture.client.sendTransaction(
            network: .amoy,
            to: "0xabc",
            value: "0",
            selectFeeOption: .firstAvailable
        )
    }
    await expectNoAuthenticatedWalletSession {
        try await feeSelectorFixture.client.callContract(
            network: .amoy,
            contractAddress: "0xcontract",
            method: "mint",
            args: nil,
            selectFeeOption: .firstAvailable
        )
    }
    #expect(feeSelectorFixture.transport.requestCount(for: WaasAPI.PrepareEthereumTransaction.urlPath) == 0)
    #expect(feeSelectorFixture.transport.requestCount(for: WaasAPI.PrepareEthereumContractCall.urlPath) == 0)
}

@Test(arguments: [Double.nan, .infinity])
func TestACustomClaimThatIsNotANumberIsRefused(_ number: Double) async throws {
    let fixture = makeMockWalletClient()
    try seedSession(fixture, wallet: activeTestWallet("0x1111111111111111111111111111111111111111", id: "wallet-main"))

    let error = await #expect(throws: OMSWalletError.self) {
        _ = try await fixture.client.getIdToken(customClaims: ["level": .number(number)])
    }

    #expect(error?.code == .validationError)
    #expect(fixture.transport.requestCount(for: WaasAPI.GetIDToken.urlPath) == 0)
}

@Test func TestAccessPagesStayOnTheWalletOfTheFirstPage() async throws {
    let fixture = makeMockWalletClient()
    try seedSession(fixture, wallet: activeTestWallet("0x1111111111111111111111111111111111111111", id: "wallet-main"))
    try fixture.transport.enqueue(
        WaasListAccessResponse(credentials: [], page: WaasPage(cursor: "next")),
        for: WaasAPI.ListAccess.urlPath
    )
    var pages = fixture.client.listAccessPages(pageSize: 1).makeAsyncIterator()
    _ = try await pages.next()

    switchTestWallet(fixture.client, to: activeTestWallet("0x2222222222222222222222222222222222222222", id: "wallet-other"))

    let error = await #expect(throws: OMSWalletError.self) { _ = try await pages.next() }
    #expect(error?.code == .sessionMissing)
    #expect(error?.operation == .walletListAccessPages)
    #expect(fixture.transport.requestCount(for: WaasAPI.ListAccess.urlPath) == 1)
}

@Test func TestWalletListAccessPaginationHelpersUseWaasPages() async throws {
    let fixture = makeMockWalletClient()
    try seedSession(fixture, wallet: activeTestWallet("0x1111111111111111111111111111111111111111", id: "wallet-main"))
    let firstCredential = WaasCredentialInfo(
        credentialId: "credential-1",
        type: .direct,
        expiresAt: "2026-01-01T00:00:00Z",
        isCaller: true
    )
    let secondCredential = WaasCredentialInfo(
        credentialId: "credential-2",
        type: .direct,
        expiresAt: "2026-01-02T00:00:00Z",
        isCaller: false
    )
    let manualCredential = WaasCredentialInfo(
        credentialId: "credential-3",
        type: .direct,
        expiresAt: "2026-01-03T00:00:00Z",
        isCaller: false
    )

    try fixture.transport.enqueue(
        WaasListAccessResponse(credentials: [firstCredential], page: WaasPage(cursor: "next")),
        for: WaasAPI.ListAccess.urlPath
    )
    try fixture.transport.enqueue(
        WaasListAccessResponse(credentials: [secondCredential]),
        for: WaasAPI.ListAccess.urlPath
    )
    try fixture.transport.enqueue(
        WaasListAccessResponse(credentials: [manualCredential], page: WaasPage(cursor: "after-manual")),
        for: WaasAPI.ListAccess.urlPath
    )

    var pages: [AccessGrantPage] = []
    for try await page in fixture.client.listAccessPages(pageSize: 1) {
        pages.append(page)
    }
    let manualPage = try await fixture.client.listAccessPage(pageSize: 2, cursor: "manual")

    // listAccess combines every page into one list.
    try fixture.transport.enqueue(
        WaasListAccessResponse(credentials: [firstCredential], page: WaasPage(cursor: "next")),
        for: WaasAPI.ListAccess.urlPath
    )
    try fixture.transport.enqueue(
        WaasListAccessResponse(credentials: [secondCredential]),
        for: WaasAPI.ListAccess.urlPath
    )
    let combined = try await fixture.client.listAccess(pageSize: 25)
    let listAccessRequests = try fixture.transport.decodedRequests(
        ListAccessRequest.self,
        for: WaasAPI.ListAccess.urlPath
    )

    #expect(pages.count == 2)
    #expect(pages[0].grants.map(\.credential.credentialId) == ["credential-1"])
    #expect(pages[0].page?.cursor == "next")
    #expect(pages[1].grants.map(\.credential.credentialId) == ["credential-2"])
    #expect(pages[1].page?.cursor == nil)
    #expect(manualPage.grants.map(\.credential.credentialId) == ["credential-3"])
    #expect(manualPage.page?.cursor == "after-manual")
    #expect(combined.map(\.credential.credentialId) == ["credential-1", "credential-2"])
    #expect(listAccessRequests.count == 5)
    #expect(listAccessRequests[0].walletId == "wallet-main")
    #expect(listAccessRequests[0].page?.limit == 1)
    #expect(listAccessRequests[0].page?.cursor == nil)
    #expect(listAccessRequests[1].walletId == "wallet-main")
    #expect(listAccessRequests[1].page?.limit == 1)
    #expect(listAccessRequests[1].page?.cursor == "next")
    #expect(listAccessRequests[2].walletId == "wallet-main")
    #expect(listAccessRequests[2].page?.limit == 2)
    #expect(listAccessRequests[2].page?.cursor == "manual")
    #expect(listAccessRequests[3].page?.limit == 25)
    #expect(listAccessRequests[3].page?.cursor == nil)
    #expect(listAccessRequests[4].page?.limit == 25)
    #expect(listAccessRequests[4].page?.cursor == "next")
}

@Test func TestWalletOwnerSmartSessionFlowUsesPublicAndSignedWaasMethods() async throws {
    let fixture = makeMockWalletClient()
    try seedSession(fixture, wallet: activeTestWallet("0x1111111111111111111111111111111111111111", id: "wallet-main"))
    let transfer = WaasGenerated.Grant(
        kind: .nativeTransfer,
        nativeTransfer: WaasGenerated.NativeTransferGrant(
            to: ["0x2222222222222222222222222222222222222222"],
            limit: "100"
        )
    )
    try fixture.transport.enqueue(
        WaasGenerated.InspectCredentialResponse(
            metadata: WaasGenerated.CredentialMetadata(
                appUrl: "https://app.example",
                appName: "Example",
                appLogoUrl: "https://app.example/logo.png",
                custom: ["environment": "test"]
            )
        ),
        for: WaasPublicAPI.InspectCredential.urlPath
    )
    try fixture.transport.enqueue(
        WaasGenerated.AuthorizeRemoteAccessResponse(
            sessionId: "session-1",
            expiry: "2099-01-01T00:00:00Z"
        ),
        for: WaasAPI.AuthorizeRemoteAccess.urlPath
    )
    try fixture.transport.enqueue(
        WaasGenerated.GetSessionResponse(
            session: WaasGenerated.SessionInfo(
                sessionId: "session-1",
                walletId: "wallet-main",
                signerAddress: "0x3333333333333333333333333333333333333333",
                grants: WaasGenerated.Grants(entries: [transfer]),
                chainId: "137",
                expiresAt: "2099-01-01T00:00:00Z"
            )
        ),
        for: WaasAPI.GetSession.urlPath
    )
    try fixture.transport.enqueue(
        WaasGenerated.GetSessionUsageResponse(
            entries: [WaasGenerated.GrantUsage(grant: transfer, used: "25")]
        ),
        for: WaasAPI.GetSessionUsage.urlPath
    )

    let metadata = try await fixture.client.inspectRemoteCredential(credentialId: "remote-credential")
    let authorization = try await fixture.client.authorizeRemoteAccess(
        credentialId: "remote-credential",
        network: .polygon,
        grants: [
            .nativeTransfer(
                to: "0x2222222222222222222222222222222222222222",
                limit: "100"
            )
        ],
        expiresAt: "2099-01-01T00:00:00Z"
    )
    let session = try await fixture.client.getRemoteAccessSession(sessionId: authorization.sessionId)
    let usage = try await fixture.client.getRemoteAccessSessionUsage(
        sessionId: authorization.sessionId,
        network: .polygon
    )
    let inspect = try fixture.transport.decodedRequest(
        WaasGenerated.InspectCredentialRequest.self,
        for: WaasPublicAPI.InspectCredential.urlPath
    )
    let authorize = try fixture.transport.decodedRequest(
        WaasGenerated.AuthorizeRemoteAccessRequest.self,
        for: WaasAPI.AuthorizeRemoteAccess.urlPath
    )

    #expect(metadata.appName == "Example")
    #expect(inspect.scope == fixture.projectId)
    #expect(authorize.walletId == "wallet-main")
    #expect(authorize.chainId == "137")
    #expect(authorization.sessionId == "session-1")
    #expect(session.chainId == 137)
    #expect(session.grants == [.nativeTransfer(to: "0x2222222222222222222222222222222222222222", limit: "100")])
    #expect(usage == [SmartSessionGrantUsage(grant: session.grants[0], used: "25")])
}

@Test func TestWalletSolanaOperationsUseSolanaRequestShapes() async throws {
    let fixture = makeMockWalletClient()
    try seedSession(fixture, wallet: activeTestWallet("3gFktQX6vki5M2DzN8Y1ESPUJ4fJ8o6hVQWf8vYvPypD", id: "solana-wallet"))
    try fixture.transport.enqueue(
        WaasGenerated.SignMessageResponse(signature: "solana-signature"),
        for: WaasAPI.SignMessage.urlPath
    )
    try fixture.transport.enqueue(
        WaasGenerated.IsValidMessageSignatureResponse(isValid: true),
        for: WaasPublicAPI.IsValidMessageSignature.urlPath
    )
    try fixture.transport.enqueue(
        sponsoredPrepareResponse("solana-txn"),
        for: WaasAPI.PrepareSolanaTransfer.urlPath
    )
    try fixture.transport.enqueue(
        ExecuteResponse(status: .executed),
        for: WaasAPI.Execute.urlPath
    )

    let signature = try await fixture.client.signSolanaMessage(message: "hello")
    let valid = try await fixture.client.isValidSolanaMessageSignature(
        walletAddress: fixture.client.activeWallet!.address,
        message: "hello",
        signature: signature
    )
    let transaction = try await fixture.client.sendSolanaTransfer(
        network: .devnet,
        asset: "SOL",
        to: "recipient",
        amount: "1000000",
        waitForStatus: false
    )
    let sign = try fixture.transport.decodedRequest(
        WaasGenerated.SignMessageRequest.self,
        for: WaasAPI.SignMessage.urlPath
    )
    let verify = try fixture.transport.decodedRequest(
        WaasGenerated.IsValidMessageSignatureRequest.self,
        for: WaasPublicAPI.IsValidMessageSignature.urlPath
    )
    let prepare = try fixture.transport.decodedRequest(
        WaasGenerated.PrepareSolanaTransferRequest.self,
        for: WaasAPI.PrepareSolanaTransfer.urlPath
    )

    #expect(sign.network.isEmpty)
    #expect(sign.walletId == "solana-wallet")
    #expect(verify.networkFamily == .solana)
    #expect(verify.network == nil)
    #expect(valid)
    #expect(prepare.network == SolanaNetwork.devnet.rawValue)
    #expect(prepare.asset == "SOL")
    #expect(prepare.amount == "1000000")
    #expect(transaction.txnId == "solana-txn")
    #expect(transaction.statusResolution == .notRequested)
}

@Test func TestWalletSolanaFirstAvailableUsesIndexerBalances() async throws {
    let fixture = makeMockWalletClient()
    try seedSession(fixture, wallet: activeTestWallet("4Nd1mYQbqjVU2aR7cJNPyqW9XjHnBYvWQd7ZxYxvT6uP", id: "solana-wallet"))
    let usdcMint = "4zMMC9srt5Ri5X14GAgXhaHii3GnPAEERYPJgZJDncDU"
    try fixture.indexerBackend.setSolanaBalancesResponse(
        """
        {
          "balances": [
            {
              "network": "solana:devnet",
              "accountAddress": "4Nd1mYQbqjVU2aR7cJNPyqW9XjHnBYvWQd7ZxYxvT6uP",
              "assetType": "native",
              "name": "Solana",
              "symbol": "SOL",
              "decimals": 9,
              "balance": "1000",
              "formattedBalance": "0.000001",
              "verificationStatus": "unknown",
              "verificationSource": "none"
            },
            {
              "network": "solana:devnet",
              "accountAddress": "4Nd1mYQbqjVU2aR7cJNPyqW9XjHnBYvWQd7ZxYxvT6uP",
              "assetType": "fungible-token",
              "tokenProgram": "spl-token",
              "mintAddress": "\(usdcMint)",
              "name": "USD Coin",
              "symbol": "USDC",
              "decimals": 6,
              "balance": "20000",
              "formattedBalance": "0.02",
              "verificationStatus": "verified",
              "verificationSource": "jupiter"
            }
          ],
          "errors": []
        }
        """
    )
    try fixture.transport.enqueue(
        PrepareResponse(
            txnId: "solana-first-available",
            status: .quoted,
            feeOptions: [
                WaasFeeOption(
                    token: WaasFeeToken(
                        network: SolanaNetwork.devnet.rawValue,
                        name: "SOL",
                        symbol: "SOL",
                        type: "native"
                    ),
                    value: "5000",
                    displayValue: "0.000005"
                ),
                WaasFeeOption(
                    token: WaasFeeToken(
                        network: SolanaNetwork.devnet.rawValue,
                        name: "USD Coin",
                        symbol: "USDC",
                        type: "spl",
                        contractAddress: usdcMint
                    ),
                    value: "10000",
                    displayValue: "0.01"
                )
            ],
            sponsored: false,
            expiresAt: "2099-01-01T00:00:00Z"
        ),
        for: WaasAPI.PrepareSolanaTransfer.urlPath
    )
    try fixture.transport.enqueue(
        ExecuteResponse(status: .pending),
        for: WaasAPI.Execute.urlPath
    )

    let result = try await fixture.client.sendSolanaTransfer(
        network: .devnet,
        asset: "SOL",
        to: "recipient",
        amount: "1000000",
        selectFeeOption: .firstAvailable,
        waitForStatus: false
    )
    let execute = try fixture.transport.decodedRequest(
        ExecuteRequest.self,
        for: WaasAPI.Execute.urlPath
    )

    #expect(result.txnId == "solana-first-available")
    #expect(execute.feeOption?.token == "USDC")
    #expect(execute.feeOption?.index == 1)
    #expect(fixture.indexerBackend.solanaBalanceRequestCount == 1)
    #expect(fixture.indexerBackend.solanaBalanceMintAddresses == [usdcMint])
}

@Test func TestWalletSendTransactionDefaultSelectsFirstFeeOptionIdentifierWithoutBalanceLookup() async throws {
    let fixture = makeMockWalletClient()
    try seedSession(fixture, wallet: activeTestWallet("0x1111111111111111111111111111111111111111", id: "wallet-main"))

    try fixture.transport.enqueue(
        PrepareResponse(
            txnId: "txn-1",
            status: .quoted,
            feeOptions: testWaasFeeOptions(),
            sponsored: false,
            expiresAt: "2026-04-27T00:00:00Z"
        ),
        for: WaasAPI.PrepareEthereumTransaction.urlPath
    )
    try fixture.transport.enqueue(
        ExecuteResponse(status: .executed),
        for: WaasAPI.Execute.urlPath
    )
    try fixture.transport.enqueue(
        WaasTransactionStatusResponse(status: .executed, txnHash: "0xdeadbeef"),
        for: WaasAPI.TransactionStatusMethod.urlPath
    )

    let txResult = try await fixture.client.sendTransaction(
        network: .amoy,
        to: "0xabc",
        value: "0"
    )
    let prepareRequest = try fixture.transport.decodedRequest(
        PrepareEthereumTransactionRequest.self,
        for: WaasAPI.PrepareEthereumTransaction.urlPath
    )
    let executeRequest = try fixture.transport.decodedRequest(
        ExecuteRequest.self,
        for: WaasAPI.Execute.urlPath
    )

    #expect(txResult.txnId == "txn-1")
    #expect(txResult.status == .executed)
    #expect(txResult.txnHash == "0xdeadbeef")
    #expect(prepareRequest.mode == .relayer)
    #expect(executeRequest.feeOption?.token == "POL")
    #expect(fixture.indexerBackend.nativeBalanceRequestCount == 0)
    #expect(fixture.indexerBackend.tokenBalanceContractAddresses.isEmpty)
}

@Test func TestWalletGetTransactionStatusKeepsCancellationError() async throws {
    let fixture = makeMockWalletClient()
    try seedSession(fixture, wallet: activeTestWallet("0x1111111111111111111111111111111111111111", id: "wallet-main"))
    fixture.transport.enqueueCancellation(for: WaasAPI.TransactionStatusMethod.urlPath)

    do {
        _ = try await fixture.client.getTransactionStatus(txnId: "txn-cancelled-1")
        #expect(Bool(false), "Expected CancellationError")
    } catch is CancellationError {
    } catch {
        #expect(Bool(false), "Expected CancellationError")
    }
}

@Test func TestWalletSendTransactionFirstAvailableSelectsFirstFundedFeeOption() async throws {
    let fixture = makeMockWalletClient()
    try seedSession(fixture, wallet: activeTestWallet("0x1111111111111111111111111111111111111111", id: "wallet-main"))
    fixture.indexerBackend.setNativeBalance(
        NativeTokenBalance(
            accountAddress: "0x1111111111111111111111111111111111111111",
            name: "POL",
            symbol: "POL",
            balance: "99",
            chainId: 80002
        )
    )
    fixture.indexerBackend.setTokenBalances(
        [
            ContractTokenBalance(
                contractType: "ERC20",
                contractAddress: "0xUSDC",
                accountAddress: "0x1111111111111111111111111111111111111111",
                tokenId: "0",
                balance: "20",
                blockHash: "0xblock",
                blockNumber: 1,
                chainId: 80002
            )
        ],
        for: "0xusdc"
    )

    try fixture.transport.enqueue(
        PrepareResponse(
            txnId: "txn-1",
            status: .quoted,
            feeOptions: testWaasFeeOptions(),
            sponsored: false,
            expiresAt: "2026-04-27T00:00:00Z"
        ),
        for: WaasAPI.PrepareEthereumTransaction.urlPath
    )
    try fixture.transport.enqueue(
        ExecuteResponse(status: .executed),
        for: WaasAPI.Execute.urlPath
    )
    try fixture.transport.enqueue(
        WaasTransactionStatusResponse(status: .executed, txnHash: "0xdeadbeef"),
        for: WaasAPI.TransactionStatusMethod.urlPath
    )

    let txResult = try await fixture.client.sendTransaction(
        network: .amoy,
        to: "0xabc",
        value: "0",
        selectFeeOption: .firstAvailable
    )
    let executeRequest = try fixture.transport.decodedRequest(
        ExecuteRequest.self,
        for: WaasAPI.Execute.urlPath
    )

    #expect(txResult.txnId == "txn-1")
    #expect(txResult.status == .executed)
    #expect(executeRequest.feeOption?.token == "usdc")
    #expect(fixture.indexerBackend.nativeBalanceRequestCount == 1)
    #expect(fixture.indexerBackend.tokenBalanceContractAddresses == ["0xusdc"])
}

@Test func TestWalletSendTransactionFirstAvailableRequiresFundedFeeOption() async throws {
    let fixture = makeMockWalletClient()
    try seedSession(fixture, wallet: activeTestWallet("0x1111111111111111111111111111111111111111", id: "wallet-main"))
    fixture.indexerBackend.setNativeBalance(
        NativeTokenBalance(
            accountAddress: "0x1111111111111111111111111111111111111111",
            name: "POL",
            symbol: "POL",
            balance: "99",
            chainId: 80002
        )
    )
    fixture.indexerBackend.setTokenBalances(
        [
            ContractTokenBalance(
                contractType: "ERC20",
                contractAddress: "0xUSDC",
                accountAddress: "0x1111111111111111111111111111111111111111",
                tokenId: "0",
                balance: "19",
                blockHash: "0xblock",
                blockNumber: 1,
                chainId: 80002
            )
        ],
        for: "0xusdc"
    )

    try fixture.transport.enqueue(
        PrepareResponse(
            txnId: "txn-1",
            status: .quoted,
            feeOptions: testWaasFeeOptions(),
            sponsored: false,
            expiresAt: "2026-04-27T00:00:00Z"
        ),
        for: WaasAPI.PrepareEthereumTransaction.urlPath
    )

    do {
        _ = try await fixture.client.sendTransaction(
            network: .amoy,
            to: "0xabc",
            value: "0",
            selectFeeOption: .firstAvailable
        )
    } catch let error as OMSWalletError {
        #expect(error.code == .feeOptionNotSelected)
        #expect(error.localizedDescription == "No offered fee option is covered by the balance found for this wallet. Nothing was sent. If the wallet has funds, try again.")
        #expect(error.operation == .walletSendTransaction)
        #expect(error.retryable == false)
        #expect(error.txnId == nil)
        #expect(error.underlyingError == nil)
        #expect(fixture.indexerBackend.nativeBalanceRequestCount == 1)
        #expect(fixture.indexerBackend.tokenBalanceContractAddresses == ["0xusdc"])
        #expect(fixture.transport.requestCount(for: WaasAPI.Execute.urlPath) == 0)
        return
    }
    #expect(Bool(false), "Expected feeOptionNotSelected")
}

@Test(arguments: [
    // (fee value override, availableRaw, selected)
    (nil as String?, "not-a-number", false),
    ("not-a-number", "100000", false),
    (nil, "000100", true),
])
func TestFeeOptionSelectorFirstAvailableParsesUnsignedDecimals(
    feeValue: String?,
    availableRaw: String,
    selected: Bool
) async throws {
    let baseFeeOption = testFeeOptions()[0]
    let feeOption = feeValue.map {
        FeeOption(token: baseFeeOption.token, value: $0, displayValue: "invalid")
    } ?? baseFeeOption

    let selection = try await FeeOptionSelector.firstAvailable([
        FeeOptionWithBalance(
            feeOption: feeOption,
            availableRaw: availableRaw
        )
    ])

    if selected {
        #expect(selection?.token == FeeOptionWithBalance(feeOption: feeOption).selection.token)
    } else {
        #expect(selection == nil)
    }
}

@Test func TestFeeBalanceIsNotFormattedWhenTheTokenDecimalsAreUnknown() async throws {
    let fixture = try sendFixture(.request)
    fixture.indexerBackend.setTokenBalances(
        [
            ContractTokenBalance(
                contractType: "ERC20",
                contractAddress: "0xUSDC",
                accountAddress: "0x1111111111111111111111111111111111111111",
                tokenId: "0",
                balance: "2000",
                blockHash: "0xblock",
                blockNumber: 1,
                chainId: 80002
            )
        ],
        for: "0xusdc"
    )
    fixture.transport.reset(WaasAPI.PrepareEthereumTransaction.urlPath)
    try fixture.transport.enqueue(
        PrepareResponse(
            txnId: "txn-1",
            status: .quoted,
            feeOptions: [
                WaasFeeOption(
                    token: WaasFeeToken(
                        network: "amoy", name: "USD Coin", symbol: "USDC", type: "ERC20", contractAddress: "0xUSDC"
                    ),
                    value: "1000",
                    displayValue: "1000"
                )
            ],
            sponsored: false,
            expiresAt: "2099-01-01T00:00:00Z"
        ),
        for: WaasAPI.PrepareEthereumTransaction.urlPath
    )
    let received = LockedBox<FeeOptionWithBalance?>(nil)

    try await SendMethod.request.send(fixture.client, selectFeeOption: .custom { options in
        received.withValue { $0 = options.first }
        return options.first?.selection
    })

    let option = try #require(received.withValue { $0 })
    #expect(option.availableRaw == "2000")
    #expect(option.decimals == nil)
    #expect(option.available == nil)
}

@Test func TestWalletSendTransactionCustomSelectorReceivesFeeOptionBalances() async throws {
    let fixture = makeMockWalletClient()
    try seedSession(fixture, wallet: activeTestWallet("0x1111111111111111111111111111111111111111", id: "wallet-main"))
    fixture.indexerBackend.setNativeBalance(
        NativeTokenBalance(
            accountAddress: "0x1111111111111111111111111111111111111111",
            name: "POL",
            symbol: "POL",
            balance: "100",
            chainId: 80002
        )
    )
    fixture.indexerBackend.setTokenBalances(
        [
            ContractTokenBalance(
                contractType: "ERC20",
                contractAddress: "0xUSDC",
                accountAddress: "0x1111111111111111111111111111111111111111",
                tokenId: "0",
                balance: "2000",
                blockHash: "0xblock",
                blockNumber: 1,
                chainId: 80002
            )
        ],
        for: "0xusdc"
    )

    try fixture.transport.enqueue(
        PrepareResponse(
            txnId: "txn-1",
            status: .quoted,
            feeOptions: testWaasFeeOptions(),
            sponsored: false,
            expiresAt: "2026-04-27T00:00:00Z"
        ),
        for: WaasAPI.PrepareEthereumTransaction.urlPath
    )
    try fixture.transport.enqueue(
        ExecuteResponse(status: .executed),
        for: WaasAPI.Execute.urlPath
    )
    try fixture.transport.enqueue(
        WaasTransactionStatusResponse(status: .executed, txnHash: "0xdeadbeef"),
        for: WaasAPI.TransactionStatusMethod.urlPath
    )

    let txResult = try await fixture.client.sendTransaction(
        network: .amoy,
        request: SendTransactionRequest(to: "0xabc", value: "0", mode: .native),
        selectFeeOption: .custom { feeOptions in
            #expect(feeOptions.count == 2)
            #expect(feeOptions[0].feeOption.token.symbol == "POL")
            #expect(feeOptions[0].balance?.balance == "100")
            #expect(feeOptions[0].available == "0.0000000000000001")
            #expect(feeOptions[0].availableRaw == "100")
            #expect(feeOptions[0].decimals == 18)
            #expect(feeOptions[1].feeOption.token.symbol == "USDC")
            #expect(feeOptions[1].balance?.balance == "2000")
            #expect(feeOptions[1].available == "0.002")
            #expect(feeOptions[1].availableRaw == "2000")
            #expect(feeOptions[1].decimals == 6)
            return feeOptions[1].selection
        }
    )
    let prepareRequest = try fixture.transport.decodedRequest(
        PrepareEthereumTransactionRequest.self,
        for: WaasAPI.PrepareEthereumTransaction.urlPath
    )
    let executeRequest = try fixture.transport.decodedRequest(
        ExecuteRequest.self,
        for: WaasAPI.Execute.urlPath
    )

    #expect(txResult.txnId == "txn-1")
    #expect(txResult.status == .executed)
    #expect(txResult.txnHash == "0xdeadbeef")
    #expect(prepareRequest.mode == .native)
    #expect(executeRequest.feeOption?.token == "usdc")
    #expect(fixture.indexerBackend.nativeBalanceRequestCount == 1)
    #expect(fixture.indexerBackend.tokenBalanceContractAddresses == ["0xusdc"])
}

@Test func TestWalletSendTransactionUnsponsoredCustomSelectorRequiresSelection() async throws {
    let fixture = makeMockWalletClient()
    try seedSession(fixture, wallet: activeTestWallet("0x1111111111111111111111111111111111111111", id: "wallet-main"))

    try fixture.transport.enqueue(
        PrepareResponse(
            txnId: "txn-1",
            status: .quoted,
            feeOptions: testWaasFeeOptions(),
            sponsored: false,
            expiresAt: "2026-04-27T00:00:00Z"
        ),
        for: WaasAPI.PrepareEthereumTransaction.urlPath
    )

    do {
        _ = try await fixture.client.sendTransaction(
            network: .amoy,
            request: SendTransactionRequest(to: "0xabc", value: "0"),
            selectFeeOption: .custom { _ in nil }
        )
        #expect(Bool(false), "Expected no fee option selected error")
    } catch let error as OMSWalletError {
        #expect(error.code == .feeOptionNotSelected)
        #expect(error.localizedDescription == "No fee option was selected. Nothing was sent.")
        #expect(error.operation == .walletSendTransaction)
    } catch {
        #expect(Bool(false), "Expected feeOptionNotSelected")
    }

    #expect(fixture.transport.requestCount(for: WaasAPI.Execute.urlPath) == 0)
}

@Test func TestWalletSendTransactionSponsoredInvokesCustomFeeSelectorWithEmptyOptions() async throws {
    let fixture = makeMockWalletClient()
    try seedSession(fixture, wallet: activeTestWallet("0x1111111111111111111111111111111111111111", id: "wallet-main"))

    try fixture.transport.enqueue(
        PrepareResponse(
            txnId: "txn-1",
            status: .quoted,
            feeOptions: testWaasFeeOptions(),
            sponsored: true,
            expiresAt: "2026-04-27T00:00:00Z"
        ),
        for: WaasAPI.PrepareEthereumTransaction.urlPath
    )
    try fixture.transport.enqueue(
        ExecuteResponse(status: .executed),
        for: WaasAPI.Execute.urlPath
    )
    try fixture.transport.enqueue(
        WaasTransactionStatusResponse(status: .executed),
        for: WaasAPI.TransactionStatusMethod.urlPath
    )

    let receivedOptionCounts = LockedBox<[Int]>([])
    let txResult = try await fixture.client.sendTransaction(
        network: .amoy,
        request: SendTransactionRequest(to: "0xabc", value: "0"),
        selectFeeOption: .custom { feeOptions in
            receivedOptionCounts.withValue { $0.append(feeOptions.count) }
            return nil
        }
    )
    let executeRequest = try fixture.transport.decodedRequest(
        ExecuteRequest.self,
        for: WaasAPI.Execute.urlPath
    )

    #expect(receivedOptionCounts.withValue { $0 } == [0])
    #expect(txResult.txnId == "txn-1")
    #expect(txResult.status == .executed)
    #expect(txResult.txnHash == nil)
    #expect(executeRequest.feeOption == nil)
    #expect(fixture.indexerBackend.nativeBalanceRequestCount == 0)
    #expect(fixture.indexerBackend.tokenBalanceContractAddresses.isEmpty)
}

@Test func TestWalletSendTransactionSponsoredContinuesWithFirstAvailable() async throws {
    let fixture = makeMockWalletClient()
    try seedSession(fixture, wallet: activeTestWallet("0x1111111111111111111111111111111111111111", id: "wallet-main"))

    try fixture.transport.enqueue(
        sponsoredPrepareResponse("txn-1"),
        for: WaasAPI.PrepareEthereumTransaction.urlPath
    )
    try fixture.transport.enqueue(
        ExecuteResponse(status: .executed),
        for: WaasAPI.Execute.urlPath
    )

    let result = try await fixture.client.sendTransaction(
        network: .amoy,
        request: SendTransactionRequest(to: "0xabc", value: "0"),
        selectFeeOption: .firstAvailable,
        waitForStatus: false
    )

    #expect(result.txnId == "txn-1")
    #expect(fixture.transport.requestCount(for: WaasAPI.Execute.urlPath) == 1)
}

@Test func TestWalletSendTransactionSponsoredDoesNotExecuteWhenAcknowledgementThrows() async throws {
    let fixture = makeMockWalletClient()
    try seedSession(fixture, wallet: activeTestWallet("0x1111111111111111111111111111111111111111", id: "wallet-main"))

    try fixture.transport.enqueue(
        sponsoredPrepareResponse("txn-1"),
        for: WaasAPI.PrepareEthereumTransaction.urlPath
    )

    do {
        _ = try await fixture.client.sendTransaction(
            network: .amoy,
            request: SendTransactionRequest(to: "0xabc", value: "0"),
            selectFeeOption: .custom { feeOptions in
                #expect(feeOptions.isEmpty)
                throw CancellationError()
            }
        )
    } catch is CancellationError {
        #expect(fixture.transport.requestCount(for: WaasAPI.Execute.urlPath) == 0)
        return
    }

    #expect(Bool(false), "Expected cancellation")
}

enum SendMethod: CaseIterable {
    case transaction, request, contractCall, solanaTransfer, tronTransaction, tronContractCall

    var walletType: WalletType {
        switch self {
        case .transaction, .request, .contractCall: .ethereum
        case .solanaTransfer: .solana
        case .tronTransaction, .tronContractCall: .tron
        }
    }

    var preparePath: String {
        switch self {
        case .transaction, .request: WaasAPI.PrepareEthereumTransaction.urlPath
        case .contractCall: WaasAPI.PrepareEthereumContractCall.urlPath
        case .solanaTransfer: WaasAPI.PrepareSolanaTransfer.urlPath
        case .tronTransaction: WaasAPI.PrepareTronTransaction.urlPath
        case .tronContractCall: WaasAPI.PrepareTronContractCall.urlPath
        }
    }

    func send(
        _ client: WalletClient,
        selectFeeOption: FeeOptionSelector? = nil,
        onPrepared: (@Sendable (String) async throws -> Void)? = nil
    ) async throws {
        _ = switch self {
        case .transaction:
            try await client.sendTransaction(network: .amoy, to: "0xabc", value: "0", selectFeeOption: selectFeeOption, onPrepared: onPrepared)
        case .request:
            try await client.sendTransaction(
                network: .amoy,
                request: SendTransactionRequest(to: "0xabc", value: "0"),
                selectFeeOption: selectFeeOption,
                onPrepared: onPrepared
            )
        case .contractCall:
            try await client.callContract(
                network: .amoy,
                contractAddress: "0xabc",
                method: "mint",
                selectFeeOption: selectFeeOption,
                onPrepared: onPrepared
            )
        case .solanaTransfer:
            try await client.sendSolanaTransfer(
                network: .devnet,
                asset: "SOL",
                to: "recipient",
                amount: "1",
                selectFeeOption: selectFeeOption,
                onPrepared: onPrepared
            )
        case .tronTransaction:
            try await client.sendTronTransaction(network: .nile, to: "recipient", selectFeeOption: selectFeeOption, onPrepared: onPrepared)
        case .tronContractCall:
            try await client.callTronContract(
                network: .nile,
                contractAddress: "contract",
                method: "mint",
                selectFeeOption: selectFeeOption,
                onPrepared: onPrepared
            )
        }
    }
}

enum KeyFailure: CaseIterable, Sendable {
    case creation, use
}

@Test(arguments: KeyFailure.allCases)
func TestAKeyThatCannotBeCreatedOrUsedIsAStorageError(_ failure: KeyFailure) async throws {
    let signer = MockCredentialSigner()
    let fixture = makeMockWalletClient(signer: signer, authClient: WaasClient(
        baseURL: "https://waas.invalid",
        transport: SignedWaasTransport(
            publishableKey: PublishableKeyHolder("test-publishable-key"),
            scope: "test-project-id",
            signer: { signer },
            attestation: nil
        )
    ))
    if failure == .creation {
        signer.cannotCreateKey = true
    } else {
        signer.cannotSign = true
    }

    let error = await #expect(throws: OMSWalletError.self) {
        try await fixture.client.startEmailAuth(email: "user@example.com")
    }

    #expect(error?.code == .storageError, "\(String(describing: error))")
    #expect(error?.operation == .walletStartEmailAuth)
    #expect(error?.errorDescription?.contains(failure == .creation ? "no key slot" : "key refused") == true)
}

@Test(arguments: SendMethod.allCases)
func TestOnPreparedGetsTheTransactionBeforeItIsSubmitted(_ method: SendMethod) async throws {
    let fixture = try sendFixture(method)
    let prepared = LockedBox<[String]>([])
    let transport = fixture.transport

    try await method.send(fixture.client) { txnId in
        #expect(transport.requestCount(for: WaasAPI.Execute.urlPath) == 0)
        prepared.withValue { $0.append(txnId) }
    }

    #expect(prepared.withValue { $0 } == ["txn-1"])
    #expect(transport.requestCount(for: WaasAPI.Execute.urlPath) == 1)
}

@Test(arguments: SendMethod.allCases)
func TestNothingIsSubmittedWhenOnPreparedThrows(_ method: SendMethod) async throws {
    struct StoreFailed: Error {}
    let fixture = try sendFixture(method)

    let error = await #expect(throws: OMSWalletError.self) {
        try await method.send(fixture.client) { _ in throw StoreFailed() }
    }

    #expect(error?.code == .validationError)
    #expect(error?.underlyingError is StoreFailed)
    #expect(fixture.transport.requestCount(for: WaasAPI.Execute.urlPath) == 0)
}

@Test func TestOnPreparedCancellationPassesThrough() async throws {
    let fixture = try sendFixture(.request)

    await #expect(throws: CancellationError.self) {
        try await SendMethod.request.send(fixture.client) { _ in throw CancellationError() }
    }
    #expect(fixture.transport.requestCount(for: WaasAPI.Execute.urlPath) == 0)
}

@Test func TestAnErrorFromTheFeeSelectorIsAValidationError() async throws {
    let fixture = try sendFixture(.request)
    let thrown = OMSWalletError(code: .requestFailed, message: "the app's own request failed")

    let error = await #expect(throws: OMSWalletError.self) {
        try await SendMethod.request.send(fixture.client, selectFeeOption: .custom { _ in throw thrown })
    }

    #expect(error?.code == .validationError)
    #expect(error?.operation == .walletSendTransaction)
    #expect((error?.underlyingError as? OMSWalletError)?.code == .requestFailed)
    #expect(fixture.transport.requestCount(for: WaasAPI.Execute.urlPath) == 0)
}

private let reservedPrefix = "OMS Wallet reserved message:"
private let reservedPrefixHex = reservedPrefix.utf8.map { String(format: "%02x", $0) }.joined()

@Test(arguments: [
    reservedPrefix, reservedPrefix + " derive a key",
    "0x" + reservedPrefixHex, "0x" + reservedPrefixHex.uppercased() + "00ff"
])
func TestSignMessageRefusesReservedMessages(message: String) async throws {
    let fixture = try sendFixture(.transaction)

    let error = await #expect(throws: OMSWalletError.self) {
        _ = try await fixture.client.signMessage(network: .amoy, message: message)
    }
    #expect(error?.code == .validationError)
    #expect(error?.operation == .walletSignMessage)
    #expect(fixture.transport.requestCount(for: WaasAPI.SignMessage.urlPath) == 0)
}

@Test(arguments: ["OMS Wallet reserved messages", " " + reservedPrefix, "0x" + reservedPrefixHex.dropLast(2)])
func TestSignMessageSignsMessagesThatOnlyResembleReservedOnes(message: String) async throws {
    let fixture = try sendFixture(.transaction)
    try fixture.transport.enqueue(SignMessageResponse(signature: "0xsigned"), for: WaasAPI.SignMessage.urlPath)

    #expect(try await fixture.client.signMessage(network: .amoy, message: message) == "0xsigned")
}

/// Calls whose contract is the active wallet itself, spelled differently from the wallet's address.
enum SelfCall: CaseIterable {
    case transactionData, bareAddressData, contractCall, solanaTransfer, tronData, tronContractCall

    var method: SendMethod {
        switch self {
        case .transactionData, .bareAddressData: .request
        case .contractCall: .contractCall
        case .solanaTransfer: .solanaTransfer
        case .tronData: .tronTransaction
        case .tronContractCall: .tronContractCall
        }
    }

    func send(_ client: WalletClient) async throws {
        let digits = String(repeating: "AB", count: 20)
        _ = switch self {
        case .transactionData, .bareAddressData:
            try await client.sendTransaction(
                network: .amoy,
                request: SendTransactionRequest(
                    to: (self == .transactionData ? "0x" : "") + digits, value: "0", data: "0x1234"
                )
            )
        case .contractCall:
            try await client.callContract(network: .amoy, contractAddress: "0x" + digits, method: "mint")
        case .solanaTransfer:
            try await client.sendSolanaTransfer(network: .devnet, asset: "0X" + digits, to: "recipient", amount: "1")
        case .tronData:
            try await client.sendTronTransaction(network: .nile, to: "0x" + digits, data: "0x")
        case .tronContractCall:
            try await client.callTronContract(network: .nile, contractAddress: "0x" + digits, method: "mint")
        }
    }
}

private let selfAddress = "0x" + String(repeating: "ab", count: 20)

@Test(arguments: SelfCall.allCases)
func TestCallsToTheActiveWalletItselfAreRefused(call: SelfCall) async throws {
    let fixture = try sendFixture(call.method, address: selfAddress)

    let error = await #expect(throws: OMSWalletError.self) {
        try await call.send(fixture.client)
    }
    #expect(error?.code == .validationError)
    #expect(fixture.transport.requestCount(for: call.method.preparePath) == 0)
}

@Test(arguments: [
    (SendMethod.request, nil), (.request, ""), (.request, "0x"), (.tronTransaction, nil), (.tronTransaction, "")
] as [(SendMethod, String?)])
func TestPlainTransferToTheActiveWalletItselfIsSent(method: SendMethod, data: String?) async throws {
    let fixture = try sendFixture(method, address: selfAddress)

    let response = if method == .tronTransaction {
        try await fixture.client.sendTronTransaction(network: .nile, to: selfAddress, value: "1", data: data)
    } else {
        try await fixture.client.sendTransaction(
            network: .amoy,
            request: SendTransactionRequest(to: selfAddress, value: "1", data: data)
        )
    }

    #expect(response.txnId == "txn-1")
    // Empty data is no data, and is not sent.
    let prepare = try fixture.transport.requestObject(for: method.preparePath)
    #expect(prepare["data"] as? String == (data == "0x" ? "0x" : nil))
    #expect((prepare["data"] == nil) == (data != "0x"))
}

enum SessionInterruption: CaseIterable {
    case walletSwitch, signOut

    func apply(to client: WalletClient, walletType: WalletType) throws {
        switch self {
        case .walletSwitch:
            switchTestWallet(client, to: Wallet(id: "wallet-other", type: walletType, address: "0xother", keyOrigin: .enclave))
        case .signOut:
            try client.signOut()
        }
    }
}

private func sendFixture(
    _ method: SendMethod,
    address: String = "0x1111111111111111111111111111111111111111"
) throws -> MockWalletClientFixture {
    let fixture = makeMockWalletClient()
    try seedSession(
        fixture,
        wallet: Wallet(
            id: "wallet-main",
            type: method.walletType,
            address: address,
            keyOrigin: .enclave
        )
    )
    try fixture.transport.enqueue(
        sponsoredPrepareResponse("txn-1"),
        for: method.preparePath
    )
    try fixture.transport.enqueue(ExecuteResponse(status: .executed), for: WaasAPI.Execute.urlPath)
    try fixture.transport.enqueue(
        WaasTransactionStatusResponse(status: .executed),
        for: WaasAPI.TransactionStatusMethod.urlPath
    )
    return fixture
}

private func expectSessionChanged(
    _ fixture: MockWalletClientFixture,
    _ body: () async throws -> Void
) async {
    do {
        try await body()
        Issue.record("Expected a session-changed error")
    } catch let error as OMSWalletError {
        #expect(error.code == .sessionMissing, "\(error)")
        #expect(error.localizedDescription == "Active wallet session changed")
        #expect(error.txnId == nil)
    } catch {
        Issue.record("Expected OMSWalletError, got \(error)")
    }
    #expect(fixture.transport.requestCount(for: WaasAPI.Execute.urlPath) == 0)
}

@Test(arguments: SendMethod.allCases, SessionInterruption.allCases)
func TestSendDoesNotExecuteWhenTheSessionChangesDuringFeeSelection(
    method: SendMethod,
    interruption: SessionInterruption
) async throws {
    let fixture = try sendFixture(method)
    let client = fixture.client

    await expectSessionChanged(fixture) {
        try await method.send(client, selectFeeOption: .custom { _ in
            try interruption.apply(to: client, walletType: method.walletType)
            return nil
        })
    }
}

@Test(arguments: SessionInterruption.allCases)
func TestSendDoesNotExecuteWhenTheSessionChangesDuringPrepare(interruption: SessionInterruption) async throws {
    let method = SendMethod.transaction
    let fixture = try sendFixture(method)
    let prepare = fixture.transport.holdResponses(for: method.preparePath)
    let client = fixture.client
    let send = Task {
        try await method.send(client, selectFeeOption: .custom { _ in nil })
    }
    while fixture.transport.requestCount(for: method.preparePath) == 0 {
        await Task.yield()
    }

    try interruption.apply(to: fixture.client, walletType: method.walletType)
    prepare.open()

    await expectSessionChanged(fixture) { try await send.value }
}

@Test(arguments: SessionInterruption.allCases)
func TestSendDoesNotExecuteWhenTheSessionChangesWhileExecuteWaitsItsTurn(
    interruption: SessionInterruption
) async throws {
    let method = SendMethod.transaction
    let fixture = try sendFixture(method)
    let gate = fixture.client.signedRequestGate
    let credentialId = try fixture.signer.credentialId()
    let client = fixture.client

    await expectSessionChanged(fixture) {
        try await method.send(client, selectFeeOption: .custom { _ in
            // Another signed request holds the turn, so Execute waits for it.
            let release = await gate.hold(credentialId)
            Task {
                while !gate.hasWaiters {
                    await Task.yield()
                }
                try interruption.apply(to: client, walletType: method.walletType)
                release()
            }
            return nil
        })
    }
}

@Test func TestWalletCallContractReturnsSendTransactionResponse() async throws {
    let fixture = makeMockWalletClient()
    try seedSession(fixture, wallet: activeTestWallet("0x1111111111111111111111111111111111111111", id: "wallet-main"))

    try fixture.transport.enqueue(
        PrepareResponse(
            txnId: "txn-contract-1",
            status: .quoted,
            feeOptions: testWaasFeeOptions(),
            sponsored: false,
            expiresAt: "2026-04-27T00:00:00Z"
        ),
        for: WaasAPI.PrepareEthereumContractCall.urlPath
    )
    try fixture.transport.enqueue(
        ExecuteResponse(status: .executed),
        for: WaasAPI.Execute.urlPath
    )
    try fixture.transport.enqueue(
        WaasTransactionStatusResponse(status: .executed, txnHash: "0xcontractdeadbeef"),
        for: WaasAPI.TransactionStatusMethod.urlPath
    )

    let txResult = try await fixture.client.callContract(
        network: .amoy,
        contractAddress: "0xcontract",
        method: "mint",
        args: [AbiArg(type: "address", value: .string("0xrecipient"))],
        mode: .native
    )
    let prepareRequest = try fixture.transport.decodedRequest(
        PrepareEthereumContractCallRequest.self,
        for: WaasAPI.PrepareEthereumContractCall.urlPath
    )
    let executeRequest = try fixture.transport.decodedRequest(
        ExecuteRequest.self,
        for: WaasAPI.Execute.urlPath
    )

    #expect(txResult.txnId == "txn-contract-1")
    #expect(txResult.status == .executed)
    #expect(txResult.txnHash == "0xcontractdeadbeef")
    #expect(txResult.statusResolution == .resolved)
    #expect(prepareRequest.mode == .native)
    #expect(executeRequest.txnId == "txn-contract-1")
    #expect(executeRequest.feeOption?.token == "POL")
}

@Test(arguments: [false, true])
func TestWalletSendTransactionCanSkipStatusPolling(viaCallContract: Bool) async throws {
    let fixture = makeMockWalletClient()
    try seedSession(fixture, wallet: activeTestWallet("0x1111111111111111111111111111111111111111", id: "wallet-main"))

    try fixture.transport.enqueue(
        sponsoredPrepareResponse("txn-no-poll-1"),
        for: viaCallContract
            ? WaasAPI.PrepareEthereumContractCall.urlPath
            : WaasAPI.PrepareEthereumTransaction.urlPath
    )
    try fixture.transport.enqueue(
        ExecuteResponse(status: .pending),
        for: WaasAPI.Execute.urlPath
    )

    let txResult = viaCallContract
        ? try await fixture.client.callContract(
            network: .amoy,
            contractAddress: "0xcontract",
            method: "mint",
            args: [AbiArg(type: "address", value: .string("0xrecipient"))],
            waitForStatus: false
        )
        : try await fixture.client.sendTransaction(
            network: .amoy,
            request: SendTransactionRequest(to: "0xabc", value: "0"),
            waitForStatus: false
        )

    #expect(txResult.txnId == "txn-no-poll-1")
    #expect(txResult.status == .pending)
    #expect(txResult.txnHash == nil)
    #expect(txResult.statusResolution == .notRequested)
    #expect(fixture.transport.requestCount(for: WaasAPI.TransactionStatusMethod.urlPath) == 0)
}

@Test(arguments: [
    WaasGenerated.TransactionStatus.pending,
    .quoted,
    .unknown("future-status"),
])
func TestWalletSendTransactionMarksTimedOutWhenPollingDeadlineExpires(
    status: WaasGenerated.TransactionStatus
) async throws {
    let fixture = makeMockWalletClient()
    try seedSession(fixture, wallet: activeTestWallet("0x1111111111111111111111111111111111111111", id: "wallet-main"))

    try fixture.transport.enqueue(
        sponsoredPrepareResponse("txn-pending-1"),
        for: WaasAPI.PrepareEthereumTransaction.urlPath
    )
    try fixture.transport.enqueue(
        ExecuteResponse(status: .pending),
        for: WaasAPI.Execute.urlPath
    )
    try fixture.transport.enqueue(
        WaasTransactionStatusResponse(status: status),
        for: WaasAPI.TransactionStatusMethod.urlPath
    )

    let txResult = try await fixture.client.sendTransaction(
        network: .amoy,
        request: SendTransactionRequest(to: "0xabc", value: "0"),
        statusPolling: TransactionStatusPollingOptions(
            timeoutMs: 0
        )
    )

    #expect(txResult.txnId == "txn-pending-1")
    #expect(txResult.status == status.sdkValue)
    #expect(txResult.txnHash == nil)
    #expect(txResult.statusResolution == .timedOut)
    #expect(fixture.transport.requestCount(for: WaasAPI.TransactionStatusMethod.urlPath) == 1)
}

@Test func TestStatusPollingIsNotCutShortWhenTheDeviceClockMoves() async throws {
    let polls = LockedBox<MockWaasTransport?>(nil)
    let fixture = makeMockWalletClient(currentDate: {
        // The clock jumps a day ahead once the first status is in.
        let transport = polls.withValue { $0 }
        let hasPolled = transport.map { $0.requestCount(for: WaasAPI.TransactionStatusMethod.urlPath) > 0 } == true
        return Date().addingTimeInterval(hasPolled ? 86_400 : 0)
    })
    try seedSession(fixture, wallet: activeTestWallet("0x1111111111111111111111111111111111111111", id: "wallet-main"))
    polls.withValue { $0 = fixture.transport }
    try fixture.transport.enqueue(sponsoredPrepareResponse("txn-1"), for: WaasAPI.PrepareEthereumTransaction.urlPath)
    try fixture.transport.enqueue(ExecuteResponse(status: .pending), for: WaasAPI.Execute.urlPath)
    for status in [WaasGenerated.TransactionStatus.pending, .executed] {
        try fixture.transport.enqueue(
            WaasTransactionStatusResponse(status: status),
            for: WaasAPI.TransactionStatusMethod.urlPath
        )
    }

    let result = try await fixture.client.sendTransaction(
        network: .amoy,
        request: SendTransactionRequest(to: "0xabc", value: "0"),
        statusPolling: TransactionStatusPollingOptions(timeoutMs: 60_000, fastIntervalMs: 1)
    )

    #expect(result.statusResolution == .resolved)
}

@Test func TestWalletSendTransactionRejectsInvalidPollingOptionsBeforeExecute() async throws {
    let invalidOptions = [
        TransactionStatusPollingOptions(intervalMs: 0),
        TransactionStatusPollingOptions(fastIntervalMs: 0),
        TransactionStatusPollingOptions(fastPollCount: -1)
    ]

    for (index, options) in invalidOptions.enumerated() {
        let fixture = makeMockWalletClient()
        try seedSession(fixture, wallet: activeTestWallet("0x1111111111111111111111111111111111111111", id: "wallet-main"))
        try fixture.transport.enqueue(
            sponsoredPrepareResponse("txn-invalid-polling-\(index)"),
            for: WaasAPI.PrepareEthereumTransaction.urlPath
        )

        do {
            _ = try await fixture.client.sendTransaction(
                network: .amoy,
                request: SendTransactionRequest(to: "0xabc", value: "0"),
                statusPolling: options
            )
            Issue.record("Expected polling option validation error")
        } catch let error as OMSWalletError {
            #expect(error.code == .validationError)
            #expect(error.operation == .walletSendTransaction)
        }

        #expect(fixture.transport.requestCount(for: WaasAPI.Execute.urlPath) == 0)
    }
}

/// The first polled status that ends the wait: a hash before execution, a failure, or a hash for
/// an already executed transaction.
struct TerminalPollCase: Sendable {
    let executed: WaasGenerated.TransactionStatus
    let polled: WaasGenerated.TransactionStatus
    let txnHash: String?
    let status: TransactionStatus
}

@Test(arguments: [
    TerminalPollCase(executed: .pending, polled: .pending, txnHash: "0xsubmitted", status: .pending),
    TerminalPollCase(executed: .pending, polled: .failed, txnHash: nil, status: .failed),
    TerminalPollCase(executed: .executed, polled: .pending, txnHash: "0xfastsubmitted", status: .pending),
])
func TestWalletSendTransactionStopsPollingOnATerminalStatusOrHash(poll: TerminalPollCase) async throws {
    let fixture = makeMockWalletClient()
    try seedSession(fixture, wallet: activeTestWallet("0x1111111111111111111111111111111111111111", id: "wallet-main"))

    try fixture.transport.enqueue(
        sponsoredPrepareResponse("txn-terminal"),
        for: WaasAPI.PrepareEthereumTransaction.urlPath
    )
    try fixture.transport.enqueue(
        ExecuteResponse(status: poll.executed),
        for: WaasAPI.Execute.urlPath
    )
    try fixture.transport.enqueue(
        WaasTransactionStatusResponse(status: poll.polled, txnHash: poll.txnHash),
        for: WaasAPI.TransactionStatusMethod.urlPath
    )

    let txResult = try await fixture.client.sendTransaction(
        network: .amoy,
        request: SendTransactionRequest(to: "0xabc", value: "0")
    )

    #expect(txResult.txnId == "txn-terminal")
    #expect(txResult.status == poll.status)
    #expect(txResult.txnHash == poll.txnHash)
    #expect(txResult.statusResolution == .resolved)
    #expect(fixture.transport.requestCount(for: WaasAPI.TransactionStatusMethod.urlPath) == 1)
}

@Test func TestWalletSendTransactionUnsponsoredWithoutFeeOptionsThrows() async throws {
    let fixture = makeMockWalletClient()
    try seedSession(fixture, wallet: activeTestWallet("0x1111111111111111111111111111111111111111", id: "wallet-main"))

    try fixture.transport.enqueue(
        PrepareResponse(
            txnId: "txn-1",
            status: .quoted,
            feeOptions: [],
            sponsored: false,
            expiresAt: "2026-04-27T00:00:00Z"
        ),
        for: WaasAPI.PrepareEthereumTransaction.urlPath
    )

    do {
        _ = try await fixture.client.sendTransaction(
            network: .amoy,
            request: SendTransactionRequest(to: "0xabc", value: "0")
        )
        #expect(Bool(false), "Expected no fee options error")
    } catch let error as OMSWalletError {
        #expect(error.code == .validationError)
        #expect(error.operation == .walletSendTransaction)
        #expect(error.localizedDescription == "No fee options are available for this transaction.")
    } catch {
        #expect(Bool(false), "Expected OMSWalletError")
    }

    #expect(fixture.transport.requestCount(for: WaasAPI.Execute.urlPath) == 0)
}

let testCredential: WaasCredentialInfo = WaasCredentialInfo(
    credentialId: "0xcredential",
    type: .direct,
    expiresAt: "2099-01-01T00:00:00Z",
    isCaller: true
)

private func expectNoAuthenticatedWalletSession<T>(
    expectedCode: OMSWalletErrorCode = .sessionMissing,
    _ operation: () async throws -> T
) async {
    do {
        _ = try await operation()
        #expect(Bool(false), "Expected no authenticated wallet session error")
    } catch let error as OMSWalletError {
        #expect(error.code == expectedCode)
        #expect(error.operation != nil)
    } catch {
        #expect(Bool(false), "Expected OMSWalletError.sessionMissing")
    }
}

private func expectNoEmailSignInInProgress(_ fixture: MockWalletClientFixture) async {
    await expectNoAuthenticatedWalletSession {
        try await fixture.client.completeEmailAuth(code: "123456")
    }
}


struct MockWalletClientFixture {
    let client: WalletClient
    let transport: MockWaasTransport
    let signer: MockCredentialSigner
    let guestSigner: MockCredentialSigner
    let keychain: InMemoryKeychain
    let environment: OMSWalletEnvironment
    let projectId: String
    let oidcRedirectAuthStore: InMemoryOIDCRedirectAuthStore
    let indexerBackend: MockIndexerBackend
    /// While set, work the client asks to run in the foreground is held and dropped.
    let holdsSessionRead: LockedBox<Bool>

    func storedCredentials() throws -> StorableCredentials? {
        guard let json = try keychain.string(
            forKey: Constants.credentialsStorageKey(environment: environment, scope: projectId)
        ) else {
            return nil
        }
        return try StorableCredentials.from(jsonString: json)
    }
}

/// The default wallet and indexer endpoints used by `makeMockWalletClient`.
let testEnvironment = OMSWalletEnvironment(
    walletApiUrl: "https://wallet.example.test",
    indexerGatewayUrl: "https://indexer.example.test/v1/IndexerGateway/"
)

/// The lifetime cap for seeded and stored test sessions, past every test expiry. Stored records
/// need a valid cap to restore.
let testExpiryBounds = SessionExpiryBounds(ceilingEpochSeconds: 4_102_444_800)!

/// Stores `record` and restores it, as a launch of the app does, but holds the expiry read a
/// restore asks for: the session is active and its expiry has not been read yet.
func seedSession(_ fixture: MockWalletClientFixture, record: StorableCredentials) throws {
    _ = try fixture.keychain.set(
        record.jsonString(),
        forKey: Constants.credentialsStorageKey(environment: fixture.environment, scope: fixture.projectId)
    )
    fixture.holdsSessionRead.withValue { $0 = true }
    defer { fixture.holdsSessionRead.withValue { $0 = false } }
    fixture.client.restoreStoredWalletSession()
    try #require(fixture.client.walletId == record.wallet.id, "The stored session was not restored")
}

/// Seeds an active email session on `wallet`, signed by the fixture's key.
func seedSession(
    _ fixture: MockWalletClientFixture,
    wallet: Wallet,
    expiresAt: String = "2099-01-01T00:00:00Z"
) throws {
    try seedSession(fixture, record: StorableCredentials(
        wallet: wallet,
        signerCredentialId: try fixture.signer.credentialId(),
        alg: fixture.signer.alg,
        expiresAt: expiresAt,
        auth: .email(OMSWalletEmailSessionAuth(email: "user@example.com")),
        expiryBounds: testExpiryBounds
    ))
}

/// Activates `wallet` as a sign-in or a wallet switch does, authenticating the client's session
/// first when it is not.
func activateTestWallet(
    _ wallet: Wallet,
    in fixture: MockWalletClientFixture,
    expiresAt: String = "2099-01-01T00:00:00Z"
) throws {
    let client = fixture.client
    try client.withSessionLock {
        if client.current.signedIn == nil {
            try client.authenticateLocked(SignedIn(
                expiresAt: expiresAt,
                auth: .email(OMSWalletEmailSessionAuth(email: "user@example.com")),
                expiryBounds: testExpiryBounds,
                signerCredentialId: try fixture.signer.credentialId()
            ))
        }
    }
    try client.commitWallet(wallet, to: client.current)
}

/// Makes `wallet` the session's active wallet while one of its requests is in flight, which a
/// wallet activation cannot do at a chosen moment: its own request queues behind that one.
func switchTestWallet(_ client: WalletClient, to wallet: Wallet) {
    client.withSessionLock {
        if case .active(let signedIn, _) = client.current.phase {
            client.current.phase = .active(signedIn, wallet)
        }
    }
}

/// Starts an email sign-in as an app does, leaving the request it made out of the recorded ones.
/// Its code completes against the challenge `challenge`.
func startTestEmailSignIn(
    _ fixture: MockWalletClientFixture,
    lifetimeSeconds: UInt32 = 604_800,
    isolation: isolated (any Actor)? = #isolation
) async throws {
    try fixture.transport.enqueueCommit(verifier: "verifier", challenge: "challenge")
    try await fixture.client.startEmailAuth(email: "user@example.com", sessionLifetimeSeconds: lifetimeSeconds)
    fixture.transport.forgetRequests()
    fixture.signer.resetClearCallCount()
}

final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) {
        self.value = value
    }

    func withValue<T>(_ body: (inout Value) -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body(&value)
    }
}

/// Reads a URL-loading request body, which `URLSession` may deliver as a stream.
func requestBodyData(_ request: URLRequest) -> Data? {
    if let body = request.httpBody {
        return body
    }

    guard let stream = request.httpBodyStream else {
        return nil
    }

    stream.open()
    defer { stream.close() }

    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 1024)

    while true {
        let count = stream.read(&buffer, maxLength: buffer.count)
        if count > 0 {
            data.append(buffer, count: count)
        } else {
            break
        }
    }

    return data
}

func makeMockWalletClient(
    environment: OMSWalletEnvironment = testEnvironment,
    projectId: String = "proj_\(UUID().uuidString)",
    keychain: InMemoryKeychain = InMemoryKeychain(),
    signer: MockCredentialSigner = MockCredentialSigner(),
    guestSigner: MockCredentialSigner = MockCredentialSigner(),
    oidcRedirectAuthStoreOverride: (any OIDCRedirectAuthStore)? = nil,
    oidcNonceGenerator: @escaping () throws -> String = OIDCRedirectAuth.generateNonce,
    currentDate: @escaping () -> Date = Date.init,
    storedCredentials: StorableCredentials? = nil,
    authClient: WaasClient? = nil,
    publicClient: WaasPublicClient? = nil,
    // Runs the session read at once; pass a `ForegroundTrigger` to hold it.
    runWhenActive: @escaping (@escaping @Sendable () -> Void) -> ForegroundActivation.Cancel = { body in
        body()
        return {}
    },
    sleep: @escaping @Sendable (TimeInterval) async -> Void = WalletClient.sleep,
    runWhenProtectedDataAvailable: @escaping (Bool, @escaping @Sendable () -> Void) -> ForegroundActivation.Cancel = { _, _ in
        {}
    },
    prepareTransport: (MockWaasTransport) throws -> Void = { _ in }
) -> MockWalletClientFixture {
    let transport = MockWaasTransport()
    // Restoring a stored session starts a credential refresh, so its responses go in first.
    try? prepareTransport(transport)
    let indexerBackend = MockIndexerBackend()
    let indexerClient = indexerBackend.makeClient(
        publishableKey: "test-publishable-key",
        environment: environment
    )
    let oidcRedirectAuthStore = InMemoryOIDCRedirectAuthStore()
    if let storedCredentials {
        _ = try? keychain.set(
            storedCredentials.jsonString(),
            forKey: Constants.credentialsStorageKey(environment: environment, scope: projectId)
        )
    }
    let credentialSession = WalletCredentialSession(
        environment: environment,
        projectId: projectId,
        keychain: keychain,
        signerFactory: { _, _, _ in signer },
        guestSignerFactory: { _, _, _ in guestSigner }
    )
    let signedClient = WaasClient(
        baseURL: environment.walletApiUrl,
        transport: transport
    )
    let publicClient = publicClient ?? WaasPublicClient(
        baseURL: environment.walletApiUrl,
        transport: transport
    )
    let holdsSessionRead = LockedBox(false)
    let client = WalletClient(
        publishableKeyHolder: PublishableKeyHolder("test-publishable-key"),
        projectId: projectId,
        environment: environment,
        credentialSession: credentialSession,
        signedClient: signedClient,
        authClient: authClient ?? signedClient,
        publicClient: publicClient,
        indexerClient: indexerClient,
        oidcRedirectAuthStore: oidcRedirectAuthStoreOverride ?? oidcRedirectAuthStore,
        oidcNonceGenerator: oidcNonceGenerator,
        currentDate: currentDate,
        runWhenActive: { (body: @escaping @Sendable () -> Void) -> ForegroundActivation.Cancel in
            if holdsSessionRead.withValue({ $0 }) {
                return {}
            }
            return runWhenActive(body)
        },
        sleep: sleep,
        runWhenProtectedDataAvailable: runWhenProtectedDataAvailable
    )
    client.executeResendDelay = { _ in }

    return MockWalletClientFixture(
        client: client,
        transport: transport,
        signer: signer,
        guestSigner: guestSigner,
        keychain: keychain,
        environment: environment,
        projectId: projectId,
        oidcRedirectAuthStore: oidcRedirectAuthStore,
        indexerBackend: indexerBackend,
        holdsSessionRead: holdsSessionRead
    )
}

let testOIDCProvider = CustomOIDCProviderConfiguration(
    issuer: "https://issuer.example",
    clientID: "client-123",
    authorizationURL: "https://issuer.example/oauth/authorize",
    providerRedirectURI: "omsclientswiftdemo://auth/callback"
)

/// A prepared transaction with nothing to pay.
func sponsoredPrepareResponse(_ txnId: String) -> PrepareResponse {
    PrepareResponse(
        txnId: txnId,
        status: .quoted,
        feeOptions: [],
        sponsored: true,
        expiresAt: "2099-01-01T00:00:00Z"
    )
}

func completeAuthResponse(
    identity: Identity = Identity(type: .email, sub: "user@example.com"),
    wallets: [WaasWallet],
    page: WaasPage? = nil,
    email: String? = "user@example.com",
    claimable: [WaasWallet]? = nil,
    credential: WaasCredentialInfo = testCredential
) -> CompleteAuthResponse {
    CompleteAuthResponse(
        identity: identity,
        wallets: wallets,
        page: page,
        email: email,
        claimable: claimable,
        credential: credential
    )
}

func testWallet(
    id: String,
    type: WaasWalletType = .ethereum,
    address: String
) -> WaasWallet {
    let networkFamily: WaasGenerated.NetworkFamily
    switch type {
    case .ethereum:
        networkFamily = .evm
    case .solana:
        networkFamily = .solana
    case .tron:
        networkFamily = .tron
    case .unknown(let value):
        networkFamily = .unknown(value)
    }
    return WaasWallet(
        id: id,
        type: type,
        networkFamily: networkFamily,
        keyOrigin: .enclave,
        address: address
    )
}

/// An SDK `Wallet` for seeding `WalletClient.activeWallet` directly. The type defaults to Ethereum
/// for `0x` addresses and Solana otherwise.
func activeTestWallet(
    _ address: String,
    id: String = "test-wallet",
    type: WalletType? = nil
) -> Wallet {
    Wallet(
        id: id,
        type: type ?? (address.hasPrefix("0x") ? .ethereum : .solana),
        address: address,
        keyOrigin: .enclave
    )
}

func testFeeOptions() -> [FeeOption] {
    [
        FeeOption(
            token: FeeToken(
                network: "polygon",
                name: "Polygon",
                symbol: "POL",
                type: "native",
                decimals: nil,
                logoUrl: "",
                contractAddress: nil,
                tokenId: nil
            ),
            value: "100",
            displayValue: "0.0000000000000001"
        ),
        FeeOption(
            token: FeeToken(
                network: "polygon",
                name: "USD Coin",
                symbol: "USDC",
                type: "erc20",
                decimals: 6,
                logoUrl: "",
                contractAddress: "0xUSDC",
                tokenId: "usdc"
            ),
            value: "20",
            displayValue: "0.002"
        )
    ]
}

func testWaasFeeOptions() -> [WaasFeeOption] {
    testFeeOptions().map { feeOption in
        WaasFeeOption(
            token: WaasFeeToken(
                network: feeOption.token.network,
                name: feeOption.token.name,
                symbol: feeOption.token.symbol,
                type: feeOption.token.type,
                decimals: feeOption.token.decimals,
                logoUrl: feeOption.token.logoUrl,
                contractAddress: feeOption.token.contractAddress,
                tokenId: feeOption.token.tokenId
            ),
            value: feeOption.value,
            displayValue: feeOption.displayValue
        )
    }
}

final class MockIndexerBackend: @unchecked Sendable {
    private struct RecordedBalanceRequest {
        let contractAddresses: [String]
        let chainIds: [Int64]
    }

    private struct GatewayBalancesGroup<Balance: Encodable>: Encodable {
        let chainId: Int64
        let results: [Balance]
    }

    private struct GatewayBalancesResponse: Encodable {
        let page: TokenBalancesPage?
        let nativeBalances: [GatewayBalancesGroup<NativeTokenBalance>]
        let balances: [GatewayBalancesGroup<ContractTokenBalance>]
    }

    private let lock = NSLock()
    private var nativeBalance: NativeTokenBalance?
    private var tokenBalancesByContract: [String: [ContractTokenBalance]] = [:]
    private var balanceRequests: [RecordedBalanceRequest] = []
    private var solanaBalancesResponse = Data(#"{"balances":[],"errors":[]}"#.utf8)
    private var solanaBalanceRequests: [RecordedBalanceRequest] = []
    private var tronBalancesResponse = Data(#"{"balances":[],"errors":[]}"#.utf8)
    private var tronBalanceRequestBodies: [Data] = []

    var nativeBalanceRequestCount: Int {
        withLock { balanceRequests.count }
    }

    var tokenBalanceContractAddresses: [String] {
        withLock {
            balanceRequests.flatMap { request in
                request.contractAddresses.map { $0.lowercased() }
            }
        }
    }

    var solanaBalanceRequestCount: Int {
        withLock { solanaBalanceRequests.count }
    }

    var solanaBalanceMintAddresses: [String] {
        withLock { solanaBalanceRequests.flatMap(\.contractAddresses) }
    }

    var tronBalanceRequestPayloads: [NSDictionary] {
        withLock {
            tronBalanceRequestBodies.compactMap {
                try? JSONSerialization.jsonObject(with: $0) as? NSDictionary
            }
        }
    }

    func makeClient(
        publishableKey: String,
        environment: OMSWalletEnvironment
    ) -> IndexerClient {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockIndexerURLProtocol.self]
        configuration.timeoutIntervalForRequest = 1
        configuration.timeoutIntervalForResource = 1

        let host = MockIndexerURLProtocol.register(backend: self)
        let session = URLSession(configuration: configuration)
        let httpClient = HttpClient(session: session)
        let indexerEnvironment = OMSWalletEnvironment(
            walletApiUrl: environment.walletApiUrl,
            indexerGatewayUrl: "https://\(host)/v1/IndexerGateway/",
            solanaIndexerGatewayUrl: "https://\(host)/v1/SolanaIndexerGateway/",
            tronIndexerGatewayUrl: "https://\(host)/v1/TronIndexerGateway/"
        )

        return IndexerClient(
            publishableKey: publishableKey,
            environment: indexerEnvironment,
            client: httpClient
        )
    }

    func setNativeBalance(_ balance: NativeTokenBalance?) {
        withLock {
            nativeBalance = balance
        }
    }

    func setTokenBalances(_ balances: [ContractTokenBalance], for contractAddress: String) {
        withLock {
            tokenBalancesByContract[contractAddress.lowercased()] = balances
        }
    }

    func setSolanaBalancesResponse(_ body: String) throws {
        let data = Data(body.utf8)
        _ = try JSONSerialization.jsonObject(with: data)
        withLock {
            solanaBalancesResponse = data
        }
    }

    func setTronBalancesResponse(_ body: String) throws {
        let data = Data(body.utf8)
        _ = try JSONSerialization.jsonObject(with: data)
        withLock {
            tronBalancesResponse = data
        }
    }

    func responseBody(for request: URLRequest) -> Data {
        withLock {
            if request.url?.path.contains("/TronIndexerGateway/") == true {
                tronBalanceRequestBodies.append(requestBodyData(request) ?? Data())
                return tronBalancesResponse
            }
            if request.url?.path.contains("/SolanaIndexerGateway/") == true {
                solanaBalanceRequests.append(decodeBalanceRequest(requestBodyData(request)))
                return solanaBalancesResponse
            }
            let requestBody = requestBodyData(request)
            let request = decodeBalanceRequest(requestBody)
            balanceRequests.append(request)
            let tokenBalances = request.contractAddresses.flatMap { contractAddress in
                tokenBalancesByContract[contractAddress.lowercased()] ?? []
            }

            let fallbackChainId = request.chainIds.first
                ?? nativeBalance?.chainId
                ?? tokenBalances.first?.chainId
                ?? Int64(Network.amoy.id)
            let response = GatewayBalancesResponse(
                page: TokenBalancesPage(page: 0, pageSize: 40, more: false),
                nativeBalances: nativeBalance.map {
                    [GatewayBalancesGroup(chainId: $0.chainId, results: [$0])]
                } ?? [],
                balances: tokenBalances.isEmpty
                    ? []
                    : [GatewayBalancesGroup(chainId: tokenBalances.first?.chainId ?? fallbackChainId, results: tokenBalances)]
            )
            return (try? JSONEncoder().encode(response)) ?? Data(#"{"nativeBalances":[],"balances":[]}"#.utf8)
        }
    }

    private func withLock<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    private func decodeBalanceRequest(_ body: Data?) -> RecordedBalanceRequest {
        guard
            let body,
            let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any]
        else {
            return RecordedBalanceRequest(contractAddresses: [], chainIds: [])
        }

        let filter = object["filter"] as? [String: Any]
        return RecordedBalanceRequest(
            contractAddresses: filter?["contractWhitelist"] as? [String] ?? [],
            chainIds: (object["chainIds"] as? [Int] ?? []).map(Int64.init)
        )
    }
}

final class MockIndexerURLProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var backendsByHost: [String: MockIndexerBackend] = [:]

    static func register(backend: MockIndexerBackend) -> String {
        let host = "wallet-indexer-\(UUID().uuidString).test"
        lock.lock()
        defer { lock.unlock() }
        backendsByHost[host] = backend
        return host
    }

    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        let body = Self.backend(for: request)?.responseBody(for: request)
            ?? Data(#"{"nativeBalances":[],"balances":[]}"#.utf8)
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: 200,
            httpVersion: nil,
            headerFields: ["Content-Type": "application/json"]
        )!

        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    private static func backend(for request: URLRequest) -> MockIndexerBackend? {
        guard let host = request.url?.host else {
            return nil
        }
        lock.lock()
        defer { lock.unlock() }
        return backendsByHost[host]
    }

}

private func uriOriginAndPath(_ url: String) -> String {
    guard let components = URLComponents(string: url) else {
        return ""
    }
    let scheme = components.scheme.map { "\($0)://" } ?? ""
    let host = components.host ?? ""
    let port = components.port.map { ":\($0)" } ?? ""
    return "\(scheme)\(host)\(port)\(components.percentEncodedPath)"
}

private func queryParams(_ url: String) -> [String: String] {
    guard let query = URLComponents(string: url)?.percentEncodedQuery else {
        return [:]
    }
    return query
        .split(separator: "&", omittingEmptySubsequences: true)
        .reduce(into: [String: String]()) { result, pair in
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let key = urlDecode(String(parts[0]))
            let value = parts.count > 1 ? urlDecode(String(parts[1])) : ""
            result[key] = value
        }
}

func oidcState(_ result: StartOIDCRedirectAuthResult) throws -> String {
    try #require(queryParams(result.authorizationURL)["state"])
}

private func decodedOidcState(_ value: String) throws -> [String: Any] {
    var base64 = value
        .replacingOccurrences(of: "-", with: "+")
        .replacingOccurrences(of: "_", with: "/")
    let padding = (4 - base64.count % 4) % 4
    base64.append(String(repeating: "=", count: padding))
    let data = try #require(Data(base64Encoded: base64))
    let object = try JSONSerialization.jsonObject(with: data)
    return try #require(object as? [String: Any])
}

private func urlDecode(_ value: String) -> String {
    value
        .replacingOccurrences(of: "+", with: " ")
        .removingPercentEncoding ?? value
}

final class InMemoryKeychain: KeychainManaging {
    private let lock = NSLock()
    private var storage: [String: String] = [:]
    private var locked = false
    private var unreadable: String?

    /// Reads of this key fail; everything else works.
    var unreadableKey: String? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return unreadable
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            unreadable = newValue
        }
    }

    /// While set, every operation fails as the keychain does while the device is locked
    /// (`errSecInteractionNotAllowed` for `WhenUnlocked` items).
    var isLocked: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            return locked
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            locked = newValue
        }
    }

    private func throwIfLockedLocked() throws {
        if locked {
            throw KeychainManager.KeychainError.unhandledError(status: errSecInteractionNotAllowed)
        }
    }

    @discardableResult
    func set(_ value: String, forKey key: String, service: String) throws -> Bool {
        lock.lock()
        defer { lock.unlock() }
        try throwIfLockedLocked()
        storage[storageKey(key: key, service: service)] = value
        return true
    }

    func string(forKey key: String, service: String) throws -> String? {
        lock.lock()
        defer { lock.unlock() }
        try throwIfLockedLocked()
        if key == unreadable {
            throw KeychainManager.KeychainError.unhandledError(status: errSecIO)
        }
        return storage[storageKey(key: key, service: service)]
    }

    @discardableResult
    func delete(forKey key: String, service: String) throws -> Bool {
        lock.lock()
        defer { lock.unlock() }
        try throwIfLockedLocked()
        return storage.removeValue(forKey: storageKey(key: key, service: service)) != nil
    }

    private func storageKey(key: String, service: String) -> String {
        "\(service):\(key)"
    }
}

final class InMemoryOIDCRedirectAuthStore: OIDCRedirectAuthStore, @unchecked Sendable {
    private let lock = NSLock()
    private(set) var pending: PendingOIDCRedirectAuth?
    private var clearFails = false

    var cannotClear: Bool {
        get { lock.withLock { clearFails } }
        set { lock.withLock { clearFails = newValue } }
    }

    func load() throws -> PendingOIDCRedirectAuth? {
        lock.lock()
        defer { lock.unlock() }
        return pending
    }

    func save(_ pending: PendingOIDCRedirectAuth) throws {
        lock.lock()
        defer { lock.unlock() }
        self.pending = pending
    }

    func clear() throws {
        try lock.withLock {
            if clearFails {
                throw TestStorageError.saveFailed
            }
            pending = nil
        }
    }
}

final class MockCredentialSigner: CredentialSigner, @unchecked Sendable {
    let alg: SigningAlgorithm = .ecdsaP256Sha256

    private let lock = NSLock()
    private var credentialAvailable = true
    private var credential = "0xmock-credential"
    private var clearCalls = 0
    private var locked = false
    private var nextNonceHook: (@Sendable () -> Void)?
    private var signHook: (@Sendable () -> Void)?
    private var creationFails = false
    private var signingFails = false

    /// While set, there is no key and none can be created.
    var cannotCreateKey: Bool {
        get { lock.withLock { creationFails } }
        set {
            lock.withLock {
                creationFails = newValue
                credentialAvailable = !newValue
            }
        }
    }

    /// While set, the key is found but signing with it fails.
    var cannotSign: Bool {
        get { lock.withLock { signingFails } }
        set { lock.withLock { signingFails = newValue } }
    }

    /// Run when a request takes its nonce, the first step of signing it.
    var onNextNonce: (@Sendable () -> Void)? {
        get { lock.withLock { nextNonceHook } }
        set { lock.withLock { nextNonceHook = newValue } }
    }

    /// Run when the key signs.
    var onSign: (@Sendable () -> Void)? {
        get { lock.withLock { signHook } }
        set { lock.withLock { signHook = newValue } }
    }

    /// While set, key lookups fail as they do while the device is locked.
    var isLocked: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            return locked
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            locked = newValue
        }
    }

    private func throwIfLockedLocked() throws {
        if locked {
            throw AppleKeychainP256CredentialSigner.SignerError.keyLookupFailed(errSecInteractionNotAllowed)
        }
    }

    /// Replaces the keychain key with a new one, as another process sharing the keychain does when
    /// it signs in again.
    func replaceKey(credentialId: String) {
        lock.lock()
        defer { lock.unlock() }
        credential = credentialId
        credentialAvailable = true
    }

    var hasStoredCredential: Bool {
        lock.lock()
        defer { lock.unlock() }
        return credentialAvailable
    }

    func resetClearCallCount() {
        lock.lock()
        defer { lock.unlock() }
        clearCalls = 0
    }

    var clearCallCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return clearCalls
    }

    func credentialId() throws -> String {
        lock.lock()
        defer { lock.unlock() }
        try throwIfLockedLocked()
        if creationFails {
            throw AppleKeychainP256CredentialSigner.SignerError.keyCreationFailed("no key slot")
        }
        credentialAvailable = true
        return credential
    }

    func nextNonce() throws -> String {
        onNextNonce?()
        return "1"
    }

    func sign(preimage: String) throws -> String {
        onSign?()
        if cannotSign {
            throw AppleKeychainP256CredentialSigner.SignerError.signingFailed("key refused")
        }
        return "0xmock-signature"
    }

    func hasCredential() throws -> Bool {
        lock.lock()
        defer { lock.unlock() }
        try throwIfLockedLocked()
        return credentialAvailable
    }

    func clear() throws {
        lock.lock()
        defer { lock.unlock() }
        try throwIfLockedLocked()
        credentialAvailable = false
        unusableKey = nil
        clearCalls += 1
    }

    private var unusableKey: String?

    /// A stored key the signer will not sign with, as a software key is on an iOS device.
    var unusableKeyCredentialId: String? {
        get {
            lock.lock()
            defer { lock.unlock() }
            return unusableKey
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            unusableKey = newValue
        }
    }

    /// Holds only an unusable key for the current credential, as a device holds a software key
    /// saved before session keys moved to the Secure Enclave.
    func holdOnlyUnusableKey() {
        lock.lock()
        defer { lock.unlock() }
        unusableKey = credential
        credentialAvailable = false
    }

    func unusableKeyCredentialIds() throws -> [String] {
        lock.lock()
        defer { lock.unlock() }
        try throwIfLockedLocked()
        return unusableKey.map { [$0] } ?? []
    }

    func deleteUnusableKeys() throws {
        lock.lock()
        defer { lock.unlock() }
        try throwIfLockedLocked()
        unusableKey = nil
    }
}

struct RecordedWebRPCRequest: Sendable {
    let path: String
    let body: Data
}

enum MockWaasResponse: Sendable {
    case success(Data)
    case httpError(statusCode: Int, body: Data)
    case failure(WebRPCTransportError)
    /// Any other error a transport throws, such as `RequestNotSentError` from signing.
    case thrown(any Error)
    case cancellation
}

final class MockWaasTransport: WebRPCTransport, @unchecked Sendable {
    enum MockError: Error {
        case unexpectedRequest(String)
        case missingRecordedRequest(String, Int)
    }

    private let lock = NSLock()
    private var responses: [String: [MockWaasResponse]] = [:]
    private var recordedRequests: [RecordedWebRPCRequest] = []
    private var gates: [String: MockResponseGate] = [:]
    private var nextGates: [String: MockResponseGate] = [:]

    /// Drops the responses queued for `path`.
    func reset(_ path: String) {
        lock.lock()
        defer { lock.unlock() }
        responses[path] = nil
    }

    func enqueue<T: Encodable>(_ response: T, for path: String) throws {
        let body = try WebRPCJSON.makeEncoder().encode(response)
        lock.lock()
        defer { lock.unlock() }
        responses[path, default: []].append(.success(body))
    }

    func enqueueCommit(verifier: String, loginHint: String? = nil, challenge: String) throws {
        try enqueue(
            CommitVerifierResponse(verifier: verifier, loginHint: loginHint, challenge: challenge),
            for: WaasAPI.CommitVerifier.urlPath
        )
    }

    /// Queues the answers of a sign-in that selects the account's one `wallet`.
    func enqueueSignIn(
        _ wallet: WaasWallet,
        email: String? = "user@example.com",
        credential: WaasCredentialInfo = testCredential
    ) throws {
        try enqueue(
            completeAuthResponse(wallets: [wallet], email: email, credential: credential),
            for: WaasAPI.CompleteAuth.urlPath
        )
        try enqueue(UseWalletResponse(wallet: wallet), for: WaasAPI.UseWallet.urlPath)
    }

    func enqueueHTTPError(
        statusCode: Int,
        errorCode: Int,
        message: String,
        for path: String
    ) {
        let body = Data(
            """
            {"error":"Internal","code":\(errorCode),"msg":"\(message)","cause":"test","status":\(statusCode)}
            """.utf8
        )
        lock.lock()
        defer { lock.unlock() }
        responses[path, default: []].append(.httpError(statusCode: statusCode, body: body))
    }

    func enqueueRawHTTPError(
        statusCode: Int,
        body: Data,
        for path: String
    ) {
        lock.lock()
        defer { lock.unlock() }
        responses[path, default: []].append(.httpError(statusCode: statusCode, body: body))
    }

    private func takeGate(for path: String) -> MockResponseGate? {
        lock.lock()
        defer { lock.unlock() }
        return nextGates.removeValue(forKey: path) ?? gates[path]
    }

    /// Holds every response for `path` until the returned gate opens.
    func holdResponses(for path: String) -> MockResponseGate {
        let gate = MockResponseGate()
        lock.lock()
        defer { lock.unlock() }
        gates[path] = gate
        return gate
    }

    /// Holds the response to the next request for `path` until the returned gate opens.
    func holdNextResponse(for path: String) -> MockResponseGate {
        let gate = MockResponseGate()
        lock.lock()
        defer { lock.unlock() }
        nextGates[path] = gate
        return gate
    }

    func enqueueTransportError(
        _ error: WebRPCTransportError,
        for path: String
    ) {
        lock.lock()
        defer { lock.unlock() }
        responses[path, default: []].append(.failure(error))
    }

    func enqueueError(_ error: any Error, for path: String) {
        lock.lock()
        defer { lock.unlock() }
        responses[path, default: []].append(.thrown(error))
    }

    func enqueueCancellation(for path: String) {
        lock.lock()
        defer { lock.unlock() }
        responses[path, default: []].append(.cancellation)
    }

    func post(
        baseURL: String,
        path: String,
        body: Data,
        headers: [String: String]
    ) async throws -> WebRPCHTTPResponse {
        let response = try recordAndDequeue(
            path: path,
            body: body
        )
        await takeGate(for: path)?.wait()

        switch response {
        case .success(let body):
            return WebRPCHTTPResponse(statusCode: 200, body: body)
        case .httpError(let statusCode, let body):
            return WebRPCHTTPResponse(statusCode: statusCode, body: body)
        case .failure(let error):
            throw error
        case .thrown(let error):
            throw error
        case .cancellation:
            throw CancellationError()
        }
    }

    private func recordAndDequeue(
        path: String,
        body: Data
    ) throws -> MockWaasResponse {
        lock.lock()
        defer { lock.unlock() }
        recordedRequests.append(
            RecordedWebRPCRequest(
                path: path,
                body: body
            )
        )
        guard var queuedResponses = responses[path], !queuedResponses.isEmpty else {
            throw MockError.unexpectedRequest(path)
        }
        let response = queuedResponses.removeFirst()
        responses[path] = queuedResponses
        return response
    }

    func requestCount(for path: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return recordedRequests.filter { $0.path == path }.count
    }

    func decodedRequest<T: Decodable>(
        _ type: T.Type,
        for path: String,
        at index: Int = 0
    ) throws -> T {
        let requests = recordedRequests(for: path)
        guard requests.indices.contains(index) else {
            throw MockError.missingRecordedRequest(path, index)
        }
        return try WebRPCJSON.makeDecoder().decode(T.self, from: requests[index].body)
    }

    /// The raw JSON object of a recorded request body, for asserting exact wire shapes.
    func requestObject(for path: String, at index: Int = 0) throws -> NSDictionary {
        let requests = recordedRequests(for: path)
        guard requests.indices.contains(index),
              let object = try JSONSerialization.jsonObject(with: requests[index].body) as? NSDictionary else {
            throw MockError.missingRecordedRequest(path, index)
        }
        return object
    }

    /// Drops the record of the requests made so far.
    func forgetRequests() {
        lock.lock()
        defer { lock.unlock() }
        recordedRequests = []
    }

    var totalRequestCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return recordedRequests.count
    }

    /// The paths of all recorded requests, in the order they were sent.
    var requestPaths: [String] {
        lock.lock()
        defer { lock.unlock() }
        return recordedRequests.map(\.path)
    }

    func decodedRequests<T: Decodable>(
        _ type: T.Type,
        for path: String
    ) throws -> [T] {
        try recordedRequests(for: path).map {
            try WebRPCJSON.makeDecoder().decode(T.self, from: $0.body)
        }
    }

    private func recordedRequests(for path: String) -> [RecordedWebRPCRequest] {
        lock.lock()
        defer { lock.unlock() }
        return recordedRequests.filter { $0.path == path }
    }
}

final class MockResponseGate: @unchecked Sendable {
    private let lock = NSLock()
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var isReached = false
    private var reachedWaiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        await withCheckedContinuation { continuation in
            lock.lock()
            isReached = true
            let reached = reachedWaiters
            reachedWaiters = []
            if isOpen {
                lock.unlock()
                continuation.resume()
            } else {
                waiters.append(continuation)
                lock.unlock()
            }
            reached.forEach { $0.resume() }
        }
    }

    /// Returns once a request is held here.
    func waitForRequest() async {
        await withCheckedContinuation { continuation in
            lock.lock()
            if isReached {
                lock.unlock()
                continuation.resume()
            } else {
                reachedWaiters.append(continuation)
                lock.unlock()
            }
        }
    }

    func open() {
        lock.lock()
        isOpen = true
        let waiters = self.waiters
        self.waiters = []
        lock.unlock()
        waiters.forEach { $0.resume() }
    }
}

@available(macOS 12.0, iOS 15.0, *)
extension SignedWaasTransport {
    /// Signs with `signer`, attesting when `trustedPcr0s` is given.
    init(
        publishableKey: String,
        scope: String,
        signer: any CredentialSigner,
        trustedPcr0s: Set<String>? = nil,
        session: URLSession = .shared
    ) {
        self.init(
            publishableKey: PublishableKeyHolder(publishableKey),
            scope: scope,
            signer: { signer },
            attestation: trustedPcr0s.map { AttestationRequirement(trustedPcr0s: $0) },
            session: session
        )
    }
}

@Test func TestSignInWithAnUnreadableOidcIdTokenKeepsTheCurrentSession() async throws {
    let fixture = makeMockWalletClient()
    let wallet = testWallet(id: "wallet-existing", address: "0x1111111111111111111111111111111111111111")
    try seedSession(fixture, wallet: activeTestWallet(wallet.address, id: wallet.id))

    await #expect(throws: OMSWalletError.self) {
        try await fixture.client.signInWithOidcIdToken(
            idToken: "not-a-token",
            issuer: "https://accounts.google.com",
            audience: "demo-web-client-id"
        )
    }

    #expect(fixture.client.walletId == wallet.id)
}
