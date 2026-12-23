import Foundation
import Testing
@testable import OMSWallet

private func isoTimestamp(_ date: Date) -> String {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return formatter.string(from: date)
}

func credentialResponse(expiresAt: String) -> WaasAPI.GetCredential.Response {
    WaasAPI.GetCredential.Response(
        credential: WaasCredentialInfo(
            credentialId: "0xmock-credential",
            type: .direct,
            expiresAt: expiresAt,
            isCaller: true
        )
    )
}

@MainActor
private func waitUntil(attempts: Int = 40, _ condition: () -> Bool) async throws {
    for _ in 0..<attempts where !condition() {
        try await Task.sleep(nanoseconds: 50_000_000)
    }
}

@Test @MainActor func TestRestoredSessionRefreshPersistsAndReschedulesExpiry() async throws {
    // The stored expiry is real-time future so restore accepts it; the server reports an earlier
    // sliding expiry, which must replace it in memory and storage and drive the timer.
    let base = Date()
    let storedExpiresAt = isoTimestamp(base.addingTimeInterval(30))
    let refreshedExpiresAt = isoTimestamp(base.addingTimeInterval(0.4))
    let now = LockedBox(base)
    let wallet = activeTestWallet("0x1111111111111111111111111111111111111111", id: "wallet-restored")
    let keychain = InMemoryKeychain()
    let environment = testEnvironment
    let projectId = "proj_\(UUID().uuidString)"
    let signer = MockCredentialSigner()
    let fixture = makeMockWalletClient(
        environment: environment,
        projectId: projectId,
        keychain: keychain,
        signer: signer,
        currentDate: { now.withValue { $0 } },
        storedCredentials: StorableCredentials(
            wallet: wallet,
            signerCredentialId: try signer.credentialId(),
            alg: signer.alg,
            expiresAt: storedExpiresAt,
            auth: .email(OMSWalletEmailSessionAuth(email: "user@example.com")),
            expiryBounds: testExpiryBounds
        ),
        prepareTransport: { transport in
            try transport.enqueue(
                credentialResponse(expiresAt: refreshedExpiresAt),
                for: WaasAPI.GetCredential.urlPath
            )
            // The rescheduled timer refreshes again at the new expiry, which WaaS reports ended.
            transport.enqueueRawHTTPError(statusCode: 400, body: keyExpiredBody, for: WaasAPI.GetCredential.urlPath)
        }
    )
    var changes: [OMSWalletSessionChangeEvent] = []
    let observation = fixture.client.addSessionChangeObserver { changes.append($0) }
    defer { observation.cancel() }

    try await waitUntil { fixture.client.session?.expiresAt == refreshedExpiresAt }
    #expect(fixture.client.session?.expiresAt == refreshedExpiresAt)
    #expect(try fixture.storedCredentials()?.expiresAt == refreshedExpiresAt)
    try await waitUntil { changes.map(\.name) == ["expiryUpdated"] }
    #expect(changes.map(\.name) == ["expiryUpdated"])

    // The read after restore ends a session found expired once it finishes, without a second read.
    try await waitUntil { fixture.client.withSessionLock { fixture.client.current.sessionRead == nil } }
    now.withValue { $0 = base.addingTimeInterval(1) }
    try await waitUntil { changes.last?.name == "expired" }

    #expect(changes.map(\.name) == ["expiryUpdated", "expired"])
    #expect(changes.last?.expiredSession?.expiredAt == refreshedExpiresAt)
    #expect(fixture.client.session == nil)
    #expect(fixture.transport.requestCount(for: WaasAPI.GetCredential.urlPath) == 2)
}

@Test @MainActor func TestExpiryTimerKeepsSessionWhenRefreshIsUnavailable() async throws {
    let now = LockedBox(Date(timeIntervalSince1970: 1_767_225_599.8))
    let fixture = makeMockWalletClient(currentDate: { now.withValue { $0 } })
    try await startTestEmailSignIn(fixture)
    let wallet = testWallet(id: "wallet-offline", address: "0x2222222222222222222222222222222222222222")
    try fixture.transport.enqueue(
        completeAuthResponse(
            wallets: [wallet],
            credential: WaasCredentialInfo(
                credentialId: "0xcredential",
                type: .direct,
                expiresAt: "2026-01-01T00:00:00Z",
                isCaller: true
            )
        ),
        for: WaasAPI.CompleteAuth.urlPath
    )
    try fixture.transport.enqueue(UseWalletResponse(wallet: wallet), for: WaasAPI.UseWallet.urlPath)
    fixture.transport.enqueueTransportError(
        WebRPCTransportError(message: "The Internet connection appears to be offline."),
        for: WaasAPI.GetCredential.urlPath
    )
    var changes: [OMSWalletSessionChangeEvent] = []
    let observation = fixture.client.addSessionChangeObserver { changes.append($0) }
    defer { observation.cancel() }

    _ = try await fixture.client.completeEmailAuth(code: "123456")
    now.withValue { $0 = Date(timeIntervalSince1970: 1_767_225_601) }
    try await waitUntil { fixture.transport.requestCount(for: WaasAPI.GetCredential.urlPath) == 1 }
    try await Task.sleep(nanoseconds: 200_000_000)

    #expect(fixture.transport.requestCount(for: WaasAPI.GetCredential.urlPath) == 1)
    // Only the sign-in: the unreachable read changed nothing.
    #expect(changes.map(\.name) == ["signedIn"])
    #expect(fixture.client.session?.expiresAt == "2026-01-01T00:00:00Z")
    #expect(fixture.client.activeWallet?.address == wallet.address)
}

@Test func TestLocallyExpiredOperationRefreshesExpiryAndContinues() async throws {
    let fixture = makeMockWalletClient(currentDate: { Date(timeIntervalSince1970: 1_767_225_601) })
    try seedSession(
        fixture,
        wallet: activeTestWallet("0x1111111111111111111111111111111111111111", id: "wallet-main"),
        expiresAt: "2026-01-01T00:00:00Z"
    )
    try fixture.transport.enqueue(
        credentialResponse(expiresAt: "2026-01-11T00:00:00Z"),
        for: WaasAPI.GetCredential.urlPath
    )
    try fixture.transport.enqueue(SignMessageResponse(signature: "0xsigned"), for: WaasAPI.SignMessage.urlPath)

    let signature = try await fixture.client.signMessage(network: .polygon, message: "hello")

    #expect(signature == "0xsigned")
    #expect(fixture.client.session?.expiresAt == "2026-01-11T00:00:00Z")
    #expect(fixture.transport.requestCount(for: WaasAPI.GetCredential.urlPath) == 1)
}

@Test @MainActor func TestLocallyExpiredOperationDoesNotUseAWalletSwitchedToDuringTheRefresh() async throws {
    let fixture = makeMockWalletClient(currentDate: { Date(timeIntervalSince1970: 1_767_225_601) })
    try seedSession(
        fixture,
        wallet: activeTestWallet("0x1111111111111111111111111111111111111111", id: "wallet-first"),
        expiresAt: "2026-01-01T00:00:00Z"
    )
    let gate = fixture.transport.holdResponses(for: WaasAPI.GetCredential.urlPath)
    try fixture.transport.enqueue(
        credentialResponse(expiresAt: "2026-01-11T00:00:00Z"),
        for: WaasAPI.GetCredential.urlPath
    )
    try fixture.transport.enqueue(SignMessageResponse(signature: "0xsigned"), for: WaasAPI.SignMessage.urlPath)
    let client = fixture.client

    let sign = Task { try await client.signMessage(network: .polygon, message: "hello") }
    try await waitUntil { fixture.transport.requestCount(for: WaasAPI.GetCredential.urlPath) == 1 }
    switchTestWallet(client, to: activeTestWallet("0x2222222222222222222222222222222222222222", id: "wallet-second"))
    gate.open()

    let error = await #expect(throws: OMSWalletError.self) { try await sign.value }
    #expect(error?.code == .sessionMissing)
    #expect(error?.operation == .walletSignMessage)
    #expect(fixture.transport.requestCount(for: WaasAPI.SignMessage.urlPath) == 0)
}

