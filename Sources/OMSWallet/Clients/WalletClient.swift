import Foundation

struct PendingEmailAuth: Sendable {
    let verifier: String
    let challenge: String
    let email: String
    let sessionLifetimeSeconds: UInt32
    /// The key that committed the verifier.
    let signerCredentialId: String
}

struct PendingEmailLink: Sendable {
    let verifier: String
    let challenge: String
    let walletIds: [String]
    let email: String
}

@available(macOS 12.0, iOS 15.0, *)
public final class WalletClient: @unchecked Sendable {
    typealias SessionChangeObserver = @MainActor @Sendable (OMSWalletSessionChangeEvent) -> Void
    typealias SessionChangeObserverRegistration = (id: UUID, observer: SessionChangeObserver)

    /// What changed the session, for its change event. `activation` (a wallet became active) is
    /// published as `walletChanged` when a wallet was active before, and as `signedIn` otherwise.
    enum SessionChange {
        case activation
        /// Another identity took over the session (a guest upgraded by linking an account).
        case signedIn
        case restored
        case expiryUpdated
        case signedOut
        case expired(OMSWalletExpiredSession)
    }

    /// The session lifetime used when a sign-in call does not pass `sessionLifetimeSeconds`
    /// (180 days, the maximum).
    public static let defaultSessionLifetimeSeconds: UInt32 = 15_552_000
    /// The largest `sessionLifetimeSeconds` the SDK accepts (180 days).
    public static let maxSessionLifetimeSeconds: UInt32 = 15_552_000

