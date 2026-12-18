import CryptoKit
import Foundation
import Testing
@testable import OMSWallet

// Shared with the other WaaS SDKs (Fixtures/endorsement-vectors.json, from the TypeScript SDK):
// every one must accept and reject the same cases. The top level is the production config with its
// cases, `staging` the staging config with its own.
private struct EndorsementVectors: Decodable {
    struct Ttp: Decodable {
        let name: String
        let publicKeysUncompressedHex: [String]
    }

    struct Case: Decodable {
        let name: String
        let header: String
        let attestedPcr0: String
        let accept: Bool
    }

    struct Stage: Decodable {
        let ttps: [Ttp]
        let threshold: Int
        let releaseSuffix: String
        let cases: [Case]

        var config: EndorsementConfig {
            EndorsementConfig(
                ttps: ttps.map(\.publicKeysUncompressedHex),
                threshold: threshold,
                releaseSuffix: releaseSuffix
            )
        }
    }

    let ttps: [Ttp]
    let threshold: Int
    let releaseSuffix: String
    let cases: [Case]
    let staging: Stage

    var production: Stage {
        Stage(ttps: ttps, threshold: threshold, releaseSuffix: releaseSuffix, cases: cases)
    }
}

private let vectors: EndorsementVectors = {
    let url = Bundle.module.url(forResource: "endorsement-vectors", withExtension: "json", subdirectory: "Fixtures")!
    return try! JSONDecoder().decode(EndorsementVectors.self, from: Data(contentsOf: url))
}()

private let production = vectors.production.config
private let staging = vectors.staging.config
private let ttps = production.ttps
private let pcr0 = vectors.cases[0].attestedPcr0
/// Two valid signatures, by ttp-a and ttp-b.
private let signatureA = byteSequences(vectors.cases[1].header)[0]
private let signatureB = byteSequences(vectors.cases[1].header)[1]
private let signatures = "signatures=(\(signatureA) \(signatureB))"
private let release = #"release="v1.4.0""#

private func byteSequences(_ header: String) -> [String] {
    header.split(separator: " ").compactMap { part -> String? in
        guard let start = part.firstIndex(of: ":") else { return nil }
        let rest = part[part.index(after: start)...]
        guard let end = rest.firstIndex(of: ":") else { return nil }
        return ":" + rest[..<end] + ":"
    }
}

private func zeroBytes(_ length: Int) -> String {
    ":\(Data(count: length).base64EncodedString()):"
}

/// Under the production config, with `configured` as its trusted third parties.
private func verify(_ header: String?, configured: [[String]] = ttps) throws {
    try AttestationEndorsement.verify(
        header: header,
        pcr0: pcr0,
        config: EndorsementConfig(ttps: configured, threshold: production.threshold, releaseSuffix: production.releaseSuffix)
    )
}

/// The failure message, or `nil` when `body` passed.
private func failure(_ body: () throws -> Void) -> String? {
    do {
        try body()
        return nil
    } catch let error as OMSWalletError {
        #expect(error.code == .attestationVerificationFailed)
        return error.errorDescription
    } catch {
        Issue.record("Unexpected error \(error)")
        return "\(error)"
    }
}

private func expectCase(_ config: EndorsementConfig, _ entry: EndorsementVectors.Case, accept: Bool? = nil) {
    let message = failure {
        try AttestationEndorsement.verify(header: entry.header, pcr0: entry.attestedPcr0, config: config)
    }
    if accept ?? entry.accept {
        #expect(message == nil, "\(entry.name)")
    } else {
        #expect(message?.hasPrefix("WaaS attestation endorsement ") == true, "\(entry.name): \(message ?? "accepted")")
    }
}

// MARK: - Vectors

@Test func TestEndorsementVectorsCoverProductionAndStaging() {
    #expect(vectors.cases.count == 15)
    #expect(vectors.staging.cases.count == 7)
    #expect(production.threshold == 2 && production.releaseSuffix == "" && production.ttps.count == 3)
    #expect(staging.threshold == 1 && staging.releaseSuffix == "+next" && staging.ttps.count == 1)
}

@Test func TestEndorsementProductionVectors() {
    for entry in vectors.cases {
        expectCase(production, entry)
    }
}

@Test func TestEndorsementStagingVectors() {
    for entry in vectors.staging.cases {
        expectCase(staging, entry)
    }
}

