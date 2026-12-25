import Foundation
import Testing
@testable import OMSWallet

struct FakeWaasFixture: @unchecked Sendable {
    let client: WalletClient
    let waas: FakeWaas
    let signer: MockCredentialSigner
    let guestSigner: MockCredentialSigner
    let keychain: InMemoryKeychain
    let environment: OMSWalletEnvironment
    let projectId: String
}

func makeFakeWaasClient(
    keychain: InMemoryKeychain = InMemoryKeychain(),
    signer: MockCredentialSigner = MockCredentialSigner(),
    guestSigner: MockCredentialSigner = MockCredentialSigner(),
    projectId: String = "proj_\(UUID().uuidString)",
    // A relaunched client passes the first one's server, which knows its credential.
    server: FakeWaas? = nil,
    currentDate: @escaping () -> Date = Date.init
) -> FakeWaasFixture {
    if (try? signer.credentialId()) == "0xmock-credential" {
        signer.replaceKey(credentialId: "0xmain-key")
    }
    if (try? guestSigner.credentialId()) == "0xmock-credential" {
        guestSigner.replaceKey(credentialId: "0xguest-key")
    }
    let environment = testEnvironment
    let credentialSession = WalletCredentialSession(
        environment: environment,
        projectId: projectId,
        keychain: keychain,
        signerFactory: { _, _, _ in signer },
        guestSignerFactory: { _, _, _ in guestSigner }
    )
    // WaaS sees the key a request is signed with.
    let waas = server ?? FakeWaas(caller: {
        try? (SignedRequestAttempt.current?.signer ?? credentialSession.signer(for: .main)).credentialId()
    })
    let client = WalletClient(
        publishableKeyHolder: PublishableKeyHolder("test-publishable-key"),
        projectId: projectId,
        environment: environment,
        credentialSession: credentialSession,
        signedClient: WaasClient(baseURL: environment.walletApiUrl, transport: waas),
        authClient: WaasClient(baseURL: environment.walletApiUrl, transport: waas.attesting),
        publicClient: WaasPublicClient(baseURL: environment.walletApiUrl, transport: waas),
        oidcRedirectAuthStore: InMemoryOIDCRedirectAuthStore(),
        currentDate: currentDate,
        runWhenActive: { body in
            body()
            return {}
        },
        runWhenProtectedDataAvailable: { _, _ in {} }
    )
    client.executeResendDelay = { _ in }
    return FakeWaasFixture(
        client: client,
        waas: waas,
        signer: signer,
        guestSigner: guestSigner,
        keychain: keychain,
        environment: environment,
        projectId: projectId
    )
}

private func expectOMSError(
    _ code: OMSWalletErrorCode,
    sourceLocation: SourceLocation = #_sourceLocation,
    _ body: () async throws -> Void
) async {
    do {
        try await body()
        Issue.record("Expected \(code.rawValue)", sourceLocation: sourceLocation)
    } catch let error as OMSWalletError {
        #expect(error.code == code, "\(error)", sourceLocation: sourceLocation)
    } catch {
        Issue.record("Expected OMSWalletError, got \(error)", sourceLocation: sourceLocation)
    }
}

private func signInWithEmail(_ fixture: FakeWaasFixture, email: String = "user@example.com") async throws -> Wallet {
    try await fixture.client.startEmailAuth(email: email)
    guard case .walletSelected(let wallet, _, _, _) = try await fixture.client.completeEmailAuth(code: FakeWaas.emailCode) else {
        throw OMSWalletError(code: .invalidResponse, message: "Expected a selected wallet")
    }
    return wallet
}

private func callbackURL(for authorizationURL: String, redirect: String, code: String = "code-ok") throws -> String {
    let components = try #require(URLComponents(string: authorizationURL))
    let state = try #require(components.queryItems?.first { $0.name == "state" }?.value)
    var callback = try #require(URLComponents(string: redirect))
    callback.queryItems = [URLQueryItem(name: "code", value: code), URLQueryItem(name: "state", value: state)]
    return try #require(callback.string)
}

// MARK: - Attestation

/// Calls that trust what WaaS answers, and so refuse an answer that is not attested.
enum AttestedCall: CaseIterable, Sendable {
    case emailLink, redirectLink, guestLinkStart, guestUpgrade, listWallets, useWallet, createWallet, claimWallet

    var path: String {
        switch self {
        case .emailLink, .redirectLink: WaasAPI.LinkAccount.urlPath
        case .guestLinkStart: WaasAPI.CommitVerifier.urlPath
        case .guestUpgrade: WaasAPI.LinkAndSwitchAccount.urlPath
        case .listWallets: WaasAPI.ListWallets.urlPath
        case .useWallet: WaasAPI.UseWallet.urlPath
        case .createWallet: WaasAPI.CreateWallet.urlPath
        case .claimWallet: WaasAPI.ClaimWallet.urlPath
        }
    }
}

@Test(arguments: AttestedCall.allCases)
func TestAnswersThatAreNotAttestedAreRefused(_ call: AttestedCall) async throws {
    let fixture = makeFakeWaasClient()
    let client = fixture.client
    if call == .guestLinkStart || call == .guestUpgrade {
        try await client.signInAsGuest()
    } else {
        _ = try await signInWithEmail(fixture)
    }
    let walletId = try #require(client.activeWallet?.id)
    let claimable = fixture.waas.addClaimableWallet()
    let provider = CustomOIDCProviderConfiguration.x(clientID: "x-client", providerRedirectURI: "myapp://x-callback")
    var callback = ""
    if call == .emailLink || call == .guestUpgrade {
        try await client.startEmailLink(email: "other@example.com")
    } else if call == .redirectLink {
        let start = try await client.startOIDCRedirectLink(provider: provider)
        callback = try callbackURL(for: start.authorizationURL, redirect: "myapp://x-callback")
    }
    fixture.waas.answerUnattested(call.path)

    await expectOMSError(.attestationVerificationFailed) {
        switch call {
        case .emailLink, .guestUpgrade: try await client.completeEmailLink(code: FakeWaas.emailCode)
        case .redirectLink: _ = try await client.handleOIDCRedirectLinkCallback(callback)
        case .guestLinkStart: try await client.startEmailLink(email: "other@example.com")
        case .listWallets: _ = try await client.listWallets()
        case .useWallet: _ = try await client.useWallet(walletId: walletId)
        case .createWallet: _ = try await client.createWallet(walletType: .ethereum)
        case .claimWallet: _ = try await client.claimWallet(walletId: claimable)
        }
    }
}

// MARK: - Guest mode

@Test func TestGuestKeepsItsWalletAcrossSignOutUntilDeleted() async throws {
    let fixture = makeFakeWaasClient()

    let first = try await fixture.client.signInAsGuest()
    #expect(fixture.client.session?.auth.isGuest == true)
    #expect(fixture.waas.linkedIdentities(first.wallet.id).map(\.type.wireValue) == ["device"])

    // Sign-out keeps the guest key and wallet ID; the next guest sign-in reaches the same wallet.
    try fixture.client.signOut()
    #expect(fixture.guestSigner.hasStoredCredential)
    let second = try await fixture.client.signInAsGuest()
    #expect(second.wallet.id == first.wallet.id)
    #expect(fixture.waas.walletCount() == 1)
    #expect(fixture.waas.requestCount(WaasAPI.CreateWallet.urlPath) == 1)

    // Deleting the guest drops the key and wallet ID: a new key starts a new guest.
    try fixture.client.deleteGuestAccount()
    #expect(fixture.client.session == nil)
    #expect(!fixture.guestSigner.hasStoredCredential)
    fixture.guestSigner.replaceKey(credentialId: "0xguest-key-2")
    let third = try await fixture.client.signInAsGuest()
    #expect(third.wallet.id != first.wallet.id)
}

