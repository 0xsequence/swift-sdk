import CryptoKit
import Foundation

class Constants {
    static func credentialsStorageKey(environment: OMSWalletEnvironment, scope: String) -> String {
        "oms-wallet-credentials-\(environmentScopedSuffix(environment: environment, scope: scope))"
    }

    static func credentialApplicationTag(environment: OMSWalletEnvironment, scope: String) -> String {
        "oms-wallet-credential-\(environmentScopedSuffix(environment: environment, scope: scope))"
    }

    static func credentialNonceStorageKey(environment: OMSWalletEnvironment, scope: String) -> String {
        "oms-wallet-credential-nonce-\(environmentScopedSuffix(environment: environment, scope: scope))"
    }

    /// The guest key's tag and nonce, and the guest's wallet IDs: separate from the session key's,
    /// so a normal sign-in or sign-out never deletes them.
    static func guestCredentialApplicationTag(environment: OMSWalletEnvironment, scope: String) -> String {
        "oms-wallet-guest-credential-\(environmentScopedSuffix(environment: environment, scope: scope))"
    }

    static func guestCredentialNonceStorageKey(environment: OMSWalletEnvironment, scope: String) -> String {
        "oms-wallet-guest-credential-nonce-\(environmentScopedSuffix(environment: environment, scope: scope))"
    }

    static func guestStorageKey(environment: OMSWalletEnvironment, scope: String) -> String {
        "oms-wallet-guest-\(environmentScopedSuffix(environment: environment, scope: scope))"
    }

    static func oidcRedirectAuthStorageKey(environment: OMSWalletEnvironment, scope: String) -> String {
        "oms-wallet-oidc-redirect-auth-\(environmentScopedSuffix(environment: environment, scope: scope))"
    }

    /// Identifies a wallet session in the process: the wallet API origin and the project, the same
    /// suffix that scopes the session's keychain items. The publishable key's own ID is not part of
    /// it, so a rotated key for the same project keeps the session.
    static func sessionScopeKey(environment: OMSWalletEnvironment, scope: String) -> String {
        environmentScopedSuffix(environment: environment, scope: scope)
    }

    private static func environmentScopedSuffix(environment: OMSWalletEnvironment, scope: String) -> String {
        let source = "\(normalizedWalletApiOrigin(environment.walletApiUrl))\u{0}\(scope)"
        let digest = SHA256.hash(data: Data(source.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private static func normalizedWalletApiOrigin(_ walletApiUrl: String) -> String {
        guard let components = URLComponents(string: walletApiUrl),
              let scheme = components.scheme?.lowercased(),
              let host = components.host?.lowercased() else {
            return walletApiUrl
        }

        var normalized = URLComponents()
        normalized.scheme = scheme
        normalized.host = host
        normalized.port = components.port
        return normalized.string ?? walletApiUrl
    }
}