// Whoever signed it: the release suffix and the keys keep the two environments apart.
@Test func TestEndorsementEnvironmentsRejectEachOthersHeaders() {
    for entry in vectors.staging.cases {
        expectCase(production, entry, accept: false)
    }
    for entry in vectors.cases {
        expectCase(staging, entry, accept: false)
    }
}

// MARK: - Header

@Test(arguments: [
    "\(release), \(signatures)",
    "\(signatures), \(release)",
    "\(release),\(signatures)",
    "\(release) \t,\t \(signatures)",
    "\(release), signatures=(  \(signatureA)   \(signatureB) )"
])
func TestEndorsementHeaderAccepts(_ header: String) {
    #expect(failure { try verify(header) } == nil)
}

@Test func TestEndorsementHeaderMissing() {
    for header in [nil, ""] as [String?] {
        #expect(failure { try verify(header) } == "WaaS response is missing its attestation endorsement")
    }
}

@Test(arguments: [
    signatures,
    release,
    "\(release), \(signatures), extra=1",
    "\(release), extra=(\(signatureA) \(signatureB))",
    "\(release), \(release), \(signatures)",
    "\(release), \(signatures), \(signatures)",
    "release=v1.4.0, \(signatures)",
    "release=:djEuNC4w:, \(signatures)",
    #"release=("v1.4.0"), "# + signatures,
    "release, \(signatures)",
    #"release="v1.4.0\"", "# + signatures,
    "\(release);a=1, \(signatures)",
    "\(release), signatures=\(signatureA)",
    #"\#(release), signatures=("a" "b")"#,
    "\(release), signatures=(1 2)",
    "\(release), signatures",
    "\(release), \(signatures);a=1",
    "\(release), signatures=(\(signatureA);a=1 \(signatureB))",
    "\(release), signatures=(\(signatureA)\t\(signatureB))",
    "\(release), signatures=(\(signatureA), \(signatureB))",
    "\(release), signatures=(\(signatureA) \(signatureB)",
    "\(release), \(signatures),",
    ", \(release), \(signatures)",
    #"Release="v1.4.0", "# + signatures,
    "\(release), signatures=(:\(String(repeating: "!", count: 128)): \(signatureB))",
    "\(release), signatures=(:\(String(repeating: "-_", count: 64)): \(signatureB))",
    "\(release), signatures=(\(signatureA.dropLast())=: \(signatureB))",
    "\(release), signatures=(\(zeroBytes(95)) \(signatureA) \(signatureB))",
    "\(release), signatures=(\(zeroBytes(97)) \(signatureA) \(signatureB))",
    "\(release), signatures=(\(zeroBytes(64)) \(signatureA) \(signatureB))",
    "\(release), signatures=(:: \(signatureA) \(signatureB))",
    "\(release), signatures=(\(signatureA) \(signatureB)\(String(repeating: " \(zeroBytes(96))", count: 7)))"
])
func TestEndorsementHeaderRejectsMalformed(_ header: String) {
    #expect(failure { try verify(header) } == "WaaS attestation endorsement is malformed")
}

@Test func TestEndorsementHeaderAcceptsEightSignatures() {
    let header = "\(release), signatures=(\(String(repeating: "\(zeroBytes(96)) ", count: 6))\(signatureA) \(signatureB))"
    #expect(failure { try verify(header) } == nil)
}

@Test(arguments: [
    "v1.4", "1.4.0", "V1.4.0", "v01.4.0", "v1.04.0", "v1.4.00", "v1.4.0-rc.1", "v1.4.0+next",
    "v1.4.0 ", " v1.4.0", "v1.4.0.1", "v１.4.0", "dev-20261126-7c4dafd7", ""
])
func TestEndorsementRejectsNonReleaseNames(_ name: String) {
    #expect(failure { try verify("release=\"\(name)\", \(signatures)") }
        == "WaaS attestation endorsement does not name a release version")
}

@Test(arguments: [
    "v1.4.0", "v1.4.0+nextx", "v1.4.0+nex", "v1.4.0+NEXT", "v1.4.0+next+next", "v1.4.0-next",
    "v1.4.0 +next", "v1.4+next", "v01.4.0+next", "+next"
])
func TestEndorsementRejectsNonStagingReleaseNames(_ name: String) {
    let message = failure {
        try AttestationEndorsement.verify(header: "release=\"\(name)\", \(signatures)", pcr0: pcr0, config: staging)
    }
    #expect(message == "WaaS attestation endorsement does not name a release version")
}

