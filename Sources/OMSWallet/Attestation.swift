import CryptoKit
import Foundation
import Security

enum WalletImportAttestationError {
    static let transportPrefix = "WaaS attestation verification failed: "
}

@available(macOS 12.0, iOS 15.0, *)
struct AttestedSignedWaasTransport: WebRPCTransport, ReportsSendStart {
    let session: URLSession
    private let client: HttpClient
    private let publishableKey: PublishableKeyHolder
    private let scope: String
    private let signer: any CredentialSigner
    private let trustedPcr0s: Set<String>
    private let attestationPolicy: OMSWalletAttestationPolicy
    private let endorsement: EndorsementConfig?
    /// The oldest `user_data` format accepted. Only `Sequence/2` binds the request's signature header,
    /// so only it proves the enclave answered the credential that signed the request: a relay that
    /// re-signs with its own credential fails here, before a code, token or key is sent on. WaaS
    /// v1.3.0 attests every route with it (sign-in, account linking and wallet import alike).
    static let minimumUserDataVersion = 2

    init(
        publishableKey: String,
        scope: String,
        signer: any CredentialSigner,
        trustedPcr0s: Set<String>,
        attestationPolicy: OMSWalletAttestationPolicy = .pinned,
        endorsement: EndorsementConfig? = nil,
        session: URLSession = .shared
    ) {
        self.init(
            publishableKey: PublishableKeyHolder(publishableKey),
            scope: scope,
            signer: signer,
            trustedPcr0s: trustedPcr0s,
            attestationPolicy: attestationPolicy,
            endorsement: endorsement,
            session: session
        )
    }

    init(
        publishableKey: PublishableKeyHolder,
        scope: String,
        signer: any CredentialSigner,
        trustedPcr0s: Set<String>,
        attestationPolicy: OMSWalletAttestationPolicy = .pinned,
        endorsement: EndorsementConfig? = nil,
        session: URLSession = .shared
    ) {
        self.publishableKey = publishableKey
        self.scope = scope
        self.signer = signer
        self.trustedPcr0s = trustedPcr0s
        self.attestationPolicy = attestationPolicy
        self.endorsement = endorsement
        self.session = session
        self.client = HttpClient(session: session)
    }

    func post(baseURL: String, path: String, body: Data, headers: [String: String]) async throws -> WebRPCHTTPResponse {
        do {
            let endpoint = resolveEndpoint(path)
            let payload = String(data: body, encoding: .utf8) ?? ""
            let nonce = try randomNonce()
            let authHeader: String
            do {
                authHeader = try await SignerWork.run { [self] in
                    try buildAuthHeader(endpoint: endpoint, payload: payload)
                }
            } catch {
                throw RequestNotSentError(underlying: error)
            }
            // As for `SignedWaasTransport`: a request whose deadline passed while it was signed is
            // not sent.
            try Task.checkCancellation()
            guard SignedRequestAttempt.current?.markSending() ?? true else {
                throw RequestNotSentError(underlying: CancellationError())
            }
            var requestHeaders = [
                "Api-Key": publishableKey.current,
                "OMS-Wallet-Signature": authHeader,
                "X-Attestation-Nonce": nonce
            ]
            for (name, value) in headers {
                // Header names are case-insensitive: a caller's value replaces the SDK's.
                for key in requestHeaders.keys where key.caseInsensitiveCompare(name) == .orderedSame {
                    requestHeaders[key] = nil
                }
                requestHeaders[name] = value
            }
            // A `Sequence/2` attestation binds the signature header WaaS received, so the check
            // uses the value as finally sent, after the caller's headers were merged.
            let sentSignature = requestHeaders.first {
                $0.key.caseInsensitiveCompare("OMS-Wallet-Signature") == .orderedSame
            }?.value ?? ""
            let response = try await client.postJson(
                baseUrl: baseURL,
                path: path,
                body: payload,
                headers: requestHeaders
            )
            guard let encodedDocument = response.headers["x-attestation-document"] else {
                throw attestationError(Self.missingDocumentMessage(status: response.statusCode))
            }
            let attestedPath = path.hasPrefix("/") ? path : "/\(path)"
            try AttestationVerifier.verify(
                encodedDocument: encodedDocument,
                method: "POST",
                path: attestedPath,
                requestSignature: sentSignature,
                requestBody: payload,
                responseBody: String(data: response.body, encoding: .utf8) ?? "",
                nonce: nonce,
                trustedPcr0s: trustedPcr0s,
                minimumUserDataVersion: Self.minimumUserDataVersion,
                policy: attestationPolicy,
                endorsementHeader: response.headers[AttestationEndorsement.headerName.lowercased()],
                endorsement: endorsement
            )
            return WebRPCHTTPResponse(statusCode: response.statusCode, body: response.body)
        } catch let error as OMSWalletError where error.code == .attestationVerificationFailed {
            throw WebRPCTransportError(
                message: WalletImportAttestationError.transportPrefix
                    + (error.errorDescription ?? "WaaS attestation verification failed"),
                underlyingDescription: error.errorDescription
            )
        }
    }

    /// Adds only the HTTP status of the unproven response, never anything from its body.
    private static func missingDocumentMessage(status: Int) -> String {
        let message = "WaaS response is missing its attestation document"
        switch status {
        case 200...299:
            return message
        case 401, 403:
            return messageWithKeyHint("\(message) (HTTP \(status))", status: 401)
        default:
            return "\(message) (HTTP \(status)). The request failed before it reached the wallet service."
        }
    }

    private func buildAuthHeader(endpoint: String, payload: String) throws -> String {
        let nonce = try signer.nextNonce()
        let preimage = RequestUtils.buildWalletRequestPreimage(
            endpoint: endpoint,
            nonce: nonce,
            scope: scope,
            payload: payload
        )
        return try RequestUtils.buildWalletSignatureHeader(
            alg: signer.alg,
            scope: scope,
            cred: signer.credentialId(),
            nonce: nonce,
            sig: signer.sign(preimage: preimage)
        )
    }

    private func resolveEndpoint(_ path: String) -> String {
        if path.hasPrefix(WaasAPI.basePath) { return String(path.dropFirst(WaasAPI.basePath.count)) }
        return path.hasPrefix("/") ? path : "/\(path)"
    }

    private func randomNonce() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 18)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw attestationError("Unable to generate an attestation nonce")
        }
        return Data(bytes).base64EncodedString()
    }
}

enum AttestationVerifier {
    private static let rootSha256 = "641a0321a3e244efe456463195d606317ed7cdcc3c1756e09893f3c68f79bb5b"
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
        guard abs(timestampDate.timeIntervalSince(now)) <= maxAge else {
            throw attestationError("WaaS attestation timestamp is outside the accepted freshness window")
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
        let leafKey = try verifyCertificateChain(leaf: certificate, bundle: bundle, now: now)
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

    private static func verifyCertificateChain(leaf: Data, bundle: [Data], now: Date) throws -> SecKey {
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
