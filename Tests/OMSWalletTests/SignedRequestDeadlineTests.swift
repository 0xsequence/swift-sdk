import Foundation
import Testing
@testable import OMSWallet

private struct SigningFailure: Error {}

/// A signer whose keychain operations fail, as when its key cannot be read.
private final class FailingCredentialSigner: CredentialSigner, @unchecked Sendable {
    let alg: SigningAlgorithm = .ecdsaP256Sha256

    func credentialId() throws -> String { "0xfailing-credential" }
    func nextNonce() throws -> String { throw SigningFailure() }
    func sign(preimage: String) throws -> String { throw SigningFailure() }
    func hasCredential() throws -> Bool { true }
    func clear() throws {}
}

/// A transport whose requests never complete until their task is cancelled.
private final class HangingTransport: WebRPCTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0
    private var cancellations = 0

    var callCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return calls
    }

    var cancellationCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return cancellations
    }

    func post(baseURL: String, path: String, body: Data, headers: [String: String]) async throws -> WebRPCHTTPResponse {
        recordCall()
        do {
            try await Task.sleep(nanoseconds: 60_000_000_000)
        } catch {
            recordCancellation()
            throw error
        }
        return WebRPCHTTPResponse(statusCode: 200, body: Data("{}".utf8))
    }

    private func recordCall() {
        lock.lock()
        defer { lock.unlock() }
        calls += 1
    }

    private func recordCancellation() {
        lock.lock()
        defer { lock.unlock() }
        cancellations += 1
    }
}

extension SignedRequestGate {
    /// Takes `credentialId`'s turn, as a request in flight does, until the returned closure is
    /// called.
    func hold(_ credentialId: String? = nil) async -> @Sendable () -> Void {
        let (started, start) = AsyncStream<Never>.makeStream()
        let (running, end) = AsyncStream<Never>.makeStream()
        _ = Task {
            try await run(credentialId) {
                start.finish()
                for await _ in running {}
            }
        }
        for await _ in started {}
        return { end.finish() }
    }
}

private func sessionTransport(
    base: any WebRPCTransport,
    gate: SignedRequestGate = SignedRequestGate(),
    deadlineSeconds: TimeInterval
) -> SessionCredentialTransport {
    SessionCredentialTransport(
        base: base,
        gate: gate,
        activeSession: { nil },
        onResponse: { _, _, _ in },
        deadlineSeconds: deadlineSeconds
    )
}

@Test func TestSigningFailureIsReportedAsNotSent() async throws {
    let transport = SignedWaasTransport(publishableKey: "pk", scope: "project", signer: FailingCredentialSigner())

    do {
        _ = try await transport.post(baseURL: "https://waas.invalid", path: "/rpc/Waas/Execute", body: Data("{}".utf8), headers: [:])
        Issue.record("Expected signing to fail")
    } catch let error as RequestNotSentError {
        #expect(error.underlying is SigningFailure)
    }
}

@Test func TestExecuteThatFailedBeforeSendingIsRequestFailure() async throws {
    // Nothing reached WaaS, so the transaction is not unconfirmed and has no `txnId` to check.
    let fixture = makeMockWalletClient()
    try seedSession(fixture, wallet: activeTestWallet("0x1111111111111111111111111111111111111111", id: "wallet-main"))
    try fixture.transport.enqueue(
        sponsoredPrepareResponse("txn-unsent"),
        for: WaasAPI.PrepareEthereumTransaction.urlPath
    )
    fixture.transport.enqueueError(RequestNotSentError(underlying: SigningFailure()), for: WaasAPI.Execute.urlPath)

    do {
        _ = try await fixture.client.sendTransaction(
            network: .polygon,
            request: SendTransactionRequest(to: "0x2222222222222222222222222222222222222222", value: "0")
        )
        Issue.record("Expected the unsent Execute to fail")
    } catch let error as OMSWalletError {
        #expect(error.code == .requestFailed)
        #expect(error.txnId == nil)
    }
}

