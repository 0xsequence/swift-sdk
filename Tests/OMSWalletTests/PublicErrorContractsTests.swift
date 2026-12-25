import Foundation
import Testing
@testable import OMSWallet

@Test func TestPublicErrorContractsWaasTransportFailuresHaveUpstreamDetails() async throws {
    let fixture = makeMockWalletClient()
    fixture.transport.enqueueTransportError(
        WebRPCTransportError(message: "WebRPC request failed"),
        for: WaasAPI.CommitVerifier.urlPath
    )

    await expectPublicError(
        try await fixture.client.startEmailAuth(email: "user@example.com"),
        equals: error(
            code: .requestFailed,
            operation: .walletStartEmailAuth,
            message: "WebRPC request failed",
            retryable: true,
            upstreamError: upstream(
                service: .waas,
                name: "WebrpcRequestFailed",
                code: "-1",
                message: "WebRPC request failed"
            )
        )
    )
}

/// Calls that trust only an attested answer, made where no answer is attested.
enum UnattestedCall: CaseIterable, Sendable {
    case listWallets, createWallet, getImportRecipientKey, startEmailAuth

    var operation: OMSWalletOperation {
        switch self {
        case .listWallets: .walletListWallets
        case .createWallet: .walletCreateWallet
        case .getImportRecipientKey: .walletGetImportRecipientKey
        case .startEmailAuth: .walletStartEmailAuth
        }
    }

    func run(_ client: WalletClient) async throws {
        switch self {
        case .listWallets: _ = try await client.listWallets()
        case .createWallet: _ = try await client.createWallet()
        case .getImportRecipientKey:
            _ = try await client.getWalletImportRecipientKey(cipherSuite: .p256Sha256Aes256Gcm)
        case .startEmailAuth: try await client.startEmailAuth(email: "user@example.com")
        }
    }
}

@Test(arguments: UnattestedCall.allCases, [200, 401, 403, 429, 502])
func TestPublicErrorContractsUnattestedAnswers(_ call: UnattestedCall, _ status: Int) async throws {
    let signer = MockCredentialSigner()
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [MissingAttestationURLProtocol.self]
    configuration.httpAdditionalHeaders = ["X-Test-Status": String(status)]
    let transport = SignedWaasTransport(
        publishableKey: "test-publishable-key",
        scope: "test-project-id",
        signer: signer,
        trustedPcr0s: Set([String(repeating: "a", count: 96)]),
        session: URLSession(configuration: configuration)
    )
    let fixture = makeMockWalletClient(
        signer: signer,
        authClient: WaasClient(baseURL: "https://wallet-import.test", transport: transport)
    )
    try seedSession(fixture, wallet: activeTestWallet("0x1111111111111111111111111111111111111111", id: "wallet-main"))

    let keyHint = status == 401 || status == 403
        ? " Check the publishable key in the OMS Dashboard. It must have no allowed origins, "
            + "because this SDK sends no origin."
        : ""
    let failed = "WaaS request failed (HTTP \(status)).\(keyHint)"
    let answer = upstream(service: .waas, name: "WebrpcRequestFailed", code: "-1", message: failed, status: status)
    let expected: PublicErrorContract
    if status == 200 {
        expected = error(
            code: .attestationVerificationFailed,
            operation: call.operation,
            message: "WaaS response is missing its attestation document",
            retryable: false
        )
    } else if call == .createWallet && status >= 500 {
        expected = error(
            code: .walletOutcomeUnconfirmed,
            operation: call.operation,
            message: "WaaS may have created the wallet. Call listWallets() before creating another, "
                + "or sign in again if this happened during sign-in.",
            status: status,
            retryable: false,
            upstreamError: answer
        )
    } else {
        expected = error(
            code: .requestFailed,
            operation: call.operation,
            message: failed,
            status: status,
            retryable: status == 429 || status >= 500,
            upstreamError: answer
        )
    }

    await expectPublicError(try await call.run(fixture.client), equals: expected)
    // The body names an expired key, which an unattested answer cannot make true.
    #expect((fixture.client.session == nil) == (call == .startEmailAuth))
}

@Test func TestPublicErrorContractsWaasDomainErrorsHaveUpstreamDetails() async throws {
    let fixture = makeMockWalletClient()
    try await startTestEmailSignIn(fixture)
    fixture.transport.enqueueRawHTTPError(
        statusCode: 400,
        body: Data(
            """
            {"error":"CommitmentConsumed","code":7008,"msg":"The authentication commitment has already been used","status":400}
            """.utf8
        ),
        for: WaasAPI.CompleteAuth.urlPath
    )

    await expectPublicError(
        try await fixture.client.completeEmailAuth(code: "123456"),
        equals: error(
            code: .authCommitmentConsumed,
            operation: .walletCompleteEmailAuth,
            message: "The authentication commitment has already been used",
            status: 400,
            retryable: false,
            upstreamError: upstream(
                service: .waas,
                name: "CommitmentConsumed",
                code: "7008",
                message: "The authentication commitment has already been used",
                status: 400
            )
        )
    )
}

@Test func TestPublicErrorContractsWalletImportAddressAlreadyImported() async throws {
    let importTransport = MockWaasTransport()
    let fixture = makeMockWalletClient(
        authClient: WaasClient(baseURL: "https://wallet-import.test", transport: importTransport)
    )
    try seedSession(fixture, wallet: activeTestWallet("0x1111111111111111111111111111111111111111", id: "wallet-main"))
    importTransport.enqueueRawHTTPError(
        statusCode: 400,
        body: Data(
            """
            {"error":"AddressAlreadyImported","code":7313,"msg":"Address already imported","status":400}
            """.utf8
        ),
        for: WaasAPI.ImportWallet.urlPath
    )

    await expectPublicError(
        try await fixture.client.importEncryptedWallet(
            walletType: .ethereum,
            keyMaterial: EncryptedWalletImportKeyMaterial(
                keyId: "recipient-key",
                cipherSuite: .p256Sha256Aes256Gcm,
                encapsulatedKey: Data([1, 2, 3]).base64EncodedString(),
                ciphertext: Data([4, 5, 6]).base64EncodedString()
            )
        ),
        equals: error(
            code: .walletAddressAlreadyImported,
            operation: .walletImportEncryptedWallet,
            message: "Address already imported",
            status: 409,
            retryable: false,
            upstreamError: upstream(
                service: .waas,
                name: "AddressAlreadyImported",
                code: "7313",
                message: "Address already imported",
                status: 400
            )
        )
    )
    #expect(fixture.client.activeWallet?.id == "wallet-main")
}

