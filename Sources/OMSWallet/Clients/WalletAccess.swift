import Foundation

@available(macOS 12.0, iOS 15.0, *)
extension WalletClient {
    /// Returns display metadata for a remote credential before the owner approves access.
    public func inspectRemoteCredential(credentialId: String) async throws -> RemoteCredentialMetadata {
        try await runOMSWalletOperation(.walletInspectRemoteCredential) {
            guard !credentialId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw OMSWalletError(code: .validationError, message: "credentialId is required")
            }
            return try await publicClient.inspectCredential(
                InspectCredentialRequest(scope: projectId, credentialId: credentialId)
            ).metadata.sdkValue
        }
    }

    /// Authorizes owner-approved EVM smart-session grants for a remote credential. Omit `sessionId`
    /// to create a session; pass an existing session ID to replace that session's grants and
    /// requested expiry without changing its signer. The wallet service caps the effective expiry
    /// at the remote credential's expiry.
    public func authorizeRemoteAccess(
        credentialId: String,
        network: Network,
        grants: [SmartSessionGrant],
        expiresAt: String,
        sessionId: String? = nil
    ) async throws -> AuthorizedRemoteAccess {
        try await runSessionOperation(.walletAuthorizeRemoteAccess) {
            try requireGrantAddressChecksums(grants)
            let walletId = try await requireActiveWalletId()
            try requireActiveCredential()
            try await requireActiveWalletType(.ethereum)
            let entries = try validateSmartSessionGrants(grants)
            let response = try await reportingUnconfirmedOutcome(
                "WaaS may have authorized the access. Call listAccess() and revoke the entry you do not "
                    + "recognise before authorizing again."
            ) {
                try await signedClient.authorizeRemoteAccess(
                    AuthorizeRemoteAccessRequest(
                        credentialId: credentialId,
                        walletId: walletId,
                        grants: Grants(entries: entries),
                        expiry: expiresAt,
                        chainId: network.waasChainId,
                        sessionId: sessionId
                    )
                )
            }
            try await requireSameActiveWalletSession(walletId)
            return AuthorizedRemoteAccess(
                walletId: walletId,
                sessionId: response.sessionId,
                expiresAt: response.expiry
            )
        }
    }

    /// Returns all wallet access grants, following the service's cursors automatically.
    public func listAccess(
        pageSize: UInt32? = nil,
        type: AccessGrantType? = nil
    ) async throws -> [AccessGrant] {
        try await runOMSWalletOperation(.walletListAccess) {
            var grants: [AccessGrant] = []
            for try await response in listAccessPages(pageSize: pageSize, type: type) {
                grants += response.grants
            }
            return grants
        }
    }

    /// Returns credential-access pages for this wallet until the wallet service stops returning a
    /// cursor. All pages are of the wallet active at the first one; if another wallet is active by
    /// then, the next page throws `sessionMissing`.
    public func listAccessPages(pageSize: UInt32? = nil, type: AccessGrantType? = nil) -> ListAccessPages {
        ListAccessPages(client: self, pageSize: pageSize, type: type)
    }

    /// Returns one credential-access page for this wallet.
    public func listAccessPage(
        pageSize: UInt32? = nil,
        cursor: String? = nil,
        type: AccessGrantType? = nil
    ) async throws -> AccessGrantPage {
        try await accessGrantPage(of: nil, pageSize: pageSize, cursor: cursor, type: type).page
    }

    /// One page of the active wallet's grants and that wallet's ID. With `expectedWalletId` the
    /// page is of that wallet or none.
    fileprivate func accessGrantPage(
        of expectedWalletId: String?,
        pageSize: UInt32?,
        cursor: String?,
        type: AccessGrantType?
    ) async throws -> (walletId: String, page: AccessGrantPage) {
        try await runSessionOperation(.walletListAccessPage) {
            let walletId = try await requireActiveWalletId()
            try requireActiveCredential()
            if let expectedWalletId, expectedWalletId != walletId {
                throw OMSWalletError(code: .sessionMissing, message: "Active wallet session changed")
            }
            let response = try await signedClient.listAccess(
                ListAccessRequest(
                    walletId: walletId,
                    page: accessPage(pageSize: pageSize, cursor: cursor)?.waasValue,
                    type: type?.waasValue
                )
            )
            let grants = response.credentials.compactMap(\.sdkValue)
            guard grants.count == response.credentials.count else {
                throw DecodingError.dataCorrupted(
                    DecodingError.Context(codingPath: [], debugDescription: "Access response contains an invalid credential")
                )
            }
            return (walletId, AccessGrantPage(grants: grants, page: response.page?.sdkValue))
        }
    }

    /// Returns one owner-visible remote session and verifies that it belongs to the selected wallet.
    public func getRemoteAccessSession(sessionId: String) async throws -> RemoteAccessSession {
        try await runSessionOperation(.walletGetRemoteAccessSession) {
            guard !sessionId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw OMSWalletError(code: .validationError, message: "sessionId is required")
            }
            let walletId = try await requireActiveWalletId()
            try requireActiveCredential()
            let response = try await signedClient.getSession(GetSessionRequest(sessionId: sessionId))
            try await requireSameActiveWalletSession(walletId)
            guard let session = response.session.sdkValue, session.walletId == walletId else {
                throw DecodingError.dataCorrupted(
                    DecodingError.Context(codingPath: [], debugDescription: "Session does not belong to the active wallet")
                )
            }
            return session
        }
    }

    /// Returns the current usage for each bounded grant in an owner-visible remote session.
    public func getRemoteAccessSessionUsage(
        sessionId: String,
        network: Network
    ) async throws -> [SmartSessionGrantUsage] {
        try await runSessionOperation(.walletGetRemoteAccessSessionUsage) {
            guard !sessionId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw OMSWalletError(code: .validationError, message: "sessionId is required")
            }
            let walletId = try await requireActiveWalletId()
            try requireActiveCredential()
            let response = try await signedClient.getSessionUsage(
                GetSessionUsageRequest(sessionId: sessionId, network: network.waasChainId)
            )
            try await requireSameActiveWalletSession(walletId)
            return try response.entries.map { entry in
                guard let grant = entry.grant.sdkValue,
                      entry.used.map(isCanonicalUnsignedDecimal) ?? true,
                      entry.window?.used.map(isCanonicalUnsignedDecimal) ?? true else {
                    throw DecodingError.dataCorrupted(
                        DecodingError.Context(codingPath: [], debugDescription: "Session usage contains an invalid grant")
                    )
                }
                return SmartSessionGrantUsage(
                    grant: grant,
                    used: entry.used,
                    uses: entry.uses,
                    window: entry.window.map {
                        SmartSessionWindowUsage(index: $0.index, uses: $0.uses, used: $0.used)
                    }
                )
            }
        }
    }

    /// Revokes one access grant from the selected wallet. Use `listAccess()` or
    /// `listAccessPage(pageSize:cursor:type:)` first to retrieve the direct or remote grant. Omit
    /// `sessionId` for a direct grant; for a remote grant, pass its session ID to revoke exactly
    /// that session.
    ///
    /// - Parameter credentialId: The unique identifier of the credential to revoke.
    /// - Parameter sessionId: The required session identifier for a remote grant, or `nil` for a
    ///   direct grant.
    public func revokeAccess(credentialId: String, sessionId: String? = nil) async throws {
        try await runSessionOperation(.walletRevokeAccess) {
            let walletId = try await requireActiveWalletId()
            try requireActiveCredential()
            // A guest wallet's only direct binding is the guest key's own; revoking it loses the
            // wallet, since WaaS locks the key out until its record expires.
            if sessionId == nil, sessionAuth?.isGuest == true {
                throw OMSWalletError(
                    code: .validationError,
                    message: "A guest cannot revoke its own access: the guest wallet would be lost. Use signOut to keep it or deleteGuestAccount to discard it."
                )
            }
            let params = RevokeAccessRequest(
                targetCredentialId: credentialId,
                walletId: walletId,
                sessionId: sessionId
            )

            _ = try await signedClient.revokeAccess(params)
        }
    }

    private func accessPage(pageSize: UInt32?, cursor: String?) -> Page? {
        if pageSize == nil && cursor == nil {
            return nil
        }

        return Page(limit: pageSize, cursor: cursor)
    }

    private func requireSameActiveWalletSession(_ expectedWalletId: String) async throws {
        guard try await requireActiveWalletId() == expectedWalletId else {
            throw OMSWalletError(code: .sessionMissing, message: "Active wallet session changed")
        }
        try requireActiveCredential()
    }

    private func requireGrantAddressChecksums(_ grants: [SmartSessionGrant]) throws {
        for (index, grant) in grants.enumerated() {
            let field = "grants[\(index)]"
            switch grant {
            case .nativeTransfer(let to, _):
                for (recipient, address) in (to ?? []).enumerated() {
                    try requireAddressChecksum(address, field: "\(field).to[\(recipient)]")
                }
            case .erc20Transfer(let token, let to, _, _):
                try requireAddressChecksum(token, field: "\(field).token")
                if let to {
                    try requireAddressChecksum(to, field: "\(field).to")
                }
            case .contractCall(let to, _, let params):
                try requireAddressChecksum(to, field: "\(field).to")
                for (position, param) in (params ?? []).enumerated() where param.type == "address" {
                    try requireAddressChecksum(param.value, field: "\(field).params[\(position)].value")
                }
            case .typedDataSign, .unknown:
                break
            }
        }
    }

    /// Checks the shape of each grant only; WaaS enforces the rules (limits, constraint types,
    /// domain pins) and answers a grant it refuses with `InvalidRequest`.
    private func validateSmartSessionGrants(_ grants: [SmartSessionGrant]) throws -> [WaasGenerated.Grant] {
        guard !grants.isEmpty else {
            throw OMSWalletError(code: .validationError, message: "At least one grant is required")
        }
        return try grants.map { grant in
            switch grant {
            case .nativeTransfer(let to, let limit):
                guard to.map({ !$0.isEmpty && $0.allSatisfy(isEthereumAddressValue) }) ?? true,
                      isCanonicalUnsignedDecimal(limit) else {
                    throw OMSWalletError(code: .validationError, message: "Invalid native transfer grant")
                }
            case .erc20Transfer(let token, let to, let limit, _):
                guard isEthereumAddressValue(token),
                      to.map(isEthereumAddressValue) ?? true,
                      isCanonicalUnsignedDecimal(limit) else {
                    throw OMSWalletError(code: .validationError, message: "Invalid ERC-20 transfer grant")
                }
            case .contractCall(let to, let signature, _):
                guard isEthereumAddressValue(to), !signature.trimmingCharacters(in: .whitespaces).isEmpty else {
                    throw OMSWalletError(code: .validationError, message: "Invalid contract call grant")
                }
            case .typedDataSign(let typedDataSign):
                guard case .object = typedDataSign.types, !typedDataSign.primaryType.isEmpty else {
                    throw OMSWalletError(code: .validationError, message: "Invalid typed data grant")
                }
            case .unknown(let kind):
                throw OMSWalletError(code: .validationError, message: "Unsupported grant kind: \(kind)")
            }
            guard let waasValue = grant.waasValue else {
                throw OMSWalletError(code: .validationError, message: "Unsupported grant")
            }
            return waasValue
        }
    }
}