@Test func TestDeletingTheGuestKeepsAnAccountsPendingWalletSelection() async throws {
    let fixture = makeFakeWaasClient()
    try await fixture.client.startEmailAuth(email: "user@example.com")
    guard case .walletSelection(let selection) = try await fixture.client.completeEmailAuth(
        code: FakeWaas.emailCode,
        walletSelection: .manual
    ) else {
        Issue.record("Expected a pending wallet selection")
        return
    }

    try fixture.client.deleteGuestAccount()

    let created = try await selection.createAndSelectWallet()
    #expect(fixture.client.activeWallet?.id == created.wallet.id)
}

@Test func TestDeletingTheGuestCancelsAGuestSignInThatHasNoWalletYet() async throws {
    let fixture = makeFakeWaasClient()
    let completeAuth = fixture.waas.hold(WaasAPI.CompleteAuth.urlPath)
    let client = fixture.client
    let signIn = Task { try await client.signInAsGuest() }
    await completeAuth.waitForRequest()

    try fixture.client.deleteGuestAccount()
    completeAuth.release()

    await #expect(throws: OMSWalletError.self) { _ = try await signIn.value }
    #expect(fixture.client.session == nil)
    #expect(!fixture.guestSigner.hasStoredCredential)
    #expect(fixture.waas.walletCount() == 0)
}

@Test func TestGuestSignInFailsWhenItsSavedWalletCannotBeRead() async throws {
    let fixture = makeFakeWaasClient()
    let guest = try await fixture.client.signInAsGuest()
    try fixture.client.signOut()
    let signIns = fixture.waas.requestCount(WaasAPI.CompleteAuth.urlPath)
    let guestKey = Constants.guestStorageKey(environment: fixture.environment, scope: fixture.projectId)
    fixture.keychain.unreadableKey = guestKey

    await expectOMSError(.storageError) { _ = try await fixture.client.signInAsGuest() }
    #expect(fixture.waas.requestCount(WaasAPI.CompleteAuth.urlPath) == signIns)
    #expect(fixture.client.session == nil)

    // Once it can be read again, the guest reaches the same wallet.
    fixture.keychain.unreadableKey = nil
    #expect(try await fixture.client.signInAsGuest().wallet.id == guest.wallet.id)

    // A record whose content cannot be decoded is ignored and written again.
    try fixture.client.signOut()
    try fixture.keychain.set("not json", forKey: guestKey)
    #expect(try await fixture.client.signInAsGuest().wallet.id == guest.wallet.id)
}

@Test func TestWalletImportSignsWithTheGuestKeyWhileAGuestIsSignedIn() async throws {
    let fixture = makeFakeWaasClient()
    let client = fixture.client
    // The key WaaS saw on an import request, which the fake server does not answer.
    func importKey() async -> String? {
        _ = try? await client.getWalletImportRecipientKey(cipherSuite: .p256Sha256Aes256Gcm)
        return fixture.waas.callers(of: WaasAPI.GetRecipientKey.urlPath).last
    }

    try await client.signInAsGuest()
    #expect(await importKey() == "0xguest-key")

    try await client.startEmailLink(email: "guest@example.com")
    try await client.completeEmailLink(code: FakeWaas.emailCode)
    // The upgraded session keeps the guest key, and so does wallet import.
    #expect(client.session?.auth.email == "guest@example.com")
    #expect(await importKey() == "0xguest-key")

    try client.signOut()
    try await client.startEmailAuth(email: "guest@example.com")
    #expect(fixture.waas.callers(of: WaasAPI.CommitVerifier.urlPath).last == "0xmain-key")
}

@Test func TestRestoredGuestSessionSignsWithTheGuestKey() async throws {
    let first = makeFakeWaasClient()
    _ = try await first.client.signInAsGuest()

    // A new launch restores the guest session from the keychain.
    let relaunched = makeFakeWaasClient(
        keychain: first.keychain,
        signer: first.signer,
        guestSigner: first.guestSigner,
        projectId: first.projectId,
        server: first.waas
    )
    #expect(relaunched.client.session?.auth.isGuest == true)
    _ = try await relaunched.client.signMessage(network: .polygon, message: "hello")

    #expect(first.waas.callers(of: WaasAPI.SignMessage.urlPath) == ["0xguest-key"])
}

@Test func TestGuestCannotRevokeItsOwnAccess() async throws {
    let fixture = makeFakeWaasClient()
    _ = try await fixture.client.signInAsGuest()

    await expectOMSError(.validationError) {
        try await fixture.client.revokeAccess(credentialId: "0xguest-key")
    }
    #expect(fixture.waas.requestCount(WaasAPI.RevokeAccess.urlPath) == 0)
    #expect(fixture.client.session?.auth.isGuest == true)
}

@Test func TestGuestWhoseStoredWalletIsUnreachableGetsNoNewWallet() async throws {
    let fixture = makeFakeWaasClient()
    let guest = try await fixture.client.signInAsGuest()
    try await fixture.client.startEmailLink(email: "user@example.com")
    try await fixture.client.completeEmailLink(code: FakeWaas.emailCode)
    try fixture.client.signOut()

    // The upgrade on another device left this device's guest record behind.
    try fixture.client.credentialSession.saveGuestRecord(
        WalletCredentialSession.GuestRecord(walletIds: ["ethereum": guest.wallet.id])
    )
    fixture.guestSigner.replaceKey(credentialId: "0xguest-key")
    await expectOMSError(.guestWalletUnreachable) {
        _ = try await fixture.client.signInAsGuest()
    }
    #expect(fixture.waas.walletCount() == 1)
    #expect(fixture.client.session == nil)
    #expect(fixture.guestSigner.hasStoredCredential)
}

@Test func TestGuestSignsInAgainWhenWaasRejectsItsCredential() async throws {
    let fixture = makeFakeWaasClient()
    let guest = try await fixture.client.signInAsGuest()
    let signIns = fixture.waas.requestCount(WaasAPI.CompleteAuth.urlPath)
    fixture.waas.expireCredential("0xguest-key")

    // The call fails with WaaS's answer; the session continues with a new credential.
    await expectOMSError(.requestFailed) {
        _ = try await fixture.client.signMessage(network: .polygon, message: "hello")
    }
    #expect(fixture.waas.requestCount(WaasAPI.CompleteAuth.urlPath) == signIns + 1)
    #expect(fixture.client.activeWallet?.id == guest.wallet.id)
    #expect(fixture.client.session?.auth.isGuest == true)
    #expect(try await fixture.client.signMessage(network: .polygon, message: "hello") == "0xsigned")
}

@Test func TestGuestSessionEndsWhenItsKeyIsGone() async throws {
    let fixture = makeFakeWaasClient()
    _ = try await fixture.client.signInAsGuest()
    try fixture.guestSigner.clear()
    fixture.waas.expireCredential("0xguest-key")

    await expectOMSError(.sessionExpired) {
        _ = try await fixture.client.signMessage(network: .polygon, message: "hello")
    }
    #expect(fixture.client.session == nil)
}

private func captureOMSError(
    isolation: isolated (any Actor)? = #isolation,
    _ body: () async throws -> Void
) async -> OMSWalletError? {
    do {
        try await body()
        return nil
    } catch {
        return error as? OMSWalletError
    }
}

/// A guest with two wallets: the first, saved in the guest record and active, and a second it
/// created, which is in neither.
private func guestWithTwoWallets(_ fixture: FakeWaasFixture) async throws -> (active: String, other: String) {
    let first = try await fixture.client.signInAsGuest()
    let second = try await fixture.client.createWallet(walletType: .ethereum)
    _ = try await fixture.client.useWallet(walletId: first.wallet.id)
    #expect(fixture.client.activeWallet?.id == first.wallet.id)
    #expect(try fixture.client.credentialSession.loadGuestRecord()?.walletIds.values.contains(second.wallet.id) == false)
    return (first.wallet.id, second.wallet.id)
}

