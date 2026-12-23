import CryptoKit
import Foundation
import Testing
@testable import OMSWallet

/// An in-memory WaaS that enforces the server rules the SDK relies on, for tests that assert
/// outcomes instead of request transcripts: email answers are `sha256(challenge + code)`
/// base64url, a device sign-in answers `""` and is the key's own identity, a wallet answers only
/// identities linked to it and credentials bound to it, linking needs a sign-in less than 10
/// minutes old (`StepUpRequired`, which uses up no attempt), a guest links with
/// `LinkAndSwitchAccount`, and an expired or revoked credential gets `KeyExpired` / `KeyNotFound`.
///
/// The caller is the credential ID of the key that signs the request (`caller`, asked when the
/// request arrives, as signing would be), since the test transport carries no signature.
final class FakeWaas: WebRPCTransport, @unchecked Sendable {
    /// The key of the request being answered.
    @TaskLocal private static var signedWith: String?

    static let emailCode = "123456"
    static let lifetime: TimeInterval = 15_552_000

    struct Commitment {
        let identityType: WaasGenerated.IdentityType
        let authMode: WaasGenerated.AuthMode
        let handle: String?
        let challenge: String
        let purpose: WaasGenerated.AuthPurpose?
        let credentialKey: String
        var consumed = false
    }

    struct Credential {
        var identity: WaasGenerated.Identity?
        var expiresAt: Date
        var signedInAt: Date
        var boundWallets: Set<String> = []
        var revoked = false
    }

    private let lock = NSRecursiveLock()
    let caller: @Sendable () -> String?
    let now: @Sendable () -> Date
    private var commitments: [String: Commitment] = [:]
    private(set) var credentials: [String: Credential] = [:]
    /// Linked identities per wallet ID.
    private(set) var accounts: [String: [WaasGenerated.Identity]] = [:]
    private var wallets: [String: WaasGenerated.Wallet] = [:]
    private var walletOrder: [String] = []
    private var counter = 0
    private(set) var requests: [(path: String, body: Data, caller: String?)] = []
    /// Answers queued per path ahead of the rules, as `(status, body)`.
    private var injected: [String: [(Int, Data)]] = [:]
    private var useWalletFailures: [String: [UseWalletFailure]] = [:]

    /// Failures queued once a request to the path arrives.
    private var armedUseWalletFailures: [String: [(walletId: String, failure: UseWalletFailure)]] = [:]

    private var unattestedPaths: Set<String> = []
    private var unsendable: [String: [URLError.Code]] = [:]
    private var lostAnswers: [String: [LostAnswer]] = [:]
    private var holds: [String: Hold] = [:]

    /// What the caller gets instead of the answer to a request WaaS has committed.
    enum LostAnswer: Sendable {
        case transport(URLError.Code)
        case status(Int, name: String, code: Int)
        case unattested
    }

    /// A request kept from reaching WaaS until `release()`.
    final class Hold: Sendable {
        private let arrived = AsyncStream.makeStream(of: Void.self)
        private let released = AsyncStream.makeStream(of: Void.self)

        func waitForRequest() async {
            for await _ in arrived.stream { return }
        }

        func release() {
            released.continuation.yield()
        }

        fileprivate func wait() async {
            arrived.continuation.yield()
            for await _ in released.stream { return }
        }
    }

    enum UseWalletFailure: Sendable {
        case status(Int, name: String, code: Int)
        case transport(URLError.Code)
    }

    init(caller: @escaping @Sendable () -> String?, now: @escaping @Sendable () -> Date = Date.init) {
        self.caller = caller
        self.now = now
    }

    // MARK: Test controls