@Test func TestRequestThatNeverGetsItsTurnIsNotSentAfterTheDeadline() async throws {
    let gate = SignedRequestGate()
    // An expiry read holds the turn and never finishes.
    let release = await gate.hold()
    let base = MockWaasTransport()
    let transport = sessionTransport(base: base, gate: gate, deadlineSeconds: 0.2)
    let record = RequestSendRecord()

    do {
        _ = try await RequestSendRecord.$current.withValue(record) {
            try await transport.post(baseURL: "https://waas.test", path: WaasAPI.Execute.urlPath, body: Data("{}".utf8), headers: [:])
        }
        Issue.record("Expected the deadline to pass")
    } catch is RequestNotSentError {}

    #expect(record.failedBeforeSending)
    #expect(base.totalRequestCount == 0)
    // The expired request left the queue as it was: once the read ends, requests run again.
    release()
    try await gate.run {}
}

@Test func TestRequestThatHangsAfterItWasSentTimesOutAsPossiblySent() async throws {
    let gate = SignedRequestGate()
    let base = HangingTransport()
    let transport = sessionTransport(base: base, gate: gate, deadlineSeconds: 0.2)
    let record = RequestSendRecord()

    do {
        _ = try await RequestSendRecord.$current.withValue(record) {
            try await transport.post(baseURL: "https://waas.test", path: WaasAPI.Execute.urlPath, body: Data("{}".utf8), headers: [:])
        }
        Issue.record("Expected the deadline to pass")
    } catch is RequestNotSentError {
        Issue.record("A request that was sent must not be reported as not sent")
    } catch let error as URLError {
        #expect(error.code == .timedOut)
    }

    #expect(!record.failedBeforeSending)
    #expect(base.callCount == 1)
    // The caller is answered before the request is cancelled; wait for the cancellation to land.
    for _ in 0..<100 where base.cancellationCount == 0 {
        try await Task.sleep(nanoseconds: 10_000_000)
    }
    #expect(base.cancellationCount == 1)
    // The request released the gate when it was cancelled.
    try await gate.run {}
}

@Test func TestCancelledQueuedRequestLetsTheNextOneWaitForTheOneInFlight() async throws {
    let gate = SignedRequestGate()
    let release = await gate.hold()
    let base = MockWaasTransport()
    try base.enqueue(SignMessageResponse(signature: "0xsigned"), for: WaasAPI.SignMessage.urlPath)
    let transport = sessionTransport(base: base, gate: gate, deadlineSeconds: 10)
    func send() -> Task<WebRPCHTTPResponse, any Error> {
        Task {
            try await transport.post(baseURL: "https://waas.test", path: WaasAPI.SignMessage.urlPath, body: Data("{}".utf8), headers: [:])
        }
    }

    let cancelled = send()
    while !gate.hasWaiters {
        await Task.yield()
    }
    cancelled.cancel()
    // It is answered at once, while the request ahead of it still runs.
    await #expect(throws: CancellationError.self) { _ = try await cancelled.value }

    let next = send()
    try await Task.sleep(nanoseconds: 50_000_000)
    #expect(base.totalRequestCount == 0)
    release()
    #expect(try await next.value.statusCode == 200)
    #expect(base.totalRequestCount == 1)
}