@Test(arguments: [
    FakeWaas.UseWalletFailure.status(503, name: "Unavailable", code: 0),
    FakeWaas.UseWalletFailure.transport(.timedOut)
])
func TestGuestStoredWalletFailureOtherThanNotOwnedKeepsTheGuest(_ failure: FakeWaas.UseWalletFailure) async throws {
    let fixture = makeFakeWaasClient()
    let guest = try await fixture.client.signInAsGuest()
    try fixture.client.signOut()

    fixture.waas.failUseWallet(guest.wallet.id, failure)
    let error = await captureOMSError { _ = try await fixture.client.signInAsGuest() }
    #expect(error != nil)
    #expect(error?.code != .guestWalletUnreachable)
    #expect(error?.retryable == true)
    #expect(fixture.guestSigner.hasStoredCredential)
    #expect(try fixture.client.credentialSession.loadGuestRecord()?.walletIds["ethereum"] == guest.wallet.id)

    // A retry reaches the same wallet.
    let retried = try await fixture.client.signInAsGuest()
    #expect(retried.wallet.id == guest.wallet.id)
    #expect(fixture.waas.walletCount() == 1)
}

@Test func TestGuestStoredWalletThatIsGoneIsUnreachable() async throws {
    let fixture = makeFakeWaasClient()
    let guest = try await fixture.client.signInAsGuest()
    try fixture.client.signOut()

    fixture.waas.removeWallet(guest.wallet.id)
    await expectOMSError(.guestWalletUnreachable) {
        _ = try await fixture.client.signInAsGuest()
    }
    #expect(fixture.guestSigner.hasStoredCredential)
}

@Test func TestGuestLinkCoversEveryWalletTheGuestOwns() async throws {
    let fixture = makeFakeWaasClient()
    let (active, other) = try await guestWithTwoWallets(fixture)

    try await fixture.client.startEmailLink(email: "user@example.com")
    try await fixture.client.completeEmailLink(code: FakeWaas.emailCode)

    let sent = fixture.waas.requestBodies(WaasAPI.LinkAndSwitchAccount.urlPath).last?["walletIds"] as? [String]
    #expect(sent == [other, active])
    #expect(fixture.waas.linkedIdentities(other).map(\.type.wireValue) == ["email"])
    #expect(fixture.waas.linkedIdentities(active).map(\.type.wireValue) == ["email"])
}

@Test(arguments: [
    FakeWaas.UseWalletFailure.status(404, name: "AccountNotFound", code: 7301),
    FakeWaas.UseWalletFailure.status(404, name: "WalletNotFound", code: 7300)
])
func TestGuestLinkLeavesOutAWalletTheGuestNoLongerReaches(_ failure: FakeWaas.UseWalletFailure) async throws {
    let fixture = makeFakeWaasClient()
    let (active, other) = try await guestWithTwoWallets(fixture)

    // Refused when the link starts and again right before the upgrade.
    fixture.waas.failUseWallet(other, failure)
    try await fixture.client.startEmailLink(email: "user@example.com")
    fixture.waas.failUseWallet(other, failure)
    try await fixture.client.completeEmailLink(code: FakeWaas.emailCode)

    let sent = fixture.waas.requestBodies(WaasAPI.LinkAndSwitchAccount.urlPath).last?["walletIds"] as? [String]
    #expect(sent == [active])
    #expect(fixture.client.session?.auth.email == "user@example.com")
}

@Test(arguments: [
    FakeWaas.UseWalletFailure.status(503, name: "Unavailable", code: 0),
    FakeWaas.UseWalletFailure.transport(.timedOut)
])
func TestGuestLinkFailsWhenAnOwnedWalletCannotBeBound(_ failure: FakeWaas.UseWalletFailure) async throws {
    let fixture = makeFakeWaasClient()
    let (active, other) = try await guestWithTwoWallets(fixture)

    // While starting the link.
    fixture.waas.failUseWallet(other, failure)
    #expect(await captureOMSError { try await fixture.client.startEmailLink(email: "user@example.com") } != nil)
    #expect(fixture.waas.requestCount(WaasAPI.LinkAndSwitchAccount.urlPath) == 0)
    #expect(fixture.client.session?.auth.isGuest == true)
    #expect(fixture.client.activeWallet?.id == active)
    #expect(try fixture.client.credentialSession.loadGuestRecord() != nil)

    // While signing in again before the upgrade.
    try await fixture.client.startEmailLink(email: "user@example.com")
    fixture.waas.failUseWallet(other, failure)
    #expect(await captureOMSError { try await fixture.client.completeEmailLink(code: FakeWaas.emailCode) } != nil)
    #expect(fixture.waas.requestCount(WaasAPI.LinkAndSwitchAccount.urlPath) == 0)
    #expect(fixture.client.session?.auth.isGuest == true)
    #expect(try fixture.client.credentialSession.loadGuestRecord() != nil)
    #expect(fixture.guestSigner.hasStoredCredential)
    #expect(fixture.waas.linkedIdentities(other).map(\.type.wireValue) == ["device"])
}

@Test func TestGuestLinkWhoseActiveWalletIsNoLongerOwnedIsUnreachable() async throws {
    let fixture = makeFakeWaasClient()
    let guest = try await fixture.client.signInAsGuest()
    fixture.waas.failUseWallet(guest.wallet.id, .status(404, name: "AccountNotFound", code: 7301))

    await expectOMSError(.guestWalletUnreachable) {
        try await fixture.client.startEmailLink(email: "user@example.com")
    }
    #expect(fixture.client.session?.auth.isGuest == true)
}

// MARK: - Guest upgrades without an answer

private func guestLinkingAnEmail(_ fixture: FakeWaasFixture) async throws -> Wallet {
    let guest = try await fixture.client.signInAsGuest()
    try await fixture.client.startEmailLink(email: "user@example.com")
    return guest.wallet
}

private func expectUpgraded(_ fixture: FakeWaasFixture) async throws {
    #expect(fixture.client.session?.auth.email == "user@example.com")
    #expect(try fixture.client.credentialSession.loadGuestRecord() == nil)
    // Listing needs the wallet bound to the account's sign-in.
    let accounts = try await fixture.client.listAccounts()
    #expect(accounts.map(\.identity.type) == ["email"])
}

@Test(arguments: [
    FakeWaas.LostAnswer.transport(.networkConnectionLost),
    FakeWaas.LostAnswer.status(502, name: "BadGateway", code: 0),
    FakeWaas.LostAnswer.status(400, name: "CommitmentConsumed", code: 7008)
])
func TestGuestUpgradeWithALostAnswerIsFinished(_ answer: FakeWaas.LostAnswer) async throws {
    let fixture = makeFakeWaasClient()
    _ = try await guestLinkingAnEmail(fixture)
    fixture.waas.loseAnswer(answer, for: WaasAPI.LinkAndSwitchAccount.urlPath)

    try await fixture.client.completeEmailLink(code: FakeWaas.emailCode)

    try await expectUpgraded(fixture)
}

@Test func TestGuestUpgradeThatCannotBeCheckedIsFinishedByRetryingTheCode() async throws {
    let fixture = makeFakeWaasClient()
    let wallet = try await guestLinkingAnEmail(fixture)
    fixture.waas.loseAnswer(.transport(.timedOut), for: WaasAPI.LinkAndSwitchAccount.urlPath)
    fixture.waas.failUseWallet(wallet.id, .transport(.notConnectedToInternet), after: WaasAPI.LinkAndSwitchAccount.urlPath)

    #expect(await captureOMSError { try await fixture.client.completeEmailLink(code: FakeWaas.emailCode) } != nil)
    #expect(fixture.client.session?.auth.isGuest == true)
    #expect(fixture.waas.requestCount(WaasAPI.LinkAndSwitchAccount.urlPath) == 1)
    let signIns = fixture.waas.requestCount(WaasAPI.CompleteAuth.urlPath)

    try await fixture.client.completeEmailLink(code: FakeWaas.emailCode)

    try await expectUpgraded(fixture)
    #expect(fixture.waas.requestCount(WaasAPI.CompleteAuth.urlPath) == signIns)
    #expect(fixture.waas.requestCount(WaasAPI.LinkAndSwitchAccount.urlPath) == 1)
}