@Test @MainActor func TestCancellingACallThatWaitsForTheExpiryRefreshLeavesTheRefreshRunning() async throws {
    let fixture = makeMockWalletClient(currentDate: { Date(timeIntervalSince1970: 1_767_225_601) })
    try seedSession(
        fixture,
        wallet: activeTestWallet("0x1111111111111111111111111111111111111111", id: "wallet-main"),
        expiresAt: "2026-01-01T00:00:00Z"
    )
    let gate = fixture.transport.holdResponses(for: WaasAPI.GetCredential.urlPath)
    try fixture.transport.enqueue(
        credentialResponse(expiresAt: "2026-01-11T00:00:00Z"),
        for: WaasAPI.GetCredential.urlPath
    )
    let client = fixture.client

    let sign = Task { try await client.signMessage(network: .polygon, message: "hello") }
    try await waitUntil { fixture.transport.requestCount(for: WaasAPI.GetCredential.urlPath) == 1 }
    sign.cancel()
    let isAnswered = LockedBox(false)
    Task {
        _ = await sign.result
        isAnswered.withValue { $0 = true }
    }
    try await waitUntil { isAnswered.withValue { $0 } }
    #expect(isAnswered.withValue { $0 })
    gate.open()

    await #expect(throws: CancellationError.self) { _ = try await sign.value }
    try await waitUntil { client.session?.expiresAt == "2026-01-11T00:00:00Z" }
    #expect(client.session?.expiresAt == "2026-01-11T00:00:00Z")
    #expect(fixture.transport.requestCount(for: WaasAPI.SignMessage.urlPath) == 0)
}

@Test func TestLocallyExpiredOperationThrowsNetworkErrorAndKeepsSessionWhenRefreshIsUnavailable() async throws {
    let fixture = makeMockWalletClient(currentDate: { Date(timeIntervalSince1970: 1_767_225_601) })
    try seedSession(
        fixture,
        wallet: activeTestWallet("0x1111111111111111111111111111111111111111", id: "wallet-main"),
        expiresAt: "2026-01-01T00:00:00Z"
    )
    fixture.transport.enqueueTransportError(
        WebRPCTransportError(message: "The Internet connection appears to be offline."),
        for: WaasAPI.GetCredential.urlPath
    )

    do {
        _ = try await fixture.client.signMessage(network: .polygon, message: "hello")
        Issue.record("Expected the refresh's network error")
    } catch let error as OMSWalletError {
        #expect(error.code == .requestFailed)
        #expect(error.operation == .walletSignMessage)
    }

    #expect(fixture.client.session?.expiresAt == "2026-01-01T00:00:00Z")
    #expect(fixture.signer.clearCallCount == 0)
    #expect(fixture.transport.requestCount(for: WaasAPI.SignMessage.urlPath) == 0)
}

@Test @MainActor func TestCredentialRefreshIsSharedAndIgnoredForReplacedSession() async throws {
    let fixture = makeMockWalletClient()
    try seedSession(
        fixture,
        wallet: activeTestWallet("0x1111111111111111111111111111111111111111", id: "wallet-first")
    )
    let gate = fixture.transport.holdResponses(for: WaasAPI.GetCredential.urlPath)
    try fixture.transport.enqueue(
        credentialResponse(expiresAt: "2030-01-01T00:00:00Z"),
        for: WaasAPI.GetCredential.urlPath
    )

    let client = fixture.client
    let first = Task { await client.refreshCredentialExpiry() }
    let second = Task { await client.refreshCredentialExpiry() }
    try await waitUntil { fixture.transport.requestCount(for: WaasAPI.GetCredential.urlPath) == 1 }

    try fixture.client.signOut()
    let replacement = activeTestWallet("0x2222222222222222222222222222222222222222", id: "wallet-second")
    try seedSession(fixture, wallet: replacement)
    gate.open()
    let outcomes = [await first.value, await second.value]

    for outcome in outcomes {
        guard case .superseded = outcome else {
            Issue.record("Expected a superseded refresh, got \(outcome)")
            continue
        }
    }
    #expect(fixture.transport.requestCount(for: WaasAPI.GetCredential.urlPath) == 1)
    #expect(fixture.client.activeWallet?.id == replacement.id)
    #expect(fixture.client.session?.expiresAt == "2099-01-01T00:00:00Z")
    #expect(try fixture.storedCredentials()?.wallet.id == replacement.id)
    #expect(try fixture.storedCredentials()?.expiresAt == "2099-01-01T00:00:00Z")
}

@Test @MainActor func TestSignedRequestWaitsForInFlightCredentialRefresh() async throws {
    // WaaS needs strictly increasing nonces per credential, so an app request must not be signed
    // while the SDK's own refresh request is in flight.
    let fixture = makeMockWalletClient()
    try seedSession(
        fixture,
        wallet: activeTestWallet("0x1111111111111111111111111111111111111111", id: "wallet-main")
    )
    let gate = fixture.transport.holdResponses(for: WaasAPI.GetCredential.urlPath)
    try fixture.transport.enqueue(
        credentialResponse(expiresAt: "2030-01-01T00:00:00Z"),
        for: WaasAPI.GetCredential.urlPath
    )
    try fixture.transport.enqueue(SignMessageResponse(signature: "0xsigned"), for: WaasAPI.SignMessage.urlPath)
    let client = fixture.client

    let refresh = Task { await client.refreshCredentialExpiry() }
    try await waitUntil { fixture.transport.requestCount(for: WaasAPI.GetCredential.urlPath) == 1 }
    let sign = Task { try await client.signMessage(network: .polygon, message: "hello") }
    try await Task.sleep(nanoseconds: 150_000_000)
    #expect(fixture.transport.requestCount(for: WaasAPI.SignMessage.urlPath) == 0)

    gate.open()
    _ = await refresh.value
    let signature = try await sign.value

    #expect(signature == "0xsigned")
    #expect(fixture.transport.requestCount(for: WaasAPI.SignMessage.urlPath) == 1)
    #expect(fixture.client.session?.expiresAt == "2030-01-01T00:00:00Z")
}

@Test @MainActor func TestCredentialRefreshWaitsForInFlightSignedRequests() async throws {
    // The other direction of the nonce ordering: a refresh must not be signed while an app request
    // is in flight, and app requests that start while the refresh waits queue behind it.
    let fixture = makeMockWalletClient()
    try seedSession(
        fixture,
        wallet: activeTestWallet("0x1111111111111111111111111111111111111111", id: "wallet-main")
    )
    let client = fixture.client
    // A first refresh stamps the refresh time, so the app calls below start no background refresh.
    try fixture.transport.enqueue(
        credentialResponse(expiresAt: "2030-01-01T00:00:00Z"),
        for: WaasAPI.GetCredential.urlPath
    )
    _ = await client.refreshCredentialExpiry()

    let gate = fixture.transport.holdResponses(for: WaasAPI.SignMessage.urlPath)
    try fixture.transport.enqueue(SignMessageResponse(signature: "0xfirst"), for: WaasAPI.SignMessage.urlPath)
    try fixture.transport.enqueue(SignMessageResponse(signature: "0xsecond"), for: WaasAPI.SignMessage.urlPath)
    try fixture.transport.enqueue(
        credentialResponse(expiresAt: "2031-01-01T00:00:00Z"),
        for: WaasAPI.GetCredential.urlPath
    )

    let first = Task { try await client.signMessage(network: .polygon, message: "first") }
    try await waitUntil { fixture.transport.requestCount(for: WaasAPI.SignMessage.urlPath) == 1 }
    let refresh = Task { await client.refreshCredentialExpiry() }
    try await waitUntil { client.signedRequestGate.hasWaiters }
    #expect(client.signedRequestGate.hasWaiters)
    let second = Task { try await client.signMessage(network: .polygon, message: "second") }
    try await Task.sleep(nanoseconds: 150_000_000)
    #expect(fixture.transport.requestCount(for: WaasAPI.GetCredential.urlPath) == 1)
    #expect(fixture.transport.requestCount(for: WaasAPI.SignMessage.urlPath) == 1)

    gate.open()
    #expect(try await first.value == "0xfirst")
    _ = await refresh.value
    #expect(try await second.value == "0xsecond")

    #expect(fixture.transport.requestPaths == [
        WaasAPI.GetCredential.urlPath,
        WaasAPI.SignMessage.urlPath,
        WaasAPI.GetCredential.urlPath,
        WaasAPI.SignMessage.urlPath,
    ])
    #expect(fixture.client.session?.expiresAt == "2031-01-01T00:00:00Z")
}

