import Foundation
import Security

/// What the enclave attestation of a response must prove (`AttestationVerifier`).
struct AttestationRequirement: Sendable {
    let trustedPcr0s: Set<String>
    var policy: OMSWalletAttestationPolicy = .pinned
    var endorsement: EndorsementConfig?
}

/// A non-2xx answer that is not WaaS's own: one to an attested request that carries no attestation,
/// or a 4xx refusing a wallet write before WaaS. The request failed, and nothing in the answer's
/// body is read or trusted. The HTTP status travels as the description of a
/// transport error, the only error the generated client passes on as it is.
enum UnattestedFailure {
    private static let transportPrefix = "WaaS request failed (HTTP "

    static func error(status: Int) -> WebRPCTransportError {
        let message = "\(transportPrefix)\(status))."
        return WebRPCTransportError(
            message: status == 401 || status == 403 ? messageWithKeyHint(message, status: 401) : message,
            underlyingDescription: String(status)
        )
    }

    static func status(of error: WebRPCTransportError) -> Int? {
        error.message.hasPrefix(transportPrefix) ? error.underlyingDescription.flatMap(Int.init) : nil
    }
}

/// Signs each request with the session credential and, with an `attestation` requirement, accepts
/// only a response the enclave attested for it.
@available(macOS 12.0, iOS 15.0, *)
struct SignedWaasTransport: WebRPCTransport, ReportsSendStart {
    /// The oldest `user_data` format accepted. Only `Sequence/2` binds the request's signature header,
    /// so only it proves the enclave answered the credential that signed the request: a relay that
    /// re-signs with its own credential fails here, before a code, token or key is sent on. WaaS
    /// v1.3.0 attests every route with it (sign-in, account linking and wallet import alike).
    static let minimumUserDataVersion = 2

    let session: URLSession
    private let client: HttpClient
    private let publishableKey: PublishableKeyHolder
    private let scope: String
    /// The signer of a request that brings none of its own (`SignedRequestAttempt.signer`).
    private let signer: @Sendable () -> any CredentialSigner
    private let attestation: AttestationRequirement?

    init(
        publishableKey: PublishableKeyHolder,
        scope: String,
        signer: @escaping @Sendable () -> any CredentialSigner,
        attestation: AttestationRequirement?,
        session: URLSession = .shared
    ) {
        self.publishableKey = publishableKey
        self.scope = scope
        self.signer = signer
        self.attestation = attestation
        self.session = session
        self.client = HttpClient(session: session, delegate: RedirectRefusal())
    }

    func post(baseURL: String, path: String, body: Data, headers: [String: String]) async throws -> WebRPCHTTPResponse {
        do {
            return try await signAndSend(baseURL: baseURL, path: path, body: body, headers: headers)
        } catch let error as OMSWalletError where error.code == .attestationVerificationFailed {
            throw WebRPCTransportError(
                message: WalletImportAttestationError.transportPrefix
                    + (error.errorDescription ?? "WaaS attestation verification failed"),
                underlyingDescription: error.errorDescription
            )
        }
    }