@Test func TestRequestStartedByAResponseIsNotHeldToTheAnsweredRequestsSender() async throws {
    let base = MockWaasTransport()
    try base.enqueue(SignMessageResponse(signature: "0xfirst"), for: WaasAPI.SignMessage.urlPath)
    try base.enqueue(SignMessageResponse(signature: "0xfollowing"), for: WaasAPI.SignMessage.urlPath)
    let gate = SignedRequestGate()
    let following = sessionTransport(base: base, gate: gate, deadlineSeconds: 10)
    let followUp = LockedBox<Task<WebRPCHTTPResponse, any Error>?>(nil)
    let transport = SessionCredentialTransport(
        base: base,
        gate: gate,
        activeSession: { SessionState() },
        // As the session does when an answer shows the credential has to be renewed.
        onResponse: { _, path, _ in
            followUp.withValue {
                $0 = Task {
                    try await following.post(baseURL: "https://waas.test", path: path, body: Data("{}".utf8), headers: [:])
                }
            }
        }
    )
    let asked = LockedBox(0)
    // The sender's condition holds for its own request only.
    let record = RequestSendRecord {
        asked.withValue { count in
            count += 1
            return count == 1
        }
    }

    _ = try await RequestSendRecord.$current.withValue(record) {
        try await transport.post(baseURL: "https://waas.test", path: WaasAPI.SignMessage.urlPath, body: Data("{}".utf8), headers: [:])
    }
    let task = try #require(followUp.withValue { $0 })

    #expect(try await task.value.statusCode == 200)
    #expect(!record.failedBeforeSending)
    #expect(asked.withValue { $0 } == 1)
}

// MARK: - A signer that blocks past the deadline

/// Counts the HTTP requests sent to its host, per path, and answers them from `responses`.
private final class CountingURLProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var counts: [String: [String: Int]] = [:]
    nonisolated(unsafe) private static var responses: [String: [String: Data]] = [:]

    static func register(responses: [String: Data] = [:]) -> String {
        let host = "count-\(UUID().uuidString.lowercased()).test"
        lock.lock()
        counts[host] = [:]
        self.responses[host] = responses
        lock.unlock()
        return host
    }

    static func count(host: String, pathSuffix: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return (counts[host] ?? [:]).filter { $0.key.hasSuffix(pathSuffix) }.map(\.value).reduce(0, +)
    }

    static func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CountingURLProtocol.self]
        return URLSession(configuration: configuration)
    }

    override class func canInit(with request: URLRequest) -> Bool {
        guard let host = request.url?.host else {
            return false
        }
        lock.lock()
        defer { lock.unlock() }
        return counts[host] != nil
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let host = request.url?.host ?? ""
        let path = request.url?.path ?? ""
        Self.lock.lock()
        Self.counts[host, default: [:]][path, default: 0] += 1
        let body = Self.responses[host]?.first { path.hasSuffix($0.key) }?.value ?? Data("{}".utf8)
        Self.lock.unlock()
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

/// Blocks its thread for `blockSeconds` while signing a preimage that contains `blockOn`, as a
/// keychain operation waiting on the system can.
private final class BlockingSigner: CredentialSigner, @unchecked Sendable {
    let alg: SigningAlgorithm = .ecdsaP256Sha256
    private let blockOn: String
    private let blockSeconds: TimeInterval
    private let lock = NSLock()
    private var nonce = 0
    private var signing = false
    private let released = DispatchSemaphore(value: 0)

    init(blockOn: String, blockSeconds: TimeInterval) {
        self.blockOn = blockOn
        self.blockSeconds = blockSeconds
    }

    /// Lets a blocked signature finish before `blockSeconds`.
    func release() {
        released.signal()
    }

    var isSigning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return signing
    }

    func credentialId() throws -> String { "0xmock-credential" }
    func hasCredential() throws -> Bool { true }
    func clear() throws {}

    func nextNonce() throws -> String {
        lock.lock()
        defer { lock.unlock() }
        nonce += 1
        return String(nonce)
    }

    func sign(preimage: String) throws -> String {
        if preimage.contains(blockOn) {
            setSigning(true)
            _ = released.wait(timeout: .now() + blockSeconds)
            setSigning(false)
        }
        return "0xsignature"
    }

    private func setSigning(_ value: Bool) {
        lock.lock()
        defer { lock.unlock() }
        signing = value
    }
}