@Test @MainActor func TestSuccessfulSignedCallRefreshesExpiryInBackgroundEverySixHours() async throws {
    let base = Date(timeIntervalSince1970: 1_767_225_600)
    let now = LockedBox(base)
    let fixture = makeMockWalletClient(currentDate: { now.withValue { $0 } })
    try await startTestEmailSignIn(fixture)
    let wallet = testWallet(id: "wallet-main", address: "0x2222222222222222222222222222222222222222")
    try fixture.transport.enqueue(
        completeAuthResponse(
            wallets: [wallet],
            credential: WaasCredentialInfo(
                credentialId: "0xcredential",
                type: .direct,
                expiresAt: "2026-01-11T00:00:00Z",
                isCaller: true
            )
        ),
        for: WaasAPI.CompleteAuth.urlPath
    )
    try fixture.transport.enqueue(UseWalletResponse(wallet: wallet), for: WaasAPI.UseWallet.urlPath)
    for signature in ["0xone", "0xtwo", "0xthree"] {
        try fixture.transport.enqueue(SignMessageResponse(signature: signature), for: WaasAPI.SignMessage.urlPath)
    }
    try fixture.transport.enqueue(
        credentialResponse(expiresAt: "2026-01-11T06:00:00Z"),
        for: WaasAPI.GetCredential.urlPath
    )

    // Sign-in counts as a refresh, so a call right after it starts none.
    _ = try await fixture.client.completeEmailAuth(code: "123456")
    _ = try await fixture.client.signMessage(network: .polygon, message: "one")
    now.withValue { $0 = base.addingTimeInterval(6 * 60 * 60 - 1) }
    _ = try await fixture.client.signMessage(network: .polygon, message: "two")
    try await Task.sleep(nanoseconds: 150_000_000)
    #expect(fixture.transport.requestCount(for: WaasAPI.GetCredential.urlPath) == 0)

    // Six hours after sign-in, a successful call refreshes the expiry in the background.
    now.withValue { $0 = base.addingTimeInterval(6 * 60 * 60) }
    _ = try await fixture.client.signMessage(network: .polygon, message: "three")
    try await waitUntil { fixture.client.session?.expiresAt == "2026-01-11T06:00:00Z" }
    #expect(fixture.transport.requestCount(for: WaasAPI.GetCredential.urlPath) == 1)
    #expect(fixture.client.session?.expiresAt == "2026-01-11T06:00:00Z")
}

