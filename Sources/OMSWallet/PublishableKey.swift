import Foundation

struct ParsedPublishableKey: Equatable, Sendable {
    let projectId: String
    let walletApiUrl: String
    let indexerGatewayUrl: String
    let solanaIndexerGatewayUrl: String
    let tronIndexerGatewayUrl: String
    let walletImportTrustedPcr0s: Set<String>
    /// How an enclave release is endorsed for this stage; `nil` where none is, and the `council`
    /// and `both` attestation policies are refused there.
    let endorsement: EndorsementConfig?

    func environment() -> OMSWalletEnvironment {
        OMSWalletEnvironment(
            walletApiUrl: walletApiUrl,
            indexerGatewayUrl: indexerGatewayUrl,
            solanaIndexerGatewayUrl: solanaIndexerGatewayUrl,
            tronIndexerGatewayUrl: tronIndexerGatewayUrl
        )
    }
}

private struct PublishableKeyRoute {
    let prefix: String
    let apiUrl: String
    let walletImportTrustedPcr0s: Set<String>
    let endorsement: EndorsementConfig?
}

// Measurements are pinned to the deployed WaaS builds. Production measurements are published in
// WaaS GitHub releases; Staging can advance between releases. During rotation, publish an SDK that
// trusts both measurements before deploying the replacement, then remove the retired measurement.
// v1.3.0 is the first release whose attestations are `Sequence/2`, which sign-in requires, so no
// earlier measurement is trusted.
private let debugWalletImportPcr0s = Set([String(repeating: "0", count: 96)])
private let stagingWalletImportPcr0s: Set<String> = [
    // v1.3.0+next
    "982d091f57a360e79219dfdd5fcb469318766702127cc546eee8bd7b5e275c99ab12ebc3dba91d01e8de6bc862761485"
]
private let productionWalletImportPcr0s: Set<String> = [
    // v1.3.0
    "c2f51e0dfe9032b98e6d8ce242aeafde599bb10b3814a1b399c50c30700cd09632da5f9f097f2c4626f8a1a2f66905a9"
]

// Trusted third parties sign the PCR0 of each release, and the `council` and `both` attestation
// policies check those signatures. Production needs two of them and names releases
// `vMAJOR.MINOR.PATCH`; Staging needs one and names releases `vMAJOR.MINOR.PATCH+next`, so neither
// accepts the other's endorsement whoever signed it. Development and local run debug enclaves and
// have no endorsement. No trusted third party keys ship yet, so `council` and `both` are refused in
// every environment until a release adds them.
private let stagingEndorsement = EndorsementConfig(ttps: [], threshold: 1, releaseSuffix: "+next")
private let productionEndorsement = EndorsementConfig(ttps: [], threshold: 2, releaseSuffix: "")

private let publishableKeyRoutes = [
    PublishableKeyRoute(
        prefix: "pk_dev_sdbx_",
        apiUrl: "https://sandbox-api.dev.polygon-dev.technology",
        walletImportTrustedPcr0s: debugWalletImportPcr0s,
        endorsement: nil
    ),
    PublishableKeyRoute(
        prefix: "pk_dev_live_",
        apiUrl: "https://api.dev.polygon-dev.technology",
        walletImportTrustedPcr0s: debugWalletImportPcr0s,
        endorsement: nil
    ),
    PublishableKeyRoute(
        prefix: "pk_stg_sdbx_",
        apiUrl: "https://sandbox-api.stg.polygon-dev.technology",
        walletImportTrustedPcr0s: stagingWalletImportPcr0s,
        endorsement: stagingEndorsement
    ),
    PublishableKeyRoute(
        prefix: "pk_stg_live_",
        apiUrl: "https://api.stg.polygon-dev.technology",
        walletImportTrustedPcr0s: stagingWalletImportPcr0s,
        endorsement: stagingEndorsement
    ),
    PublishableKeyRoute(
        prefix: "pk_sdbx_",
        apiUrl: "https://sandbox-api.polygon.technology",
        walletImportTrustedPcr0s: productionWalletImportPcr0s,
        endorsement: productionEndorsement
    ),
    PublishableKeyRoute(
        prefix: "pk_live_",
        apiUrl: "https://api.polygon.technology",
        walletImportTrustedPcr0s: productionWalletImportPcr0s,
        endorsement: productionEndorsement
    )
]

func parsePublishableKey(_ publishableKey: String) throws -> ParsedPublishableKey {
    if publishableKey.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("sk_") {
        throw OMSWalletError(
            code: .validationError,
            message: "Invalid publishableKey: got a secret key. Secret keys belong on a server only."
        )
    }
    guard !publishableKey.contains(where: \.isWhitespace),
          let route = publishableKeyRoutes.first(where: { publishableKey.hasPrefix($0.prefix) }) else {
        throw invalidPublishableKey()
    }

    let suffix = String(publishableKey.dropFirst(route.prefix.count))
    let keyParts = suffix.split(separator: "_", omittingEmptySubsequences: false)
    guard keyParts.count == 2,
          keyParts.allSatisfy({ !$0.isEmpty }) else {
        throw invalidPublishableKey()
    }

    return ParsedPublishableKey(
        projectId: "prj_\(keyParts[0])",
        walletApiUrl: route.apiUrl,
        indexerGatewayUrl: "\(route.apiUrl)/v1/IndexerGateway/",
        solanaIndexerGatewayUrl: "\(route.apiUrl)/v1/SolanaIndexerGateway/",
        tronIndexerGatewayUrl: "\(route.apiUrl)/v1/TronIndexerGateway/",
        walletImportTrustedPcr0s: route.walletImportTrustedPcr0s,
        endorsement: route.endorsement
    )
}

private func invalidPublishableKey() -> OMSWalletError {
    OMSWalletError(
        code: .validationError,
        message: "Invalid publishableKey: expected pk_sdbx_... or pk_live_... from the OMS Dashboard."
    )
}

/// The publishable key a shared `WalletClient` sends. Another `OMSWallet` for the same project and
/// environment can bring a newer key (a rotated one) for the same session: requests started after
/// it read the new key, and one in flight keeps the key it was sent with.
final class PublishableKeyHolder: @unchecked Sendable {
    private let lock = NSLock()
    private var key: String

    init(_ key: String) {
        self.key = key
    }

    var current: String {
        lock.lock()
        defer { lock.unlock() }
        return key
    }

    func update(_ key: String) {
        lock.lock()
        defer { lock.unlock() }
        self.key = key
    }
}