@Test func TestEndorsementNeverReadsAPcr0FromTheHeader() {
    #expect(failure { try verify("\(release), \(signatures), pcr0=\"\(pcr0)\"") } == "WaaS attestation endorsement is malformed")
}

@Test func TestEndorsementRejectsAPcr0ThatIsNotA48ByteMeasurement() {
    for measurement in [pcr0.uppercased(), "0x\(pcr0)", String(pcr0.prefix(64))] {
        let message = failure {
            try AttestationEndorsement.verify(header: "\(release), \(signatures)", pcr0: measurement, config: production)
        }
        #expect(message == "WaaS attestation PCR0 is not a 48-byte measurement")
    }
}

// MARK: - Trusted third parties

@Test func TestEndorsementRejectsTooFewConfiguredTrustedThirdParties() {
    for configured in [[], [ttps[0]]] as [[[String]]] {
        #expect(failure { try verify("\(release), \(signatures)", configured: configured) }
            == "WaaS attestation endorsement has too few trusted third parties configured")
    }
    let message = failure {
        try AttestationEndorsement.verify(
            header: "\(release), \(signatures)",
            pcr0: pcr0,
            config: EndorsementConfig(ttps: ttps, threshold: 4, releaseSuffix: "")
        )
    }
    #expect(message == "WaaS attestation endorsement has too few trusted third parties configured")
}

@Test func TestEndorsementRejectsWithoutAConfig() {
    #expect(failure { try AttestationEndorsement.verify(header: "\(release), \(signatures)", pcr0: pcr0, config: nil) }
        == "WaaS attestation endorsement is not configured for this environment")
}

@Test(arguments: [0, -1])
func TestEndorsementRejectsAnInvalidThreshold(_ threshold: Int) {
    let message = failure {
        try AttestationEndorsement.verify(
            header: "\(release), \(signatures)",
            pcr0: pcr0,
            config: EndorsementConfig(ttps: ttps, threshold: threshold, releaseSuffix: "")
        )
    }
    #expect(message == "WaaS attestation endorsement has an invalid threshold configured")
}

@Test func TestEndorsementNeedsAsManyDistinctTrustedThirdPartiesAsTheThreshold() {
    let three = vectors.cases[0]
    let two = vectors.cases[1]
    let one = vectors.cases.first { $0.name == "one signature" }!
    expectCase(EndorsementConfig(ttps: ttps, threshold: 3, releaseSuffix: ""), three, accept: true)
    expectCase(EndorsementConfig(ttps: ttps, threshold: 3, releaseSuffix: ""), two, accept: false)
    expectCase(EndorsementConfig(ttps: ttps, threshold: 1, releaseSuffix: ""), one, accept: true)
}

@Test func TestEndorsementRejectsSignersThatAreNotConfigured() {
    #expect(failure { try verify("\(release), \(signatures)", configured: [ttps[2], [ttps[0][1]]]) }
        == "WaaS attestation endorsement is not signed by enough trusted third parties")
}

@Test func TestEndorsementRejectsAKeyConfiguredForTwoTrustedThirdParties() {
    // Otherwise ttp-a alone would pass with a signature and its `(r, n - s)` form.
    let malleated = vectors.cases.first { $0.name.contains("malleated") }!
    #expect(failure { try verify(malleated.header, configured: [[ttps[0][0]], [ttps[0][0]], ttps[2]]) }
        == "WaaS attestation endorsement has invalid trusted third party keys configured")
}

@Test func TestEndorsementRejectsMisformattedOrNonP384Keys() {
    let p256 = P256.Signing.PrivateKey().publicKey.x963Representation.map { String(format: "%02x", $0) }.joined()
    let keys = [
        ttps[1][0].uppercased(),
        "02" + ttps[1][0].dropFirst(2).prefix(96),
        "0x" + ttps[1][0],
        p256
    ]
    for key in keys {
        #expect(failure { try verify("\(release), \(signatures)", configured: [ttps[0], [key], ttps[2]]) }
            == "WaaS attestation endorsement has invalid trusted third party keys configured")
    }
}

// MARK: - Policy on a real attestation document

private struct RealDocument: Decodable {
    let encodedDocument: String
    let method: String
    let path: String
    let requestBody: String
    let responseBody: String
    let nonce: String
    let pcr0: String
    let now: String
}

