import CryptoKit
import Foundation
import Security

enum WalletImportAttestationError {
    static let transportPrefix = "WaaS attestation verification failed: "
}

enum AttestationVerifier {
    static let awsNitroRootSha256 = "641a0321a3e244efe456463195d606317ed7cdcc3c1756e09893f3c68f79bb5b"
    private static let maxAge: TimeInterval = 5 * 60

    static func verify(
        encodedDocument: String,
        method: String,
        path: String,
        requestSignature: String,
        requestBody: String,
        responseBody: String,
        nonce: String,
        trustedPcr0s: Set<String>,
        minimumUserDataVersion: Int = 1,
        policy: OMSWalletAttestationPolicy = .pinned,
        endorsementHeader: String? = nil,
        endorsement: EndorsementConfig? = nil,
        rootSha256: String = awsNitroRootSha256,
        now: Date = Date()
    ) throws {
        guard let documentBytes = Data(base64Encoded: encodedDocument),
              documentBytes.base64EncodedString() == encodedDocument else {
            throw attestationError("WaaS attestation has an invalid COSE_Sign1 structure")
        }
        let decoded: AttestationCBOR.Value
        do {
            decoded = try AttestationCBOR.decode(documentBytes)
        } catch {
            throw attestationError("WaaS attestation has an invalid COSE_Sign1 structure")
        }
        let cose: [AttestationCBOR.Value]
        switch decoded {
        case .tagged(18, .array(let values)), .array(let values):
            cose = values
        default:
            throw attestationError("WaaS attestation has an invalid COSE_Sign1 structure")
        }
        guard
              cose.count == 4,
              case .byteString(let protectedHeader) = cose[0],
              case .map(let unprotectedHeader) = cose[1], unprotectedHeader.isEmpty,
              case .byteString(let payload) = cose[2],
              case .byteString(let signature) = cose[3], signature.count == 96 else {
            throw attestationError("WaaS attestation has an invalid COSE_Sign1 structure")
        }
        let protected: AttestationCBOR.Value
        do {
            protected = try AttestationCBOR.decode(protectedHeader)
        } catch {
            throw attestationError("WaaS attestation does not use COSE ES384")
        }
        guard case .negative(34)? = protected.value(forUnsignedKey: 1) else {
            throw attestationError("WaaS attestation does not use COSE ES384")
        }
        let payloadValue: AttestationCBOR.Value
        do {
            payloadValue = try AttestationCBOR.decode(payload)
        } catch {
            throw attestationError("WaaS attestation payload is not a CBOR map")
        }
        guard case .map = payloadValue else {
            throw attestationError("WaaS attestation payload is not a CBOR map")
        }
        guard case .textString("SHA384")? = payloadValue.value(forTextKey: "digest"),
              case .unsigned(let timestamp)? = payloadValue.value(forTextKey: "timestamp"),
              case .map(let pcrs)? = payloadValue.value(forTextKey: "pcrs"),
              case .byteString(let certificate)? = payloadValue.value(forTextKey: "certificate"),
              case .array(let bundleValues)? = payloadValue.value(forTextKey: "cabundle"),
              case .byteString(let userData)? = payloadValue.value(forTextKey: "user_data"),
              case .byteString(let documentNonce)? = payloadValue.value(forTextKey: "nonce") else {
            throw attestationError("WaaS attestation payload is missing required fields")
        }
        let timestampDate = Date(timeIntervalSince1970: TimeInterval(timestamp) / 1_000)
        let age = abs(timestampDate.timeIntervalSince(now))
        guard age <= maxAge else {
            throw attestationError(
                "WaaS attestation timestamp is outside the accepted freshness window: it differs from the "
                    + "device clock by \(Int(age)) seconds. Check the device's date and time."
            )
        }
        guard !pcrs.isEmpty, pcrs.count <= 32 else {
            throw attestationError("WaaS attestation contains an invalid PCR measurement")
        }
        for (index, measurement) in pcrs {
            guard case .unsigned(let index) = index, index < 32,
                  case .byteString(let bytes) = measurement,
                  [32, 48, 64].contains(bytes.count) else {
                throw attestationError("WaaS attestation contains an invalid PCR measurement")
            }
        }
        let pcr0 = pcrs.first { entry in
            guard case .unsigned(0) = entry.0 else { return false }
            return true
        }?.1
        // `council` trusts an endorsed PCR0 in place of the pinned list; `both` needs each.
        guard case .byteString(let pcr0)? = pcr0,
              policy == .council || trustedPcr0s.contains(pcr0.hexString) else {
            throw attestationError("WaaS attestation PCR0 is not trusted")
        }
        guard documentNonce == Data(nonce.utf8) else {
            throw attestationError("WaaS attestation nonce does not match the request")
        }
        try userDataVersion(
            userData,
            method: method,
            path: path,
            requestSignature: requestSignature,
            requestBody: requestBody,
            responseBody: responseBody,
            minimumVersion: minimumUserDataVersion
        )
        let bundle = try bundleValues.map { value -> Data in
            guard case .byteString(let bytes) = value else {
                throw attestationError("WaaS attestation certificate bundle is invalid")
            }
            return bytes
        }
        let leafKey = try verifyCertificateChain(leaf: certificate, bundle: bundle, rootSha256: rootSha256, now: now)
        let signatureInput = try AttestationCBOR.encode(.array([
            .textString("Signature1"),
            .byteString(protectedHeader),
            .byteString(Data()),
            .byteString(payload)
        ]))
        let derSignature = try rawEcdsaSignatureToDer(signature, componentSize: 48)
        guard SecKeyVerifySignature(
            leafKey,
            .ecdsaSignatureMessageX962SHA384,
            signatureInput as CFData,
            derSignature as CFData,
            nil
        ) else {
            throw attestationError("WaaS attestation signature is invalid")
        }
        // Last, so the PCR0 an endorsement is checked against comes from a document that verified.
        if policy != .pinned {
            try AttestationEndorsement.verify(
                header: endorsementHeader,
                pcr0: pcr0.hexString,
                config: endorsement
            )
        }
    }

