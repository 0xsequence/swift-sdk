import Foundation
import Testing
@testable import OMSWallet

// What each way a session ends leaves on the device, for each kind of session.

enum SessionKind: CaseIterable {
    case account, guest, upgradedGuest
}

enum SessionEnding: CaseIterable {
    case signOut, expiry, serverRejection, keyReplacedElsewhere
}

/// What is left on the device and reported after a session ends.
private struct Aftermath: Equatable {
    var keepsRecord: Bool
    var keepsMainKey: Bool
    var keepsGuestKey: Bool
    var keepsPendingRedirect: Bool
    var event: String
}

private func expectedAftermath(_ kind: SessionKind, _ ending: SessionEnding) -> Aftermath {
    switch ending {
    case .signOut:
        // The guest key is a guest's only way back to its wallet; once upgraded it goes too.
        return Aftermath(
            keepsRecord: false,
            keepsMainKey: false,
            keepsGuestKey: kind != .upgradedGuest,
            keepsPendingRedirect: false,
            event: "signedOut"
        )
    case .expiry, .serverRejection:
        // The record stays as the sign-in hint, and only the session's own key goes.
        return Aftermath(
            keepsRecord: true,
            keepsMainKey: kind != .account,
            keepsGuestKey: kind != .upgradedGuest,
            keepsPendingRedirect: true,
            event: "expired"
        )
    case .keyReplacedElsewhere:
        // Everything left belongs to the sign-in that replaced this one.
        return Aftermath(
            keepsRecord: true,
            keepsMainKey: true,
            keepsGuestKey: true,
            keepsPendingRedirect: true,
            event: "signedOut"
        )
    }
}

@Test(arguments: SessionKind.allCases, SessionEnding.allCases) @MainActor
func TestEndedSessionLeavesWhatItsKindAndEndCallFor(_ kind: SessionKind, _ ending: SessionEnding) async throws {
    let signedInAt = Date(timeIntervalSince1970: 1_900_000_000)
    let now = LockedBox(signedInAt)
    let fixture = makeMockWalletClient(currentDate: { now.withValue { $0 } })
    let wallet = activeTestWallet("0x1111111111111111111111111111111111111111", id: "wallet-main")
    let signer = kind == .account ? fixture.signer : fixture.guestSigner
    let expiresAt = signedInAt.addingTimeInterval(60 * 60)
    try seedSession(fixture, record: StorableCredentials(
        wallet: wallet,
        signerCredentialId: try signer.credentialId(),
        alg: signer.alg,
        expiresAt: ISO8601DateFormatter().string(from: expiresAt),
        auth: kind == .guest ? .guest : .email(OMSWalletEmailSessionAuth(email: "user@example.com")),
        expiryBounds: SessionExpiryBounds(ceilingEpochSeconds: expiresAt.timeIntervalSince1970),
        signerSlot: kind == .account ? .main : .guest
    ))
    // A redirect another sign-in sharing the keychain started.
    try fixture.oidcRedirectAuthStore.save(PendingOIDCRedirectAuth(
        verifier: "verifier",
        challenge: "challenge",
        nonce: "nonce",
        authMode: .authCodePKCE,
        redirectUri: "omsclientswiftdemo://auth/callback",
        issuer: "https://issuer.example",
        provider: nil,
        providerLabel: nil,
        authorizationScope: fixture.projectId,
        walletType: .ethereum,
        walletSelection: nil,
        sessionLifetimeSeconds: nil,
        signerCredentialId: "0xnewer-sign-in",
        signerKeyType: .ecdsaP256Sha256
    ))
    var events: [String] = []
    let observation = fixture.client.addSessionChangeObserver { events.append($0.name) }
    defer { observation.cancel() }
    // A guest whose credential ended signs in again with its key first; here that fails.
    fixture.transport.enqueueTransportError(
        WebRPCTransportError(message: "The network connection was lost."),
        for: WaasAPI.CommitVerifier.urlPath
    )

    switch ending {
    case .signOut:
        try fixture.client.signOut()
    case .expiry:
        now.withValue { $0 = expiresAt.addingTimeInterval(1) }
        await #expect(throws: OMSWalletError.self) {
            try await fixture.client.signMessage(network: .polygon, message: "message")
        }
    case .serverRejection:
        fixture.transport.enqueueRawHTTPError(
            statusCode: 400,
            body: Data(#"{"error":"KeyExpired","code":7203,"msg":"key expired","status":400}"#.utf8),
            for: WaasAPI.SignMessage.urlPath
        )
        await #expect(throws: OMSWalletError.self) {
            try await fixture.client.signMessage(network: .polygon, message: "message")
        }
    case .keyReplacedElsewhere:
        signer.replaceKey(credentialId: "0xnewer-sign-in")
        await #expect(throws: OMSWalletError.self) {
            try await fixture.client.signMessage(network: .polygon, message: "message")
        }
    }
    for _ in 0..<80 where events.isEmpty {
        try await Task.sleep(nanoseconds: 25_000_000)
    }

    #expect(Aftermath(
        keepsRecord: try fixture.storedCredentials() != nil,
        keepsMainKey: fixture.signer.hasStoredCredential,
        keepsGuestKey: fixture.guestSigner.hasStoredCredential,
        keepsPendingRedirect: fixture.oidcRedirectAuthStore.pending != nil,
        event: events.joined(separator: ",")
    ) == expectedAftermath(kind, ending))
    #expect(fixture.client.session == nil)
}