private let unauthorizedBody = Data(
    #"{"error":"Unauthorized","code":7207,"msg":"Unauthorized","cause":"credential revoked","status":401}"#.utf8
)
private let keyExpiredBody = Data(#"{"error":"KeyExpired","code":7203,"msg":"key expired","status":400}"#.utf8)

/// Signs in by email at the fixture's current time, requesting `lifetimeSeconds`, with a credential
/// that expires at `expiresAt`.
@MainActor
private func signIn(
    _ fixture: MockWalletClientFixture,
    lifetimeSeconds: UInt32 = 604_800,
    expiresAt: Date
) async throws {
    try await startTestEmailSignIn(fixture, lifetimeSeconds: lifetimeSeconds)
    let wallet = testWallet(id: "wallet-main", address: "0x2222222222222222222222222222222222222222")
    try fixture.transport.enqueue(
        completeAuthResponse(
            wallets: [wallet],
            credential: WaasCredentialInfo(
                credentialId: "0xcredential",
                type: .direct,
                expiresAt: isoTimestamp(expiresAt),
                isCaller: true
            )
        ),
        for: WaasAPI.CompleteAuth.urlPath
    )
    try fixture.transport.enqueue(UseWalletResponse(wallet: wallet), for: WaasAPI.UseWallet.urlPath)
    _ = try await fixture.client.completeEmailAuth(code: "123456")
}

private func isSameInstant(_ lhs: Date?, _ rhs: Date) -> Bool {
    guard let lhs else {
        return false
    }
    return abs(lhs.timeIntervalSince(rhs)) < 0.001
}

@Test @MainActor func TestExpiryTimerEndsSessionWhenCredentialRefreshIsUnauthorized() async throws {
    // GetCredential involves no wallet, so its 7207 means the credential was revoked.
    let base = Date(timeIntervalSince1970: 1_767_225_600)
    let now = LockedBox(base)
    let fixture = makeMockWalletClient(currentDate: { now.withValue { $0 } })
    let expiry = base.addingTimeInterval(0.5)
    try await signIn(fixture, expiresAt: expiry)
    fixture.transport.enqueueRawHTTPError(statusCode: 401, body: unauthorizedBody, for: WaasAPI.GetCredential.urlPath)
    var changes: [OMSWalletSessionChangeEvent] = []
    let observation = fixture.client.addSessionChangeObserver { changes.append($0) }
    defer { observation.cancel() }

    now.withValue { $0 = expiry.addingTimeInterval(1) }
    try await waitUntil { changes.last?.name == "expired" }
    try await Task.sleep(nanoseconds: 100_000_000)

    #expect(changes.map(\.name) == ["expired"])
    #expect(changes.last?.expiredSession?.wallet?.id == "wallet-main")
    #expect(fixture.client.session == nil)
    #expect(fixture.client.activeWallet == nil)
    #expect(fixture.signer.clearCallCount == 1)
    #expect(fixture.transport.requestCount(for: WaasAPI.GetCredential.urlPath) == 1)
}

@Test @MainActor func TestLocallyExpiredOperationThrowsSessionExpiredWhenCredentialRefreshIsUnauthorized() async throws {
    let fixture = makeMockWalletClient(currentDate: { Date(timeIntervalSince1970: 1_767_225_601) })
    try seedSession(
        fixture,
        wallet: activeTestWallet("0x1111111111111111111111111111111111111111", id: "wallet-main"),
        expiresAt: "2026-01-01T00:00:00Z"
    )
    fixture.transport.enqueueRawHTTPError(statusCode: 401, body: unauthorizedBody, for: WaasAPI.GetCredential.urlPath)
    var changes: [OMSWalletSessionChangeEvent] = []
    let observation = fixture.client.addSessionChangeObserver { changes.append($0) }
    defer { observation.cancel() }

    do {
        _ = try await fixture.client.signMessage(network: .polygon, message: "hello")
        Issue.record("Expected sessionExpired")
    } catch let error as OMSWalletError {
        #expect(error.code == .sessionExpired)
        #expect(error.operation == .walletSignMessage)
        #expect(error.upstreamError == nil)
    }
    try await waitUntil { changes.last?.name == "expired" }

    #expect(changes.map(\.name) == ["expired"])
    #expect(fixture.client.session == nil)
    #expect(fixture.signer.clearCallCount == 1)
    #expect(fixture.transport.requestCount(for: WaasAPI.SignMessage.urlPath) == 0)
}

@Test func TestCredentialRefreshKeepsSessionForGatewayUnauthorized() async throws {
    // The API gateway also names an error "Unauthorized", with code 1000; only WaaS's 7207 counts.
    let fixture = makeMockWalletClient(currentDate: { Date(timeIntervalSince1970: 1_767_225_601) })
    try seedSession(
        fixture,
        wallet: activeTestWallet("0x1111111111111111111111111111111111111111", id: "wallet-main"),
        expiresAt: "2026-01-01T00:00:00Z"
    )
    fixture.transport.enqueueRawHTTPError(
        statusCode: 401,
        body: Data(#"{"error":"Unauthorized","code":1000,"msg":"Unauthorized","status":401}"#.utf8),
        for: WaasAPI.GetCredential.urlPath
    )

    do {
        _ = try await fixture.client.signMessage(network: .polygon, message: "hello")
        Issue.record("Expected the refresh's request error")
    } catch let error as OMSWalletError {
        #expect(error.code == .requestFailed)
        #expect(error.upstreamError?.code == "1000")
    }

    #expect(fixture.client.session?.expiresAt == "2026-01-01T00:00:00Z")
    #expect(fixture.signer.clearCallCount == 0)
}

@Test @MainActor func TestExpiryTimerReadsAtExpiryAndEndsSessionTheServerEnded() async throws {
    let base = Date(timeIntervalSince1970: 1_767_225_600)
    let now = LockedBox(base)
    let fixture = makeMockWalletClient(currentDate: { now.withValue { $0 } })
    let expiry = base.addingTimeInterval(0.5)
    try await signIn(fixture, expiresAt: expiry)
    fixture.transport.enqueueRawHTTPError(statusCode: 400, body: keyExpiredBody, for: WaasAPI.GetCredential.urlPath)
    var changes: [OMSWalletSessionChangeEvent] = []
    let observation = fixture.client.addSessionChangeObserver { changes.append($0) }
    defer { observation.cancel() }

    now.withValue { $0 = expiry.addingTimeInterval(1) }
    try await waitUntil { changes.last?.name == "expired" }

    #expect(fixture.transport.requestCount(for: WaasAPI.GetCredential.urlPath) == 1)
    #expect(changes.map(\.name) == ["expired"])
    #expect(fixture.client.session == nil)
}

@Test @MainActor func TestExpiryTimerAppliesServerExtendedExpiryAndReschedules() async throws {
    let base = Date(timeIntervalSince1970: 1_767_225_600)
    let now = LockedBox(base)
    let sleeps = LockedBox<[TimeInterval]>([])
    let fixture = makeMockWalletClient(currentDate: { now.withValue { $0 } }, sleep: recordingSleep(into: sleeps))
    let expiry = base.addingTimeInterval(0.5)
    let extendedExpiry = base.addingTimeInterval(3_600)
    try await signIn(fixture, expiresAt: expiry)
    try fixture.transport.enqueue(
        credentialResponse(expiresAt: isoTimestamp(extendedExpiry)),
        for: WaasAPI.GetCredential.urlPath
    )
    var changes: [OMSWalletSessionChangeEvent] = []
    let observation = fixture.client.addSessionChangeObserver { changes.append($0) }
    defer { observation.cancel() }

    now.withValue { $0 = expiry.addingTimeInterval(1) }
    try await waitUntil { fixture.client.session?.expiresAt == isoTimestamp(extendedExpiry) }
    // The timer is scheduled again, for the extended expiry.
    let delayToExtendedExpiry = extendedExpiry.timeIntervalSince(now.withValue { $0 })
    try await waitUntil { sleeps.withValue { $0.last } == delayToExtendedExpiry }

    #expect(fixture.client.session?.expiresAt == isoTimestamp(extendedExpiry))
    #expect(try fixture.storedCredentials()?.expiresAt == isoTimestamp(extendedExpiry))
    #expect(fixture.transport.requestCount(for: WaasAPI.GetCredential.urlPath) == 1)
    try await waitUntil { changes.map(\.name) == ["expiryUpdated"] }
    #expect(changes.map(\.name) == ["expiryUpdated"])
    #expect(fixture.client.activeWallet?.id == "wallet-main")
}

// MARK: - Lifetime cap (N from sign-in)

private let day: TimeInterval = 24 * 60 * 60
private let hour: TimeInterval = 60 * 60

/// Fires the expiry timer at the current mock time; a scheduled timer sleeps in real time.
private func fireExpiryTimer(_ client: WalletClient) throws {
    _ = try #require(client.currentSessionSnapshot())
    client.scheduleSessionExpiry()
}

@MainActor
private func signMessage(_ fixture: MockWalletClientFixture) async throws {
    try fixture.transport.enqueue(SignMessageResponse(signature: "0xsigned"), for: WaasAPI.SignMessage.urlPath)
    _ = try await fixture.client.signMessage(network: .polygon, message: "hello")
}

@Test(arguments: [false, true])
@MainActor func TestExpiryTimerEndsSessionAtItsLifetimeCapWithoutARequest(_ offline: Bool) async throws {
    // A 70-second lifetime puts the expiry at the cap, which nothing extends.
    let signInAt = Date(timeIntervalSince1970: 1_767_225_600)
    let now = LockedBox(signInAt)
    let fixture = makeMockWalletClient(currentDate: { now.withValue { $0 } })
    let expiry = signInAt.addingTimeInterval(70)
    try await signIn(fixture, lifetimeSeconds: 70, expiresAt: expiry)
    if offline {
        fixture.transport.enqueueTransportError(offlineError, for: WaasAPI.GetCredential.urlPath)
    }
    var changes: [OMSWalletSessionChangeEvent] = []
    let observation = fixture.client.addSessionChangeObserver { changes.append($0) }
    defer { observation.cancel() }

    now.withValue { $0 = expiry }
    try fireExpiryTimer(fixture.client)
    try await waitUntil { changes.last?.name == "expired" }

    #expect(changes.map(\.name) == ["expired"])
    #expect(changes.last?.expiredSession?.expiredAt == isoTimestamp(expiry))
    #expect(fixture.client.session == nil)
    #expect(fixture.transport.requestCount(for: WaasAPI.GetCredential.urlPath) == 0)
}

@Test @MainActor func TestWalletCallPastTheLifetimeCapThrowsSessionExpiredWithoutARequest() async throws {
    let signInAt = Date(timeIntervalSince1970: 1_767_225_600)
    let now = LockedBox(signInAt)
    let fixture = makeMockWalletClient(currentDate: { now.withValue { $0 } })
    let expiry = signInAt.addingTimeInterval(70)
    try await signIn(fixture, lifetimeSeconds: 70, expiresAt: expiry)

    now.withValue { $0 = expiry.addingTimeInterval(1) }
    do {
        _ = try await fixture.client.signMessage(network: .polygon, message: "hello")
        Issue.record("Expected sessionExpired")
    } catch let error as OMSWalletError {
        #expect(error.code == .sessionExpired)
    }

    #expect(fixture.client.session == nil)
    #expect(fixture.transport.requestCount(for: WaasAPI.GetCredential.urlPath) == 0)
    #expect(fixture.transport.requestCount(for: WaasAPI.SignMessage.urlPath) == 0)
}

@Test @MainActor func TestExpiryTimerEndsSessionAtTheCapOnceUseMovedItsExpiryThere() async throws {
    // A 12-day lifetime: a read on day 9 moves the expiry to the cap, not 10 days later.
    let signInAt = Date(timeIntervalSince1970: 1_767_225_600)
    let now = LockedBox(signInAt)
    let fixture = makeMockWalletClient(currentDate: { now.withValue { $0 } })
    let ceiling = signInAt.addingTimeInterval(12 * day)
    try await signIn(fixture, lifetimeSeconds: UInt32(12 * day), expiresAt: signInAt.addingTimeInterval(10 * day))
    now.withValue { $0 = signInAt.addingTimeInterval(9 * day) }
    try fixture.transport.enqueue(credentialResponse(expiresAt: isoTimestamp(ceiling)), for: WaasAPI.GetCredential.urlPath)
    _ = await fixture.client.refreshCredentialExpiry()
    #expect(fixture.client.session?.expiresAt == isoTimestamp(ceiling))

    now.withValue { $0 = ceiling }
    try fireExpiryTimer(fixture.client)
    try await waitUntil { fixture.client.session == nil }

    #expect(fixture.client.session == nil)
    #expect(fixture.transport.requestCount(for: WaasAPI.GetCredential.urlPath) == 1)
}

@Test @MainActor func TestExpiryTimerReadFailingOfflineKeepsTheSessionAndRetries() async throws {
    let signInAt = Date(timeIntervalSince1970: 1_767_225_600)
    let now = LockedBox(signInAt)
    let gate = RetrySleepGate()
    let fixture = makeMockWalletClient(currentDate: { now.withValue { $0 } }, sleep: gate.sleep)
    let expiry = signInAt.addingTimeInterval(10 * day)
    try await signIn(fixture, lifetimeSeconds: WalletClient.maxSessionLifetimeSeconds, expiresAt: expiry)
    fixture.transport.enqueueTransportError(offlineError, for: WaasAPI.GetCredential.urlPath)
    fixture.transport.enqueueRawHTTPError(statusCode: 400, body: keyExpiredBody, for: WaasAPI.GetCredential.urlPath)
    var changes: [OMSWalletSessionChangeEvent] = []
    let observation = fixture.client.addSessionChangeObserver { changes.append($0) }
    defer { observation.cancel() }

    now.withValue { $0 = expiry.addingTimeInterval(1) }
    try fireExpiryTimer(fixture.client)
    try await waitUntil { gate.waitingCount == 1 }
    #expect(fixture.transport.requestCount(for: WaasAPI.GetCredential.urlPath) == 1)
    #expect(fixture.client.activeWallet?.id == "wallet-main")
    // The timer firing again while the retry waits starts no second read.
    try fireExpiryTimer(fixture.client)
    try await Task.sleep(nanoseconds: 100_000_000)
    #expect(fixture.transport.requestCount(for: WaasAPI.GetCredential.urlPath) == 1)

    gate.releaseAll()
    try await waitUntil { changes.last?.name == "expired" }
    #expect(gate.delays == [60])
    #expect(fixture.transport.requestCount(for: WaasAPI.GetCredential.urlPath) == 2)
    #expect(fixture.client.session == nil)
}

@Test @MainActor func TestLifetimeCapPersistsAcrossRestore() async throws {
    // Restore checks the stored expiry against the real clock, so the times start now.
    let signInAt = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
    let now = LockedBox(signInAt)
    let keychain = InMemoryKeychain()
    let projectId = "proj_\(UUID().uuidString)"
    let signer = MockCredentialSigner()
    let first = makeMockWalletClient(
        projectId: projectId,
        keychain: keychain,
        signer: signer,
        currentDate: { now.withValue { $0 } }
    )
    let expiry = signInAt.addingTimeInterval(10 * day)
    try await signIn(first, lifetimeSeconds: WalletClient.maxSessionLifetimeSeconds, expiresAt: expiry)
    let expectedBounds = try #require(
        SessionExpiryBounds(
            ceilingEpochSeconds: signInAt.timeIntervalSince1970 + Double(WalletClient.maxSessionLifetimeSeconds)
        )
    )
    let stored = try #require(try first.storedCredentials())
    #expect(stored.expiryCeilingEpochSeconds == expectedBounds.ceilingEpochSeconds)

    // A new client restores the session; its read 1 hour after sign-in extends it by a day.
    let extendedExpiry = isoTimestamp(expiry.addingTimeInterval(day))
    now.withValue { $0 = signInAt.addingTimeInterval(hour) }
    let restored = makeMockWalletClient(
        projectId: projectId,
        keychain: keychain,
        signer: signer,
        currentDate: { now.withValue { $0 } },
        prepareTransport: { transport in
            try transport.enqueue(credentialResponse(expiresAt: extendedExpiry), for: WaasAPI.GetCredential.urlPath)
        }
    )
    #expect(restored.client.activeWallet?.id == "wallet-main")
    try await waitUntil { restored.client.session?.expiresAt == extendedExpiry }
    // The refresh rewrote the stored record and kept the cap.
    #expect(try restored.storedCredentials()?.expiresAt == extendedExpiry)
    #expect(try restored.storedCredentials()?.expiryBounds == expectedBounds)
}

/// Stores a session record for `expiresAt`, with `fields` merged into its JSON.
private func storeSessionRecord(
    keychain: InMemoryKeychain,
    projectId: String,
    signer: MockCredentialSigner,
    expiresAt: Date,
    fields: [String: Any]
) throws {
    let record = StorableCredentials(
        wallet: activeTestWallet("0x2222222222222222222222222222222222222222", id: "wallet-main"),
        signerCredentialId: try signer.credentialId(),
        alg: signer.alg,
        expiresAt: isoTimestamp(expiresAt),
        auth: .email(OMSWalletEmailSessionAuth(email: "user@example.com"))
    )
    var object = try #require(
        try JSONSerialization.jsonObject(with: Data(record.jsonString().utf8)) as? [String: Any]
    )
    #expect(object["expiryCeilingEpochSeconds"] == nil)
    object.merge(fields) { _, new in new }
    let json = String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
    try keychain.set(json, forKey: Constants.credentialsStorageKey(environment: testEnvironment, scope: projectId))
}