    @discardableResult
    static func userDataVersion(
        _ userData: Data,
        method: String,
        path: String,
        requestSignature: String,
        requestBody: String,
        responseBody: String,
        minimumVersion: Int = 1
    ) throws -> Int {
        let text = String(decoding: userData, as: UTF8.self)
        guard let separator = text.firstIndex(of: ":") else {
            throw attestationError("WaaS attestation user data has an unsupported version")
        }
        let request = "\(method.uppercased()) \(path)\n"
        let version: Int
        let preimage: String
        switch text[..<separator] {
        case "Sequence/1":
            version = 1
            preimage = request + "\(requestBody)\n\(responseBody)"
        case "Sequence/2":
            version = 2
            preimage = request + "\(requestSignature)\n\(requestBody)\n\(responseBody)"
        default:
            throw attestationError("WaaS attestation user data has an unsupported version")
        }
        guard version >= minimumVersion else {
            throw attestationError("WaaS attestation user data version \(version) is older than this request requires")
        }
        let hash = Data(SHA256.hash(data: Data(preimage.utf8))).base64EncodedString()
        guard text[text.index(after: separator)...] == hash else {
            throw attestationError("WaaS attestation is not bound to the request and response")
        }
        return version
    }

    private static func verifyCertificateChain(
        leaf: Data,
        bundle: [Data],
        rootSha256: String,
        now: Date
    ) throws -> SecKey {
        // AWS specifies cabundle as [ROOT_CERT, INTERM_1, ..., INTERM_N].
        // https://docs.aws.amazon.com/enclaves/latest/user/verify-root.html
        guard let rootData = bundle.first,
              Data(SHA256.hash(data: rootData)).hexString == rootSha256,
              let leafCertificate = SecCertificateCreateWithData(nil, leaf as CFData) else {
            throw attestationError("WaaS attestation certificate chain does not use the AWS Nitro root")
        }
        let authorities = try bundle.map { data -> SecCertificate in
            guard let certificate = SecCertificateCreateWithData(nil, data as CFData) else {
                throw attestationError("WaaS attestation certificate bundle is invalid")
            }
            return certificate
        }
        var trust: SecTrust?
        let certificates: [SecCertificate] = [leafCertificate] + authorities.dropFirst()
        guard SecTrustCreateWithCertificates(certificates as CFArray, SecPolicyCreateBasicX509(), &trust) == errSecSuccess,
              let trust else {
            throw attestationError("WaaS attestation certificate chain is invalid")
        }
        SecTrustSetAnchorCertificates(trust, [authorities[0]] as CFArray)
        SecTrustSetAnchorCertificatesOnly(trust, true)
        SecTrustSetVerifyDate(trust, now as CFDate)
        guard SecTrustEvaluateWithError(trust, nil),
              let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate],
              chain.count == bundle.count + 1,
              let trustedRoot = chain.last,
              SecCertificateCopyData(trustedRoot) as Data == rootData,
              let key = SecCertificateCopyKey(leafCertificate) else {
            throw attestationError("WaaS attestation certificate chain is incomplete")
        }
        // The signature check accepts any curve; ES384 means P-384.
        let attributes = SecKeyCopyAttributes(key) as? [String: Any]
        guard attributes?[kSecAttrKeyType as String] as? String == kSecAttrKeyTypeECSECPrimeRandom as String,
              attributes?[kSecAttrKeySizeInBits as String] as? Int == 384 else {
            throw attestationError("WaaS attestation leaf key is not P-384")
        }
        return key
    }

    private static func rawEcdsaSignatureToDer(_ raw: Data, componentSize: Int) throws -> Data {
        guard raw.count == componentSize * 2 else { throw attestationError("WaaS attestation signature is invalid") }
        func integer(_ value: Data) -> Data {
            var bytes = Array(value.drop(while: { $0 == 0 }))
            if bytes.isEmpty { bytes = [0] }
            if bytes[0] & 0x80 != 0 { bytes.insert(0, at: 0) }
            return Data([0x02]) + derLength(bytes.count) + Data(bytes)
        }
        let r = integer(raw.prefix(componentSize))
        let s = integer(raw.suffix(componentSize))
        return Data([0x30]) + derLength(r.count + s.count) + r + s
    }

    private static func derLength(_ length: Int) -> Data {
        if length < 128 { return Data([UInt8(length)]) }
        return Data([0x81, UInt8(length)])
    }
}

func attestationError(_ message: String) -> OMSWalletError {
    OMSWalletError(code: .attestationVerificationFailed, message: message)
}

private extension Data {
    var hexString: String { map { String(format: "%02x", $0) }.joined() }
}