private let realDocument: RealDocument = {
    let url = Bundle.module.url(forResource: "attestation", withExtension: "json", subdirectory: "Fixtures")!
    return try! JSONDecoder().decode(RealDocument.self, from: Data(contentsOf: url))
}()

/// Three fresh trusted third parties needing two signatures, and a header in which the first two
/// endorse `pcr0` for `releaseName`.
private func endorse(
    _ pcr0: String = realDocument.pcr0,
    releaseName: String = "v1.4.0",
    suffix: String = ""
) throws -> (header: String, config: EndorsementConfig) {
    let keys = (0..<3).map { _ in P384.Signing.PrivateKey() }
    let message = Data("waas-endorsement/1;release=\"\(releaseName)\(suffix)\";pcr0=\"\(pcr0)\"".utf8)
    let signatures = try keys.prefix(2).map { ":\(try $0.signature(for: message).rawRepresentation.base64EncodedString()):" }
    let config = EndorsementConfig(
        ttps: keys.map { [$0.publicKey.x963Representation.map { String(format: "%02x", $0) }.joined()] },
        threshold: 2,
        releaseSuffix: suffix
    )
    return ("release=\"\(releaseName)\(suffix)\", signatures=(\(signatures.joined(separator: " ")))", config)
}

private func verifyDocument(
    policy: OMSWalletAttestationPolicy,
    trustedPcr0s: Set<String> = [realDocument.pcr0],
    header: String? = nil,
    endorsement: EndorsementConfig? = nil
) -> String? {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return failure {
        try AttestationVerifier.verify(
            encodedDocument: realDocument.encodedDocument.trimmingCharacters(in: .whitespacesAndNewlines),
            method: realDocument.method,
            path: realDocument.path,
            requestSignature: "",
            requestBody: realDocument.requestBody,
            responseBody: realDocument.responseBody,
            nonce: realDocument.nonce,
            trustedPcr0s: trustedPcr0s,
            policy: policy,
            endorsementHeader: header,
            endorsement: endorsement,
            now: formatter.date(from: realDocument.now)!
        )
    }
}

private let otherPcr0s: Set<String> = [String(repeating: "1", count: 96)]

@Test func TestPinnedPolicyIgnoresTheEndorsement() throws {
    #expect(verifyDocument(policy: .pinned, header: "malformed") == nil)
    let (header, config) = try endorse()
    #expect(verifyDocument(policy: .pinned, trustedPcr0s: otherPcr0s, header: header, endorsement: config)
        == "WaaS attestation PCR0 is not trusted")
}

@Test func TestCouncilPolicyTrustsAnEndorsedPcr0ThatIsNotPinned() throws {
    let (header, config) = try endorse()
    #expect(verifyDocument(policy: .council, trustedPcr0s: otherPcr0s, header: header, endorsement: config) == nil)
}

@Test func TestCouncilPolicyRejectsAPinnedPcr0ThatIsNotEndorsed() throws {
    let (header, config) = try endorse()
    #expect(verifyDocument(policy: .council, endorsement: config) == "WaaS response is missing its attestation endorsement")
    #expect(verifyDocument(policy: .council, header: "malformed", endorsement: config) == "WaaS attestation endorsement is malformed")
    let (otherHeader, otherConfig) = try endorse(String(repeating: "2", count: 96))
    #expect(verifyDocument(policy: .council, header: otherHeader, endorsement: otherConfig)
        == "WaaS attestation endorsement is not signed by enough trusted third parties")
    _ = header
}

@Test func TestBothPolicyRequiresThePinAndTheEndorsement() throws {
    let (header, config) = try endorse()
    #expect(verifyDocument(policy: .both, header: header, endorsement: config) == nil)
    #expect(verifyDocument(policy: .both, trustedPcr0s: otherPcr0s, header: header, endorsement: config)
        == "WaaS attestation PCR0 is not trusted")
    #expect(verifyDocument(policy: .both, endorsement: config) == "WaaS response is missing its attestation endorsement")
}