@Test(arguments: [
    [:],
    ["expiryCeilingEpochSeconds": "4102444800"],
    ["idleWindowSeconds": 864_000.0],
] as [[String: any Sendable]])
func TestStoredSessionWithoutValidLifetimeCapIsDiscardedOnRestore(_ fields: [String: any Sendable]) throws {
    // Only pre-release 0.4.0 builds wrote records without the cap; like any invalid record they
    // are discarded, and the user signs in again.
    let keychain = InMemoryKeychain()
    let projectId = "proj_\(UUID().uuidString)"
    let signer = MockCredentialSigner()
    let expiry = Date().addingTimeInterval(10 * day)
    try storeSessionRecord(keychain: keychain, projectId: projectId, signer: signer, expiresAt: expiry, fields: fields)

    let fixture = makeMockWalletClient(projectId: projectId, keychain: keychain, signer: signer)

    #expect(fixture.client.activeWallet == nil)
    #expect(fixture.client.session == nil)
    #expect(try fixture.storedCredentials() == nil)
    #expect(fixture.signer.clearCallCount == 1)
    #expect(fixture.transport.requestCount(for: WaasAPI.GetCredential.urlPath) == 0)
}

@Test @MainActor func TestExpiryTimerReadsAtExpiryWhenTheCapIsUnknown() async throws {
    // A sign-in whose credential expiry is not after its send gives no cap, so a read decides: the
    // timer, due at once, reads right after the sign-in.
    let signInAt = Date(timeIntervalSince1970: 1_767_225_600)
    let fixture = makeMockWalletClient(currentDate: { signInAt })
    fixture.transport.enqueueRawHTTPError(statusCode: 400, body: keyExpiredBody, for: WaasAPI.GetCredential.urlPath)
    var changes: [OMSWalletSessionChangeEvent] = []
    let observation = fixture.client.addSessionChangeObserver { changes.append($0) }
    defer { observation.cancel() }

    try await signIn(fixture, lifetimeSeconds: WalletClient.maxSessionLifetimeSeconds, expiresAt: signInAt)
    try await waitUntil { changes.last?.name == "expired" }

    #expect(changes.map(\.name) == ["signedIn", "expired"])
    #expect(fixture.transport.requestCount(for: WaasAPI.GetCredential.urlPath) == 1)
}

enum SignInPath: CaseIterable, Sendable {
    case email, oidcIdToken, oidcRedirect, manualSelection
}

@Test(arguments: SignInPath.allCases)
@MainActor func TestEverySignInPathKeepsAndPersistsTheLifetimeCap(_ path: SignInPath) async throws {
    // N = max(C0 + R, L0), from the CompleteAuth exchange of each sign-in path.
    let signInAt = Date(timeIntervalSince1970: 1_767_225_600)
    let now = LockedBox(signInAt)
    let fixture = makeMockWalletClient(currentDate: { now.withValue { $0 } })
    let lifetime = UInt32(12 * day)
    let wallet = testWallet(id: "wallet-main", address: "0x2222222222222222222222222222222222222222")
    let completeAuth = completeAuthResponse(
        identity: path == .email || path == .manualSelection
            ? Identity(type: .email, sub: "user@example.com")
            : Identity(type: .oidc, iss: "https://issuer.example", sub: "oidc-sub-123"),
        wallets: [wallet],
        credential: WaasCredentialInfo(
            credentialId: "0xcredential",
            type: .direct,
            expiresAt: isoTimestamp(signInAt.addingTimeInterval(10 * day)),
            isCaller: true
        )
    )
    if path == .oidcIdToken || path == .oidcRedirect {
        try fixture.transport.enqueueCommit(
            verifier: "oidc-verifier",
            loginHint: "",
            challenge: "pkce-challenge"
        )
    }
    try fixture.transport.enqueue(completeAuth, for: WaasAPI.CompleteAuth.urlPath)
    try fixture.transport.enqueue(UseWalletResponse(wallet: wallet), for: WaasAPI.UseWallet.urlPath)

    switch path {
    case .email:
        try await startTestEmailSignIn(fixture, lifetimeSeconds: lifetime)
        _ = try await fixture.client.completeEmailAuth(code: "123456")
    case .oidcIdToken:
        _ = try await fixture.client.signInWithOidcIdToken(
            idToken: try fakeOidcIdToken(),
            issuer: "https://accounts.google.com",
            audience: "demo-web-client-id",
            sessionLifetimeSeconds: lifetime
        )
    case .oidcRedirect:
        let started = try await fixture.client.startOIDCRedirectAuth(
            provider: testOIDCProvider,
            sessionLifetimeSeconds: lifetime
        )
        _ = try await fixture.client.handleOIDCRedirectCallback(
            "omsclientswiftdemo://auth/callback?code=auth-code&state=\(try oidcState(started))"
        )
    case .manualSelection:
        try await startTestEmailSignIn(fixture, lifetimeSeconds: lifetime)
        let result = try await fixture.client.completeEmailAuth(code: "123456", walletSelection: .manual)
        guard case .walletSelection(let selection) = result else {
            Issue.record("Expected a pending wallet selection")
            return
        }
        // The values come from the sign-in, not from when the selection completes.
        now.withValue { $0 = signInAt.addingTimeInterval(hour) }
        _ = try await selection.selectWallet(walletId: wallet.id)
    }

    let expected = SessionExpiryBounds(
        ceilingEpochSeconds: signInAt.addingTimeInterval(12 * day).timeIntervalSince1970
    )
    #expect(fixture.client.activeWallet?.id == "wallet-main")
    #expect(try fixture.storedCredentials()?.expiryBounds == expected)

    // Sign-out drops them.
    try fixture.client.signOut()
    #expect(try fixture.storedCredentials() == nil)
}