    /// How long after sign-in or the last credential refresh a successful wallet call triggers a
    /// background refresh of the sliding session expiry.
    static let credentialRefreshIntervalSeconds: TimeInterval = 6 * 60 * 60
    /// The first delay before the expiry timer rechecks a session it could not refresh; each retry
    /// doubles it.
    static let sessionExpiryRetryBaseSeconds: TimeInterval = 60
    /// The cap on that retry delay (15 minutes).
    static let sessionExpiryRetryMaxSeconds: TimeInterval = 15 * 60
    /// The longest the expiry timer sleeps at once (about 100 years, well below 2^63 nanoseconds);
    /// a later expiry is checked again when it wakes.
    static let sessionExpiryMaxTimerDelaySeconds: TimeInterval = 100 * 365 * 24 * 60 * 60
    /// Sleeps for the given seconds; a cancelled task wakes early.
    static let sleep: @Sendable (TimeInterval) async -> Void = { seconds in
        try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000))
    }

    /// Waits between resends of a request; tests shorten it.
    var executeResendDelay: @Sendable (TimeInterval) async -> Void = WalletClient.sleep

    static let defaultTransactionStatusPollTimeoutMs: UInt64 = 60_000
    static let defaultFastTransactionStatusPollIntervalMs: UInt64 = 400
    static let defaultFastTransactionStatusPollCount = 5
    static let defaultTransactionStatusPollIntervalMs: UInt64 = 2_000

    private let sessionLock = NSRecursiveLock()
    /// The clients that sign with the session credential, `authClient` accepting only attested
    /// responses. Both go through `SessionCredentialTransport`.
    private(set) var signedClient: WaasClient
    private(set) var authClient: WaasClient
    var publicClient: WaasPublicClient
    /// Shared by every client that signs with the session credential, so their nonces stay ordered.
    let signedRequestGate = SignedRequestGate()
    /// The deadline of each signed request.
    private let signedRequestDeadlineSeconds: TimeInterval
    let indexerClient: IndexerClient
    /// The publishable key every transport of this client sends; see `adoptPublishableKey(_:)`.
    let publishableKeyHolder: PublishableKeyHolder
    
    let projectId: String
    /// What must accept the enclave measurement of attested responses; see `OMSWallet`.
    let attestationPolicy: OMSWalletAttestationPolicy
    let environment: OMSWalletEnvironment
    let credentialSession: WalletCredentialSession
    let oidcRedirectAuthStore: any OIDCRedirectAuthStore
    private let oidcRedirectAuthLock: NSRecursiveLock
    let oidcNonceGenerator: () throws -> String
    let currentDate: () -> Date
    /// Runs the session read once the app is in the foreground (`ForegroundActivation`).
    let runWhenActive: (@escaping @Sendable () -> Void) -> ForegroundActivation.Cancel
    /// Waits before retrying a session read that could not reach the wallet API.
    let sleep: @Sendable (TimeInterval) async -> Void
    /// Runs a deferred keychain restore once protected data may be readable
    /// (`ForegroundActivation.runWhenProtectedDataAvailable`); the flag allows an immediate check.
    let runWhenProtectedDataAvailable: (Bool, @escaping @Sendable () -> Void) -> ForegroundActivation.Cancel
    /// The current session, replaced under the session lock by every sign-in, sign-out and end.
    var current = SessionState()
    /// When a session read last retried a deferred restore, to retry at most once a second.
    var lastDeferredRestoreAttempt: Date?
    /// The active wallet and session of the last published change; a change is published only when
    /// they differ.
    var publishedState: (wallet: Wallet?, session: OMSWalletSession?) = (nil, nil)
    /// In registration order.
    private(set) var sessionChangeObservers: [SessionChangeObserverRegistration] = []
    /// Held while the guest signs in again or a guest link runs; see `withGuestKey(_:)`.
    let guestKeyGate = SignedRequestGate()

    /// The active wallet, or `nil` until auth completes or a session is restored, while a manual
    /// wallet selection is pending, and after sign-out or session expiry. Same shape as
    /// `listWallets()` entries.
    public var activeWallet: Wallet? {
        retryDeferredRestore(throttled: true)
        return withSessionLock { current.wallet }
    }
    /// The active wallet's ID, or `""` when there is none.
    var walletId: String {
        withSessionLock { current.wallet?.id ?? "" }
    }
    var sessionAuth: OMSWalletSessionAuth? {
        withSessionLock { current.signedIn?.auth }
    }
    var activePendingWalletSelection: PendingWalletSelectionSession? {
        withSessionLock { current.pendingSelection }
    }

    func saveNewPendingOIDCRedirectAuth(
        _ pending: PendingOIDCRedirectAuth,
        requiredSession: SessionState
    ) throws {
        try withOIDCRedirectAuthProjectLock {
            try withSessionLock {
                try requireCurrentSession(requiredSession)
                try oidcRedirectAuthStore.save(pending)
            }
        }
    }

    func loadPendingOIDCRedirectAuth() throws -> PendingOIDCRedirectAuth? {
        try withOIDCRedirectAuthProjectLock { try oidcRedirectAuthStore.load() }
    }

    func consumeOIDCRedirectAuth(_ pending: PendingOIDCRedirectAuth) throws -> Bool {
        try withOIDCRedirectAuthProjectLock {
            let flowIdentifier = pending.flowIdentifier
            guard let current = try oidcRedirectAuthStore.load(),
                  current.flowIdentifier == flowIdentifier,
                  !current.isConsumed else {
                return false
            }
            try oidcRedirectAuthStore.save(current.markingConsumed())
            return true
        }
    }

    func clearPendingOIDCRedirectAuthBestEffort(_ pending: PendingOIDCRedirectAuth) {
        try? withOIDCRedirectAuthProjectLock {
            guard let current = try oidcRedirectAuthStore.load(),
                  current.flowIdentifier == pending.flowIdentifier else {
                return
            }
            try oidcRedirectAuthStore.clear()
        }
    }

    func withOIDCRedirectAuthOwnership<T>(
        _ pending: PendingOIDCRedirectAuth,
        _ body: () throws -> T
    ) throws -> T {
        try withOIDCRedirectAuthProjectLock {
            guard let current = try oidcRedirectAuthStore.load(),
                  current.flowIdentifier == pending.flowIdentifier,
                  current.isConsumed else {
                throw OIDCRedirectAuthError.staleFlow
            }
            return try body()
        }
    }

    deinit {
        withSessionLock {
            current.retire()
        }
    }

    convenience init(
        publishableKey: String,
        projectId: String,
        environment: OMSWalletEnvironment,
        walletImportTrustedPcr0s: Set<String>,
        attestationPolicy: OMSWalletAttestationPolicy = .pinned,
        endorsement: EndorsementConfig? = nil
    ) {
        let publishableKeyHolder = PublishableKeyHolder(publishableKey)
        let credentialSession = WalletCredentialSession(environment: environment, projectId: projectId)
        let makeClient = { (attestation: AttestationRequirement?) in
            WaasClient(
                baseURL: environment.walletApiUrl,
                transport: SignedWaasTransport(
                    publishableKey: publishableKeyHolder,
                    scope: projectId,
                    signer: { credentialSession.signer(for: .main) },
                    attestation: attestation
                ),
                headers: { [:] }
            )
        }
        self.init(
            publishableKeyHolder: publishableKeyHolder,
            projectId: projectId,
            environment: environment,
            credentialSession: credentialSession,
            signedClient: makeClient(nil),
            authClient: makeClient(AttestationRequirement(
                trustedPcr0s: walletImportTrustedPcr0s,
                policy: attestationPolicy,
                endorsement: endorsement
            )),
            publicClient: Self.makePublicClient(publishableKey: publishableKeyHolder, environment: environment),
            attestationPolicy: attestationPolicy
        )
    }

    init(
        publishableKeyHolder: PublishableKeyHolder,
        projectId: String,
        environment: OMSWalletEnvironment,
        credentialSession: WalletCredentialSession,
        signedClient: WaasClient,
        authClient: WaasClient,
        publicClient: WaasPublicClient,
        attestationPolicy: OMSWalletAttestationPolicy = .pinned,
        indexerClient: IndexerClient? = nil,
        oidcRedirectAuthStore: (any OIDCRedirectAuthStore)? = nil,
        oidcNonceGenerator: @escaping () throws -> String = OIDCRedirectAuth.generateNonce,
        currentDate: @escaping () -> Date = Date.init,
        runWhenActive: @escaping (@escaping @Sendable () -> Void) -> ForegroundActivation.Cancel = ForegroundActivation.runWhenActive,
        sleep: @escaping @Sendable (TimeInterval) async -> Void = WalletClient.sleep,
        runWhenProtectedDataAvailable: @escaping (Bool, @escaping @Sendable () -> Void) -> ForegroundActivation.Cancel =
            ForegroundActivation.runWhenProtectedDataAvailable,
        signedRequestDeadlineSeconds: TimeInterval = SessionCredentialTransport.requestDeadlineSeconds
    ) {
        self.projectId = projectId
        self.attestationPolicy = attestationPolicy
        self.environment = environment
        self.publishableKeyHolder = publishableKeyHolder
        self.credentialSession = credentialSession
        self.signedClient = signedClient
        self.authClient = authClient
        self.publicClient = publicClient
        self.indexerClient = indexerClient ?? IndexerClient(
            publishableKey: publishableKeyHolder,
            environment: environment
        )
        self.oidcRedirectAuthStore = oidcRedirectAuthStore ?? KeychainOIDCRedirectAuthStore(projectId: projectId, environment: environment)
        self.oidcRedirectAuthLock = OIDCRedirectAuthLockRegistry.lock(
            for: Constants.oidcRedirectAuthStorageKey(environment: environment, scope: projectId)
        )
        self.oidcNonceGenerator = oidcNonceGenerator
        self.currentDate = currentDate
        self.runWhenActive = runWhenActive
        self.sleep = sleep
        self.runWhenProtectedDataAvailable = runWhenProtectedDataAvailable
        self.signedRequestDeadlineSeconds = signedRequestDeadlineSeconds
        // The public client is never wrapped: its errors (for example `inspectRemoteCredential`'s
        // 7202 for an unknown remote credential) say nothing about the session.
        self.signedClient = observingSessionCredential(signedClient)
        self.authClient = observingSessionCredential(authClient)
        restoreStoredWalletSession()
    }

    private func observingSessionCredential(_ client: WaasClient) -> WaasClient {
        WaasClient(
            baseURL: client.baseURL,
            transport: SessionCredentialTransport(
                base: client.transport,
                gate: signedRequestGate,
                currentSession: { [weak self] in self?.withSessionLock { self?.current } },
                sessionEnd: { [weak self] session, credentialId in
                    self?.sessionEnd(of: session, signingWith: credentialId)
                },
                activeSession: { [weak self] in self?.activeSession() },
                onResponse: { [weak self] response, path, session in
                    self?.handleSessionCredentialResponse(response, path: path, session: session)
                },
                deadlineSeconds: signedRequestDeadlineSeconds,
                signer: { [weak self] in self?.signer }
            ),
            headers: client.headers
        )
    }

    /// Calls `observer` on the main actor after every change of `activeWallet` or `session`, in
    /// order and after the change (never during the call that made it). Add the observer first,
    /// then read `activeWallet` and `session`, so no change is missed. An observer added while signed
    /// out first receives the last `.expired` change, if a session expired since the last sign-in or
    /// sign-out (for example while the app was not running).
    ///
    /// Keep the returned observation: delivery stops when it is cancelled or released.
    public func addSessionChangeObserver(
        _ observer: @escaping @MainActor @Sendable (OMSWalletSessionChangeEvent) -> Void
    ) -> OMSWalletSessionChangeObservation {
        let registration = (id: UUID(), observer: observer)
        withSessionLock {
            sessionChangeObservers.append(registration)
            if case .signedOut(let replay?) = current.phase {
                deliverLocked(replay, to: [registration])
            }
        }
        return OMSWalletSessionChangeObservation { [weak self] in
            self?.withSessionLock {
                self?.sessionChangeObservers.removeAll { $0.id == registration.id }
            }
        }
    }

    /// Calls `observers` on the main actor, after the changes queued before this one; one removed
    /// meanwhile is skipped.
    func deliverLocked(_ event: OMSWalletSessionChangeEvent, to observers: [SessionChangeObserverRegistration]) {
        guard !observers.isEmpty else {
            return
        }
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                for registration in observers where self?.isSessionChangeObserverRegistered(registration.id) == true {
                    registration.observer(event)
                }
            }
        }
    }

    private func isSessionChangeObserverRegistered(_ id: UUID) -> Bool {
        withSessionLock { sessionChangeObservers.contains { $0.id == id } }
    }

    func withSessionLock<T>(_ body: () throws -> T) rethrows -> T {
        sessionLock.lock()
        defer {
            sessionLock.unlock()
        }
        return try body()
    }

    func withOIDCRedirectAuthProjectLock<T>(_ body: () throws -> T) rethrows -> T {
        oidcRedirectAuthLock.lock()
        defer { oidcRedirectAuthLock.unlock() }
        return try body()
    }

    func requireWalletSelectionOrActiveSession() async throws {
        try await refreshLocallyExpiredSession()
        if expireCurrentSessionIfNeeded() {
            throw OMSWalletError.sessionExpired()
        }
        let hasActiveSession = withSessionLock { () -> Bool in
            let hasWallet = !(current.wallet?.id ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            let hasVerifiedAuth = !(current.signedIn?.expiresAt ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            return hasWallet || hasVerifiedAuth
        }
        guard hasActiveSession else {
            throw OMSWalletError.sessionMissing()
        }
    }

    func requireActiveWalletId() async throws -> String {
        let calledFor = self.walletId
        try await refreshLocallyExpiredSession()
        if expireCurrentSessionIfNeeded() {
            throw OMSWalletError.sessionExpired()
        }
        let walletId = self.walletId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !walletId.isEmpty else {
            throw OMSWalletError.sessionMissing()
        }
        // The call is for the wallet that was active before the refresh, not one switched to meanwhile.
        guard self.walletId == calledFor else {
            throw OMSWalletError(code: .sessionMissing, message: "Active wallet session changed")
        }
        return walletId
    }

    func requireActiveCredential() throws {
        try requireSessionSignerMatches()
        guard try signer.hasCredential() else {
            throw OMSWalletError.sessionMissing()
        }
    }

    /// Persists the given wallet and signer metadata to the keychain
    /// so the session can be restored on a later launch.
    ///
    /// - Parameter wallet: The wallet returned by `createWallet`, `useWallet`, or wallet import.
    func createSequenceWallet(
        wallet: Wallet,
        sessionMetadata: SessionMetadata,
        requiredSession: SessionState,
        oidcRedirectAuthOwnership: PendingOIDCRedirectAuth? = nil
    ) throws {
        guard StorableCredentials.isValidStoredWallet(wallet) else {
            throw OMSWalletError(
                code: .invalidResponse,
                message: "Wallet response has an unsupported wallet type or key origin"
            )
        }
        let persist = {
            try self.withSessionLock {
                try self.requireCurrentSession(requiredSession)
                // Within the same session only the wallet changes: the session's current expiry
                // and auth win over `sessionMetadata`, captured before the activation request, so
                // an expiry read applied meanwhile is not rolled back.
                var signedIn = self.current.signedIn ?? SignedIn(
                    expiresAt: sessionMetadata.expiresAt,
                    auth: sessionMetadata.auth,
                    expiryBounds: sessionMetadata.expiryBounds
                )
                try self.persistSessionLocked(wallet: wallet, signedIn)
                // The credential `persist` just recorded with the wallet.
                signedIn.signerCredentialId = try? self.signer.credentialId()
                // Activating another wallet is not an expiry read: a restored session not read yet
                // stays unread, so the expiry timer keeps the restore-time bound.
                self.commitLocked(signedIn, wallet: wallet, as: .activation)
            }
        }
        if let oidcRedirectAuthOwnership {
            try withOIDCRedirectAuthOwnership(oidcRedirectAuthOwnership, persist)
        } else {
            try persist()
        }
    }

    /// Makes later requests of every transport send `publishableKey`, a newer key for this
    /// client's project and environment (see `OMSWallet`). The session is kept: it belongs to the
    /// project, not to the key.
    func adoptPublishableKey(_ publishableKey: String) {
        publishableKeyHolder.update(publishableKey)
    }

    private static func makePublicClient(
        publishableKey: PublishableKeyHolder,
        environment: OMSWalletEnvironment
    ) -> WaasPublicClient {
        return WaasPublicClient(
            baseURL: environment.walletApiUrl,
            headers: {
                [
                    "Api-Key": publishableKey.current
                ]
            }
        )
    }
}

@available(macOS 12.0, iOS 15.0, *)
/// Keeps a session change observer registered; delivery stops when it is cancelled or released.
public final class OMSWalletSessionChangeObservation: @unchecked Sendable {
    private let lock = NSLock()
    private var onCancel: (@Sendable () -> Void)?

    init(onCancel: @escaping @Sendable () -> Void) {
        self.onCancel = onCancel
    }

    deinit {
        cancel()
    }

    public func cancel() {
        lock.lock()
        let onCancel = self.onCancel
        self.onCancel = nil
        lock.unlock()
        onCancel?()
    }
}