@Test func TestPublicErrorContractsWaasHttpAndBadResponsesHaveUpstreamDetails() async throws {
    let httpFixture = try makeRestoredWalletClient()
    httpFixture.transport.enqueueRawHTTPError(
        statusCode: 500,
        body: Data(
            """
            {"error":"WebrpcBadRequest","code":-4,"msg":"bad request","status":500}
            """.utf8
        ),
        for: WaasAPI.SignMessage.urlPath
    )

    await expectPublicError(
        try await httpFixture.client.signMessage(network: .polygon, message: "hello"),
        equals: error(
            code: .httpError,
            operation: .walletSignMessage,
            message: "bad request",
            status: 500,
            retryable: true,
            upstreamError: upstream(
                service: .waas,
                name: "WebrpcBadRequest",
                code: "-4",
                message: "bad request",
                status: 500
            )
        )
    )

    let serverPanicFixture = try makeRestoredWalletClient()
    serverPanicFixture.transport.enqueueRawHTTPError(
        statusCode: 500,
        body: Data(
            """
            {"error":"WebrpcServerPanic","code":-6,"msg":"server panic","status":500}
            """.utf8
        ),
        for: WaasAPI.SignMessage.urlPath
    )

    await expectPublicError(
        try await serverPanicFixture.client.signMessage(network: .polygon, message: "hello"),
        equals: error(
            code: .httpError,
            operation: .walletSignMessage,
            message: "server panic",
            status: 500,
            retryable: true,
            upstreamError: upstream(
                service: .waas,
                name: "WebrpcServerPanic",
                code: "-6",
                message: "server panic",
                status: 500
            )
        )
    )

    let nonJsonFixture = try makeRestoredWalletClient()
    nonJsonFixture.transport.enqueueRawHTTPError(
        statusCode: 502,
        body: Data("<html>Bad Gateway</html>".utf8),
        for: WaasAPI.SignMessage.urlPath
    )

    let failure = await publicError {
        try await nonJsonFixture.client.signMessage(network: .polygon, message: "hello")
    }
    #expect(failure == error(
        code: .httpError,
        operation: .walletSignMessage,
        message: "Unreadable response from the wallet service (HTTP 502). If this repeats, check the publishable key.",
        status: 502,
        retryable: true,
        upstreamError: upstream(
            service: .waas,
            name: "WebrpcBadResponse",
            code: "-5",
            message: "bad response",
            status: 502
        )
    ))
    #expect(failure.message?.contains("Bad Gateway") == false)
    #expect(failure.upstreamError?.message?.contains("Bad Gateway") == false)
}