@Test func TestSessionExpiryBoundsFromSignIn() throws {
    let sentAt = Date(timeIntervalSince1970: 1_767_225_600)
    // Lifetime shorter than the idle window: the expiry is the cap.
    let short = try #require(
        SessionExpiryBounds(signInSentAt: sentAt, expiresAt: "2026-01-01T01:00:00Z", requestedLifetimeSeconds: 3_600)
    )
    #expect(short.ceiling == sentAt.addingTimeInterval(3_600))
    // The server raises a lifetime under 1 minute; N is never below L0.
    let clamped = try #require(
        SessionExpiryBounds(signInSentAt: sentAt, expiresAt: "2026-01-01T00:01:00Z", requestedLifetimeSeconds: 1)
    )
    #expect(clamped.ceiling == sentAt.addingTimeInterval(60))
    #expect(SessionExpiryBounds(signInSentAt: sentAt, expiresAt: "not-a-date", requestedLifetimeSeconds: 60) == nil)
    #expect(SessionExpiryBounds(signInSentAt: sentAt, expiresAt: "2026-01-01T00:00:00Z", requestedLifetimeSeconds: 60) == nil)
}

// MARK: - Session read waits for the foreground

/// Stands in for app activation: holds the work the client asks to run when active.
private final class ForegroundTrigger: @unchecked Sendable {
    private let lock = NSLock()
    private var pending: [UUID: @Sendable () -> Void] = [:]

    /// Work still waiting, as NotificationCenter would keep its observers registered.
    var pendingCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return pending.count
    }

    func runWhenActive(_ body: @escaping @Sendable () -> Void) -> ForegroundActivation.Cancel {
        let id = UUID()
        lock.lock()
        defer { lock.unlock() }
        pending[id] = body
        return { [weak self] in
            guard let self else {
                return
            }
            self.lock.lock()
            defer { self.lock.unlock() }
            self.pending[id] = nil
        }
    }

    func activate() {
        lock.lock()
        let bodies = Array(pending.values)
        pending = [:]
        lock.unlock()
        bodies.forEach { $0() }
    }
}

/// Restores a session expiring 2 days after `restoredAt`.
private func makeRestoredFixture(
    restoredAt: Date,
    now: LockedBox<Date>,
    trigger: ForegroundTrigger,
    prepareTransport: (MockWaasTransport) throws -> Void = { _ in }
) throws -> MockWalletClientFixture {
    let keychain = InMemoryKeychain()
    let projectId = "proj_\(UUID().uuidString)"
    let signer = MockCredentialSigner()
    try storeSessionRecord(
        keychain: keychain,
        projectId: projectId,
        signer: signer,
        expiresAt: restoredAt.addingTimeInterval(2 * day),
        fields: ["expiryCeilingEpochSeconds": restoredAt.timeIntervalSince1970 + 100 * day]
    )
    return makeMockWalletClient(
        projectId: projectId,
        keychain: keychain,
        signer: signer,
        currentDate: { now.withValue { $0 } },
        runWhenActive: trigger.runWhenActive,
        prepareTransport: prepareTransport
    )
}

@Test @MainActor func TestBackgroundRestoreReadsOnlyOnceTheAppIsActive() async throws {
    // A background launch is not use, so the restore read waits; the expiry timer joins it.
    let restoredAt = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
    let expiry = restoredAt.addingTimeInterval(2 * day)
    let now = LockedBox(restoredAt)
    let trigger = ForegroundTrigger()
    let serverExpiry = restoredAt.addingTimeInterval(12 * day)
    let fixture = try makeRestoredFixture(restoredAt: restoredAt, now: now, trigger: trigger) { transport in
        try transport.enqueue(credentialResponse(expiresAt: isoTimestamp(serverExpiry)), for: WaasAPI.GetCredential.urlPath)
    }
    #expect(fixture.client.activeWallet?.id == "wallet-main")
    now.withValue { $0 = expiry.addingTimeInterval(1) }
    try fireExpiryTimer(fixture.client)
    try await Task.sleep(nanoseconds: 200_000_000)
    #expect(fixture.transport.requestCount(for: WaasAPI.GetCredential.urlPath) == 0)
    #expect(trigger.pendingCount == 1)
    #expect(fixture.client.activeWallet?.id == "wallet-main")

    trigger.activate()
    try await waitUntil { fixture.client.session?.expiresAt == isoTimestamp(serverExpiry) }
    try await Task.sleep(nanoseconds: 100_000_000)
    #expect(fixture.transport.requestCount(for: WaasAPI.GetCredential.urlPath) == 1)
    #expect(fixture.client.session?.expiresAt == isoTimestamp(serverExpiry))
}

@Test(arguments: [false, true])
@MainActor func TestRestoreReadIsSkippedWhenSessionChangesBeforeActivation(_ signsInAgain: Bool) async throws {
    let restoredAt = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
    let now = LockedBox(restoredAt)
    let trigger = ForegroundTrigger()
    let fixture = try makeRestoredFixture(restoredAt: restoredAt, now: now, trigger: trigger)
    #expect(fixture.client.activeWallet?.id == "wallet-main")

    #expect(trigger.pendingCount == 1)

    try fixture.client.signOut()
    // Ending the session stops the wait, so nothing stays registered for an activation that may never come.
    try await waitUntil { trigger.pendingCount == 0 }
    #expect(trigger.pendingCount == 0)
    if signsInAgain {
        try await signIn(fixture, expiresAt: restoredAt.addingTimeInterval(10 * day))
        #expect(fixture.client.activeWallet?.id == "wallet-main")
    }
    trigger.activate()
    try await Task.sleep(nanoseconds: 200_000_000)

    #expect(fixture.transport.requestCount(for: WaasAPI.GetCredential.urlPath) == 0)
}

@Test func TestForegroundActivationRunsOnceOnNextNotification() async throws {
    let center = NotificationCenter()
    let name = Notification.Name("TestDidBecomeActive")
    let runs = LockedBox(0)
    ForegroundActivation.runOnce(onNext: name, in: center) { runs.withValue { $0 += 1 } }
    #expect(runs.withValue { $0 } == 0)

    center.post(name: name, object: nil)
    center.post(name: name, object: nil)

    #expect(runs.withValue { $0 } == 1)
}

@Test func TestForegroundActivationRunsRightAwayWhenAlreadyActive() async throws {
    // A client created after launch, while the app is already active, reads without waiting.
    let center = NotificationCenter()
    let name = Notification.Name("TestDidBecomeActive")
    let runs = LockedBox(0)
    ForegroundActivation.runOnce(onNext: name, in: center, orNowIf: { true }) { runs.withValue { $0 += 1 } }

    try await waitUntil { runs.withValue { $0 } == 1 }
    #expect(runs.withValue { $0 } == 1)

    // Only once: the activation that follows does not run it again.
    center.post(name: name, object: nil)
    #expect(runs.withValue { $0 } == 1)
}

