import Foundation

@available(macOS 12.0, iOS 15.0, *)
public final class OMSWallet: Sendable {
    public let wallet: WalletClient
    public let indexer: IndexerClient

    /// Creating `OMSWallet` again for the same project and environment returns the same `wallet`:
    /// one session, active wallet, expiry timer, and set of observers per project in the process,
    /// so instances cannot drift apart. A publishable key with another key ID for the same project
    /// (a rotated key) keeps that session and is used for later requests. Another project or
    /// environment is a separate session.
    ///
    /// `attestationPolicy` selects what must accept the enclave measurement (PCR0) of attested
    /// responses, during sign-in, account linking, guest sign-in and wallet import:
    /// - `.pinned`, the default: the PCR0 must be one of the measurements this SDK version ships.
    /// - `.council`: enough of the trusted third parties whose keys this SDK version ships must have
    ///   signed that PCR0 for a release, two in Production and one in Staging.
    /// - `.both`: each of the above.
    ///
    /// Development has no trusted third parties, and this version ships none for Production or
    /// Staging either, so `.council` and `.both` throw `validationError` here; they never fall back
    /// to `.pinned`. Creating `OMSWallet` again for the same project and environment with another
    /// policy also throws `validationError`, as both would share one wallet.
    ///
    /// Creates the SDK client. Sign in next, with `wallet.startEmailAuth(email:)` or
    /// `wallet.signInAsGuest()`. Throws `validationError` for a `publishableKey` that is not a
    /// publishable key from the OMS Dashboard.
    public convenience init(
        publishableKey: String,
        attestationPolicy: OMSWalletAttestationPolicy = .pinned
    ) throws {
        let parsedKey = try parsePublishableKey(publishableKey)
        try self.init(
            publishableKey: publishableKey,
            parsedKey: parsedKey,
            environment: parsedKey.environment(),
            attestationPolicy: attestationPolicy
        )
    }

    init(
        publishableKey: String,
        parsedKey: ParsedPublishableKey,
        environment: OMSWalletEnvironment,
        attestationPolicy: OMSWalletAttestationPolicy = .pinned,
        registry: WalletClientRegistry = .shared
    ) throws {
        if attestationPolicy != .pinned, parsedKey.endorsement?.isUsable != true {
            throw OMSWalletError(
                code: .validationError,
                message: "attestationPolicy \"\(attestationPolicy.rawValue)\" needs trusted third parties this SDK version does not ship for this environment."
            )
        }
        let wallet = try registry.client(
            scope: Constants.sessionScopeKey(environment: environment, scope: parsedKey.projectId),
            publishableKey: publishableKey,
            attestationPolicy: attestationPolicy
        ) {
            WalletClient(
                publishableKey: publishableKey,
                projectId: parsedKey.projectId,
                environment: environment,
                walletImportTrustedPcr0s: parsedKey.walletImportTrustedPcr0s,
                attestationPolicy: attestationPolicy,
                endorsement: parsedKey.endorsement
            )
        }
        self.wallet = wallet
        // Shares the wallet's publishable key, so it follows a rotated key too.
        self.indexer = wallet.indexerClient
    }

}

/// The process's `WalletClient`s, one per session scope (`Constants.sessionScopeKey`). Entries live
/// as long as the process, as the session they hold does; there is one per project and
/// environment the app uses.
@available(macOS 12.0, iOS 15.0, *)
final class WalletClientRegistry: @unchecked Sendable {
    static let shared = WalletClientRegistry()

    private let lock = NSLock()
    private var clients: [String: WalletClient] = [:]

    /// The client for `scope`, made with `makeClient` the first time. A later caller's
    /// `publishableKey` replaces the client's for later requests; a later caller's other
    /// `attestationPolicy` is refused, since one client cannot apply two. The client is made under
    /// the lock, so concurrent callers for one scope get one client and one restore.
    func client(
        scope: String,
        publishableKey: String,
        attestationPolicy: OMSWalletAttestationPolicy = .pinned,
        makeClient: () -> WalletClient
    ) throws -> WalletClient {
        lock.lock()
        defer { lock.unlock() }
        if let client = clients[scope] {
            guard client.attestationPolicy == attestationPolicy else {
                throw OMSWalletError(
                    code: .validationError,
                    message: "This process already has the wallet session of another OMSWallet for this project and environment, "
                        + "with a different attestationPolicy. Pass the same attestationPolicy to use that wallet."
                )
            }
            client.adoptPublishableKey(publishableKey)
            return client
        }
        let client = makeClient()
        clients[scope] = client
        return client
    }
}