@Test func TestBlockingSignerReturnsAtTheDeadlineWithoutSending() async throws {
    let host = CountingURLProtocol.register()
    // Blocks until the test releases it, so the caller's answer is checked while it still runs.
    let signer = BlockingSigner(blockOn: "SignMessage", blockSeconds: 60)
    let gate = SignedRequestGate()
    let transport = sessionTransport(
        base: SignedWaasTransport(publishableKey: "pk", scope: "prj_project", signer: signer, session: CountingURLProtocol.session()),
        gate: gate,
        deadlineSeconds: 2
    )
    let record = RequestSendRecord()

    do {
        _ = try await RequestSendRecord.$current.withValue(record) {
            try await transport.post(baseURL: "https://\(host)", path: WaasAPI.SignMessage.urlPath, body: Data("{}".utf8), headers: [:])
        }
        Issue.record("Expected the deadline to pass")
    } catch is RequestNotSentError {}

    // The caller has its answer at the deadline, while the signer is still running.
    #expect(signer.isSigning)
    #expect(record.failedBeforeSending)
    // The request keeps its turn until its signer stops; then it ends without sending.
    signer.release()
    let release = await gate.hold()
    #expect(!signer.isSigning)
    release()
    try await Task.sleep(nanoseconds: 100_000_000)
    #expect(CountingURLProtocol.count(host: host, pathSuffix: "/SignMessage") == 0)
}

@Test func TestExecuteSignedPastTheDeadlineIsARequestFailure() async throws {
    // Nothing reached WaaS, so the transaction is not unconfirmed and has no `txnId` to check.
    let host = CountingURLProtocol.register(responses: [
        "/PrepareEthereumTransaction": try WebRPCJSON.makeEncoder().encode(
            sponsoredPrepareResponse("txn-unsent")
        )
    ])
    let signer = BlockingSigner(blockOn: "/Execute", blockSeconds: 60)
    let projectId = "prj_\(UUID().uuidString)"
    let keychain = InMemoryKeychain()
    try keychain.set(
        StorableCredentials(
            wallet: activeTestWallet("0x1111111111111111111111111111111111111111", id: "wallet-main"),
            signerCredentialId: try signer.credentialId(),
            alg: signer.alg,
            expiresAt: "2099-01-01T00:00:00Z",
            auth: .email(OMSWalletEmailSessionAuth(email: "user@example.com")),
            expiryBounds: testExpiryBounds
        ).jsonString(),
        forKey: Constants.credentialsStorageKey(environment: testEnvironment, scope: projectId)
    )
    let client = WalletClient(
        publishableKeyHolder: PublishableKeyHolder("pk"),
        projectId: projectId,
        environment: testEnvironment,
        credentialSession: WalletCredentialSession(
            environment: testEnvironment,
            projectId: projectId,
            keychain: keychain,
            signerFactory: { _, _, _ in signer },
            guestSignerFactory: { _, _, _ in MockCredentialSigner() }
        ),
        signedClient: WaasClient(
            baseURL: "https://\(host)",
            transport: SignedWaasTransport(publishableKey: "pk", scope: projectId, signer: signer, session: CountingURLProtocol.session())
        ),
        authClient: WaasClient(baseURL: "https://\(host)", transport: MockWaasTransport()),
        publicClient: WaasPublicClient(baseURL: "https://\(host)", transport: MockWaasTransport()),
        runWhenActive: { _ in {} },
        // Prepare has to finish within it, also on a busy machine.
        signedRequestDeadlineSeconds: 3
    )
    #expect(client.walletId == "wallet-main")

    do {
        _ = try await client.sendTransaction(
            network: .polygon,
            request: SendTransactionRequest(to: "0x2222222222222222222222222222222222222222", value: "0")
        )
        Issue.record("Expected the Execute to time out")
    } catch let error as OMSWalletError {
        #expect(error.code == .requestFailed)
        #expect(error.txnId == nil)
    }

    signer.release()
    try await Task.sleep(nanoseconds: 200_000_000)
    #expect(CountingURLProtocol.count(host: host, pathSuffix: "/PrepareEthereumTransaction") == 1)
    #expect(CountingURLProtocol.count(host: host, pathSuffix: "/Execute") == 0)
}