// On the main actor, so the immediate check `runOnce` schedules there cannot run before `cancel()`.
@Test @MainActor func TestForegroundActivationCancelStopsObserving() async throws {
    let center = NotificationCenter()
    let name = Notification.Name("TestDidBecomeActive")
    let runs = LockedBox(0)
    let cancel = ForegroundActivation.runOnce(onNext: name, in: center, orNowIf: { true }) {
        runs.withValue { $0 += 1 }
    }

    cancel()
    center.post(name: name, object: nil)
    try await Task.sleep(nanoseconds: 100_000_000)

    #expect(runs.withValue { $0 } == 0)
}

@Test @MainActor func TestReleasedClientStopsWaitingForActivation() async throws {
    let restoredAt = Date(timeIntervalSince1970: Date().timeIntervalSince1970.rounded(.down))
    let trigger = ForegroundTrigger()
    weak var releasedClient: WalletClient?
    do {
        let fixture = try makeRestoredFixture(restoredAt: restoredAt, now: LockedBox(restoredAt), trigger: trigger)
        releasedClient = fixture.client
        #expect(trigger.pendingCount == 1)
    }

    #expect(releasedClient == nil)
    try await waitUntil { trigger.pendingCount == 0 }
    #expect(trigger.pendingCount == 0)
}

// MARK: - Timer scheduling, activation metadata, and 7207 reads

@Test func TestExpiryTimerSchedulesFarFutureExpiryWithoutOverflow() async throws {
    let sleeps = LockedBox<[TimeInterval]>([])
    let fixture = makeMockWalletClient(sleep: recordingSleep(into: sleeps))
    try seedSession(
        fixture,
        wallet: activeTestWallet("0x1111111111111111111111111111111111111111", id: "wallet-main"),
        expiresAt: "9999-12-31T23:59:59Z"
    )

    try await waitUntil { sleeps.withValue { $0 } == [WalletClient.sessionExpiryMaxTimerDelaySeconds] }
}

private func recordingSleep(
    into sleeps: LockedBox<[TimeInterval]>
) -> @Sendable (TimeInterval) async -> Void {
    { seconds in
        sleeps.withValue { $0.append(seconds) }
        await WalletClient.sleep(seconds)
    }
}

@Test @MainActor func TestWalletActivationKeepsExpiryReadWhileItWasInFlight() async throws {
    // useWallet captures the session metadata before its request, which waits behind the read.
    let fixture = makeMockWalletClient()
    try seedSession(
        fixture,
        wallet: activeTestWallet("0x1111111111111111111111111111111111111111", id: "wallet-main"),
        expiresAt: "2098-01-01T00:00:00Z"
    )
    let laterExpiry = "2099-06-01T00:00:00Z"
    let readGate = fixture.transport.holdResponses(for: WaasAPI.GetCredential.urlPath)
    let useWalletGate = fixture.transport.holdResponses(for: WaasAPI.UseWallet.urlPath)
    try fixture.transport.enqueue(credentialResponse(expiresAt: laterExpiry), for: WaasAPI.GetCredential.urlPath)
    let other = testWallet(id: "wallet-other", address: "0x3333333333333333333333333333333333333333")
    try fixture.transport.enqueue(UseWalletResponse(wallet: other), for: WaasAPI.UseWallet.urlPath)
    let client = fixture.client

    let refresh = Task { await client.refreshCredentialExpiry() }
    try await waitUntil { fixture.transport.requestCount(for: WaasAPI.GetCredential.urlPath) == 1 }
    let activation = Task { try await client.useWallet(walletId: "wallet-other") }
    try await Task.sleep(nanoseconds: 100_000_000)
    readGate.open()
    _ = await refresh.value
    #expect(client.session?.expiresAt == laterExpiry)
    try await waitUntil { fixture.transport.requestCount(for: WaasAPI.UseWallet.urlPath) == 1 }
    useWalletGate.open()
    _ = try await activation.value

    #expect(client.activeWallet?.id == "wallet-other")
    #expect(client.session?.expiresAt == laterExpiry)
    #expect(try fixture.storedCredentials()?.expiresAt == laterExpiry)
    #expect(try fixture.storedCredentials()?.wallet.id == "wallet-other")
    #expect(try fixture.storedCredentials()?.expiryBounds == testExpiryBounds)
}

private let walletCallUnauthorizedBody = Data(
    #"{"error":"Unauthorized","code":7207,"msg":"Unauthorized","status":401}"#.utf8
)

@Test @MainActor func TestWalletCallUnauthorizedReadEndsRevokedSession() async throws {
    let now = Date(timeIntervalSince1970: 1_767_225_600)
    let fixture = makeMockWalletClient(currentDate: { now })
    try seedSession(
        fixture,
        wallet: activeTestWallet("0x1111111111111111111111111111111111111111", id: "wallet-main")
    )
    fixture.transport.enqueueRawHTTPError(statusCode: 401, body: walletCallUnauthorizedBody, for: WaasAPI.SignMessage.urlPath)
    fixture.transport.enqueueRawHTTPError(statusCode: 401, body: unauthorizedBody, for: WaasAPI.GetCredential.urlPath)
    var changes: [OMSWalletSessionChangeEvent] = []
    let observation = fixture.client.addSessionChangeObserver { changes.append($0) }
    defer { observation.cancel() }

    do {
        _ = try await fixture.client.signMessage(network: .polygon, message: "hello")
        Issue.record("Expected the wallet call's 7207")
    } catch let error as OMSWalletError {
        #expect(error.code == .requestFailed)
        #expect(error.upstreamError?.code == "7207")
    }
    try await waitUntil { changes.last?.name == "expired" }

    #expect(changes.map(\.name) == ["expired"])
    // The session ended when the revocation was found, ahead of its expiry.
    #expect(changes.last?.expiredSession?.expiredAt == ISO8601DateFormatter().string(from: now))
    #expect(fixture.client.session == nil)
    #expect(fixture.transport.requestCount(for: WaasAPI.GetCredential.urlPath) == 1)
}

@Test @MainActor func TestWalletCallUnauthorizedReadKeepsSessionWithAccess() async throws {
    // The credential is fine (the call lacked access to something else): the read only refreshes.
    let fixture = makeMockWalletClient()
    try seedSession(
        fixture,
        wallet: activeTestWallet("0x1111111111111111111111111111111111111111", id: "wallet-main")
    )
    fixture.transport.enqueueRawHTTPError(statusCode: 401, body: walletCallUnauthorizedBody, for: WaasAPI.SignMessage.urlPath)
    try fixture.transport.enqueue(credentialResponse(expiresAt: "2099-06-01T00:00:00Z"), for: WaasAPI.GetCredential.urlPath)

    _ = try? await fixture.client.signMessage(network: .polygon, message: "hello")
    try await waitUntil { fixture.client.session?.expiresAt == "2099-06-01T00:00:00Z" }
    try await Task.sleep(nanoseconds: 100_000_000)

    #expect(fixture.client.session?.expiresAt == "2099-06-01T00:00:00Z")
    #expect(fixture.client.activeWallet?.id == "wallet-main")
    #expect(fixture.transport.requestCount(for: WaasAPI.GetCredential.urlPath) == 1)
}

/// Restores a session saved with expiry 2026-01-01T00:00:00Z at `restoredAt` (04:00 that day by
/// default): requests after its last read may have extended it on the server, so the restored
/// session's read decides.
@MainActor
private func restoreFourHoursPastSavedExpiry(
    keychain: InMemoryKeychain = InMemoryKeychain(),
    signer: MockCredentialSigner = MockCredentialSigner(),
    runWhenActive: @escaping (@escaping @Sendable () -> Void) -> ForegroundActivation.Cancel = { body in
        body()
        return {}
    },
    sleep: @escaping @Sendable (TimeInterval) async -> Void = WalletClient.sleep,
    restoredAt: Date = Date(timeIntervalSince1970: 1_767_225_600 + 4 * 3_600),
    expiryBounds: SessionExpiryBounds = testExpiryBounds,
    prepareTransport: (MockWaasTransport) throws -> Void
) throws -> MockWalletClientFixture {
    makeMockWalletClient(
        projectId: "proj_restore_past_expiry",
        keychain: keychain,
        signer: signer,
        currentDate: { restoredAt },
        storedCredentials: StorableCredentials(
            wallet: activeTestWallet("0x1111111111111111111111111111111111111111", id: "wallet-restored"),
            signerCredentialId: try signer.credentialId(),
            alg: signer.alg,
            expiresAt: "2026-01-01T00:00:00Z",
            auth: .email(OMSWalletEmailSessionAuth(email: "user@example.com")),
            expiryBounds: expiryBounds
        ),
        runWhenActive: runWhenActive,
        sleep: sleep,
        prepareTransport: prepareTransport
    )
}