private extension AccessGrantType {
    var waasValue: WaasGenerated.CredentialType {
        switch self {
        case .direct: .direct
        case .remote: .remote
        }
    }
}

@available(macOS 12.0, iOS 15.0, *)
public struct ListAccessPages: AsyncSequence {
    public typealias Element = AccessGrantPage

    private let client: WalletClient
    private let pageSize: UInt32?
    private let type: AccessGrantType?

    fileprivate init(client: WalletClient, pageSize: UInt32?, type: AccessGrantType?) {
        self.client = client
        self.pageSize = pageSize
        self.type = type
    }

    public func makeAsyncIterator() -> AsyncIterator {
        AsyncIterator(client: client, pageSize: pageSize, type: type)
    }

    public struct AsyncIterator: AsyncIteratorProtocol {
        private let client: WalletClient
        private let pageSize: UInt32?
        private let type: AccessGrantType?
        private var cursor: String?
        /// The wallet of the first page; `nil` until it arrived.
        private var walletId: String?

        fileprivate init(client: WalletClient, pageSize: UInt32?, type: AccessGrantType?) {
            self.client = client
            self.pageSize = pageSize
            self.type = type
        }

        public mutating func next() async throws -> AccessGrantPage? {
            try await runOMSWalletOperation(.walletListAccessPages) {
                if walletId != nil && cursor == nil {
                    return nil
                }

                let (listedWalletId, response) = try await client.accessGrantPage(
                    of: walletId,
                    pageSize: pageSize,
                    cursor: cursor,
                    type: type
                )
                walletId = listedWalletId
                cursor = client.nonEmptyCursor(response.page?.cursor)
                return response
            }
        }
    }
}
