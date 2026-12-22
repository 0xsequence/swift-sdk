import CryptoKit
import Foundation

/// What must accept the enclave measurement (PCR0) of an attested wallet service response, during
/// sign-in, account linking, guest sign-in and wallet import.
public enum OMSWalletAttestationPolicy: String, Sendable, CaseIterable {
    /// The PCR0 must be one of the measurements this SDK version ships. The default.
    case pinned
    /// Enough of the trusted third parties whose keys this SDK version ships must have signed the
    /// PCR0 for a release; the PCR0 need not be pinned. The wallet service sends the signatures in
    /// the `X-Attestation-Endorsement` response header.
    case council
    /// Each of `pinned` and `council`.
    case both
}

/// How one environment's endorsements are checked. Each is a constant of the SDK: nothing in it may
/// come from the header, the server or a caller's option.
struct EndorsementConfig: Equatable, Sendable {
    /// Each trusted third party's P-384 public keys, as lowercase hex of the uncompressed point. One
    /// has more than one key only while it rotates.
    let ttps: [[String]]
    /// Distinct trusted third parties that must each have signed the release. Never derived from
    /// `ttps`.
    let threshold: Int
    /// What follows `vMAJOR.MINOR.PATCH` in this environment's release names, `""` for none. It is
    /// in the signed message, so an endorsement for one environment is not one for another.
    let releaseSuffix: String

    /// Whether `council` and `both` can be satisfied at all: enough trusted third parties ship.
    var isUsable: Bool {
        threshold >= 1 && ttps.count >= threshold
    }
}

/// Verifies the `X-Attestation-Endorsement` header. The host proxy adds it, not the enclave, so it
/// is untrusted: everything in it is checked against the configured keys.
enum AttestationEndorsement {
    static let headerName = "X-Attestation-Endorsement"
    static let maxSignatures = 8

    /// Verifies that at least `config.threshold` of `config.ttps` signed the release named by
    /// `header` for `pcr0`, the lowercase hex PCR0 of an attestation document that already
    /// verified. Throws `attestationVerificationFailed` naming the failed check; no config, a
    /// threshold that is not from 1 to the number of trusted third parties, or a missing or
    /// malformed header is a failure.
    static func verify(header: String?, pcr0: String, config: EndorsementConfig?) throws {
        guard let config else {
            throw attestationError("WaaS attestation endorsement is not configured for this environment")
        }
        guard config.threshold >= 1 else {
            throw attestationError("WaaS attestation endorsement has an invalid threshold configured")
        }
        guard config.ttps.count >= config.threshold else {
            throw attestationError("WaaS attestation endorsement has too few trusted third parties configured")
        }
        let keys = config.ttps.flatMap { $0 }
        // A key listed twice would let one signer count as two trusted third parties. The form admits
        // only a P-384 point: a key on another curve is refused, not skipped.
        guard Set(keys).count == keys.count, keys.allSatisfy(isUncompressedP384Hex) else {
            throw attestationError("WaaS attestation endorsement has invalid trusted third party keys configured")
        }
        guard let header, !header.isEmpty else {
            throw attestationError("WaaS response is missing its attestation endorsement")
        }
        let (release, signatures) = try parse(header)
        // The version, then exactly the suffix: no pattern is built from the suffix.
        guard release.hasSuffix(config.releaseSuffix),
              isReleaseVersion(String(release.dropLast(config.releaseSuffix.count))) else {
            throw attestationError("WaaS attestation endorsement does not name a release version")
        }
        guard pcr0.utf8.count == 96, pcr0.utf8.allSatisfy(isLowerHex) else {
            throw attestationError("WaaS attestation PCR0 is not a 48-byte measurement")
        }

        // The PCR0 is the attested one: the header only names the release and carries signatures.
        let message = Data("waas-endorsement/1;release=\"\(release)\";pcr0=\"\(pcr0)\"".utf8)
        let ttpKeys = try config.ttps.map { ttp in
            try ttp.map { hex -> P384.Signing.PublicKey in
                do {
                    return try P384.Signing.PublicKey(x963Representation: Data(hexBytes: hex))
                } catch {
                    throw attestationError("WaaS attestation endorsement has invalid trusted third party keys configured")
                }
            }
        }
        // Counts trusted third parties, not signatures or keys: `(r, n - s)` verifies wherever
        // `(r, s)` does, and a rotating one has two valid keys.
        var matched = Set<Int>()
        for signatureBytes in signatures {
            guard let signature = try? P384.Signing.ECDSASignature(rawRepresentation: signatureBytes) else {
                continue
            }
            for (index, keys) in ttpKeys.enumerated() where !matched.contains(index) {
                if keys.contains(where: { $0.isValidSignature(signature, for: message) }) {
                    matched.insert(index)
                    break
                }
            }
        }
        guard matched.count >= config.threshold else {
            throw attestationError("WaaS attestation endorsement is not signed by enough trusted third parties")
        }
    }