@Test func TestCancelledCallerIsAnsweredAtOnceWhileItsSignerRuns() async throws {
    let host = CountingURLProtocol.register()
    let signer = BlockingSigner(blockOn: "SignMessage", blockSeconds: 60)
    let gate = SignedRequestGate()
    let transport = sessionTransport(
        base: SignedWaasTransport(publishableKey: "pk", scope: "prj_project", signer: signer, session: CountingURLProtocol.session()),
        gate: gate,
        deadlineSeconds: 30
    )
    let caller = Task {
        try await transport.post(baseURL: "https://\(host)", path: WaasAPI.SignMessage.urlPath, body: Data("{}".utf8), headers: [:])
    }
    for _ in 0..<1000 where !signer.isSigning {
        try await Task.sleep(nanoseconds: 10_000_000)
    }

    let cancelledAt = Date()
    caller.cancel()
    await #expect(throws: CancellationError.self) { try await caller.value }

    #expect(Date().timeIntervalSince(cancelledAt) < 10)
    #expect(signer.isSigning)
    // The request keeps its turn until its signer stops, and then sends nothing.
    signer.release()
    let release = await gate.hold()
    #expect(!signer.isSigning)
    release()
    try await Task.sleep(nanoseconds: 100_000_000)
    #expect(CountingURLProtocol.count(host: host, pathSuffix: "/SignMessage") == 0)
}

enum SessionEndWhileQueued: CaseIterable {
    case signOut, serverRejection, keyReplacedElsewhere
}