/// A client clock that runs `onNextRead` inside its next read, to place a change between a check
/// and the end that follows it.
private final class InterruptibleClock: @unchecked Sendable {
    let now = LockedBox(Date(timeIntervalSince1970: 1_900_000_000))
    let onNextRead = LockedBox<(() -> Void)?>(nil)

    func read() -> Date {
        let interruption = onNextRead.withValue { pending -> (() -> Void)? in
            defer { pending = nil }
            return pending
        }
        interruption?()
        return now.withValue { $0 }
    }
}

@Test func TestSessionPastItsCapEndsThoughTheWalletWasSwitchedMeanwhile() async throws {
    let clock = InterruptibleClock()
    let fixture = makeMockWalletClient(currentDate: clock.read)
    let expiresAt = clock.now.withValue { $0.addingTimeInterval(60 * 60) }
    try seedSession(fixture, record: StorableCredentials(
        wallet: activeTestWallet("0x1111111111111111111111111111111111111111", id: "wallet-main"),
        signerCredentialId: try fixture.signer.credentialId(),
        alg: fixture.signer.alg,
        expiresAt: ISO8601DateFormatter().string(from: expiresAt),
        auth: .email(OMSWalletEmailSessionAuth(email: "user@example.com")),
        expiryBounds: SessionExpiryBounds(ceilingEpochSeconds: expiresAt.timeIntervalSince1970)
    ))
    clock.now.withValue { $0 = expiresAt.addingTimeInterval(1) }
    clock.onNextRead.withValue {
        $0 = {
            switchTestWallet(
                fixture.client,
                to: activeTestWallet("0x2222222222222222222222222222222222222222", id: "wallet-other")
            )
        }
    }

    await #expect(throws: OMSWalletError.self) {
        try await fixture.client.signMessage(network: .polygon, message: "message")
    }

    #expect(fixture.client.session == nil)
}

@Test func TestExpiredWalletSelectionDoesNotEndTheSignInThatReplacedIt() throws {
    let clock = InterruptibleClock()
    let fixture = makeMockWalletClient(currentDate: clock.read)
    let client = fixture.client
    let expiresAt = clock.now.withValue { $0.addingTimeInterval(60 * 60) }
    try client.withSessionLock {
        try client.authenticateLocked(SignedIn(
            expiresAt: ISO8601DateFormatter().string(from: expiresAt),
            auth: .email(OMSWalletEmailSessionAuth(email: "user@example.com")),
            expiryBounds: testExpiryBounds,
            signerCredentialId: try fixture.signer.credentialId()
        ))
    }
    let selection = try client.beginPendingWalletSelection(
        walletType: .ethereum,
        signerCredentialId: try fixture.signer.credentialId(),
        requiredSession: client.current
    )
    clock.now.withValue { $0 = expiresAt.addingTimeInterval(1) }
    clock.onNextRead.withValue {
        $0 = {
            try? client.signOut()
            try? activateTestWallet(
                activeTestWallet("0x2222222222222222222222222222222222222222", id: "wallet-newer"),
                in: fixture
            )
        }
    }

    #expect(throws: OMSWalletError.self) {
        try client.requireActivePendingWalletSelection(selection)
    }

    #expect(client.walletId == "wallet-newer")
}