@Test func TestGuestLinkRestartedAfterAnUnattestedAnswerChecksTheUpgradeFirst() async throws {
    let fixture = makeFakeWaasClient()
    _ = try await guestLinkingAnEmail(fixture)
    fixture.waas.loseAnswer(.unattested, for: WaasAPI.LinkAndSwitchAccount.urlPath)

    await expectOMSError(.attestationVerificationFailed) {
        try await fixture.client.completeEmailLink(code: FakeWaas.emailCode)
    }
    #expect(fixture.waas.requestCount(WaasAPI.ListAccounts.urlPath) == 0)
    let signIns = fixture.waas.requestCount(WaasAPI.CompleteAuth.urlPath)

    try await fixture.client.startEmailLink(email: "second@example.com")

    try await expectUpgraded(fixture)
    #expect(fixture.waas.requestCount(WaasAPI.CompleteAuth.urlPath) == signIns)
}

@Test(arguments: [WriteCall.createWallet, .claimWallet, .importWallet])
func TestAWalletTheGuestGainsDuringAnUpgradeGoesToTheAccount(_ call: WriteCall) async throws {
    let fixture = makeFakeWaasClient()
    _ = try await guestLinkingAnEmail(fixture)
    let upgrade = fixture.waas.hold(WaasAPI.LinkAndSwitchAccount.urlPath)
    let linking = Task { try await fixture.client.completeEmailLink(code: FakeWaas.emailCode) }
    await upgrade.waitForRequest()

    // The guest sign-in already created a wallet of its own.
    let sent = fixture.waas.requestCount(call.path)
    let gaining = Task { try await call.run(fixture) }
    try await waitUntil {
        fixture.client.guestKeyGate.hasWaiters || fixture.waas.requestCount(call.path) > sent
    }
    #expect(fixture.waas.requestCount(call.path) == sent)
    upgrade.release()
    try await linking.value
    try await gaining.value

    let gained = try #require(fixture.client.activeWallet?.id)
    #expect(fixture.waas.linkedIdentities(gained).map(\.type.wireValue) == ["email"])
}

@Test func TestGuestUpgradeWhoseAnswerIsAnUnattestedServerErrorIsSettled() async throws {
    let fixture = makeFakeWaasClient()
    _ = try await guestLinkingAnEmail(fixture)
    fixture.waas.loseAnswer(.status(502, name: "Unavailable", code: 0), for: WaasAPI.LinkAndSwitchAccount.urlPath)
    fixture.waas.answerUnattested(WaasAPI.LinkAndSwitchAccount.urlPath)

    try await fixture.client.completeEmailLink(code: FakeWaas.emailCode)

    try await expectUpgraded(fixture)
}

@Test func TestGuestUpgradeThatWasNotCommittedStaysAGuest() async throws {
    let fixture = makeFakeWaasClient()
    _ = try await guestLinkingAnEmail(fixture)
    fixture.waas.inject(503, name: "Unavailable", code: 0, for: WaasAPI.LinkAndSwitchAccount.urlPath)

    let error = await captureOMSError { try await fixture.client.completeEmailLink(code: FakeWaas.emailCode) }
    #expect(error?.status == 503)
    #expect(fixture.client.session?.auth.isGuest == true)

    try await fixture.client.completeEmailLink(code: FakeWaas.emailCode)
    try await expectUpgraded(fixture)
}

@Test @MainActor func TestGuestUpgradeStandsWhenBindingItsWalletFails() async throws {
    let fixture = makeFakeWaasClient()
    let wallet = try await guestLinkingAnEmail(fixture)
    var changes: [String] = []
    let observation = fixture.client.addSessionChangeObserver { changes.append($0.name) }
    defer { observation.cancel() }
    for _ in 0..<3 {
        fixture.waas.failUseWallet(wallet.id, .status(503, name: "Unavailable", code: 0), after: WaasAPI.LinkAndSwitchAccount.urlPath)
    }

    let error = await captureOMSError { try await fixture.client.completeEmailLink(code: FakeWaas.emailCode) }

    #expect(error?.status == 503)
    #expect(fixture.client.session?.auth.email == "user@example.com")
    try await waitUntil { changes.last == "signedIn" }
    let relaunched = makeFakeWaasClient(
        keychain: fixture.keychain,
        guestSigner: fixture.guestSigner,
        projectId: fixture.projectId,
        server: fixture.waas
    )
    #expect(relaunched.client.session?.auth.email == "user@example.com")
    _ = try await fixture.client.useWallet(walletId: wallet.id)
    try await expectUpgraded(fixture)
}

// MARK: - Guest sign-ins during wallet changes and links

private func waitUntil(
    isolation: isolated (any Actor)? = #isolation,
    _ condition: () -> Bool
) async throws {
    let deadline = Date().addingTimeInterval(10)
    while !condition() {
        try #require(Date() < deadline, "Timed out waiting")
        try await Task.sleep(nanoseconds: 1_000_000)
    }
}

/// Starts the background sign-in a guest runs when WaaS rejects its credential.
private func startGuestRenewal(_ client: WalletClient) throws -> Task<Bool, Never> {
    client.endSessionRejectedByServer(client.current)
    return try #require(client.withSessionLock { client.current.guestRenewal })
}

enum ForeignRecordChange: CaseIterable, Sendable {
    case deleted, replacedByAccount, replacedWithoutCap, upgradedElsewhere
}

enum SessionUpdate: CaseIterable, Sendable {
    case walletSwitch, expiryRefresh, guestRenewal
}