    /// Reads `release="<text>", signatures=(:<base64>: :<base64>:)`: an RFC 9651 dictionary with
    /// exactly the members `release`, a string, and `signatures`, an inner list of 96-byte byte
    /// sequences. Parameters, other members, a repeated member and any other type are refused.
    private static func parse(_ header: String) throws -> (release: String, signatures: [Data]) {
        var members: [String: String] = [:]
        for member in splitMembers(header) {
            guard let equals = member.firstIndex(of: "=") else { throw malformed() }
            let name = String(member[..<equals])
            let value = String(member[member.index(after: equals)...])
            guard !name.isEmpty, name.unicodeScalars.allSatisfy({ ("a"..."z").contains($0) }),
                  !value.isEmpty, members[name] == nil else {
                throw malformed()
            }
            members[name] = value
        }
        guard members.count == 2,
              let releaseValue = members["release"],
              let listValue = members["signatures"],
              let release = quotedString(releaseValue),
              let list = innerList(listValue) else {
            throw malformed()
        }
        let items = list.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        guard items.count <= maxSignatures else { throw malformed() }
        let signatures = try items.map { item -> Data in
            guard let bytes = byteSequence(item) else { throw malformed() }
            return bytes
        }
        return (release, signatures)
    }

    /// Splits on commas with optional spaces and tabs around them, as `/[ \t]*,[ \t]*/` does.
    private static func splitMembers(_ header: String) -> [Substring] {
        let parts = header.split(separator: ",", omittingEmptySubsequences: false)
        return parts.enumerated().map { index, part in
            var part = part[...]
            if index > 0 { part = part.drop { $0 == " " || $0 == "\t" } }
            if index < parts.count - 1 {
                while let last = part.last, last == " " || last == "\t" { part = part.dropLast() }
            }
            return part
        }
    }

    /// `"<text>"` with no quote or backslash inside.
    private static func quotedString(_ value: String) -> String? {
        guard value.count >= 2, value.hasPrefix("\""), value.hasSuffix("\"") else { return nil }
        let inner = value.dropFirst().dropLast()
        guard !inner.contains("\""), !inner.contains("\\") else { return nil }
        return String(inner)
    }

    /// `( <items> )`, spaces allowed inside the parentheses.
    private static func innerList(_ value: String) -> String? {
        guard value.hasPrefix("("), value.hasSuffix(")"), value.count >= 2 else { return nil }
        let inner = value.dropFirst().dropLast()
        guard !inner.contains("("), !inner.contains(")") else { return nil }
        return String(inner)
    }

    /// `:<base64>:` holding exactly 96 bytes in standard base64, which has no padding at that length.
    private static func byteSequence(_ item: String) -> Data? {
        let scalars = Array(item.unicodeScalars)
        guard scalars.count == 130, scalars.first == ":", scalars.last == ":" else { return nil }
        let body = scalars[1..<129]
        guard body.allSatisfy({ ("A"..."Z").contains($0) || ("a"..."z").contains($0)
            || ("0"..."9").contains($0) || $0 == "+" || $0 == "/" }) else {
            return nil
        }
        return Data(base64Encoded: String(String.UnicodeScalarView(body)))
    }

    /// `vMAJOR.MINOR.PATCH` of ASCII digits with no leading zeros.
    private static func isReleaseVersion(_ value: String) -> Bool {
        guard value.hasPrefix("v") else { return false }
        let parts = value.dropFirst().split(separator: ".", omittingEmptySubsequences: false)
        return parts.count == 3 && parts.allSatisfy { part in
            !part.isEmpty
                && part.utf8.allSatisfy { (0x30...0x39).contains($0) }
                && (part == "0" || part.first != "0")
        }
    }

    private static func isUncompressedP384Hex(_ key: String) -> Bool {
        key.utf8.count == 194 && key.hasPrefix("04") && key.utf8.allSatisfy(isLowerHex)
    }

    private static func isLowerHex(_ byte: UInt8) -> Bool {
        (0x30...0x39).contains(byte) || (0x61...0x66).contains(byte)
    }

    private static func malformed() -> OMSWalletError {
        attestationError("WaaS attestation endorsement is malformed")
    }
}

private extension Data {
    /// Bytes of lowercase hex that `AttestationEndorsement` has already checked.
    init(hexBytes hex: String) {
        var bytes = [UInt8]()
        bytes.reserveCapacity(hex.utf8.count / 2)
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            bytes.append(UInt8(hex[index..<next], radix: 16) ?? 0)
            index = next
        }
        self.init(bytes)
    }
}