@Test(arguments: [
    (
        400, #"{"error":"InvalidRequest","code":7200,"msg":"The request was invalid","cause":"invalid to address: 0x12","status":400}"#,
        "The request was invalid: invalid to address: 0x12"
    ),
    (
        401, #"{"error":"AccessError","code":7007,"msg":"Access error","status":401}"#,
        "Access error. Check the publishable key in the OMS Dashboard. It must have no allowed origins, "
            + "because this SDK sends no origin."
    ),
    (401, #"{"error":"Unauthorized","code":7207,"msg":"Unauthorized","status":401}"#, "Unauthorized"),
    (
        500, "<html>oops</html>",
        "Unreadable response from the wallet service (HTTP 500). If this repeats, check the publishable key."
    ),
])
func TestPublicErrorContractsMessagesSayWhatToDo(status: Int, body: String, message: String) async throws {
    let fixture = try makeRestoredWalletClient()
    fixture.transport.enqueueRawHTTPError(statusCode: status, body: Data(body.utf8), for: WaasAPI.SignMessage.urlPath)

    let failure = await publicError {
        try await fixture.client.signMessage(network: .polygon, message: "hello")
    }
    #expect(failure.message == message)
}

@Test(arguments: [
    (
        "AnswerIncorrect", 7003, OMSWalletErrorCode.codeIncorrect,
        "The code is incorrect. Check it and try again."
    ),
    (
        "ChallengeExpired", 7004, .codeExpired,
        "This code can no longer be used. Call startEmailAuth(email:) to send a new one."
    ),
    (
        "TooManyAttempts", 7005, .codeExpired,
        "This code can no longer be used. Call startEmailAuth(email:) to send a new one."
    ),
])
func TestPublicErrorContractsEmailCodeRefusals(
    name: String,
    serviceCode: Int,
    code: OMSWalletErrorCode,
    message: String
) async throws {
    let fixture = makeMockWalletClient()
    try await startTestEmailSignIn(fixture, lifetimeSeconds: 60)
    fixture.transport.enqueueRawHTTPError(
        statusCode: 400,
        body: Data(#"{"error":"\#(name)","code":\#(serviceCode),"msg":"refused","status":400}"#.utf8),
        for: WaasAPI.CompleteAuth.urlPath
    )

    let failure = await publicError { try await fixture.client.completeEmailAuth(code: "123456") }

    #expect(failure.code == code)
    #expect(failure.message == message)
    #expect(failure.retryable == false)
    #expect(failure.upstreamError?.code == String(serviceCode))
    // The attempt stays: another code is sent for it.
    _ = await publicError { try await fixture.client.completeEmailAuth(code: "654321") }
    #expect(fixture.transport.requestCount(for: WaasAPI.CompleteAuth.urlPath) == 2)
}

@Test func TestPublicErrorContractsLocalAuthAndSelectionErrorsHaveNoUpstreamDetails() async throws {
    let emailFixture = makeMockWalletClient()

    await expectPublicError(
        try await emailFixture.client.completeEmailAuth(code: "123456"),
        equals: error(
            code: .sessionMissing,
            operation: .walletCompleteEmailAuth,
            message: "No email sign-in in progress. Call startEmailAuth(email:) first."
        )
    )

    await expectPublicError(
        try await emailFixture.client.completeEmailLink(code: "123456"),
        equals: error(
            code: .sessionMissing,
            operation: .walletCompleteEmailLink,
            message: "No email link in progress. Call startEmailLink(email:) first."
        )
    )

    let invalidLifetimeFixture = makeMockWalletClient()
    await expectPublicError(
        try await invalidLifetimeFixture.client.startEmailAuth(
            email: "user@example.com",
            sessionLifetimeSeconds: 0
        ),
        equals: error(
            code: .validationError,
            operation: .walletStartEmailAuth,
            message: "sessionLifetimeSeconds must be an integer between 1 and 15552000"
        )
    )

    let selectionFixture = makeMockWalletClient()
    try await startTestEmailSignIn(selectionFixture)
    let availableWallet = testWallet(id: "wallet-1", address: "0x1111111111111111111111111111111111111111")
    try selectionFixture.transport.enqueue(
        completeAuthResponse(wallets: [availableWallet]),
        for: WaasAPI.CompleteAuth.urlPath
    )
    let result = try await selectionFixture.client.completeEmailAuth(
        code: "123456",
        walletSelection: .manual
    )
    guard case .walletSelection(let pendingSelection) = result else {
        Issue.record("Expected pending wallet selection")
        return
    }

    await expectPublicError(
        try await pendingSelection.selectWallet(walletId: "wallet-missing"),
        equals: error(
            code: .walletSelectionUnavailable,
            operation: .pendingWalletSelectionSelectWallet,
            message: "Selected wallet is not one of the available options."
        )
    )

    try selectionFixture.client.signOut()
    await expectPublicError(
        try await pendingSelection.createAndSelectWallet(),
        equals: error(
            code: .walletSelectionStale,
            operation: .pendingWalletSelectionCreateAndSelectWallet,
            message: "Pending wallet selection is no longer active."
        )
    )
}

@Test func TestPublicErrorContractsPendingSelectionBackendErrorsAreNormalized() async throws {
    let fixture = makeMockWalletClient()
    try await startTestEmailSignIn(fixture)
    let availableWallet = testWallet(id: "wallet-1", address: "0x1111111111111111111111111111111111111111")
    try fixture.transport.enqueue(
        completeAuthResponse(wallets: [availableWallet]),
        for: WaasAPI.CompleteAuth.urlPath
    )
    fixture.transport.enqueueRawHTTPError(
        statusCode: 500,
        body: Data(#"{"error":"WebrpcBadRequest","code":-4,"msg":"use wallet failed","status":500}"#.utf8),
        for: WaasAPI.UseWallet.urlPath
    )

    let result = try await fixture.client.completeEmailAuth(
        code: "123456",
        walletSelection: .manual
    )
    guard case .walletSelection(let pendingSelection) = result else {
        Issue.record("Expected pending wallet selection")
        return
    }

    await expectPublicError(
        try await pendingSelection.selectWallet(walletId: availableWallet.id),
        equals: error(
            code: .httpError,
            operation: .pendingWalletSelectionSelectWallet,
            message: "use wallet failed",
            status: 500,
            retryable: true,
            upstreamError: upstream(
                service: .waas,
                name: "WebrpcBadRequest",
                code: "-4",
                message: "use wallet failed",
                status: 500
            )
        )
    )
}

@Test func TestPublicErrorContractsMissingAndExpiredSessionErrorsHaveNoUpstreamDetails() async throws {
    let missingFixture = makeMockWalletClient()

    await expectPublicError(
        try await missingFixture.client.signMessage(network: .polygon, message: "hello"),
        equals: error(
            code: .sessionMissing,
            operation: .walletSignMessage,
            message: "No authenticated wallet session. Sign in first with startEmailAuth(email:) or signInAsGuest()."
        )
    )

    await expectPublicError(
        try await missingFixture.client.signSolanaMessage(message: "hello"),
        equals: error(
            code: .sessionMissing,
            operation: .walletSignSolanaMessage,
            message: "No authenticated wallet session. Sign in first with startEmailAuth(email:) or signInAsGuest()."
        )
    )

    await expectPublicError(
        try await missingFixture.client.getTransactionStatus(txnId: "txn-missing"),
        equals: error(
            code: .sessionMissing,
            operation: .walletGetTransactionStatus,
            message: "No authenticated wallet session. Sign in first with startEmailAuth(email:) or signInAsGuest()."
        )
    )

    var iterator = missingFixture.client.listAccessPages().makeAsyncIterator()
    await expectPublicError(
        try await iterator.next(),
        equals: error(
            code: .sessionMissing,
            operation: .walletListAccessPages,
            message: "No authenticated wallet session. Sign in first with startEmailAuth(email:) or signInAsGuest()."
        )
    )

    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let expiredFixture = makeMockWalletClient(currentDate: { now })
    try seedSession(expiredFixture, wallet: activeTestWallet("0x1111111111111111111111111111111111111111", id: "wallet-main"), expiresAt: "2025-01-01T00:00:00Z")
    expiredFixture.transport.enqueueRawHTTPError(
        statusCode: 400,
        body: Data(#"{"error":"KeyExpired","code":7203,"msg":"key expired","status":400}"#.utf8),
        for: WaasAPI.GetCredential.urlPath
    )

    await expectPublicError(
        try await expiredFixture.client.signMessage(network: .polygon, message: "hello"),
        equals: error(
            code: .sessionExpired,
            operation: .walletSignMessage,
            message: "No active credential."
        )
    )

    let missingCredentialFixture = try makeRestoredWalletClient()
    // Signed out by another client: the stored record and the key are both gone.
    try missingCredentialFixture.keychain.delete(forKey: Constants.credentialsStorageKey(
        environment: missingCredentialFixture.environment,
        scope: missingCredentialFixture.projectId
    ))
    try missingCredentialFixture.signer.clear()

    await expectPublicError(
        try await missingCredentialFixture.client.signMessage(network: .polygon, message: "hello"),
        equals: error(
            code: .sessionMissing,
            operation: .walletSignMessage,
            message: "No authenticated wallet session. Sign in first with startEmailAuth(email:) or signInAsGuest()."
        )
    )
}

@Test(arguments: [
    (statusCode: 404, name: "KeyNotFound", code: 7202),
    (statusCode: 400, name: "KeyExpired", code: 7203)
])
func TestPublicErrorContractsServerRejectedCredentialEndsSessionOnce(
    statusCode: Int,
    name: String,
    code: Int
) async throws {
    let fixture = try makeRestoredWalletClient()
    for _ in 0..<2 {
        fixture.transport.enqueueRawHTTPError(
            statusCode: statusCode,
            body: Data(
                """
                {"error":"\(name)","code":\(code),"msg":"credential rejected","status":\(statusCode)}
                """.utf8
            ),
            for: WaasAPI.SignMessage.urlPath
        )
    }
    let changes = LockedBox<[OMSWalletSessionChangeEvent]>([])
    let observation = fixture.client.addSessionChangeObserver { event in
        changes.withValue { $0.append(event) }
    }
    defer { observation.cancel() }

    // The second call waits behind the first: the rejection ends both, and only the first is sent.
    let gate = fixture.transport.holdResponses(for: WaasAPI.SignMessage.urlPath)
    let client = fixture.client
    let first = Task { try await client.signMessage(network: .polygon, message: "first") }
    let second = Task { try await client.signMessage(network: .polygon, message: "second") }
    while !client.signedRequestGate.hasWaiters {
        await Task.yield()
    }
    gate.open()

    for task in [first, second] {
        await expectPublicError(
            try await task.value,
            equals: error(
                code: .sessionExpired,
                operation: .walletSignMessage,
                message: "No active credential."
            )
        )
    }
    for _ in 0..<10 where changes.withValue({ $0.last?.name != "expired" }) {
        try await Task.sleep(nanoseconds: 20_000_000)
    }
    try await Task.sleep(nanoseconds: 50_000_000)

    let events = changes.withValue { $0 }
    #expect(fixture.transport.requestCount(for: WaasAPI.SignMessage.urlPath) == 1)
    #expect(events.map(\.name) == ["expired"])
    #expect(events.last?.expiredSession?.wallet?.id == "wallet-main")
    #expect(fixture.client.session == nil)
    #expect(fixture.signer.clearCallCount == 1)
}

@Test func TestPublicErrorContractsPublicKeyNotFoundKeepsSession() async throws {
    // WaasPublic.InspectCredential reports an unknown remote credential as 7202; that is about the
    // remote credential, not the signed-in session.
    let fixture = try makeRestoredWalletClient()
    fixture.transport.enqueueRawHTTPError(
        statusCode: 404,
        body: Data(
            """
            {"error":"KeyNotFound","code":7202,"msg":"credential not found","status":404}
            """.utf8
        ),
        for: WaasPublicAPI.InspectCredential.urlPath
    )

    await expectPublicError(
        try await fixture.client.inspectRemoteCredential(credentialId: "unknown-remote-credential"),
        equals: error(
            code: .requestFailed,
            operation: .walletInspectRemoteCredential,
            message: "credential not found",
            status: 404,
            retryable: false,
            upstreamError: upstream(
                service: .waas,
                name: "KeyNotFound",
                code: "7202",
                message: "credential not found",
                status: 404
            )
        )
    )

    #expect(fixture.client.session != nil)
    #expect(fixture.client.activeWallet?.id == "wallet-main")
    #expect(fixture.signer.clearCallCount == 0)
}

@Test func TestPublicErrorContractsWalletCallUnauthorizedKeepsSession() async throws {
    // A wallet call's 7207 is not specific to the credential (for example, no access to that
    // wallet), so only GetCredential's 7207 ends the session. The background read it starts finds
    // the credential valid here.
    let fixture = try makeRestoredWalletClient()
    fixture.transport.enqueueRawHTTPError(
        statusCode: 401,
        body: Data(
            #"{"error":"Unauthorized","code":7207,"msg":"Unauthorized","status":401}"#.utf8
        ),
        for: WaasAPI.SignMessage.urlPath
    )
    try fixture.transport.enqueue(
        WaasAPI.GetCredential.Response(
            credential: WaasCredentialInfo(
                credentialId: "0xmock-credential",
                type: .direct,
                expiresAt: "2099-01-01T00:00:00Z",
                isCaller: true
            )
        ),
        for: WaasAPI.GetCredential.urlPath
    )

    await expectPublicError(
        try await fixture.client.signMessage(network: .polygon, message: "hello"),
        equals: error(
            code: .requestFailed,
            operation: .walletSignMessage,
            message: "Unauthorized",
            status: 401,
            retryable: false,
            upstreamError: upstream(
                service: .waas,
                name: "Unauthorized",
                code: "7207",
                message: "Unauthorized",
                status: 401
            )
        )
    )

    #expect(fixture.client.session != nil)
    #expect(fixture.client.activeWallet?.id == "wallet-main")
    #expect(fixture.signer.clearCallCount == 0)
}

@Test func TestPublicErrorContractsStaleNonceSurfacesAfterTwoResends() async throws {
    let fixture = try makeRestoredWalletClient()
    for _ in 0..<3 {
        fixture.transport.enqueueRawHTTPError(
            statusCode: 412,
            body: Data(
                #"{"error":"PreconditionFailed","code":7206,"msg":"Precondition failed; try again with a higher nonce value","status":412}"#.utf8
            ),
            for: WaasAPI.SignMessage.urlPath
        )
    }

    await expectPublicError(
        try await fixture.client.signMessage(network: .polygon, message: "hello"),
        equals: error(
            code: .requestFailed,
            operation: .walletSignMessage,
            message: "Precondition failed; try again with a higher nonce value",
            status: 412,
            retryable: true,
            upstreamError: upstream(
                service: .waas,
                name: "PreconditionFailed",
                code: "7206",
                message: "Precondition failed; try again with a higher nonce value",
                status: 412
            )
        )
    )

    #expect(fixture.transport.requestCount(for: WaasAPI.SignMessage.urlPath) == 3)
    #expect(fixture.client.session != nil)
}

@Test func TestPublicErrorContractsAuthorizeRemoteAccessSessionCapExceeded() async throws {
    let fixture = try makeRestoredWalletClient()
    let message = "Too many active sessions for this wallet; revoke one before authorizing another"
    fixture.transport.enqueueRawHTTPError(
        statusCode: 409,
        body: Data(
            #"{"error":"SessionCapExceeded","code":7208,"msg":"\#(message)","cause":"limit is 100 active sessions per wallet","status":409}"#.utf8
        ),
        for: WaasAPI.AuthorizeRemoteAccess.urlPath
    )

    await expectPublicError(
        try await fixture.client.authorizeRemoteAccess(
            credentialId: "remote-credential",
            network: .polygon,
            grants: [.nativeTransfer(to: "0x2222222222222222222222222222222222222222", limit: "100")],
            expiresAt: "2099-01-01T00:00:00Z"
        ),
        equals: error(
            code: .requestFailed,
            operation: .walletAuthorizeRemoteAccess,
            message: "\(message): limit is 100 active sessions per wallet",
            status: 409,
            retryable: false,
            upstreamError: upstream(
                service: .waas,
                name: "SessionCapExceeded",
                code: "7208",
                message: message,
                cause: "limit is 100 active sessions per wallet",
                status: 409
            )
        )
    )
    #expect(fixture.client.session != nil)
}

private final class MissingAttestationURLProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: request.value(forHTTPHeaderField: "X-Test-Status").flatMap(Int.init) ?? 200,
            httpVersion: nil,
            headerFields: ["Content-Type": "application/json"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(#"{"error":"KeyExpired","code":7203,"msg":"key expired"}"#.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@Test func TestPublicErrorContractsOidcLocalErrorsHaveNoUpstreamDetails() async throws {
    let fixture = makeMockWalletClient(oidcNonceGenerator: { "nonce-123" })
    try fixture.transport.enqueueCommit(verifier: "oidc-verifier", challenge: "pkce-challenge")

    let started = try await fixture.client.startOIDCRedirectAuth(
        provider: publicErrorOIDCProvider
    )

    await expectPublicError(
        try await fixture.client.handleOIDCRedirectCallback(
            "omsclientswiftdemo://auth/callback?error=access_denied&error_description=User%20cancelled&state=\(try oidcState(started))"
        ),
        equals: error(
            code: .signInCancelled,
            operation: .walletHandleOIDCRedirectCallback,
            message: "The sign-in was cancelled.",
            retryable: false
        )
    )

    let invalidLifetimeFixture = makeMockWalletClient(oidcNonceGenerator: { "nonce-789" })
    try invalidLifetimeFixture.transport.enqueueCommit(verifier: "oidc-verifier", challenge: "pkce-challenge")
    let invalidLifetimeStart = try await invalidLifetimeFixture.client.startOIDCRedirectAuth(
        provider: publicErrorOIDCProvider
    )
    await expectPublicError(
        try await invalidLifetimeFixture.client.handleOIDCRedirectCallback(
            "omsclientswiftdemo://auth/callback?code=auth-code&state=\(try oidcState(invalidLifetimeStart))",
            sessionLifetimeSeconds: 0
        ),
        equals: error(
            code: .validationError,
            operation: .walletHandleOIDCRedirectCallback,
            message: "sessionLifetimeSeconds must be an integer between 1 and 15552000"
        )
    )

    let storageFixture = makeMockWalletClient(
        oidcRedirectAuthStoreOverride: ThrowingOIDCRedirectAuthStore(),
        oidcNonceGenerator: { "nonce-456" }
    )
    try storageFixture.transport.enqueueCommit(verifier: "oidc-verifier", challenge: "pkce-challenge")

    await expectPublicError(
        try await storageFixture.client.startOIDCRedirectAuth(
            provider: publicErrorOIDCProvider
        ),
        equals: error(
            code: .storageError,
            operation: .walletStartOIDCRedirectAuth,
            message: "OIDC redirect auth state persistence failed."
        )
    )

    let restoreFixture = makeMockWalletClient(
        oidcRedirectAuthStoreOverride: LoadThrowingOIDCRedirectAuthStore()
    )
    await expectPublicError(
        try await restoreFixture.client.handleOIDCRedirectCallback(
            "omsclientswiftdemo://auth/callback?code=auth-code&state=state"
        ),
        equals: error(
            code: .storageError,
            operation: .walletHandleOIDCRedirectCallback,
            message: "OIDC redirect auth state restore failed."
        )
    )
}

@Test func TestPublicErrorContractsLocalTransactionValidationErrorsHaveNoUpstreamDetails() async throws {
    let fixture = try makeRestoredWalletClient()
    try fixture.transport.enqueue(
        PrepareResponse(
            txnId: "txn-no-fees",
            status: .quoted,
            feeOptions: [],
            sponsored: false,
            expiresAt: "2026-04-27T00:00:00Z"
        ),
        for: WaasAPI.PrepareEthereumTransaction.urlPath
    )

    await expectPublicError(
        try await fixture.client.sendTransaction(
            network: .polygon,
            request: SendTransactionRequest(to: "0x1111111111111111111111111111111111111111", value: "0")
        ),
        equals: error(
            code: .validationError,
            operation: .walletSendTransaction,
            message: "No fee options are available for this transaction."
        )
    )
}

@Test func TestPublicErrorContractsBackendFailuresOnWalletReadMethodsHaveUpstreamDetails() async throws {
    let signatureFixture = try makeRestoredWalletClient()
    signatureFixture.transport.enqueueRawHTTPError(
        statusCode: 500,
        body: Data(#"{"error":"WebrpcBadRequest","code":-4,"msg":"signature backend failed","status":500}"#.utf8),
        for: WaasPublicAPI.IsValidMessageSignature.urlPath
    )

    await expectPublicError(
        try await signatureFixture.client.isValidMessageSignature(
            network: .polygon,
            walletAddress: "0x1111111111111111111111111111111111111111",
            message: "hello",
            signature: "0xsig"
        ),
        equals: error(
            code: .httpError,
            operation: .walletIsValidMessageSignature,
            message: "signature backend failed",
            status: 500,
            retryable: true,
            upstreamError: upstream(
                service: .waas,
                name: "WebrpcBadRequest",
                code: "-4",
                message: "signature backend failed",
                status: 500
            )
        )
    )

    let solanaSignatureFixture = try makeRestoredWalletClient()
    solanaSignatureFixture.transport.enqueueRawHTTPError(
        statusCode: 500,
        body: Data(#"{"error":"WebrpcBadRequest","code":-4,"msg":"signature backend failed","status":500}"#.utf8),
        for: WaasPublicAPI.IsValidMessageSignature.urlPath
    )

    await expectPublicError(
        try await solanaSignatureFixture.client.isValidSolanaMessageSignature(
            walletAddress: "solana-wallet-address",
            message: "hello",
            signature: "solana-signature"
        ),
        equals: error(
            code: .httpError,
            operation: .walletIsValidSolanaMessageSignature,
            message: "signature backend failed",
            status: 500,
            retryable: true,
            upstreamError: upstream(
                service: .waas,
                name: "WebrpcBadRequest",
                code: "-4",
                message: "signature backend failed",
                status: 500
            )
        )
    )

    let accessFixture = try makeRestoredWalletClient()
    accessFixture.transport.enqueueRawHTTPError(
        statusCode: 500,
        body: Data(#"{"error":"WebrpcBadRequest","code":-4,"msg":"access backend failed","status":500}"#.utf8),
        for: WaasAPI.ListAccess.urlPath
    )

    await expectPublicError(
        try await accessFixture.client.listAccessPage(),
        equals: error(
            code: .httpError,
            operation: .walletListAccessPage,
            message: "access backend failed",
            status: 500,
            retryable: true,
            upstreamError: upstream(
                service: .waas,
                name: "WebrpcBadRequest",
                code: "-4",
                message: "access backend failed",
                status: 500
            )
        )
    )
}

@Test func TestPublicErrorContractsDirectTransactionStatusBackendFailuresUsePublicOperation() async throws {
    let fixture = try makeRestoredWalletClient()
    fixture.transport.enqueueRawHTTPError(
        statusCode: 404,
        body: Data(#"{"error":"TransactionNotFound","code":7308,"msg":"Transaction not found","status":404}"#.utf8),
        for: WaasAPI.TransactionStatusMethod.urlPath
    )

    await expectPublicError(
        try await fixture.client.getTransactionStatus(txnId: "txn-direct"),
        equals: error(
            code: .requestFailed,
            operation: .walletGetTransactionStatus,
            message: "Transaction not found",
            status: 404,
            retryable: false,
            upstreamError: upstream(
                service: .waas,
                name: "TransactionNotFound",
                code: "7308",
                message: "Transaction not found",
                status: 404
            )
        )
    )
}

@Test func TestPublicErrorContractsTransactionExecuteFailuresAreUnconfirmedWrites() async throws {
    let fixture = try makeRestoredWalletClient()
    try fixture.transport.enqueue(
        sponsoredPrepareResponse("txn-execute"),
        for: WaasAPI.PrepareEthereumTransaction.urlPath
    )
    // No answer WaaS could have sent: the same txnId is sent again three times, then left
    // unconfirmed.
    for _ in 0..<4 {
        fixture.transport.enqueueRawHTTPError(
            statusCode: 502,
            body: Data("<html>Bad Gateway</html>".utf8),
            for: WaasAPI.Execute.urlPath
        )
    }

    await expectPublicError(
        try await fixture.client.sendTransaction(
            network: .polygon,
            request: SendTransactionRequest(to: "0x1111111111111111111111111111111111111111", value: "0")
        ),
        equals: error(
            code: .transactionExecutionUnconfirmed,
            operation: .walletExecute,
            message: "Transaction execution failed before status could be confirmed",
            status: 502,
            retryable: false,
            txnId: "txn-execute",
            upstreamError: upstream(
                service: .waas,
                name: "WebrpcBadResponse",
                code: "-5",
                message: "bad response",
                status: 502
            )
        )
    )
    #expect(fixture.transport.requestCount(for: WaasAPI.Execute.urlPath) == 4)
    for index in 0..<4 {
        #expect(try fixture.transport.requestObject(for: WaasAPI.Execute.urlPath, at: index)["txnId"] as? String == "txn-execute")
    }
}

@Test func TestPublicErrorContractsSimulationRevertedExecuteIsRequestFailure() async throws {
    // WaaS answers Execute with 7314 when the relayer refuses to dispatch a reverting transaction:
    // it closes the transaction as failed and never sends it, so the write is not unconfirmed.
    let fixture = try makeRestoredWalletClient()
    try fixture.transport.enqueue(
        sponsoredPrepareResponse("txn-reverted"),
        for: WaasAPI.PrepareEthereumTransaction.urlPath
    )
    fixture.transport.enqueueRawHTTPError(
        statusCode: 400,
        body: Data(
            #"{"error":"TransactionSimulationFailed","code":7314,"msg":"Transaction simulation failed","status":400}"#.utf8
        ),
        for: WaasAPI.Execute.urlPath
    )

    await expectPublicError(
        try await fixture.client.sendTransaction(
            network: .polygon,
            request: SendTransactionRequest(to: "0x1111111111111111111111111111111111111111", value: "0")
        ),
        equals: error(
            code: .requestFailed,
            operation: .walletSendTransaction,
            message: "Transaction simulation failed",
            status: 400,
            retryable: false,
            upstreamError: upstream(
                service: .waas,
                name: "TransactionSimulationFailed",
                code: "7314",
                message: "Transaction simulation failed",
                status: 400
            )
        )
    )
}

@Test func TestPublicErrorContractsStaleNonceExecuteIsRequestFailure() async throws {
    // WaaS rejects a stale nonce (7206) in its credential middleware before Execute runs, so an
    // Execute still rejected after the resends was never submitted.
    let fixture = try makeRestoredWalletClient()
    try fixture.transport.enqueue(
        sponsoredPrepareResponse("txn-stale-nonce"),
        for: WaasAPI.PrepareEthereumTransaction.urlPath
    )
    for _ in 0..<3 {
        fixture.transport.enqueueRawHTTPError(
            statusCode: 412,
            body: Data(
                #"{"error":"PreconditionFailed","code":7206,"msg":"Precondition failed; try again with a higher nonce value","status":412}"#.utf8
            ),
            for: WaasAPI.Execute.urlPath
        )
    }

    await expectPublicError(
        try await fixture.client.sendTransaction(
            network: .polygon,
            request: SendTransactionRequest(to: "0x1111111111111111111111111111111111111111", value: "0")
        ),
        equals: error(
            code: .requestFailed,
            operation: .walletSendTransaction,
            message: "Precondition failed; try again with a higher nonce value",
            status: 412,
            retryable: true,
            upstreamError: upstream(
                service: .waas,
                name: "PreconditionFailed",
                code: "7206",
                message: "Precondition failed; try again with a higher nonce value",
                status: 412
            )
        )
    )
    #expect(fixture.transport.requestCount(for: WaasAPI.Execute.urlPath) == 3)
}

@Test(arguments: [
    (7201, "InvalidSignature", "The signature was invalid", 400),
    (7205, "UsageLimitExceeded", "Too many requests", 429),
    (7207, "Unauthorized", "Unauthorized", 401),
])
func TestPublicErrorContractsExecuteRefusedBeforeSubmissionIsRequestFailure(
    _ refusal: (code: Int, name: String, message: String, status: Int)
) async throws {
    // WaaS refuses these before Execute submits anything (in its credential middleware, or for
    // 7207 also in Execute's access checks), so the write is not unconfirmed.
    let fixture = try makeRestoredWalletClient()
    try fixture.transport.enqueue(
        sponsoredPrepareResponse("txn-refused"),
        for: WaasAPI.PrepareEthereumTransaction.urlPath
    )
    fixture.transport.enqueueRawHTTPError(
        statusCode: refusal.status,
        body: Data(
            #"{"error":"\#(refusal.name)","code":\#(refusal.code),"msg":"\#(refusal.message)","status":\#(refusal.status)}"#.utf8
        ),
        for: WaasAPI.Execute.urlPath
    )
    // A 7207 starts a background credential read; this one keeps the session.
    try fixture.transport.enqueue(
        WaasAPI.GetCredential.Response(
            credential: WaasCredentialInfo(
                credentialId: "0xmock-credential",
                type: .direct,
                expiresAt: "2099-01-01T00:00:00Z",
                isCaller: true
            )
        ),
        for: WaasAPI.GetCredential.urlPath
    )

    await expectPublicError(
        try await fixture.client.sendTransaction(
            network: .polygon,
            request: SendTransactionRequest(to: "0x1111111111111111111111111111111111111111", value: "0")
        ),
        equals: error(
            code: .requestFailed,
            operation: .walletSendTransaction,
            message: refusal.message,
            status: refusal.status,
            retryable: false,
            upstreamError: upstream(
                service: .waas,
                name: refusal.name,
                code: String(refusal.code),
                message: refusal.message,
                status: refusal.status
            )
        )
    )
    #expect(fixture.client.activeWallet?.id == "wallet-main")
}

@Test func TestPublicErrorContractsServerRejectedCredentialDuringTransactionFlow() async throws {
    let keyExpired = Data(#"{"error":"KeyExpired","code":7203,"msg":"key expired","status":400}"#.utf8)
    let request = SendTransactionRequest(to: "0x1111111111111111111111111111111111111111", value: "0")
    func preparedFixture(txnId: String) throws -> MockWalletClientFixture {
        let fixture = try makeRestoredWalletClient()
        try fixture.transport.enqueue(
            PrepareResponse(
                txnId: txnId,
                status: .quoted,
                feeOptions: [],
                sponsored: true,
                expiresAt: "2026-04-27T00:00:00Z"
            ),
            for: WaasAPI.PrepareEthereumTransaction.urlPath
        )
        return fixture
    }

    // The credential middleware rejects Execute before its handler runs, so nothing was sent.
    let executeFixture = try preparedFixture(txnId: "txn-execute-expired")
    executeFixture.transport.enqueueRawHTTPError(statusCode: 400, body: keyExpired, for: WaasAPI.Execute.urlPath)
    await expectPublicError(
        try await executeFixture.client.sendTransaction(network: .polygon, request: request),
        equals: error(
            code: .sessionExpired,
            operation: .walletSendTransaction,
            message: "No active credential."
        )
    )
    #expect(executeFixture.client.session == nil)

    // After a submitted transaction, the status lookup failure keeps its txnId.
    let pollingFixture = try preparedFixture(txnId: "txn-polling-expired")
    try pollingFixture.transport.enqueue(ExecuteResponse(status: .pending), for: WaasAPI.Execute.urlPath)
    pollingFixture.transport.enqueueRawHTTPError(
        statusCode: 400,
        body: keyExpired,
        for: WaasAPI.TransactionStatusMethod.urlPath
    )
    await expectPublicError(
        try await pollingFixture.client.sendTransaction(network: .polygon, request: request),
        equals: error(
            code: .transactionStatusLookupFailed,
            operation: .walletTransactionStatus,
            message: "Transaction was submitted, but status polling failed",
            status: 400,
            retryable: true,
            txnId: "txn-polling-expired",
            upstreamError: upstream(
                service: .waas,
                name: "KeyExpired",
                code: "7203",
                message: "key expired",
                status: 400
            )
        )
    )
    #expect(pollingFixture.client.session == nil)
}

@Test func TestPublicErrorContractsTransactionStatusPollingFailuresPreserveTxnAndUpstreamDetails() async throws {
    let backendFixture = try makeRestoredWalletClient()
    try backendFixture.transport.enqueue(
        sponsoredPrepareResponse("txn-status"),
        for: WaasAPI.PrepareEthereumTransaction.urlPath
    )
    try backendFixture.transport.enqueue(
        ExecuteResponse(status: .pending),
        for: WaasAPI.Execute.urlPath
    )
    backendFixture.transport.enqueueRawHTTPError(
        statusCode: 404,
        body: Data(#"{"error":"TransactionNotFound","code":7308,"msg":"Transaction not found","status":404}"#.utf8),
        for: WaasAPI.TransactionStatusMethod.urlPath
    )

    await expectPublicError(
        try await backendFixture.client.sendTransaction(
            network: .polygon,
            request: SendTransactionRequest(to: "0x1111111111111111111111111111111111111111", value: "0")
        ),
        equals: error(
            code: .transactionStatusLookupFailed,
            operation: .walletTransactionStatus,
            message: "Transaction was submitted, but status polling failed",
            status: 404,
            retryable: true,
            txnId: "txn-status",
            upstreamError: upstream(
                service: .waas,
                name: "TransactionNotFound",
                code: "7308",
                message: "Transaction not found",
                status: 404
            )
        )
    )

    let transportFixture = try makeRestoredWalletClient()
    try transportFixture.transport.enqueue(
        sponsoredPrepareResponse("txn-transport"),
        for: WaasAPI.PrepareEthereumTransaction.urlPath
    )
    try transportFixture.transport.enqueue(
        ExecuteResponse(status: .pending),
        for: WaasAPI.Execute.urlPath
    )
    transportFixture.transport.enqueueTransportError(
        WebRPCTransportError(message: "WebRPC request failed"),
        for: WaasAPI.TransactionStatusMethod.urlPath
    )

    await expectPublicError(
        try await transportFixture.client.sendTransaction(
            network: .polygon,
            request: SendTransactionRequest(to: "0x1111111111111111111111111111111111111111", value: "0")
        ),
        equals: error(
            code: .transactionStatusLookupFailed,
            operation: .walletTransactionStatus,
            message: "Transaction was submitted, but status polling failed",
            retryable: true,
            txnId: "txn-transport",
            upstreamError: upstream(
                service: .waas,
                name: "WebrpcRequestFailed",
                code: "-1",
                message: "WebRPC request failed"
            )
        )
    )
}

@Test func TestPublicErrorContractsIndexerFailuresHaveUpstreamDetails() async throws {
    let backendClient = makeRecordingIndexerClient(
        recorder: IndexerRequestRecorder(
            statusCode: 500,
            responseBody: Data(#"{"error":"IndexerDown","code":123,"message":"down"}"#.utf8)
        )
    )

    await expectPublicError(
        try await backendClient.getBalances(
            GetBalancesParams(walletAddress: "0x1111111111111111111111111111111111111111", networks: [.polygon])
        ),
        equals: error(
            code: .httpError,
            operation: .indexerGetBalances,
            message: "down",
            status: 500,
            retryable: true,
            upstreamError: upstream(
                service: .indexer,
                name: "IndexerDown",
                code: "123",
                message: "down",
                status: 500
            )
        )
    )

    // A `msg` field is used as the message when `message` is absent.
    let msgFieldClient = makeRecordingIndexerClient(
        recorder: IndexerRequestRecorder(
            statusCode: 500,
            responseBody: Data(#"{"msg":"gateway unavailable"}"#.utf8)
        )
    )
    await expectPublicError(
        try await msgFieldClient.getBalances(
            GetBalancesParams(walletAddress: "0x1111111111111111111111111111111111111111", networks: [.polygon], includeMetadata: true)
        ),
        equals: error(
            code: .httpError,
            operation: .indexerGetBalances,
            message: "gateway unavailable",
            status: 500,
            retryable: true,
            upstreamError: upstream(
                service: .indexer,
                message: "gateway unavailable",
                status: 500
            )
        )
    )

    // A 4xx without a usable message is not retryable and gets the generic HTTP message.
    let notFoundClient = makeRecordingIndexerClient(
        recorder: IndexerRequestRecorder(
            statusCode: 404,
            responseBody: Data(#"{"cause":"not found"}"#.utf8)
        )
    )
    await expectPublicError(
        try await notFoundClient.getTransactionHistory(
            GetTransactionHistoryParams(walletAddress: "0x1111111111111111111111111111111111111111", networks: [.polygon])
        ),
        equals: error(
            code: .httpError,
            operation: .indexerGetTransactionHistory,
            message: "indexer.getTransactionHistory failed with HTTP 404",
            status: 404,
            retryable: false,
            upstreamError: upstream(
                service: .indexer,
                message: "indexer.getTransactionHistory failed with HTTP 404",
                cause: "not found",
                status: 404
            )
        )
    )

    let nonJsonClient = makeRecordingIndexerClient(
        recorder: IndexerRequestRecorder(
            statusCode: 502,
            responseBody: Data("<html>Bad Gateway</html>".utf8)
        )
    )
    let nonJsonFailure = await publicError {
        try await nonJsonClient.getBalances(
            GetBalancesParams(walletAddress: "0x1111111111111111111111111111111111111111", networks: [.polygon])
        )
    }
    #expect(nonJsonFailure == error(
        code: .httpError,
        operation: .indexerGetBalances,
        message: "Unreadable response from the wallet service (HTTP 502). If this repeats, check the publishable key.",
        status: 502,
        retryable: true,
        upstreamError: upstream(
            service: .indexer,
            message: "indexer.getBalances failed with HTTP 502",
            status: 502
        )
    ))
    #expect(nonJsonFailure.message?.contains("Bad Gateway") == false)
    #expect(nonJsonFailure.upstreamError?.message?.contains("Bad Gateway") == false)

    let transportClient = makeRecordingIndexerClient(
        recorder: IndexerRequestRecorder(transportError: URLError(.cannotConnectToHost))
    )
    await expectPublicError(
        try await transportClient.getBalances(
            GetBalancesParams(walletAddress: "0x1111111111111111111111111111111111111111", networks: [.polygon])
        ),
        equals: error(
            code: .requestFailed,
            operation: .indexerGetBalances,
            message: URLError(.cannotConnectToHost).localizedDescription,
            retryable: true,
            upstreamError: upstream(
                service: .indexer,
                name: "NSURLError",
                message: URLError(.cannotConnectToHost).localizedDescription
            )
        )
    )

    let malformedClient = makeRecordingIndexerClient(
        recorder: IndexerRequestRecorder(
            statusCode: 200,
            responseBody: Data("not json".utf8)
        )
    )
    await expectPublicError(
        try await malformedClient.getTransactionHistory(
            GetTransactionHistoryParams(walletAddress: "0x1111111111111111111111111111111111111111", networks: [.polygon])
        ),
        equals: error(
            code: .invalidResponse,
            operation: .indexerGetTransactionHistory,
            message: "Invalid JSON response from indexer.getTransactionHistory",
            status: 200,
            upstreamError: upstream(
                service: .indexer,
                message: "Invalid JSON response from indexer.getTransactionHistory",
                status: 200
            )
        )
    )

    let invalidUrlClient = IndexerClient(
        publishableKey: "test-key",
        environment: OMSWalletEnvironment(
            walletApiUrl: "https://wallet.example.test",
            indexerGatewayUrl: "http://[::1"
        )
    )
    let invalidUrlFailure = await publicError {
        try await invalidUrlClient.getBalances(
            GetBalancesParams(walletAddress: "0x1111111111111111111111111111111111111111", networks: [.polygon])
        )
    }
    #expect(invalidUrlFailure.code == .validationError)
    #expect(invalidUrlFailure.operation == .indexerGetBalances)
    #expect(invalidUrlFailure.status == nil)
    #expect(invalidUrlFailure.retryable == nil)
    #expect(invalidUrlFailure.upstreamError == nil)
}

private let publicErrorOIDCProvider = CustomOIDCProviderConfiguration(
    issuer: "https://issuer.example.test",
    clientID: "client-123",
    authorizationURL: "https://issuer.example.test/authorize",
    providerRedirectURI: "omsclientswiftdemo://auth/callback"
)

private func makeRestoredWalletClient() throws -> MockWalletClientFixture {
    let fixture = makeMockWalletClient()
    try seedSession(fixture, wallet: activeTestWallet("0x1111111111111111111111111111111111111111", id: "wallet-main"))
    return fixture
}

private func expectPublicError<T>(
    _ operation: @autoclosure @escaping () async throws -> T,
    equals expected: PublicErrorContract,
    sourceLocation: SourceLocation = #_sourceLocation
) async {
    let actual = await publicError(operation)
    #expect(actual == expected, sourceLocation: sourceLocation)
}

private func publicError<T>(
    _ operation: () async throws -> T,
    sourceLocation: SourceLocation = #_sourceLocation
) async -> PublicErrorContract {
    do {
        _ = try await operation()
        Issue.record("Expected public SDK error", sourceLocation: sourceLocation)
        return PublicErrorContract(
            code: nil,
            operation: nil,
            message: nil,
            status: nil,
            retryable: nil,
            txnId: nil,
            upstreamError: nil
        )
    } catch {
        return serialize(error)
    }
}

private func serialize(_ error: any Error) -> PublicErrorContract {
    guard let sdkError = error as? OMSWalletError else {
        return PublicErrorContract(
            code: nil,
            operation: nil,
            message: error.localizedDescription,
            status: nil,
            retryable: nil,
            txnId: nil,
            upstreamError: nil
        )
    }

    return serialize(sdkError)
}

private func serialize(_ error: OMSWalletError) -> PublicErrorContract {
    PublicErrorContract(
        code: error.code,
        operation: error.operation,
        message: error.localizedDescription,
        status: error.status,
        retryable: error.retryable,
        txnId: error.txnId,
        upstreamError: error.upstreamError.map {
            SerializedUpstreamError(
                service: $0.service,
                name: $0.name,
                code: $0.code,
                message: $0.message,
                cause: $0.cause,
                status: $0.status
            )
        }
    )
}

private func error(
    code: OMSWalletErrorCode,
    operation: OMSWalletOperation,
    message: String,
    status: Int? = nil,
    retryable: Bool? = nil,
    txnId: String? = nil,
    upstreamError: SerializedUpstreamError? = nil
) -> PublicErrorContract {
    PublicErrorContract(
        code: code,
        operation: operation,
        message: message,
        status: status,
        retryable: retryable,
        txnId: txnId,
        upstreamError: upstreamError
    )
}

private func upstream(
    service: OMSWalletUpstreamService,
    name: String? = nil,
    code: String? = nil,
    message: String? = nil,
    cause: String? = nil,
    status: Int? = nil
) -> SerializedUpstreamError {
    SerializedUpstreamError(
        service: service,
        name: name,
        code: code,
        message: message,
        cause: cause,
        status: status
    )
}

private struct PublicErrorContract: Equatable {
    let code: OMSWalletErrorCode?
    let operation: OMSWalletOperation?
    let message: String?
    let status: Int?
    let retryable: Bool?
    let txnId: String?
    let upstreamError: SerializedUpstreamError?
}

private struct SerializedUpstreamError: Equatable {
    let service: OMSWalletUpstreamService?
    let name: String?
    let code: String?
    let message: String?
    let cause: String?
    let status: Int?
}

private final class ThrowingOIDCRedirectAuthStore: OIDCRedirectAuthStore, @unchecked Sendable {
    func load() throws -> PendingOIDCRedirectAuth? {
        nil
    }

    func save(_ pending: PendingOIDCRedirectAuth) throws {
        throw TestStorageError.saveFailed
    }

    func clear() throws {}
}

private final class LoadThrowingOIDCRedirectAuthStore: OIDCRedirectAuthStore, @unchecked Sendable {
    func load() throws -> PendingOIDCRedirectAuth? {
        throw TestStorageError.loadFailed
    }

    func save(_ pending: PendingOIDCRedirectAuth) throws {}

    func clear() throws {}
}

enum TestStorageError: LocalizedError {
    case loadFailed
    case saveFailed

    var errorDescription: String? {
        switch self {
        case .loadFailed:
            return "OIDC redirect state load failed"
        case .saveFailed:
            return "OIDC redirect state save failed"
        }
    }
}