@Test(arguments: SessionEndWhileQueued.allCases)
func TestRequestStillQueuedWhenItsSessionEndsIsNotSent(_ end: SessionEndWhileQueued) async throws {
    let fixture = makeMockWalletClient()
    try seedSession(fixture, wallet: activeTestWallet("0x1111111111111111111111111111111111111111", id: "wallet-main"))
    if end == .serverRejection {
        fixture.transport.enqueueRawHTTPError(
            statusCode: 400,
            body: Data(#"{"error":"KeyExpired","code":7203,"msg":"key expired","status":400}"#.utf8),
            for: WaasAPI.SignMessage.urlPath
        )
    } else {
        try fixture.transport.enqueue(SignMessageResponse(signature: "0xsigned"), for: WaasAPI.SignMessage.urlPath)
    }
    try fixture.transport.enqueue(SignMessageResponse(signature: "0xqueued"), for: WaasAPI.SignMessage.urlPath)
    let held = fixture.transport.holdNextResponse(for: WaasAPI.SignMessage.urlPath)
    let client = fixture.client
    let sent = Task { try await client.signMessage(network: .polygon, message: "sent") }
    await held.waitForRequest()
    let queued = Task { try await client.signMessage(network: .polygon, message: "queued") }
    while !client.signedRequestGate.hasWaiters {
        await Task.yield()
    }

    switch end {
    case .signOut:
        try client.signOut()
    case .serverRejection:
        break
    case .keyReplacedElsewhere:
        fixture.signer.replaceKey(credentialId: "0xnewer-sign-in")
    }
    held.open()

    let error = await #expect(throws: OMSWalletError.self) { try await queued.value }
    #expect(error?.code == (end == .serverRejection ? .sessionExpired : .sessionMissing))
    #expect(error?.operation == .walletSignMessage)
    #expect(fixture.transport.requestCount(for: WaasAPI.SignMessage.urlPath) == 1)
    #expect(fixture.signer.hasStoredCredential == (end == .keyReplacedElsewhere))
    // The request already sent keeps its own answer.
    if end == .serverRejection {
        await #expect(throws: OMSWalletError.self) { try await sent.value }
    } else {
        #expect(try await sent.value == "0xsigned")
    }
}

/// A client whose requests are signed by `signer` and counted at `host`, with no session stored.
private func makeSigningClient(
    host: String,
    signer: any CredentialSigner,
    projectId: String = "prj_\(UUID().uuidString)",
    keychain: InMemoryKeychain = InMemoryKeychain()
) -> WalletClient {
    let transport = SignedWaasTransport(
        publishableKey: "pk", scope: projectId, signer: signer, session: CountingURLProtocol.session()
    )
    return WalletClient(
        publishableKeyHolder: PublishableKeyHolder("pk"),
        projectId: projectId,
        environment: testEnvironment,
        credentialSession: WalletCredentialSession(
            environment: testEnvironment,
            projectId: projectId,
            keychain: keychain,
            signerFactory: { _, _, _ in signer },
            guestSignerFactory: { _, _, _ in signer }
        ),
        signedClient: WaasClient(baseURL: "https://\(host)", transport: transport),
        authClient: WaasClient(baseURL: "https://\(host)", transport: transport),
        publicClient: WaasPublicClient(baseURL: "https://\(host)", transport: MockWaasTransport()),
        runWhenActive: { _ in {} }
    )
}

enum KeyChangeWhileSigning: CaseIterable {
    case removedBeforeSigning, replacedWhileSigning
}

@Test(arguments: KeyChangeWhileSigning.allCases)
func TestRequestWhoseKeyChangesWhileItIsSignedIsNotSent(_ change: KeyChangeWhileSigning) async throws {
    let host = CountingURLProtocol.register()
    let signer = MockCredentialSigner()
    let projectId = "prj_\(UUID().uuidString)"
    let keychain = InMemoryKeychain()
    try keychain.set(
        StorableCredentials(
            wallet: activeTestWallet("0x1111111111111111111111111111111111111111", id: "wallet-main"),
            signerCredentialId: try signer.credentialId(),
            alg: signer.alg,
            expiresAt: "2099-01-01T00:00:00Z",
            auth: .email(OMSWalletEmailSessionAuth(email: "user@example.com")),
            expiryBounds: testExpiryBounds
        ).jsonString(),
        forKey: Constants.credentialsStorageKey(environment: testEnvironment, scope: projectId)
    )
    let client = makeSigningClient(host: host, signer: signer, projectId: projectId, keychain: keychain)
    #expect(client.walletId == "wallet-main")
    switch change {
    case .removedBeforeSigning:
        signer.onNextNonce = { try? signer.clear() }
    case .replacedWhileSigning:
        signer.onSign = { signer.replaceKey(credentialId: "0xnewer-sign-in") }
    }

    let error = await #expect(throws: OMSWalletError.self) {
        try await client.signMessage(network: .polygon, message: "message")
    }

    #expect(error?.code == .sessionMissing)
    #expect(CountingURLProtocol.count(host: host, pathSuffix: "/SignMessage") == 0)
    #expect(signer.hasStoredCredential == (change == .replacedWhileSigning))
}

enum SignInStart: CaseIterable {
    case email, idToken, guest
}

@Test(arguments: SignInStart.allCases)
func TestSignInsFirstRequestCreatesItsKey(_ start: SignInStart) async throws {
    let host = CountingURLProtocol.register()
    let signer = MockCredentialSigner()
    try signer.clear()
    let client = makeSigningClient(host: host, signer: signer)

    // The stub's empty answer fails the sign-in after its first request, which needs a key to be sent.
    switch start {
    case .email:
        try? await client.startEmailAuth(email: "user@example.com")
    case .idToken:
        _ = try? await client.signInWithOidcIdToken(
            idToken: try fakeOidcIdToken(), issuer: "https://issuer.example", audience: "audience"
        )
    case .guest:
        _ = try? await client.signInAsGuest()
    }

    #expect(CountingURLProtocol.count(host: host, pathSuffix: "/CommitVerifier") == 1)
}