    private func signAndSend(
        baseURL: String,
        path: String,
        body: Data,
        headers: [String: String]
    ) async throws -> WebRPCHTTPResponse {
        let endpoint = resolveEndpoint(path)
        let payload = String(data: body, encoding: .utf8) ?? ""
        let publishableKey = self.publishableKey.current
        let challenge = try attestation.map { (requirement: $0, nonce: try randomNonce()) }

        let authHeader: String
        let scope = self.scope
        let attempt = SignedRequestAttempt.current
        let signer = attempt?.signer ?? self.signer()
        let credentialId = attempt?.credentialId
        let createsKey = attempt == nil || SignedRequestAttempt.createsKey
        do {
            authHeader = try await SignerWork.run {
                try Self.buildAuthHeader(
                    endpoint: endpoint,
                    scope: scope,
                    signer: signer,
                    credentialId: credentialId,
                    createsKey: createsKey,
                    payload: payload
                )
            }
        } catch {
            throw RequestNotSentError(underlying: error)
        }
        // A request whose caller gave up (or whose deadline passed) while it was signed is not sent.
        try Task.checkCancellation()
        guard SignedRequestAttempt.current?.markSending() ?? true else {
            throw RequestNotSentError(underlying: CancellationError())
        }

        var requestHeaders = [
            "Api-Key": publishableKey,
            "OMS-Wallet-Signature": authHeader
        ]
        if let challenge {
            requestHeaders["X-Attestation-Nonce"] = challenge.nonce
        }
        for (name, value) in headers {
            // Header names are case-insensitive: a caller's value replaces the SDK's.
            for key in requestHeaders.keys where key.caseInsensitiveCompare(name) == .orderedSame {
                requestHeaders[key] = nil
            }
            requestHeaders[name] = value
        }

        let response = try await client.postJson(
            baseUrl: baseURL,
            path: path,
            body: payload,
            headers: requestHeaders
        )

        if let (requirement, nonce) = challenge {
            guard let encodedDocument = response.headers["x-attestation-document"] else {
                guard (200...299).contains(response.statusCode) else {
                    throw UnattestedFailure.error(status: response.statusCode)
                }
                throw attestationError("WaaS response is missing its attestation document")
            }
            // A `Sequence/2` attestation binds the signature header WaaS received, so the check
            // uses the value as finally sent, after the caller's headers were merged.
            let sentSignature = requestHeaders.first {
                $0.key.caseInsensitiveCompare("OMS-Wallet-Signature") == .orderedSame
            }?.value ?? ""
            try AttestationVerifier.verify(
                encodedDocument: encodedDocument,
                method: "POST",
                path: path.hasPrefix("/") ? path : "/\(path)",
                requestSignature: sentSignature,
                requestBody: payload,
                responseBody: String(data: response.body, encoding: .utf8) ?? "",
                nonce: nonce,
                trustedPcr0s: requirement.trustedPcr0s,
                minimumUserDataVersion: Self.minimumUserDataVersion,
                policy: requirement.policy,
                endorsementHeader: response.headers[AttestationEndorsement.headerName.lowercased()],
                endorsement: requirement.endorsement
            )
        }
        return WebRPCHTTPResponse(statusCode: response.statusCode, body: response.body)
    }

    /// The request is signed with the key it was made with, `credentialId`, or not at all. A request
    /// made without a readable key uses the stored one, and creates one only with `createsKey`.
    private static func buildAuthHeader(
        endpoint: String,
        scope: String,
        signer: any CredentialSigner,
        credentialId: String?,
        createsKey: Bool,
        payload: String
    ) throws -> String {
        var credentialId = credentialId
        if credentialId == nil, !createsKey {
            guard let stored = try signer.storedCredentialId() else {
                throw SigningKeyUnavailable()
            }
            credentialId = stored
        }
        let nonce = try signer.nextNonce()
        let preimage = RequestUtils.buildWalletRequestPreimage(endpoint: endpoint, nonce: nonce, scope: scope, payload: payload)
        let signature = try credentialId.map { try signer.sign(preimage: preimage, credentialId: $0) }
            ?? signer.sign(preimage: preimage)
        let signedWith = try credentialId ?? signer.credentialId()
        // Another process can replace the key while it signs.
        guard try signer.storedCredentialId()?.lowercased() == signedWith.lowercased() else {
            throw SigningKeyUnavailable()
        }

        return try RequestUtils.buildWalletSignatureHeader(
            alg: signer.alg,
            scope: scope,
            cred: signedWith,
            nonce: nonce,
            sig: signature
        )
    }

    private func resolveEndpoint(_ path: String) -> String {
        if path.hasPrefix(WaasAPI.basePath) {
            return String(path.dropFirst(WaasAPI.basePath.count))
        }
        if path.hasPrefix("/") {
            return path
        }
        return "/\(path)"
    }

    private func randomNonce() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 18)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw attestationError("Unable to generate an attestation nonce")
        }
        return Data(bytes).base64EncodedString()
    }
}

/// Runs synchronous signer work (keychain reads, nonce updates, signing) on a dedicated queue. A
/// signer can block its thread, and on the cooperative pool that could hold up the task that
/// enforces the request's deadline (a single cooperative thread on a small machine).
enum SignerWork {
    private static let queue = DispatchQueue(
        label: "technology.polygon.omswallet.signer",
        qos: .userInitiated,
        attributes: .concurrent
    )

    static func run<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                continuation.resume(with: Result { try body() })
            }
        }
    }
}