    func inject(_ status: Int, name: String, code: Int, for path: String) {
        withLock {
            injected[path, default: []].append(
                (status, Data(#"{"error":"\#(name)","code":\#(code),"msg":"\#(name)","status":\#(status)}"#.utf8))
            )
        }
    }

    /// The answers to `path` carry no attestation.
    func answerUnattested(_ path: String) {
        withLock {
            _ = unattestedPaths.insert(path)
        }
    }

    /// The transport of the client that checks attestations, as sign-in's does. The other client
    /// takes an unattested answer as it is.
    var attesting: any WebRPCTransport {
        Attesting(waas: self)
    }

    private struct Attesting: WebRPCTransport {
        let waas: FakeWaas

        func post(baseURL: String, path: String, body: Data, headers: [String: String]) async throws -> WebRPCHTTPResponse {
            let response = try await waas.post(baseURL: baseURL, path: path, body: body, headers: headers)
            guard !waas.withLock({ waas.unattestedPaths.contains(path) }) else {
                guard (200...299).contains(response.statusCode) else {
                    throw UnattestedFailure.error(status: response.statusCode)
                }
                throw WebRPCTransportError(message: WalletImportAttestationError.transportPrefix + "no document")
            }
            return response
        }
    }

    /// A wallet no identity owns yet, which `ClaimWallet` gives to the caller.
    func addClaimableWallet() -> String {
        withLock { nextWallet(.evm).id }
    }

    /// The next request to `path` fails with `code` without reaching WaaS.
    func failToSend(_ path: String, _ code: URLError.Code) {
        withLock {
            unsendable[path, default: []].append(code)
        }
    }

    /// Commits the next request to `path`, then answers it with `answer`.
    func loseAnswer(_ answer: LostAnswer, for path: String) {
        withLock {
            lostAnswers[path, default: []].append(answer)
        }
    }

    /// Holds the next request to `path`.
    func hold(_ path: String) -> Hold {
        withLock {
            let hold = Hold()
            holds[path] = hold
            return hold
        }
    }

    /// Fails the next `UseWallet` of `walletId` (one failure per call, in order), or with `path` the
    /// next one after a request to `path` arrives.
    func failUseWallet(_ walletId: String, _ failure: UseWalletFailure, after path: String? = nil) {
        withLock {
            if let path {
                armedUseWalletFailures[path, default: []].append((walletId, failure))
            } else {
                useWalletFailures[walletId, default: []].append(failure)
            }
        }
    }

    /// A wallet created for the identity signed in with `key` by a request the client did not make.
    func addWallet(for key: String) throws -> String {
        try withLock {
            let identity = try #require(credentials[key]?.identity)
            let wallet = nextWallet(.evm)
            accounts[wallet.id] = [identity]
            return wallet.id
        }
    }

    /// Removes the wallet, as WaaS does for a deleted wallet or one in another scope.
    func removeWallet(_ walletId: String) {
        withLock {
            wallets[walletId] = nil
            accounts[walletId] = nil
            walletOrder.removeAll { $0 == walletId }
        }
    }

    func expireCredential(_ key: String) {
        withLock { credentials[key]?.expiresAt = now().addingTimeInterval(-1) }
    }


    /// Makes `key`'s sign-in older than the 10-minute step-up window.
    func ageSignIn(_ key: String) {
        withLock { credentials[key]?.signedInAt = now().addingTimeInterval(-11 * 60) }
    }

    /// The key each request to `path` was signed with, oldest first.
    func callers(of path: String) -> [String] {
        withLock { requests.filter { $0.path == path }.compactMap(\.caller) }
    }

    func requestCount(_ path: String) -> Int {
        withLock { requests.filter { $0.path == path }.count }
    }

    func requestBodies(_ path: String) -> [[String: Any]] {
        withLock {
            requests.filter { $0.path == path }.compactMap {
                try? JSONSerialization.jsonObject(with: $0.body) as? [String: Any]
            }
        }
    }

    func linkedIdentities(_ walletId: String) -> [WaasGenerated.Identity] {
        withLock { accounts[walletId] ?? [] }
    }

    func walletCount() -> Int {
        withLock { wallets.count }
    }

    static func deviceIdentity(_ key: String) -> WaasGenerated.Identity {
        WaasGenerated.Identity(type: .device, sub: "device:\(key)")
    }

    static func emailAnswer(challenge: String, code: String) -> String {
        Data(SHA256.hash(data: Data((challenge + code).utf8))).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    // MARK: Transport

    func post(baseURL: String, path: String, body: Data, headers: [String: String]) async throws -> WebRPCHTTPResponse {
        let key = caller()
        await withLock { holds.removeValue(forKey: path) }?.wait()
        return try Self.$signedWith.withValue(key) {
            try answer(path: path, body: body)
        }
    }

    private func answer(path: String, body: Data) throws -> WebRPCHTTPResponse {
        try withLock {
            if var queue = unsendable[path], !queue.isEmpty {
                let code = queue.removeFirst()
                unsendable[path] = queue
                throw URLError(code)
            }
            requests.append((path, body, Self.signedWith))
            for armed in armedUseWalletFailures.removeValue(forKey: path) ?? [] {
                useWalletFailures[armed.walletId, default: []].append(armed.failure)
            }
            if path == WaasAPI.UseWallet.urlPath,
               let walletId = (try? JSONSerialization.jsonObject(with: body) as? [String: Any])?["walletId"] as? String,
               var queue = useWalletFailures[walletId], !queue.isEmpty {
                let failure = queue.removeFirst()
                useWalletFailures[walletId] = queue
                switch failure {
                case .status(let status, let name, let code):
                    return WebRPCHTTPResponse(
                        statusCode: status,
                        body: Data(#"{"error":"\#(name)","code":\#(code),"msg":"\#(name)","status":\#(status)}"#.utf8)
                    )
                case .transport(let code):
                    throw URLError(code)
                }
            }
            if var queue = injected[path], !queue.isEmpty {
                let (status, data) = queue.removeFirst()
                injected[path] = queue
                return WebRPCHTTPResponse(statusCode: status, body: data)
            }
            do {
                let answer = try handle(path: path, body: body)
                guard var queue = lostAnswers[path], !queue.isEmpty else {
                    return WebRPCHTTPResponse(statusCode: 200, body: answer)
                }
                let lost = queue.removeFirst()
                lostAnswers[path] = queue
                switch lost {
                case .transport(let code):
                    throw URLError(code)
                case .status(let status, let name, let code):
                    throw Failure(status: status, name: name, code: code)
                case .unattested:
                    throw WebRPCTransportError(message: WalletImportAttestationError.transportPrefix + "no document")
                }
            } catch let failure as Failure {
                return WebRPCHTTPResponse(
                    statusCode: failure.status,
                    body: Data(#"{"error":"\#(failure.name)","code":\#(failure.code),"msg":"\#(failure.name)","status":\#(failure.status)}"#.utf8)
                )
            }
        }
    }

    private struct Failure: Error {
        let status: Int
        let name: String
        let code: Int

        static let invalidRequest = Failure(status: 400, name: "InvalidRequest", code: 7200)
        static let keyNotFound = Failure(status: 404, name: "KeyNotFound", code: 7202)
        static let keyExpired = Failure(status: 400, name: "KeyExpired", code: 7203)
        static let unauthorized = Failure(status: 401, name: "Unauthorized", code: 7207)
        static let stepUpRequired = Failure(status: 401, name: "StepUpRequired", code: 7209)
        static let answerIncorrect = Failure(status: 400, name: "AnswerIncorrect", code: 7003)
        static let commitmentConsumed = Failure(status: 400, name: "CommitmentConsumed", code: 7008)
        static let walletNotFound = Failure(status: 404, name: "WalletNotFound", code: 7300)
        static let accountNotFound = Failure(status: 404, name: "AccountNotFound", code: 7301)
        static let accountAlreadyExists = Failure(status: 409, name: "AccountAlreadyExists", code: 7302)
    }

    private func decode<T: Decodable>(_ type: T.Type, _ body: Data) throws -> T {
        try WebRPCJSON.makeDecoder().decode(type, from: body)
    }

    private func encode<T: Encodable>(_ value: T) throws -> Data {
        try WebRPCJSON.makeEncoder().encode(value)
    }

    private func callerKey() throws -> String {
        guard let key = Self.signedWith else {
            throw Failure.keyNotFound
        }
        return key
    }

    /// The caller's live credential.
    private func liveCredential() throws -> (String, Credential) {
        let key = try callerKey()
        guard let credential = credentials[key], !credential.revoked else {
            throw Failure.keyNotFound
        }
        guard credential.expiresAt > now() else {
            throw Failure.keyExpired
        }
        return (key, credential)
    }

    private func requireBound(_ walletId: String) throws -> (String, Credential) {
        let (key, credential) = try liveCredential()
        guard credential.boundWallets.contains(walletId) else {
            throw Failure.unauthorized
        }
        return (key, credential)
    }

    private func credentialInfo(_ key: String, _ credential: Credential) -> WaasGenerated.CredentialInfo {
        WaasGenerated.CredentialInfo(
            credentialId: key,
            type: .direct,
            expiresAt: ISO8601DateFormatter().string(from: credential.expiresAt),
            isCaller: true,
            identity: credential.identity
        )
    }

    private func walletsOf(_ identity: WaasGenerated.Identity) -> [WaasGenerated.Wallet] {
        walletOrder.filter { accounts[$0]?.contains(where: { same($0, identity) }) == true }.compactMap { wallets[$0] }
    }

    private func same(_ a: WaasGenerated.Identity, _ b: WaasGenerated.Identity) -> Bool {
        a.type.wireValue == b.type.wireValue && (a.iss ?? "") == (b.iss ?? "") && a.sub == b.sub
    }

    /// Checks `answer` for the commitment `verifier` of the caller's key and returns the identity
    /// it proves. A wrong answer keeps the commitment.
    private func verify(
        verifier: String,
        identityType: WaasGenerated.IdentityType,
        answer: String,
        key: String,
        purpose: WaasGenerated.AuthPurpose?
    ) throws -> (WaasGenerated.Identity, String?) {
        guard var commitment = commitments[verifier], commitment.credentialKey == key,
              commitment.identityType.wireValue == identityType.wireValue,
              commitment.purpose?.wireValue == purpose?.wireValue else {
            throw Failure.invalidRequest
        }
        guard !commitment.consumed else {
            throw Failure.commitmentConsumed
        }
        let identity: WaasGenerated.Identity
        var email: String?
        switch commitment.identityType {
        case .email:
            guard answer == Self.emailAnswer(challenge: commitment.challenge, code: Self.emailCode) else {
                throw Failure.answerIncorrect
            }
            identity = WaasGenerated.Identity(type: .email, sub: commitment.handle ?? "")
            email = commitment.handle
        case .device:
            guard answer.isEmpty else {
                throw Failure.answerIncorrect
            }
            identity = Self.deviceIdentity(key)
        case .oidc:
            guard answer.split(separator: ".").count == 3 || answer == "code-ok" else {
                throw Failure.answerIncorrect
            }
            identity = WaasGenerated.Identity(type: .oidc, iss: "https://issuer.example", sub: "oidc-user")
        case .oauth2:
            guard answer == "code-ok" else {
                throw Failure.answerIncorrect
            }
            identity = WaasGenerated.Identity(type: .oauth2, iss: "https://x.com", sub: "x-user")
            email = "x-user@example.com"
        default:
            throw Failure.invalidRequest
        }
        commitment.consumed = true
        commitments[verifier] = commitment
        return (identity, email)
    }

    private func nextWallet(_ family: WaasGenerated.NetworkFamily) -> WaasGenerated.Wallet {
        counter += 1
        let wallet = WaasGenerated.Wallet(
            id: "wallet-\(counter)",
            networkFamily: family,
            keyOrigin: .enclave,
            address: "0x" + String(format: "%040x", counter)
        )
        wallets[wallet.id] = wallet
        walletOrder.append(wallet.id)
        return wallet
    }

    private func handle(path: String, body: Data) throws -> Data {
        switch path {
        case WaasAPI.CommitVerifier.urlPath:
            let request = try decode(WaasGenerated.CommitVerifierRequest.self, body)
            let key = try callerKey()
            if request.purpose == .link {
                _ = try liveCredential()
            }
            counter += 1
            let verifier = "verifier-\(counter)"
            let challenge = request.identityType == .device ? "" : "challenge-\(counter)"
            commitments[verifier] = Commitment(
                identityType: request.identityType,
                authMode: request.authMode,
                handle: request.handle,
                challenge: challenge,
                purpose: request.purpose,
                credentialKey: key
            )
            return try encode(WaasGenerated.CommitVerifierResponse(verifier: verifier, challenge: challenge))

        case WaasAPI.CompleteAuth.urlPath:
            let request = try decode(WaasGenerated.CompleteAuthRequest.self, body)
            let key = try callerKey()
            let (identity, email) = try verify(
                verifier: request.verifier,
                identityType: request.identityType,
                answer: request.answer,
                key: key,
                purpose: nil
            )
            // A new sign-in starts with no wallet bound.
            let credential = Credential(
                identity: identity,
                expiresAt: now().addingTimeInterval(TimeInterval(request.lifetime ?? UInt32(Self.lifetime))),
                signedInAt: now()
            )
            credentials[key] = credential
            return try encode(
                WaasGenerated.CompleteAuthResponse(
                    identity: identity,
                    wallets: walletsOf(identity),
                    email: email,
                    credential: credentialInfo(key, credential)
                )
            )

        case WaasAPI.CreateWallet.urlPath:
            let request = try decode(WaasGenerated.CreateWalletRequest.self, body)
            let (key, credential) = try liveCredential()
            guard let identity = credential.identity else {
                throw Failure.unauthorized
            }
            let wallet = nextWallet(request.networkFamily ?? .evm)
            accounts[wallet.id] = [identity]
            credentials[key]?.boundWallets.insert(wallet.id)
            return try encode(WaasGenerated.CreateWalletResponse(wallet: wallet))

        case WaasAPI.UseWallet.urlPath:
            let request = try decode(WaasGenerated.UseWalletRequest.self, body)
            let (key, credential) = try liveCredential()
            guard let wallet = wallets[request.walletId] else {
                throw Failure.walletNotFound
            }
            guard let identity = credential.identity,
                  accounts[wallet.id]?.contains(where: { same($0, identity) }) == true else {
                throw Failure.accountNotFound
            }
            credentials[key]?.boundWallets.insert(wallet.id)
            return try encode(WaasGenerated.UseWalletResponse(wallet: wallet))

        case WaasAPI.ClaimWallet.urlPath:
            let request = try decode(WaasGenerated.ClaimWalletRequest.self, body)
            let (key, credential) = try liveCredential()
            guard let identity = credential.identity, let wallet = wallets[request.walletId],
                  accounts[wallet.id] == nil else {
                throw Failure.accountNotFound
            }
            accounts[wallet.id] = [identity]
            credentials[key]?.boundWallets.insert(wallet.id)
            return try encode(WaasGenerated.ClaimWalletResponse(wallet: wallet))

        case WaasAPI.ImportWallet.urlPath:
            let request = try decode(WaasGenerated.ImportWalletRequest.self, body)
            let (key, credential) = try liveCredential()
            guard let identity = credential.identity else {
                throw Failure.unauthorized
            }
            let wallet = nextWallet(request.networkFamily)
            accounts[wallet.id] = [identity]
            credentials[key]?.boundWallets.insert(wallet.id)
            return try encode(WaasGenerated.ImportWalletResponse(wallet: wallet))

        case WaasAPI.AuthorizeRemoteAccess.urlPath:
            let request = try decode(WaasGenerated.AuthorizeRemoteAccessRequest.self, body)
            _ = try requireBound(request.walletId)
            return try encode(WaasGenerated.AuthorizeRemoteAccessResponse(sessionId: "session-1", expiry: request.expiry))

        case WaasAPI.ListWallets.urlPath:
            let (_, credential) = try liveCredential()
            return try encode(WaasGenerated.ListWalletsResponse(wallets: credential.identity.map(walletsOf) ?? []))

        case WaasAPI.GetCredential.urlPath:
            var (key, credential) = try liveCredential()
            // WaaS does not fill in `identity` here.
            credential.identity = nil
            return try encode(WaasAPI.GetCredential.Response(credential: credentialInfo(key, credential)))

        case WaasAPI.SignMessage.urlPath:
            let request = try decode(WaasGenerated.SignMessageRequest.self, body)
            _ = try requireBound(request.walletId)
            return try encode(WaasGenerated.SignMessageResponse(signature: "0xsigned"))

        case WaasAPI.RevokeAccess.urlPath:
            let request = try decode(WaasGenerated.RevokeAccessRequest.self, body)
            _ = try requireBound(request.walletId)
            credentials[request.targetCredentialId]?.revoked = true
            return try encode(WaasGenerated.RevokeAccessResponse(ok: true))

        case WaasAPI.ListAccounts.urlPath:
            let request = try decode(WaasGenerated.ListAccountsRequest.self, body)
            let (_, credential) = try requireBound(request.walletId)
            let linked = (accounts[request.walletId] ?? []).map { identity in
                WaasGenerated.Account(
                    identity: identity,
                    walletId: request.walletId,
                    email: identity.type == .email ? identity.sub : nil,
                    linkedAt: "2026-01-01T00:00:00Z",
                    isCaller: credential.identity.map { same($0, identity) } ?? false
                )
            }
            return try encode(WaasGenerated.ListAccountsResponse(accounts: linked))

        case WaasAPI.LinkAccount.urlPath:
            let request = try decode(WaasGenerated.LinkAccountRequest.self, body)
            let (key, credential) = try liveCredential()
            guard let callerIdentity = credential.identity, callerIdentity.type != .device else {
                // A guest links with LinkAndSwitchAccount.
                throw Failure.unauthorized
            }
            guard now().timeIntervalSince(credential.signedInAt) < 10 * 60 else {
                throw Failure.stepUpRequired
            }
            for walletId in request.walletIds where !credential.boundWallets.contains(walletId) {
                _ = walletId
                throw Failure.unauthorized
            }
            let (identity, _) = try verify(
                verifier: request.verifier,
                identityType: request.identityType,
                answer: request.answer,
                key: key,
                purpose: .link
            )
            guard walletsOf(identity).isEmpty else {
                throw Failure.accountAlreadyExists
            }
            for walletId in request.walletIds {
                accounts[walletId, default: []].append(identity)
            }
            return try encode(WaasGenerated.LinkAccountResponse(ok: true))

        case WaasAPI.LinkAndSwitchAccount.urlPath:
            let request = try decode(WaasGenerated.LinkAndSwitchAccountRequest.self, body)
            let (key, credential) = try liveCredential()
            guard commitments[request.verifier]?.consumed != true else {
                throw Failure.commitmentConsumed
            }
            guard let callerIdentity = credential.identity, callerIdentity.type == .device else {
                throw Failure.unauthorized
            }
            guard now().timeIntervalSince(credential.signedInAt) < 10 * 60 else {
                throw Failure.stepUpRequired
            }
            for walletId in request.walletIds where !credential.boundWallets.contains(walletId) {
                _ = walletId
                throw Failure.unauthorized
            }
            let (identity, email) = try verify(
                verifier: request.verifier,
                identityType: request.identityType,
                answer: request.answer,
                key: key,
                purpose: .link
            )
            // The account takes the wallets and becomes the credential's identity, the guest leaves
            // every wallet it created, and the wallet bindings go dormant until UseWallet.
            for walletId in Array(accounts.keys) {
                accounts[walletId]?.removeAll { same($0, callerIdentity) }
            }
            for walletId in request.walletIds {
                accounts[walletId, default: []].append(identity)
            }
            let switched = Credential(
                identity: identity,
                expiresAt: now().addingTimeInterval(TimeInterval(request.lifetime ?? UInt32(Self.lifetime))),
                signedInAt: now()
            )
            credentials[key] = switched
            return try encode(
                WaasGenerated.CompleteAuthResponse(
                    identity: identity,
                    wallets: walletsOf(identity),
                    email: email,
                    credential: credentialInfo(key, switched)
                )
            )

        case WaasAPI.UnlinkAccount.urlPath:
            let request = try decode(WaasGenerated.UnlinkAccountRequest.self, body)
            let (_, credential) = try requireBound(request.walletId)
            guard let callerIdentity = credential.identity, callerIdentity.type != .device else {
                throw Failure.unauthorized
            }
            guard !same(callerIdentity, request.identity) else {
                throw Failure.invalidRequest
            }
            guard accounts[request.walletId]?.contains(where: { same($0, request.identity) }) == true else {
                throw Failure.accountNotFound
            }
            accounts[request.walletId]?.removeAll { same($0, request.identity) }
            return try encode(WaasGenerated.UnlinkAccountResponse(ok: true))

        default:
            throw Failure(status: 404, name: "WebrpcBadRoute", code: -2)
        }
    }

    private func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }
}
