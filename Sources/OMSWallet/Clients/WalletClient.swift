import Foundation

struct PendingEmailAuth: Sendable {
    let email: String
    let sessionLifetimeSeconds: UInt32
}

struct PendingEmailLink: Sendable {
    let verifier: String
    let challenge: String
    let walletIds: [String]
    let email: String
    let revision: UInt64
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
    private var _signedClient: WaasClient
    var signedClient: WaasClient {
        get {
            withSessionLock { _signedClient }
        }
        set {
            withSessionLock { _signedClient = observingSessionCredential(newValue) }
        }
    }
    var publicClient: WaasPublicClient
    private var _walletImportClient: WaasClient?
    var walletImportClient: WaasClient? {
        withSessionLock { _walletImportClient }
    }
    private var _authClient: WaasClient
    var authClient: WaasClient {
        get {
            withSessionLock { _authClient }
        }
        set {
            withSessionLock { _authClient = observingSessionCredential(newValue) }
        }
    }
    /// Shared by every client that signs with the session credential, so their nonces stay ordered.
    let signedRequestGate = SignedRequestGate()
    /// The deadline of each signed request; tests shorten it before installing a signed client.
    var signedRequestDeadlineSeconds = SessionCredentialTransport.requestDeadlineSeconds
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
    let signedClientFactory: (any CredentialSigner) -> WaasClient
    let authClientFactory: (any CredentialSigner) -> WaasClient
    let walletImportClientFactory: ((any CredentialSigner) -> WaasClient)?
    let currentDate: () -> Date
    /// Runs the session read once the app is in the foreground (`ForegroundActivation`).
    let runWhenActive: (@escaping @Sendable () -> Void) -> ForegroundActivation.Cancel
    /// Waits before retrying a session read that could not reach the wallet API.
    let sleep: @Sendable (TimeInterval) async -> Void
    /// Runs a deferred keychain restore once protected data may be readable
    /// (`ForegroundActivation.runWhenProtectedDataAvailable`); the flag allows an immediate check.
    let runWhenProtectedDataAvailable: (Bool, @escaping @Sendable () -> Void) -> ForegroundActivation.Cancel
    private var _sessionExpiresAt: String?
    var sessionExpiresAt: String? {
        get {
            withSessionLock { _sessionExpiresAt }
        }
        set {
            withSessionLock { _sessionExpiresAt = newValue }
        }
    }
    private var _sessionAuth: OMSWalletSessionAuth?
    var sessionAuth: OMSWalletSessionAuth? {
        get {
            withSessionLock { _sessionAuth }
        }
        set {
            withSessionLock { _sessionAuth = newValue }
        }
    }
    private var _activePendingWalletSelection: PendingWalletSelectionSession?
    var activePendingWalletSelection: PendingWalletSelectionSession? {
        get {
            withSessionLock { _activePendingWalletSelection }
        }
        set {
            withSessionLock { _activePendingWalletSelection = newValue }
        }
    }
    private var _sessionExpiryTask: Task<Void, Never>?
    var sessionExpiryTask: Task<Void, Never>? {
        get {
            withSessionLock { _sessionExpiryTask }
        }
        set {
            withSessionLock { _sessionExpiryTask = newValue }
        }
    }
    /// Whether restoring the stored session waits for the keychain to become readable (for example
    /// after a launch while the device was locked).
    var _restoreDeferred = false
    /// Stops waiting for protected data for a deferred restore.
    var _cancelDeferredRestore: ForegroundActivation.Cancel?
    /// When a session read last retried a deferred restore, to retry at most once a second.
    var _lastDeferredRestoreAttempt: Date?
    /// Cancels the session read waiting for the app to become active or for its retry.
    var _cancelSessionRead: ForegroundActivation.Cancel?
    /// Whether a session read is waiting, running or retrying, so the timer and a restore never
    /// start a second one.
    var _sessionReadPending = false
    /// How many times the pending session read has failed to reach the wallet API in a row.
    var _sessionReadRetryAttempt = 0
    /// The last `expired` change, replayed to observers added before the next sign-in or sign-out.
    var _latestExpiredChange: OMSWalletSessionChangeEvent?
    /// The active wallet and session of the last published change; a change is published only when
    /// they differ.
    var _publishedState: (wallet: Wallet?, session: OMSWalletSession?) = (nil, nil)
    /// Changes not yet delivered, each with the observers registered when it happened.
    private var _pendingSessionChanges: [(
        event: OMSWalletSessionChangeEvent,
        observers: [SessionChangeObserverRegistration]
    )] = []
    private var _sessionChangeDeliveryScheduled = false
    var _activeWallet: Wallet?
    var _sessionRevision: UInt64 = 0
    /// The in-flight `getCredential` refresh, shared by concurrent callers of the same session.
    var _credentialRefresh: (
        id: UUID,
        revision: UInt64,
        task: Task<CredentialRefreshOutcome, Never>
    )?
    /// When the request that last gave the active session's expiry completed: the sign-in, or the
    /// last successful `GetCredential`. `nil` after a restore until a read succeeds.
    var _lastCredentialRefreshAt: Date?
    /// The active session's lifetime cap from its sign-in, or `nil` when unknown (a sign-in whose
    /// credential expiry was not after its send).
    var _sessionExpiryBounds: SessionExpiryBounds?
    /// The last session revision ended because WaaS rejected its credential.
    var _serverRejectedSessionRevision: UInt64?
    /// The revision of a guest session whose credential WaaS rejected while it signs in again.
    var _guestCredentialRejectedRevision: UInt64?
    /// The signer credential the active wallet session was signed in with, or `nil` without one.
    /// Another process sharing the keychain can sign in again and replace the key; operations
    /// compare it with the signer's current credential first (`requireSessionSignerMatches`).
    var _sessionSignerCredentialId: String?
    /// In registration order.
    private var _sessionChangeObservers: [SessionChangeObserverRegistration] = []
    /// The silent guest sign-in in flight, shared by every caller that needs it.
    var _guestReauthentication: Task<Bool, Never>?
    /// Held while the guest signs in again or a guest link runs; see `withGuestKey(_:)`.
    let guestKeyGate = SignedRequestGate()
    /// A guest upgrade sent to WaaS whose outcome is not known yet.
    var _unsettledGuestUpgrade: UnsettledGuestUpgrade?
    /// The email link `startEmailLink` started, until `completeEmailLink` uses it.
    var _pendingEmailLink: PendingEmailLink?
    private var _verifier = ""
    private var _challenge = ""
    private var _pendingEmailAuth: PendingEmailAuth?