@Test(arguments: [OMSWalletAttestationPolicy.council, .both])
func TestEndorsingPoliciesNeedConfiguredTrustedThirdParties(_ policy: OMSWalletAttestationPolicy) throws {
    let (header, config) = try endorse()
    for configured in [[], [config.ttps[0]]] as [[[String]]] {
        let message = verifyDocument(
            policy: policy,
            header: header,
            endorsement: EndorsementConfig(ttps: configured, threshold: 2, releaseSuffix: "")
        )
        #expect(message == "WaaS attestation endorsement has too few trusted third parties configured")
    }
    // An environment with no endorsement config, such as Development.
    #expect(verifyDocument(policy: policy, header: header)
        == "WaaS attestation endorsement is not configured for this environment")
}

@Test func TestCouncilPolicyAcceptsOneSignatureWhereTheEnvironmentAsksForOne() throws {
    let (header, config) = try endorse(suffix: "+next")
    let single = EndorsementConfig(ttps: [config.ttps[0]], threshold: 1, releaseSuffix: "+next")
    #expect(verifyDocument(policy: .council, header: header, endorsement: single) == nil)
    let production = EndorsementConfig(ttps: config.ttps, threshold: 2, releaseSuffix: "")
    #expect(verifyDocument(policy: .council, header: header, endorsement: production)
        == "WaaS attestation endorsement does not name a release version")
}

@Test func TestEndorsementIsCheckedOnlyForADocumentThatVerified() throws {
    let (header, config) = try endorse()
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    let message = failure {
        try AttestationVerifier.verify(
            encodedDocument: realDocument.encodedDocument.trimmingCharacters(in: .whitespacesAndNewlines),
            method: realDocument.method,
            path: realDocument.path,
            requestSignature: "",
            requestBody: realDocument.requestBody,
            responseBody: "{}",
            nonce: realDocument.nonce,
            trustedPcr0s: otherPcr0s,
            policy: .council,
            endorsementHeader: header,
            endorsement: config,
            now: formatter.date(from: realDocument.now)!
        )
    }
    #expect(message == "WaaS attestation is not bound to the request and response")
}

// MARK: - OMSWallet

@Test(arguments: ["pk_dev_sdbx_proj_key", "pk_stg_sdbx_proj_key", "pk_live_proj_key"])
func TestEndorsingPoliciesAreRefusedWithoutShippedTrustedThirdParties(_ key: String) {
    for policy in [OMSWalletAttestationPolicy.council, .both] {
        do {
            _ = try OMSWallet(publishableKey: key, attestationPolicy: policy)
            Issue.record("\(policy) was accepted for \(key)")
        } catch let error as OMSWalletError {
            #expect(error.code == .validationError)
            #expect((error.errorDescription ?? "").contains("attestationPolicy \"\(policy.rawValue)\""))
        } catch {
            Issue.record("Unexpected error \(error)")
        }
    }
}

@Test func TestSharedWalletRefusesAnotherAttestationPolicy() throws {
    let registry = WalletClientRegistry()
    let parsedKey = try parsePublishableKey("pk_dev_sdbx_endorse_key")
    let usable = ParsedPublishableKey(
        projectId: parsedKey.projectId,
        walletApiUrl: parsedKey.walletApiUrl,
        indexerGatewayUrl: parsedKey.indexerGatewayUrl,
        solanaIndexerGatewayUrl: parsedKey.solanaIndexerGatewayUrl,
        tronIndexerGatewayUrl: parsedKey.tronIndexerGatewayUrl,
        walletImportTrustedPcr0s: parsedKey.walletImportTrustedPcr0s,
        endorsement: try endorse().config
    )
    let council = try OMSWallet(
        publishableKey: "pk_dev_sdbx_endorse_key",
        parsedKey: usable,
        environment: usable.environment(),
        attestationPolicy: .council,
        registry: registry
    )
    #expect(council.wallet.attestationPolicy == .council)
    let again = try OMSWallet(
        publishableKey: "pk_dev_sdbx_endorse_key",
        parsedKey: usable,
        environment: usable.environment(),
        attestationPolicy: .council,
        registry: registry
    )
    #expect(again.wallet === council.wallet)
    do {
        _ = try OMSWallet(
            publishableKey: "pk_dev_sdbx_endorse_key",
            parsedKey: usable,
            environment: usable.environment(),
            attestationPolicy: .pinned,
            registry: registry
        )
        Issue.record("Another policy shared the wallet")
    } catch let error as OMSWalletError {
        #expect(error.code == .validationError)
        #expect((error.errorDescription ?? "").contains("attestationPolicy"))
    }
}