@Test(arguments: [4 * 3_600, 30 * 24 * 3_600] as [TimeInterval])
@MainActor func TestRestoredSessionPastSavedExpiryContinuesWhenTheServerExtendedIt(_ sinceExpiry: TimeInterval) async throws {
    // However long ago the saved expiry passed, the read decides while the cap has not.
    let restoredAt = Date(timeIntervalSince1970: 1_767_225_600 + sinceExpiry)
    let serverExpiry = isoTimestamp(restoredAt.addingTimeInterval(10 * day))
    let fixture = try restoreFourHoursPastSavedExpiry(restoredAt: restoredAt) { transport in
        try transport.enqueue(
            credentialResponse(expiresAt: serverExpiry),
            for: WaasAPI.GetCredential.urlPath
        )
    }
    var changes: [OMSWalletSessionChangeEvent] = []
    let observation = fixture.client.addSessionChangeObserver { changes.append($0) }
    defer { observation.cancel() }

    #expect(fixture.client.session != nil)
    try await waitUntil { fixture.client.session?.expiresAt == serverExpiry }
    #expect(fixture.client.session?.expiresAt == serverExpiry)
    #expect(fixture.transport.requestCount(for: WaasAPI.GetCredential.urlPath) == 1)
    try await waitUntil { changes.map(\.name) == ["expiryUpdated"] }
    #expect(changes.map(\.name) == ["expiryUpdated"])
}

@Test @MainActor func TestRestoredSessionPastItsLifetimeCapEndsWithoutARead() async throws {
    let fixture = try restoreFourHoursPastSavedExpiry(
        expiryBounds: try #require(SessionExpiryBounds(ceilingEpochSeconds: 1_767_225_600))
    ) { _ in }
    // Never restored, so no timer or read runs for it.
    #expect(fixture.client.walletId.isEmpty)
    var replayed: OMSWalletExpiredSession?
    let observation = fixture.client.addSessionChangeObserver { replayed = $0.expiredSession }
    defer { observation.cancel() }

    try await waitUntil { replayed != nil }
    #expect(replayed?.expiredAt == "2026-01-01T00:00:00Z")
    #expect(fixture.client.session == nil)
    #expect(fixture.transport.requestCount(for: WaasAPI.GetCredential.urlPath) == 0)
    #expect(try fixture.storedCredentials() != nil)
}

@Test @MainActor func TestRestoredSessionPastSavedExpiryEndsWhenTheServerEndedIt() async throws {
    let fixture = try restoreFourHoursPastSavedExpiry { transport in
        transport.enqueueRawHTTPError(statusCode: 400, body: keyExpiredBody, for: WaasAPI.GetCredential.urlPath)
    }
    var changes: [OMSWalletSessionChangeEvent] = []
    let observation = fixture.client.addSessionChangeObserver { changes.append($0) }
    defer { observation.cancel() }

    try await waitUntil { changes.last?.name == "expired" }
    #expect(changes.map(\.name) == ["expired"])
    #expect(fixture.client.session == nil)
    #expect(fixture.transport.requestCount(for: WaasAPI.GetCredential.urlPath) == 1)
}


@Test @MainActor func TestRestoredSessionPastSavedExpiryReplaysOnTheNextLaunchAfterTheServerEndedIt() async throws {
    let keychain = InMemoryKeychain()
    let signer = MockCredentialSigner()
    let first = try restoreFourHoursPastSavedExpiry(keychain: keychain, signer: signer) { transport in
        transport.enqueueRawHTTPError(statusCode: 400, body: keyExpiredBody, for: WaasAPI.GetCredential.urlPath)
    }
    try await waitUntil { first.client.session == nil }
    #expect(!signer.hasStoredCredential)

    // The expiry kept the record without its key: the next launch replays it without a read.
    let next = makeMockWalletClient(
        projectId: "proj_restore_past_expiry",
        keychain: keychain,
        signer: signer,
        currentDate: { Date(timeIntervalSince1970: 1_767_225_600 + 5 * 3_600) }
    )
    var replayed: OMSWalletExpiredSession?
    let observation = next.client.addSessionChangeObserver { replayed = $0.expiredSession }
    defer { observation.cancel() }
    try await waitUntil { replayed != nil }
    #expect(replayed?.expiredAt == "2026-01-01T00:00:00Z")
    #expect(next.client.session == nil)
    #expect(next.transport.requestCount(for: WaasAPI.GetCredential.urlPath) == 0)
    #expect(try next.storedCredentials() != nil)
}

/// Holds each session-read retry until the test releases it, and records its delay. Longer sleeps,
/// the expiry timer's, run as usual.
private final class RetrySleepGate: @unchecked Sendable {
    private let lock = NSLock()
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private var requested: [TimeInterval] = []

    var delays: [TimeInterval] {
        lock.lock()
        defer { lock.unlock() }
        return requested
    }

    var waitingCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return waiting.count
    }

    func sleep(_ seconds: TimeInterval) async {
        guard seconds <= WalletClient.sessionExpiryRetryMaxSeconds else {
            await WalletClient.sleep(seconds)
            return
        }
        await withCheckedContinuation { continuation in
            lock.lock()
            requested.append(seconds)
            waiting.append(continuation)
            lock.unlock()
        }
    }

    func releaseAll() {
        lock.lock()
        let released = waiting
        waiting = []
        lock.unlock()
        released.forEach { $0.resume() }
    }
}

private let offlineError = WebRPCTransportError(message: "The Internet connection appears to be offline.")

@Test @MainActor func TestRestoredSessionReadIsRetriedWhileActiveUntilItSucceeds() async throws {
    let gate = RetrySleepGate()
    let fixture = try restoreFourHoursPastSavedExpiry(sleep: gate.sleep) { transport in
        transport.enqueueTransportError(offlineError, for: WaasAPI.GetCredential.urlPath)
        transport.enqueueTransportError(offlineError, for: WaasAPI.GetCredential.urlPath)
        transport.enqueueRawHTTPError(statusCode: 400, body: keyExpiredBody, for: WaasAPI.GetCredential.urlPath)
    }
    var changes: [OMSWalletSessionChangeEvent] = []
    let observation = fixture.client.addSessionChangeObserver { changes.append($0) }
    defer { observation.cancel() }

    try await waitUntil { gate.waitingCount == 1 }
    #expect(fixture.client.session != nil)
    gate.releaseAll()
    try await waitUntil { gate.waitingCount == 1 && gate.delays.count == 2 }
    gate.releaseAll()
    try await waitUntil { changes.last?.name == "expired" }

    // The backoff: 1 minute, then 2.
    #expect(gate.delays == [60, 120])
    #expect(fixture.transport.requestCount(for: WaasAPI.GetCredential.urlPath) == 3)
    #expect(changes.map(\.name) == ["expired"])
    #expect(fixture.client.session == nil)
}

@Test @MainActor func TestRestoredSessionReadRetryStopsOnceAWalletCallReadsTheExpiry() async throws {
    let gate = RetrySleepGate()
    let fixture = try restoreFourHoursPastSavedExpiry(sleep: gate.sleep) { transport in
        transport.enqueueTransportError(offlineError, for: WaasAPI.GetCredential.urlPath)
        try transport.enqueue(
            credentialResponse(expiresAt: "2026-01-11T04:00:00.000Z"),
            for: WaasAPI.GetCredential.urlPath
        )
    }
    try await waitUntil { gate.waitingCount == 1 }

    // The call reads the locally expired session's expiry before signing.
    try await signMessage(fixture)
    #expect(fixture.client.session?.expiresAt == "2026-01-11T04:00:00.000Z")
    #expect(fixture.transport.requestCount(for: WaasAPI.GetCredential.urlPath) == 2)

    gate.releaseAll()
    try await Task.sleep(nanoseconds: 200_000_000)
    #expect(fixture.transport.requestCount(for: WaasAPI.GetCredential.urlPath) == 2)
    #expect(gate.delays == [60])
}