    /// The active wallet, or `nil` until auth completes or a session is restored, while a manual
    /// wallet selection is pending, and after sign-out or session expiry. Same shape as
    /// `listWallets()` entries.
    public internal(set) var activeWallet: Wallet? {
        get {
            retryDeferredRestore(throttled: true)
            return withSessionLock { _activeWallet }
        }
        set {
            withSessionLock { _activeWallet = newValue }
        }
    }
    /// The active wallet's ID, or `""` when there is none.
    var walletId: String {
        withSessionLock { _activeWallet?.id ?? "" }
    }
    var verifier: String {
        get {
            withSessionLock { _verifier }
        }
        set {
            withSessionLock { _verifier = newValue }
        }
    }
    var challenge: String {
        get {
            withSessionLock { _challenge }
        }
        set {
            withSessionLock { _challenge = newValue }
        }
    }
    var pendingEmailAuth: PendingEmailAuth? {
        get {
            withSessionLock { _pendingEmailAuth }
        }
        set {
            withSessionLock { _pendingEmailAuth = newValue }
        }
    }

    func saveNewPendingOIDCRedirectAuth(
        _ pending: PendingOIDCRedirectAuth,
        requiredSessionRevision: UInt64
    ) throws {
        try withOIDCRedirectAuthProjectLock {
            try withSessionLock {
                try requireCurrentSessionRevisionLocked(requiredSessionRevision)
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
            sessionExpiryTask?.cancel()
            sessionExpiryTask = nil
            _cancelSessionRead?()
            _cancelSessionRead = nil
        }
    }

    init(
        publishableKey: String,
        projectId: String,
        environment: OMSWalletEnvironment,
        walletImportTrustedPcr0s: Set<String>,
        attestationPolicy: OMSWalletAttestationPolicy = .pinned,
        endorsement: EndorsementConfig? = nil
    ) {
        self.projectId = projectId
        self.attestationPolicy = attestationPolicy
        self.environment = environment
        let publishableKeyHolder = PublishableKeyHolder(publishableKey)
        self.publishableKeyHolder = publishableKeyHolder
        let credentialSession = WalletCredentialSession(environment: environment, projectId: projectId)
        self.oidcRedirectAuthStore = KeychainOIDCRedirectAuthStore(projectId: projectId, environment: environment)
        self.oidcRedirectAuthLock = OIDCRedirectAuthLockRegistry.lock(
            for: Constants.oidcRedirectAuthStorageKey(environment: environment, scope: projectId)
        )
        self.oidcNonceGenerator = OIDCRedirectAuth.generateNonce
        self.currentDate = Date.init
        self.runWhenActive = ForegroundActivation.runWhenActive
        self.sleep = WalletClient.sleep
        self.runWhenProtectedDataAvailable = ForegroundActivation.runWhenProtectedDataAvailable
        let makeSignedClient: (any CredentialSigner) -> WaasClient = { signer in
            Self.makeSignedClient(
                publishableKey: publishableKeyHolder,
                projectId: projectId,
                environment: environment,
                signer: signer
            )
        }
        self.signedClientFactory = makeSignedClient
        let makeAttestedClient: (any CredentialSigner) -> WaasClient = { signer in
            Self.makeAttestedClient(
                publishableKey: publishableKeyHolder,
                projectId: projectId,
                environment: environment,
                signer: signer,
                trustedPcr0s: walletImportTrustedPcr0s,
                attestationPolicy: attestationPolicy,
                endorsement: endorsement
            )
        }
        self.authClientFactory = makeAttestedClient
        self.walletImportClientFactory = makeAttestedClient
        self._walletImportClient = makeAttestedClient(credentialSession.signer)

        self._activeWallet = nil
        self._sessionExpiresAt = nil
        self._sessionAuth = nil
        self.credentialSession = credentialSession

        self._signedClient = makeSignedClient(credentialSession.signer)
        self._authClient = makeAttestedClient(credentialSession.signer)
        self.publicClient = Self.makePublicClient(
            publishableKey: publishableKeyHolder,
            environment: environment
        )
        self.indexerClient = IndexerClient(
            publishableKey: publishableKeyHolder,
            environment: environment
        )
        observeSessionCredentialClients()
        restoreStoredWalletSession()
    }

    init(
        publishableKey: String,
        projectId: String,
        environment: OMSWalletEnvironment,
        credentialSession: WalletCredentialSession,
        signedClient: WaasClient,
        publicClient: WaasPublicClient,
        indexerClient: IndexerClient? = nil,
        oidcRedirectAuthStore: (any OIDCRedirectAuthStore)? = nil,
        oidcNonceGenerator: @escaping () throws -> String = OIDCRedirectAuth.generateNonce,
        signedClientFactory: ((any CredentialSigner) -> WaasClient)? = nil,
        currentDate: @escaping () -> Date = Date.init,
        runWhenActive: @escaping (@escaping @Sendable () -> Void) -> ForegroundActivation.Cancel = ForegroundActivation.runWhenActive,
        sleep: @escaping @Sendable (TimeInterval) async -> Void = WalletClient.sleep,
        runWhenProtectedDataAvailable: @escaping (Bool, @escaping @Sendable () -> Void) -> ForegroundActivation.Cancel =
            ForegroundActivation.runWhenProtectedDataAvailable,
        walletImportClient: WaasClient? = nil,
        walletImportClientFactory: ((any CredentialSigner) -> WaasClient)? = nil,
        authClient: WaasClient? = nil
    ) {
        self.projectId = projectId
        self.attestationPolicy = .pinned
        self.environment = environment
        let publishableKeyHolder = PublishableKeyHolder(publishableKey)
        self.publishableKeyHolder = publishableKeyHolder
        self.oidcRedirectAuthStore = oidcRedirectAuthStore ?? KeychainOIDCRedirectAuthStore(projectId: projectId, environment: environment)
        self.oidcRedirectAuthLock = OIDCRedirectAuthLockRegistry.lock(
            for: Constants.oidcRedirectAuthStorageKey(environment: environment, scope: projectId)
        )
        self.oidcNonceGenerator = oidcNonceGenerator
        self.currentDate = currentDate
        self.runWhenActive = runWhenActive
        self.sleep = sleep
        self.runWhenProtectedDataAvailable = runWhenProtectedDataAvailable
        let makeSignedClient = signedClientFactory ?? { _ in signedClient }
        self.signedClientFactory = makeSignedClient
        self.authClientFactory = authClient.map { authClient in { _ in authClient } } ?? makeSignedClient

        self._activeWallet = nil
        self._sessionExpiresAt = nil
        self._sessionAuth = nil
        self.credentialSession = credentialSession
        self._signedClient = signedClient
        self.walletImportClientFactory = walletImportClientFactory
            ?? walletImportClient.map { walletImportClient in { _ in walletImportClient } }
        self._walletImportClient = walletImportClient ?? walletImportClientFactory?(credentialSession.signer)
        self._authClient = authClient ?? signedClient
        self.publicClient = publicClient
        self.indexerClient = indexerClient ?? IndexerClient(
            publishableKey: publishableKeyHolder,
            environment: environment
        )
        observeSessionCredentialClients()
        restoreStoredWalletSession()
    }

    /// Routes the clients that sign with the session credential through
    /// `SessionCredentialTransport`. The public client is never wrapped: its errors (for example
    /// `inspectRemoteCredential`'s 7202 for an unknown remote credential) say nothing about the
    /// session.
    private func observeSessionCredentialClients() {
        _signedClient = observingSessionCredential(_signedClient)
        _walletImportClient = _walletImportClient.map(observingSessionCredential)
        _authClient = observingSessionCredential(_authClient)
    }

    func observingSessionCredential(_ client: WaasClient) -> WaasClient {
        WaasClient(
            baseURL: client.baseURL,
            transport: SessionCredentialTransport(
                base: client.transport,
                gate: signedRequestGate,
                sessionRevision: { [weak self] in self?.sessionRevisionSnapshot() ?? 0 },
                sessionEnd: { [weak self] revision, credentialId in
                    self?.sessionEnd(since: revision, signingWith: credentialId)
                },
                activeSessionRevision: { [weak self] in self?.activeWalletSessionRevision() },
                onResponse: { [weak self] response, path, revision in
                    self?.handleSessionCredentialResponse(response, path: path, revision: revision)
                },
                deadlineSeconds: signedRequestDeadlineSeconds,
                signingCredentialId: { [weak self] in self?.signerCredentialIdIfPresent() }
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
            _sessionChangeObservers.append(registration)
            if let replay = _latestExpiredChange, _activeWallet == nil {
                queueSessionChangeLocked(replay, observers: [registration])
            }
        }
        return OMSWalletSessionChangeObservation { [weak self] in
            self?.withSessionLock {
                self?._sessionChangeObservers.removeAll { $0.id == registration.id }
            }
        }
    }

    /// Publishes a change of `activeWallet` or `session` to the observers registered now. Every
    /// change except `expired` is published only when they differ from the last published ones.
    /// Call it, under the session lock, once the change is complete; observers run later on the main
    /// actor.
    func publishSessionChangeLocked(_ change: SessionChange) {
        let wallet = _activeWallet
        let session = currentSessionLocked()?.session
        let previous = _publishedState
        var expiredSession: OMSWalletExpiredSession?
        if case .expired(let expired) = change, wallet == nil {
            expiredSession = expired
        }
        guard expiredSession != nil || previous.wallet != wallet || previous.session != session else {
            return
        }
        _publishedState = (wallet, session)

        let event: OMSWalletSessionChangeEvent
        if let expiredSession {
            event = .expired(expiredSession)
            _latestExpiredChange = event
        } else if let wallet, let session {
            switch change {
            case .restored:
                event = .restored(wallet: wallet, session: session)
            case .expiryUpdated:
                event = .expiryUpdated(wallet: wallet, session: session)
            case .signedIn:
                event = .signedIn(wallet: wallet, session: session)
            case .activation, .signedOut, .expired:
                event = previous.wallet == nil
                    ? .signedIn(wallet: wallet, session: session)
                    : .walletChanged(wallet: wallet, session: session)
            }
            _latestExpiredChange = nil
        } else {
            event = .signedOut
        }
        queueSessionChangeLocked(event, observers: _sessionChangeObservers)
    }

    private func queueSessionChangeLocked(
        _ event: OMSWalletSessionChangeEvent,
        observers: [SessionChangeObserverRegistration]
    ) {
        guard !observers.isEmpty else {
            return
        }
        _pendingSessionChanges.append((event, observers))
        guard !_sessionChangeDeliveryScheduled else {
            return
        }
        _sessionChangeDeliveryScheduled = true
        Task { @MainActor [weak self] in
            self?.deliverSessionChanges()
        }
    }

    /// Delivers queued changes in the order they happened; a change an observer causes is
    /// delivered after the ones before it.
    @MainActor
    private func deliverSessionChanges() {
        while let next = withSessionLock({ () -> (OMSWalletSessionChangeEvent, [SessionChangeObserverRegistration])? in
            guard !_pendingSessionChanges.isEmpty else {
                _sessionChangeDeliveryScheduled = false
                return nil
            }
            let next = _pendingSessionChanges.removeFirst()
            return (next.event, next.observers)
        }) {
            for registration in next.1 where isSessionChangeObserverRegistered(registration.id) {
                registration.observer(next.0)
            }
        }
    }

    private func isSessionChangeObserverRegistered(_ id: UUID) -> Bool {
        withSessionLock { _sessionChangeObservers.contains { $0.id == id } }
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

    func sessionRevisionSnapshot() -> UInt64 {
        withSessionLock { _sessionRevision }
    }

    func requireCurrentSessionRevision(_ revision: UInt64) throws {
        try withSessionLock {
            try requireCurrentSessionRevisionLocked(revision)
        }
    }

    func requireCurrentSessionRevisionLocked(_ revision: UInt64) throws {
        guard _sessionRevision == revision else {
            throw OMSWalletError.sessionMissing()
        }
    }

    func requireWalletSelectionOrActiveSession() async throws {
        try await refreshLocallyExpiredSession()
        if expireCurrentSessionIfNeeded() {
            throw OMSWalletError.sessionExpired()
        }
        let hasActiveSession = withSessionLock { () -> Bool in
            let hasWallet = !(_activeWallet?.id ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            let hasVerifiedAuth = !(_sessionExpiresAt ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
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

    func requireActiveWalletAddress() throws -> String {
        guard let activeWallet else {
            throw OMSWalletError.sessionMissing()
        }
        return activeWallet.address
    }

    func walletAddressIfNeeded(for selectFeeOption: FeeOptionSelector?) throws -> String? {
        guard selectFeeOption != nil else {
            return nil
        }
        return try requireActiveWalletAddress()
    }

    /// The signer's credential ID, or `nil` when it has no key. Never creates one, as reading the
    /// ID of a missing key would.
    func signerCredentialIdIfPresent() -> String? {
        let signer = credentialSession.signer
        guard (try? signer.hasCredential()) == true else {
            return nil
        }
        return try? signer.credentialId()
    }

    func requireActiveCredential() throws {
        try requireSessionSignerMatches()
        guard try credentialSession.signer.hasCredential() else {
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
        requiredSessionRevision: UInt64,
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
                try self.requireCurrentSessionRevisionLocked(requiredSessionRevision)
                // Within the same session only the wallet changes: the session's current metadata
                // wins over `sessionMetadata`, captured before the activation request, so an expiry
                // read applied meanwhile is not rolled back. Sign-in set it before activating.
                let metadata = self.currentSessionMetadataLocked() ?? sessionMetadata
                try self.persistSessionLocked(
                    wallet: wallet,
                    expiresAt: metadata.expiresAt,
                    auth: metadata.auth,
                    expiryBounds: metadata.expiryBounds
                )
                // An activation also ends a selection the sign-in was still waiting for.
                self.activePendingWalletSelection = nil
                // The credential `persist` just recorded with the wallet.
                self._sessionSignerCredentialId = try? self.credentialSession.signer.credentialId()
                self._activeWallet = wallet
                self._sessionExpiresAt = metadata.expiresAt
                self._sessionAuth = metadata.auth
                self._sessionExpiryBounds = metadata.expiryBounds
                // Sign-in recorded its read in `completeWalletAuth`. Activating another wallet is not
                // a read: a restored session not read yet stays unread, so the expiry timer keeps
                // the restore-time bound instead of trusting the saved expiry.
                self.publishSessionChangeLocked(.activation)
            }
            if let snapshot = self.currentSessionSnapshot() {
                self.scheduleSessionExpiry(snapshot)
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

    private static func makeSignedClient(
        publishableKey: PublishableKeyHolder,
        projectId: String,
        environment: OMSWalletEnvironment,
        signer: any CredentialSigner
    ) -> WaasClient {
        return WaasClient(
            baseURL: environment.walletApiUrl,
            transport: SignedWaasTransport(
                publishableKey: publishableKey,
                scope: projectId,
                signer: signer
            ),
            headers: { [:] }
        )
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

    private static func makeAttestedClient(
        publishableKey: PublishableKeyHolder,
        projectId: String,
        environment: OMSWalletEnvironment,
        signer: any CredentialSigner,
        trustedPcr0s: Set<String>,
        attestationPolicy: OMSWalletAttestationPolicy,
        endorsement: EndorsementConfig?
    ) -> WaasClient {
        WaasClient(
            baseURL: environment.walletApiUrl,
            transport: AttestedSignedWaasTransport(
                publishableKey: publishableKey,
                scope: projectId,
                signer: signer,
                trustedPcr0s: trustedPcr0s,
                attestationPolicy: attestationPolicy,
                endorsement: endorsement
            ),
            headers: { [:] }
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

@available(macOS 12.0, iOS 15.0, *)
extension WalletClient {
    /// Rebuilds every client that signs with the session credential for the current signer slot,
    /// so none keeps signing with the other slot's key (the main and guest keys differ).
    func installCredentialClients() {
        withSessionLock {
            signedClient = signedClientFactory(credentialSession.signer)
            authClient = authClientFactory(credentialSession.signer)
            _walletImportClient = walletImportClientFactory.map { observingSessionCredential($0(credentialSession.signer)) }
        }
    }
}