/// Another process sharing the keychain changed the stored record and left the guest key.
@Test(arguments: ForeignRecordChange.allCases, SessionUpdate.allCases)
func TestSessionUpdateNeverRecreatesOrOverwritesAnotherSignInsRecord(
    _ change: ForeignRecordChange,
    _ update: SessionUpdate
) async throws {
    let fixture = makeFakeWaasClient()
    let client = fixture.client
    let (_, other) = try await guestWithTwoWallets(fixture)
    let storageKey = Constants.credentialsStorageKey(environment: fixture.environment, scope: fixture.projectId)
    let own = try StorableCredentials.from(jsonString: try #require(try fixture.keychain.string(forKey: storageKey)))
    if change == .deleted {
        _ = try fixture.keychain.delete(forKey: storageKey)
    } else {
        let isAccount = change != .upgradedElsewhere
        let signer = isAccount ? fixture.signer : fixture.guestSigner
        let record = StorableCredentials(
            wallet: own.wallet,
            signerCredentialId: try signer.credentialId(),
            alg: signer.alg,
            expiresAt: own.expiresAt,
            auth: .email(OMSWalletEmailSessionAuth(email: "other@example.com")),
            expiryBounds: change == .replacedWithoutCap ? nil : testExpiryBounds,
            signerSlot: isAccount ? .main : .guest
        )
        _ = try fixture.keychain.set(record.jsonString(), forKey: storageKey)
    }
    let stored = try fixture.keychain.string(forKey: storageKey)
    let hasMainKey = fixture.signer.hasStoredCredential
    let signIns = fixture.waas.requestCount(WaasAPI.CompleteAuth.urlPath)

    switch update {
    case .walletSwitch:
        #expect(await captureOMSError { try await client.useWallet(walletId: other) }?.code == .sessionMissing)
    case .expiryRefresh:
        _ = await client.refreshCredentialExpiry()
    case .guestRenewal:
        #expect(try await startGuestRenewal(client).value == false)
    }

    #expect(try fixture.keychain.string(forKey: storageKey) == stored)
    #expect(fixture.waas.requestCount(WaasAPI.CompleteAuth.urlPath) == signIns)
    #expect(client.session == nil)
    #expect(fixture.guestSigner.hasStoredCredential)
    #expect(fixture.signer.hasStoredCredential == hasMainKey)
}

enum SwitchedDuringRenewal: CaseIterable, Sendable {
    case signingIn, bindingTheOldWallet, failingToBindTheOldWallet
}

@Test(arguments: SwitchedDuringRenewal.allCases)
func TestGuestRenewalKeepsAWalletSwitchedToMeanwhile(_ moment: SwitchedDuringRenewal) async throws {
    let fixture = makeFakeWaasClient()
    let client = fixture.client
    let (active, other) = try await guestWithTwoWallets(fixture)
    let otherWallet = try #require(try await client.listWallets().first { $0.id == other })
    let held = fixture.waas.hold(moment == .signingIn ? WaasAPI.CompleteAuth.urlPath : WaasAPI.UseWallet.urlPath)
    let renewal = try startGuestRenewal(client)
    await held.waitForRequest()

    // What `useWallet` does with its answer; a request of its own would queue behind the held one.
    try client.commitWallet(otherWallet, to: client.current)
    if moment == .failingToBindTheOldWallet {
        fixture.waas.failUseWallet(active, .transport(.timedOut))
    }
    held.release()

    #expect(await renewal.value)
    #expect(client.activeWallet?.id == other)
    #expect(client.session?.auth.isGuest == true)
    _ = try await client.signMessage(network: .polygon, message: "bound")
}

@Test func TestGuestRenewalWaitingForAnUpgradeDoesNotSignTheGuestIn() async throws {
    let fixture = makeFakeWaasClient()
    let client = fixture.client
    _ = try await guestLinkingAnEmail(fixture)
    let held = fixture.waas.hold(WaasAPI.LinkAndSwitchAccount.urlPath)
    let link = Task { try await client.completeEmailLink(code: FakeWaas.emailCode) }
    await held.waitForRequest()
    let signIns = fixture.waas.requestCount(WaasAPI.CompleteAuth.urlPath)

    let renewal = try startGuestRenewal(client)
    try await waitUntil { client.guestKeyGate.hasWaiters }
    held.release()

    try await link.value
    #expect(await renewal.value)
    #expect(fixture.waas.requestCount(WaasAPI.CompleteAuth.urlPath) == signIns)
    try await expectUpgraded(fixture)
}

@Test(arguments: [false, true])
func TestGuestUpgradeWaitsForARenewalUnderWay(renewalFails: Bool) async throws {
    let fixture = makeFakeWaasClient()
    let client = fixture.client
    _ = try await guestLinkingAnEmail(fixture)
    let held = fixture.waas.hold(WaasAPI.CompleteAuth.urlPath)
    let renewal = try startGuestRenewal(client)
    await held.waitForRequest()

    let link = Task { try await client.completeEmailLink(code: FakeWaas.emailCode) }
    try await waitUntil { client.guestKeyGate.hasWaiters }
    if renewalFails {
        fixture.waas.inject(503, name: "Unavailable", code: 0, for: WaasAPI.CompleteAuth.urlPath)
    }
    held.release()

    #expect(await renewal.value == !renewalFails)
    if renewalFails {
        // The guest session ended before the link could run; the guest key stays.
        await expectOMSError(.sessionMissing) { try await link.value }
        #expect(client.session == nil)
        #expect(fixture.guestSigner.hasStoredCredential)
        #expect(fixture.waas.requestCount(WaasAPI.LinkAndSwitchAccount.urlPath) == 0)
    } else {
        try await link.value
        try await expectUpgraded(fixture)
    }
}

@Test func TestCancellingACallThatWaitsForAGuestRenewalLeavesTheRenewalRunning() async throws {
    let now = LockedBox(Date())
    let fixture = makeFakeWaasClient(currentDate: { now.withValue { $0 } })
    let client = fixture.client
    _ = try await client.signInAsGuest()
    now.withValue { $0 = $0.addingTimeInterval(TimeInterval(WalletClient.defaultSessionLifetimeSeconds) + 60) }
    let held = fixture.waas.hold(WaasAPI.CompleteAuth.urlPath)

    let sign = Task { try await client.signMessage(network: .polygon, message: "cancelled") }
    await held.waitForRequest()
    sign.cancel()
    let isAnswered = LockedBox(false)
    Task {
        _ = await sign.result
        isAnswered.withValue { $0 = true }
    }
    try await waitUntil { isAnswered.withValue { $0 } }
    held.release()

    await #expect(throws: CancellationError.self) { _ = try await sign.value }
    _ = try await client.signMessage(network: .polygon, message: "after the renewal")
    #expect(client.session?.auth.isGuest == true)
}

@Test func TestGuestSessionEndsWhenItsRenewalFailsAfterAWalletSwitch() async throws {
    let now = LockedBox(Date())
    let fixture = makeFakeWaasClient(currentDate: { now.withValue { $0 } })
    let client = fixture.client
    let (_, other) = try await guestWithTwoWallets(fixture)
    let otherWallet = try #require(try await client.listWallets().first { $0.id == other })
    now.withValue { $0 = $0.addingTimeInterval(TimeInterval(WalletClient.defaultSessionLifetimeSeconds) + 60) }
    let held = fixture.waas.hold(WaasAPI.CompleteAuth.urlPath)
    fixture.waas.inject(503, name: "Unavailable", code: 0, for: WaasAPI.CompleteAuth.urlPath)
    fixture.waas.inject(503, name: "Unavailable", code: 0, for: WaasAPI.GetCredential.urlPath)
    #expect(!client.expireCurrentSessionIfNeeded())
    let renewal = try #require(client.withSessionLock { client.current.guestRenewal })
    await held.waitForRequest()

    try client.commitWallet(otherWallet, to: client.current)
    held.release()

    #expect(await renewal.value == false)
    #expect(client.session == nil)
}

// MARK: - Guest renewal after an upgrade whose outcome is unknown

/// Why the check of the upgrade, made before the guest would sign in again, gets no answer.
enum UpgradeCheck: CaseIterable, Sendable {
    case answersUpgraded, answersNotUpgraded, credentialEnded, fails
}

@Test(arguments: UpgradeCheck.allCases)
func TestGuestRenewalChecksAnUnsettledUpgradeBeforeSigningIn(_ check: UpgradeCheck) async throws {
    let fixture = makeFakeWaasClient()
    let client = fixture.client
    let wallet = try await guestLinkingAnEmail(fixture)
    let committed = check == .answersUpgraded || check == .fails
    if committed {
        fixture.waas.loseAnswer(.transport(.timedOut), for: WaasAPI.LinkAndSwitchAccount.urlPath)
    } else {
        fixture.waas.inject(503, name: "Unavailable", code: 0, for: WaasAPI.LinkAndSwitchAccount.urlPath)
    }
    // The check right after the lost answer cannot reach WaaS.
    fixture.waas.failUseWallet(wallet.id, .transport(.notConnectedToInternet), after: WaasAPI.LinkAndSwitchAccount.urlPath)
    #expect(await captureOMSError { try await client.completeEmailLink(code: FakeWaas.emailCode) } != nil)
    #expect(client.session?.auth.isGuest == true)
    let signIns = fixture.waas.requestCount(WaasAPI.CompleteAuth.urlPath)
    if check == .credentialEnded {
        fixture.waas.expireCredential("0xguest-key")
    }
    if check == .fails {
        fixture.waas.failUseWallet(wallet.id, .transport(.notConnectedToInternet))
    }

    let renewal = try startGuestRenewal(client)

    switch check {
    case .answersUpgraded:
        #expect(await renewal.value)
        #expect(fixture.waas.requestCount(WaasAPI.CompleteAuth.urlPath) == signIns)
        try await expectUpgraded(fixture)
    case .answersNotUpgraded, .credentialEnded:
        #expect(await renewal.value)
        #expect(fixture.waas.requestCount(WaasAPI.CompleteAuth.urlPath) == signIns + 1)
        #expect(client.session?.auth.isGuest == true)
        _ = try await client.signMessage(network: .polygon, message: "guest")
    case .fails:
        #expect(await renewal.value == false)
        #expect(fixture.waas.requestCount(WaasAPI.CompleteAuth.urlPath) == signIns)
        #expect(client.session == nil)
        #expect(fixture.guestSigner.hasStoredCredential)
    }
}

@Test func TestGuestRenewalKeepsAnUpgradeThatStandsWhenBindingASwitchedWalletFails() async throws {
    let fixture = makeFakeWaasClient()
    let client = fixture.client
    let (active, other) = try await guestWithTwoWallets(fixture)
    let otherWallet = try #require(try await client.listWallets().first { $0.id == other })
    try await client.startEmailLink(email: "user@example.com")
    fixture.waas.loseAnswer(.transport(.timedOut), for: WaasAPI.LinkAndSwitchAccount.urlPath)
    fixture.waas.failUseWallet(active, .transport(.notConnectedToInternet), after: WaasAPI.LinkAndSwitchAccount.urlPath)
    #expect(await captureOMSError { try await client.completeEmailLink(code: FakeWaas.emailCode) } != nil)
    let held = fixture.waas.hold(WaasAPI.ListAccounts.urlPath)
    let renewal = try startGuestRenewal(client)
    let isChecking = LockedBox(false)
    Task {
        await held.waitForRequest()
        isChecking.withValue { $0 = true }
    }
    try await waitUntil { isChecking.withValue { $0 } }

    try client.commitWallet(otherWallet, to: client.current)
    for _ in 0..<3 {
        fixture.waas.failUseWallet(other, .status(503, name: "Unavailable", code: 0))
    }
    held.release()

    #expect(await renewal.value)
    #expect(client.session?.auth.email == "user@example.com")
}

// MARK: - Linked accounts

@Test func TestGuestUpgradesByLinkingAnEmail() async throws {
    let fixture = makeFakeWaasClient()
    let guest = try await fixture.client.signInAsGuest()

    try await fixture.client.startEmailLink(email: "user@example.com")
    // A wrong code keeps the attempt.
    await expectOMSError(.codeIncorrect) {
        try await fixture.client.completeEmailLink(code: "000000")
    }
    try await fixture.client.completeEmailLink(code: FakeWaas.emailCode)

    #expect(fixture.client.session?.auth.email == "user@example.com")
    #expect(fixture.client.session?.auth.isGuest == false)
    #expect(fixture.client.activeWallet?.id == guest.wallet.id)
    #expect(fixture.waas.linkedIdentities(guest.wallet.id).map(\.type.wireValue) == ["email"])
    #expect(try fixture.client.credentialSession.loadGuestRecord() == nil)
    #expect(try await fixture.client.signMessage(network: .polygon, message: "hello") == "0xsigned")

    // The guest key now signs the email session, and goes when it ends.
    try fixture.client.signOut()
    #expect(!fixture.guestSigner.hasStoredCredential)
}

enum GuestLinkMethod: CaseIterable, Sendable {
    case email, redirect, idToken
}

@Test(arguments: GuestLinkMethod.allCases)
func TestGuestUpgradeTakesAWalletCreatedAfterTheLinkStarted(_ method: GuestLinkMethod) async throws {
    let fixture = makeFakeWaasClient()
    let client = fixture.client
    let guest = try await client.signInAsGuest()
    var created = ""
    switch method {
    case .email:
        try await client.startEmailLink(email: "user@example.com")
        created = try await client.createWallet(walletType: .ethereum).wallet.id
        try await client.completeEmailLink(code: FakeWaas.emailCode)
    case .redirect:
        let provider = CustomOIDCProviderConfiguration.x(clientID: "x-client", providerRedirectURI: "myapp://x-callback")
        let start = try await client.startOIDCRedirectLink(provider: provider)
        created = try await client.createWallet(walletType: .ethereum).wallet.id
        let callback = try callbackURL(for: start.authorizationURL, redirect: "myapp://x-callback")
        #expect(try await client.handleOIDCRedirectLinkCallback(callback))
    case .idToken:
        // Created after the link listed the guest's wallets: the guest's first commitment is that
        // sign-in's, the second the link's own.
        let idToken = try fakeOidcIdToken(exp: 4_102_444_800)
        let signIn = fixture.waas.hold(WaasAPI.CommitVerifier.urlPath)
        let link = Task {
            try await client.linkOidcIdToken(idToken: idToken, issuer: "https://issuer.example", audience: "client")
        }
        await signIn.waitForRequest()
        let linkCommit = fixture.waas.hold(WaasAPI.CommitVerifier.urlPath)
        signIn.release()
        await linkCommit.waitForRequest()
        // A request of its own would queue behind the held one, so WaaS is asked directly.
        created = try fixture.waas.addWallet(for: "0xguest-key")
        linkCommit.release()
        try await link.value
    }

    let sent = fixture.waas.requestBodies(WaasAPI.LinkAndSwitchAccount.urlPath).last?["walletIds"] as? [String]
    #expect(Set(sent ?? []) == [guest.wallet.id, created])
    #expect(client.session?.auth.isGuest == false)
    #expect(fixture.waas.linkedIdentities(created).map(\.type.wireValue) == fixture.waas.linkedIdentities(guest.wallet.id).map(\.type.wireValue))
}

@Test func TestAccountEmailLinkIsRefusedForAWalletItWasNotStartedFor() async throws {
    let fixture = makeFakeWaasClient()
    let first = try await signInWithEmail(fixture)
    let other = try await fixture.client.createWallet(walletType: .ethereum).wallet
    _ = try await fixture.client.useWallet(walletId: first.id)
    try await fixture.client.startEmailLink(email: "second@example.com")
    _ = try await fixture.client.useWallet(walletId: other.id)

    await expectOMSError(.sessionMissing) {
        try await fixture.client.completeEmailLink(code: FakeWaas.emailCode)
    }
    #expect(fixture.waas.requestCount(WaasAPI.LinkAccount.urlPath) == 0)

    // Switching back keeps the attempt.
    _ = try await fixture.client.useWallet(walletId: first.id)
    try await fixture.client.completeEmailLink(code: FakeWaas.emailCode)
    #expect(fixture.waas.linkedIdentities(first.id).count == 2)
}

@Test func TestGuestSignInWaitsForARunningGuestLink() async throws {
    let fixture = makeFakeWaasClient()
    let client = fixture.client
    _ = try await client.signInAsGuest()
    try await client.startEmailLink(email: "user@example.com")
    let held = fixture.waas.hold(WaasAPI.LinkAndSwitchAccount.urlPath)
    let link = Task { try await client.completeEmailLink(code: FakeWaas.emailCode) }
    await held.waitForRequest()

    let signIn = Task { try await client.signInAsGuest() }
    try await waitUntil { client.guestKeyGate.hasWaiters }
    held.release()

    try await link.value
    _ = try await signIn.value
    #expect(client.session?.auth.isGuest == true)
}

@Test(arguments: [false, true])
func TestSignOutOrSignInMadeWhileAGuestSignInWaitsWins(deletesGuest: Bool) async throws {
    let fixture = makeFakeWaasClient()
    let client = fixture.client
    _ = try await client.signInAsGuest()
    try await client.startEmailLink(email: "user@example.com")
    let held = fixture.waas.hold(WaasAPI.LinkAndSwitchAccount.urlPath)
    let link = Task { try await client.completeEmailLink(code: FakeWaas.emailCode) }
    await held.waitForRequest()
    let signIn = Task { try await client.signInAsGuest() }
    try await waitUntil { client.guestKeyGate.hasWaiters }

    if deletesGuest {
        try client.deleteGuestAccount()
    } else {
        try client.signOut()
    }
    held.release()

    await expectOMSError(.sessionMissing) { try await link.value }
    await expectOMSError(.sessionMissing) { _ = try await signIn.value }
    #expect(client.session == nil)
}

/// A sign-in too old for the step-up check, or a guest sign-in since the link started that left the
/// other wallet unbound, would have WaaS refuse the upgrade.
@Test(arguments: [true, false])
func TestGuestLinkSignsInAgainBeforeTheUpgrade(isStale: Bool) async throws {
    let fixture = makeFakeWaasClient()
    _ = try await guestWithTwoWallets(fixture)
    try await fixture.client.startEmailLink(email: "user@example.com")
    if isStale {
        fixture.waas.ageSignIn("0xguest-key")
    } else {
        #expect(try await fixture.client.reauthenticateGuest())
    }
    let signIns = fixture.waas.requestCount(WaasAPI.CompleteAuth.urlPath)

    try await fixture.client.completeEmailLink(code: FakeWaas.emailCode)

    #expect(fixture.waas.requestCount(WaasAPI.CompleteAuth.urlPath) == signIns + 1)
    #expect(fixture.waas.requestCount(WaasAPI.LinkAndSwitchAccount.urlPath) == 1)
    #expect(fixture.client.session?.auth.email == "user@example.com")
}

@Test func TestSignedInUserLinksListsAndUnlinksAnEmail() async throws {
    let fixture = makeFakeWaasClient()
    let wallet = try await signInWithEmail(fixture)

    try await fixture.client.startEmailLink(email: "other@example.com")
    try await fixture.client.completeEmailLink(code: FakeWaas.emailCode)
    #expect(fixture.client.session?.auth.email == "user@example.com")

    let accounts = try await fixture.client.listAccounts()
    #expect(accounts.map(\.identity.subject) == ["user@example.com", "other@example.com"])
    #expect(accounts.map(\.isCaller) == [true, false])
    #expect(accounts.allSatisfy { $0.walletId == wallet.id })

    try await fixture.client.unlinkAccount(identity: accounts[1].identity)
    #expect(fixture.waas.linkedIdentities(wallet.id).map(\.sub) == ["user@example.com"])
    await expectOMSError(.requestFailed) {
        try await fixture.client.unlinkAccount(identity: accounts[0].identity)
    }
}

@Test func TestLinkNeedsARecentSignIn() async throws {
    let fixture = makeFakeWaasClient()
    _ = try await signInWithEmail(fixture)
    try await fixture.client.startEmailLink(email: "other@example.com")
    fixture.waas.ageSignIn("0xmain-key")

    do {
        try await fixture.client.completeEmailLink(code: FakeWaas.emailCode)
        Issue.record("Expected stepUpRequired")
    } catch let error as OMSWalletError {
        #expect(error.code == .stepUpRequired)
        #expect(!error.localizedDescription.contains("publishable key"))
    }
    #expect(fixture.waas.requestCount(WaasAPI.LinkAccount.urlPath) == 1)
}

// MARK: - X (OAuth 2.0) redirect

@Test func TestXRedirectSignInUsesOAuth2Identity() async throws {
    let fixture = makeFakeWaasClient()
    let provider = CustomOIDCProviderConfiguration.x(clientID: "x-client", providerRedirectURI: "myapp://x-callback")

    let start = try await fixture.client.startOIDCRedirectAuth(provider: provider)
    #expect(URL(string: start.authorizationURL)?.host == "x.com")
    #expect(fixture.waas.requestBodies(WaasAPI.CommitVerifier.urlPath).last?["identityType"] as? String == "oauth2")

    let result = try await fixture.client.handleOIDCRedirectCallback(
        try callbackURL(for: start.authorizationURL, redirect: "myapp://x-callback")
    )
    guard case .completed = result else {
        Issue.record("Expected the X sign-in to complete, got \(result)")
        return
    }
    #expect(fixture.waas.requestBodies(WaasAPI.CompleteAuth.urlPath).last?["identityType"] as? String == "oauth2")
    guard case .oauth2(let auth) = fixture.client.session?.auth else {
        Issue.record("Expected OAuth 2.0 session auth")
        return
    }
    #expect(auth.issuer == "https://x.com")
    #expect(auth.provider == "x")
    #expect(auth.email == "x-user@example.com")
}

@Test func TestGuestUpgradesThroughARedirectLink() async throws {
    let fixture = makeFakeWaasClient()
    let guest = try await fixture.client.signInAsGuest()
    let provider = CustomOIDCProviderConfiguration.x(clientID: "x-client", providerRedirectURI: "myapp://x-callback")

    let start = try await fixture.client.startOIDCRedirectLink(provider: provider)
    #expect(fixture.waas.requestBodies(WaasAPI.CommitVerifier.urlPath).last?["purpose"] as? String == "link")
    let callback = try callbackURL(for: start.authorizationURL, redirect: "myapp://x-callback")

    // The sign-in handler leaves a link redirect alone.
    guard case .notOIDCRedirectCallback = try await fixture.client.handleOIDCRedirectCallback(callback) else {
        Issue.record("Expected the sign-in handler to ignore the link callback")
        return
    }
    #expect(try await fixture.client.handleOIDCRedirectLinkCallback(callback))
    #expect(fixture.client.activeWallet?.id == guest.wallet.id)
    guard case .oauth2 = fixture.client.session?.auth else {
        Issue.record("Expected the upgraded session to be the X account's")
        return
    }
    #expect(fixture.waas.linkedIdentities(guest.wallet.id).map(\.type.wireValue) == ["oauth2"])
    #expect(try await fixture.client.handleOIDCRedirectLinkCallback(callback) == false)
}

// MARK: - Writes WaaS may have committed

/// The requests that create something on WaaS.
enum WriteCall: CaseIterable, Sendable {
    case createWallet, claimWallet, importWallet, authorizeAccess

    var path: String {
        switch self {
        case .createWallet: WaasAPI.CreateWallet.urlPath
        case .claimWallet: WaasAPI.ClaimWallet.urlPath
        case .importWallet: WaasAPI.ImportWallet.urlPath
        case .authorizeAccess: WaasAPI.AuthorizeRemoteAccess.urlPath
        }
    }

    /// Makes the call on a signed-in fixture.
    func run(_ fixture: FakeWaasFixture) async throws {
        let client = fixture.client
        switch self {
        case .createWallet:
            _ = try await client.createWallet(walletType: .ethereum)
        case .claimWallet:
            _ = try await client.claimWallet(walletId: fixture.waas.addClaimableWallet())
        case .importWallet:
            _ = try await client.importEncryptedWallet(
                walletType: .ethereum,
                keyMaterial: EncryptedWalletImportKeyMaterial(
                    keyId: "key-1", cipherSuite: .p256Sha256Aes256Gcm, encapsulatedKey: "AQID", ciphertext: "BAUG"
                )
            )
        case .authorizeAccess:
            _ = try await client.authorizeRemoteAccess(
                credentialId: "0xremote", network: .amoy, grants: [.nativeTransfer(to: nil, limit: "1")],
                expiresAt: "2027-01-01T00:00:00Z"
            )
        }
    }

    fileprivate func failure(after prepare: (FakeWaas) -> Void) async throws -> OMSWalletError {
        let fixture = makeFakeWaasClient()
        _ = try await signInWithEmail(fixture)
        prepare(fixture.waas)
        let error = await #expect(throws: OMSWalletError.self) { try await run(fixture) }
        return try #require(error)
    }
}

/// Ends of a sent request that do not say whether WaaS committed it.
enum UnknownOutcome: CaseIterable, Sendable {
    case timeout, lostConnection, serverError, staleNonce

    func apply(to waas: FakeWaas, path: String) {
        switch self {
        case .timeout: waas.loseAnswer(.transport(.timedOut), for: path)
        case .lostConnection: waas.loseAnswer(.transport(.networkConnectionLost), for: path)
        case .serverError: waas.loseAnswer(.status(502, name: "WebrpcBadResponse", code: -5), for: path)
        case .staleNonce:
            // Once for each resend the SDK makes of a method it may resend.
            for _ in 0...SessionCredentialTransport.maxStaleNonceRetries {
                waas.inject(412, name: "PreconditionFailed", code: 7206, for: path)
            }
        }
    }
}

@Test(arguments: WriteCall.allCases, UnknownOutcome.allCases)
func TestAWriteWithAnUnknownOutcomeIsReportedUnconfirmed(_ call: WriteCall, _ outcome: UnknownOutcome) async throws {
    let error = try await call.failure { outcome.apply(to: $0, path: call.path) }

    #expect(error.code == .walletOutcomeUnconfirmed, "\(error)")
    #expect(error.retryable == false)
    let check = call == .authorizeAccess ? "listAccess()" : "listWallets()"
    #expect(error.errorDescription?.contains(check) == true)
}

@Test(arguments: [WriteCall.createWallet, .claimWallet, .importWallet])
func TestAWriteWhoseAnswerFailsVerificationSaysSo(_ call: WriteCall) async throws {
    let error = try await call.failure { $0.loseAnswer(.unattested, for: call.path) }

    #expect(error.code == .attestationVerificationFailed, "\(error)")
    #expect(error.retryable == false)
}

@Test(
    arguments: WriteCall.allCases,
    [URLError.Code.notConnectedToInternet, .cannotFindHost, .dnsLookupFailed, .cannotConnectToHost]
)
func TestAWriteThatWasNeverSentStaysRetryable(_ call: WriteCall, _ code: URLError.Code) async throws {
    let error = try await call.failure { $0.failToSend(call.path, code) }

    #expect(error.code == .requestFailed, "\(error)")
    #expect(error.retryable == true)
}

@Test(arguments: WriteCall.allCases)
func TestAWriteWaasRefusesIsNotReportedUnconfirmed(_ call: WriteCall) async throws {
    let error = try await call.failure { $0.inject(400, name: "InvalidRequest", code: 7200, for: call.path) }

    #expect(error.code == .requestFailed, "\(error)")
    #expect(error.status == 400)
}

@Test(arguments: WriteCall.allCases, [403, 429])
func TestAWriteRefusedBeforeWaasIsNotReportedUnconfirmed(_ call: WriteCall, _ status: Int) async throws {
    // A 4xx whose body is not WaaS's, as the edge in front of it answers.
    let error = try await call.failure { $0.inject(status, name: "WebrpcBadResponse", code: -5, for: call.path) }

    #expect(error.code == .requestFailed, "\(error)")
    #expect(error.status == status)
    #expect(error.retryable == (status == 429))
}

@Test func TestCreateWalletIsNotResentOnStaleNonce() async throws {
    let fixture = makeFakeWaasClient()
    fixture.waas.inject(412, name: "PreconditionFailed", code: 7206, for: WaasAPI.CreateWallet.urlPath)

    await expectOMSError(.walletOutcomeUnconfirmed) {
        _ = try await signInWithEmail(fixture)
    }
    #expect(fixture.waas.requestCount(WaasAPI.CreateWallet.urlPath) == 1)
}

@Test func TestExecuteResendsTheSameTransactionAfterBroadcastFailure() async throws {
    let fixture = makeMockWalletClient()
    try seedSession(fixture, wallet: activeTestWallet("0x1111111111111111111111111111111111111111", id: "wallet-main"))
    try fixture.transport.enqueue(
        sponsoredPrepareResponse("txn-resend"),
        for: WaasAPI.PrepareEthereumTransaction.urlPath
    )
    fixture.transport.enqueueRawHTTPError(
        statusCode: 400,
        body: Data(#"{"error":"TransactionBroadcastFailed","code":7311,"msg":"broadcast failed","status":400}"#.utf8),
        for: WaasAPI.Execute.urlPath
    )
    try fixture.transport.enqueue(ExecuteResponse(status: .pending), for: WaasAPI.Execute.urlPath)

    let response = try await fixture.client.sendTransaction(
        network: .polygon,
        request: SendTransactionRequest(to: "0x2222222222222222222222222222222222222222", value: "0"),
        waitForStatus: false
    )

    #expect(response.txnId == "txn-resend")
    #expect(fixture.transport.requestCount(for: WaasAPI.Execute.urlPath) == 2)
    #expect(try fixture.transport.requestObject(for: WaasAPI.Execute.urlPath, at: 1)["txnId"] as? String == "txn-resend")
}

// MARK: - Grants

@Test func TestGrantKindsMapBothWaysAndUnknownKindsReadAsUnknown() throws {
    let contractCall = SmartSessionGrant.contractCall(
        to: "0x3333333333333333333333333333333333333333",
        signature: "transfer(address,uint256)",
        params: [ContractCallParamConstraint(name: "amount", type: "uint256", operation: .lte, value: "1000")]
    )
    let wire = try #require(contractCall.waasValue)
    #expect(wire.kind == .contractCall)
    #expect(try wire.sdkValue == contractCall)

    let unknown = try JSONDecoder().decode(
        WaasGenerated.Grant.self,
        from: Data(#"{"kind":"futureKind"}"#.utf8)
    )
    #expect(try unknown.sdkValue == .unknown(kind: "futureKind"))
    #expect(SmartSessionGrant.unknown(kind: "futureKind").waasValue == nil)

    let anyRecipient = SmartSessionGrant.nativeTransfer(to: nil, limit: "5")
    #expect(try #require(anyRecipient.waasValue).nativeTransfer?.to == nil)
}

// MARK: - Guard co-signer

@Test func TestGuardRefusalsHaveTheirOwnCodesAndSendNothing() async throws {
    let fixture = makeMockWalletClient()
    try seedSession(fixture, wallet: activeTestWallet("0x1111111111111111111111111111111111111111", id: "wallet-main"))
    fixture.transport.enqueueRawHTTPError(
        statusCode: 503,
        body: Data(#"{"error":"GuardUnavailable","code":7316,"msg":"guard unavailable","status":503}"#.utf8),
        for: WaasAPI.SignMessage.urlPath
    )
    do {
        _ = try await fixture.client.signMessage(network: .polygon, message: "hello")
        Issue.record("Expected GuardUnavailable")
    } catch let error as OMSWalletError {
        #expect(error.code == .guardUnavailable)
        #expect(error.retryable == true)
    }

    try fixture.transport.enqueue(
        sponsoredPrepareResponse("txn-guarded"),
        for: WaasAPI.PrepareEthereumTransaction.urlPath
    )
    fixture.transport.enqueueRawHTTPError(
        statusCode: 403,
        body: Data(#"{"error":"GuardRejected","code":7315,"msg":"guard rejected","status":403}"#.utf8),
        for: WaasAPI.Execute.urlPath
    )
    do {
        _ = try await fixture.client.sendTransaction(
            network: .polygon,
            request: SendTransactionRequest(to: "0x2222222222222222222222222222222222222222", value: "0")
        )
        Issue.record("Expected GuardRejected")
    } catch let error as OMSWalletError {
        #expect(error.code == .guardRejected)
        #expect(error.retryable == false)
        #expect(error.txnId == nil)
    }
    #expect(fixture.transport.requestCount(for: WaasAPI.Execute.urlPath) == 1)
}

@Test func TestCallRejectedWhileAGuestSignsInAgainReportsTheExpiry() async throws {
    let now = LockedBox(Date())
    let fixture = makeFakeWaasClient(currentDate: { now.withValue { $0 } })
    let client = fixture.client
    _ = try await client.signInAsGuest()
    let rejected = fixture.waas.hold(WaasAPI.SignMessage.urlPath)
    fixture.waas.inject(400, name: "KeyExpired", code: 7203, for: WaasAPI.SignMessage.urlPath)
    let sent = Task { try await client.signMessage(network: .polygon, message: "sent") }
    await rejected.waitForRequest()

    // The session expires locally, so the next call signs the guest in again, which fails.
    now.withValue { $0 = $0.addingTimeInterval(FakeWaas.lifetime + 60) }
    let renewal = fixture.waas.hold(WaasAPI.CommitVerifier.urlPath)
    fixture.waas.inject(503, name: "Unavailable", code: 0, for: WaasAPI.CommitVerifier.urlPath)
    let later = Task { try await client.signMessage(network: .polygon, message: "later") }
    while !client.signedRequestGate.hasWaiters {
        await Task.yield()
    }
    rejected.release()
    await renewal.waitForRequest()
    renewal.release()

    let sentError = await captureOMSError { _ = try await sent.value }
    let laterError = await captureOMSError { _ = try await later.value }
    #expect(sentError?.code == .sessionExpired)
    #expect(laterError?.code == .sessionExpired)
    #expect(client.session == nil)
}
