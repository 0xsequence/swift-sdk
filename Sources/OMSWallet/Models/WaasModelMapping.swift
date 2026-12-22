import Foundation

extension JSONValue {
    var waasValue: WaasGenerated.WebRPCJSONValue {
        switch self {
        case .object(let value):
            return .object(value.mapValues { $0.waasValue })
        case .array(let value):
            return .array(value.map { $0.waasValue })
        case .string(let value):
            return .string(value)
        case .integer(let value):
            return .integer(value)
        case .unsignedInteger(let value):
            return .unsignedInteger(value)
        case .number(let value):
            return .number(value)
        case .bool(let value):
            return .bool(value)
        case .null:
            return .null
        }
    }
}

extension JSONValue {
    /// EIP-712 and TIP-712 typed data as the JSON text that is signed, which keeps every integer
    /// exact. A `.string` is taken to be that text already.
    func waasTypedData() throws -> WaasGenerated.WebRPCJSONValue {
        if case .string = self {
            return waasValue
        }
        try requireExactNumbers()
        return .string(String(decoding: try JSONEncoder().encode(self), as: UTF8.self))
    }

    private func requireExactNumbers() throws {
        switch self {
        case .object(let value):
            try value.values.forEach { try $0.requireExactNumbers() }
        case .array(let value):
            try value.forEach { try $0.requireExactNumbers() }
        case .number(let value):
            // From 2^53 on a `Double` may be a rounded integer. NaN fails the comparison too.
            guard abs(value) < 0x1p53 else {
                throw OMSWalletError(
                    code: .validationError,
                    message: "Typed data has a number too large to be exact. Pass it as a decimal string."
                )
            }
        case .string, .integer, .unsignedInteger, .bool, .null:
            break
        }
    }
}

extension WaasGenerated.WebRPCJSONValue {
    var sdkValue: JSONValue {
        switch self {
        case .object(let value):
            return .object(value.mapValues { $0.sdkValue })
        case .array(let value):
            return .array(value.map { $0.sdkValue })
        case .string(let value):
            return .string(value)
        case .integer(let value):
            return .integer(value)
        case .unsignedInteger(let value):
            return .unsignedInteger(value)
        case .number(let value):
            return .number(value)
        case .bool(let value):
            return .bool(value)
        case .null:
            return .null
        }
    }
}

extension Dictionary where Key == String, Value == JSONValue {
    var waasValues: [String: WaasGenerated.WebRPCJSONValue] {
        mapValues { $0.waasValue }
    }
}

extension WaasGenerated.NetworkFamily {
    var sdkWalletType: WalletType? {
        switch self {
        case .evm:
            return .ethereum
        case .solana:
            return .solana
        case .tron:
            return .tron
        case .unknown(let value):
            return .unknown(value)
        }
    }
}

extension WaasGenerated.KeyOrigin {
    var sdkValue: WalletKeyOrigin? {
        switch self {
        case .enclave:
            return .enclave
        case .imported:
            return .imported
        case .unknown(let value):
            return .unknown(value)
        }
    }
}

extension WalletImportCipherSuite {
    var waasValue: WaasGenerated.Ciphersuite {
        switch self {
        case .x25519Sha256Aes256Gcm: .x25519Sha256Aes256Gcm
        case .x25519Sha256ChaCha20Poly1305: .x25519Sha256ChaCha20Poly1305
        case .p256Sha256Aes256Gcm: .p256Sha256Aes256Gcm
        case .p256Sha256ChaCha20Poly1305: .p256Sha256ChaCha20Poly1305
        case .mlkem768X25519Sha256Aes256Gcm: .mlkem768X25519Sha256Aes256Gcm
        case .mlkem768X25519Sha256ChaCha20Poly1305: .mlkem768X25519Sha256ChaCha20Poly1305
        }
    }
}

extension TransactionMode {
    var waasValue: WaasGenerated.TransactionMode {
        switch self {
        case .native:
            return .native
        case .relayer:
            return .relayer
        case .unknown(let value):
            return .unknown(value)
        }
    }
}

extension WaasGenerated.TransactionStatus {
    var sdkValue: TransactionStatus {
        switch self {
        case .quoted:
            return .quoted
        case .pending:
            return .pending
        case .executed:
            return .executed
        case .failed:
            return .failed
        case .unknown(let value):
            return .unknown(value)
        }
    }
}

extension Wallet {
    init(waasValue: WaasGenerated.Wallet) throws {
        guard let type = waasValue.networkFamily?.sdkWalletType else {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(
                    codingPath: [],
                    debugDescription: "Wallet response is missing or has an invalid networkFamily"
                )
            )
        }
        guard let keyOrigin = waasValue.keyOrigin?.sdkValue else {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(
                    codingPath: [],
                    debugDescription: "Wallet response is missing or has an invalid keyOrigin"
                )
            )
        }
        // Checks the shape only; EIP-55 checksum casing is not enforced.
        if type == .ethereum && !isEthereumAddressValue(waasValue.address) {
            throw OMSWalletError(code: .invalidResponse, message: "Ethereum wallet response has an invalid address")
        }
        self.init(
            id: waasValue.id,
            type: type,
            address: waasValue.address,
            reference: waasValue.reference,
            keyOrigin: keyOrigin
        )
    }
}

extension WaasGenerated.Wallet {
    var sdkValue: Wallet {
        get throws {
            try Wallet(waasValue: self)
        }
    }
}

extension FeeToken {
    init(waasValue: WaasGenerated.FeeToken) {
        self.init(
            network: waasValue.network,
            name: waasValue.name,
            symbol: waasValue.symbol,
            type: waasValue.type,
            decimals: waasValue.decimals,
            logoUrl: waasValue.logoUrl,
            contractAddress: waasValue.contractAddress,
            tokenId: waasValue.tokenId
        )
    }
}

extension WaasGenerated.FeeToken {
    var sdkValue: FeeToken {
        FeeToken(waasValue: self)
    }
}

extension FeeOption {
    init(waasValue: WaasGenerated.FeeOption) {
        self.init(
            token: waasValue.token.sdkValue,
            value: waasValue.value,
            displayValue: waasValue.displayValue
        )
    }
}

extension WaasGenerated.FeeOption {
    var sdkValue: FeeOption {
        FeeOption(waasValue: self)
    }
}

extension FeeOptionSelection {
    var waasValue: WaasGenerated.FeeOptionSelection {
        WaasGenerated.FeeOptionSelection(token: token, index: index)
    }
}

extension Page {
    var waasValue: WaasGenerated.Page {
        WaasGenerated.Page(limit: limit, cursor: cursor)
    }

    init(waasValue: WaasGenerated.Page) {
        self.init(limit: waasValue.limit, cursor: waasValue.cursor)
    }
}

extension WaasGenerated.Page {
    var sdkValue: Page {
        Page(waasValue: self)
    }
}

extension AbiArg {
    var waasValue: WaasGenerated.AbiArg {
        WaasGenerated.AbiArg(type: type, value: value.waasValue)
    }
}

extension WaasGenerated.CredentialMetadata {
    var sdkValue: RemoteCredentialMetadata {
        RemoteCredentialMetadata(
            appUrl: appUrl,
            appName: appName,
            appLogoUrl: appLogoUrl,
            custom: custom
        )
    }
}

extension SmartSessionRuleOperation {
    var waasValue: WaasGenerated.RuleOperation {
        WaasGenerated.RuleOperation(wireValue: wireValue)
    }
}

extension SmartSessionGrant {
    /// `nil` for `.unknown`, which cannot be sent.
    var waasValue: WaasGenerated.Grant? {
        switch self {
        case .nativeTransfer(let to, let limit):
            return WaasGenerated.Grant(
                kind: .nativeTransfer,
                nativeTransfer: WaasGenerated.NativeTransferGrant(to: to, limit: limit)
            )
        case .erc20Transfer(let token, let to, let limit, let cumulative):
            return WaasGenerated.Grant(
                kind: .erc20transfer,
                erc20transfer: WaasGenerated.ERC20TransferGrant(
                    token: token,
                    to: to,
                    limit: limit,
                    cumulative: cumulative
                )
            )
        case .contractCall(let to, let signature, let params):
            return WaasGenerated.Grant(
                kind: .contractCall,
                contractCall: WaasGenerated.ContractCallGrant(
                    to: to,
                    signature: signature,
                    params: params?.map {
                        WaasGenerated.ParamConstraint(
                            name: $0.name,
                            type: $0.type,
                            operation: $0.operation.waasValue,
                            value: $0.value,
                            cumulative: $0.cumulative
                        )
                    }
                )
            )
        case .typedDataSign(let grant):
            return WaasGenerated.Grant(
                kind: .typedDataSign,
                typedDataSign: WaasGenerated.TypedDataSignGrant(
                    domain: WaasGenerated.TypedDataDomainPin(
                        name: grant.domain.name,
                        version: grant.domain.version,
                        chainId: String(grant.domain.chainId),
                        verifyingContract: grant.domain.verifyingContract,
                        salt: grant.domain.salt
                    ),
                    types: grant.types.waasValue,
                    primaryType: grant.primaryType,
                    fields: grant.fields?.map {
                        WaasGenerated.TypedDataFieldConstraint(
                            path: $0.path,
                            operation: $0.operation.waasValue,
                            value: $0.value,
                            cumulative: $0.cumulative
                        )
                    },
                    maxUses: grant.maxUses,
                    window: grant.window.map {
                        WaasGenerated.UsageWindow(start: $0.start, duration: $0.duration, maxUses: $0.maxUses)
                    }
                )
            )
        case .unknown:
            return nil
        }
    }
}

extension WaasGenerated.Grant {
    /// The grant as read from WaaS: a kind this SDK does not know is `.unknown`; a known kind
    /// without its body is `nil` (an invalid response). Only the shape is checked; WaaS enforces
    /// the rules.
    var sdkValue: SmartSessionGrant? {
        switch kind {
        case .nativeTransfer:
            guard let nativeTransfer, isCanonicalUnsignedDecimal(nativeTransfer.limit) else {
                return nil
            }
            return .nativeTransfer(to: nativeTransfer.to, limit: nativeTransfer.limit)
        case .erc20transfer:
            guard let erc20transfer,
                  isEthereumAddressValue(erc20transfer.token),
                  erc20transfer.to.map(isEthereumAddressValue) ?? true,
                  isCanonicalUnsignedDecimal(erc20transfer.limit) else {
                return nil
            }
            return .erc20Transfer(
                token: erc20transfer.token,
                to: erc20transfer.to,
                limit: erc20transfer.limit,
                cumulative: erc20transfer.cumulative
            )
        case .contractCall:
            guard let contractCall else {
                return nil
            }
            return .contractCall(
                to: contractCall.to,
                signature: contractCall.signature,
                params: contractCall.params?.map {
                    ContractCallParamConstraint(
                        name: $0.name,
                        type: $0.type,
                        operation: SmartSessionRuleOperation(wireValue: $0.operation.wireValue),
                        value: $0.value,
                        cumulative: $0.cumulative
                    )
                }
            )
        case .typedDataSign:
            guard let typedDataSign,
                  let chainId = UInt64(typedDataSign.domain.chainId),
                  String(chainId) == typedDataSign.domain.chainId else {
                return nil
            }
            let domain = typedDataSign.domain
            return .typedDataSign(
                TypedDataSignGrant(
                    domain: TypedDataDomainPin(
                        name: domain.name,
                        version: domain.version,
                        chainId: chainId,
                        verifyingContract: domain.verifyingContract,
                        salt: domain.salt
                    ),
                    types: typedDataSign.types.sdkValue,
                    primaryType: typedDataSign.primaryType,
                    fields: typedDataSign.fields?.map {
                        TypedDataFieldConstraint(
                            path: $0.path,
                            operation: SmartSessionRuleOperation(wireValue: $0.operation.wireValue),
                            value: $0.value,
                            cumulative: $0.cumulative
                        )
                    },
                    maxUses: typedDataSign.maxUses,
                    window: typedDataSign.window.map {
                        SmartSessionUsageWindow(start: $0.start, duration: $0.duration, maxUses: $0.maxUses)
                    }
                )
            )
        case .unknown(let value):
            return .unknown(kind: value)
        }
    }
}

extension WaasGenerated.CredentialInfo {
    var walletCredential: WalletCredential {
        WalletCredential(
            credentialId: credentialId,
            expiresAt: expiresAt,
            isCaller: isCaller,
            identity: identity?.sdkValue
        )
    }

    var sdkValue: AccessGrant? {
        let credential = walletCredential
        switch type {
        case .direct:
            return .direct(credential)
        case .remote:
            guard let sessionId, !sessionId.isEmpty,
                  let metadata,
                  let entries = grants?.entries,
                  entries.allSatisfy({ $0.sdkValue != nil }) else {
                return nil
            }
            return .remote(
                RemoteAccessGrant(
                    credential: credential,
                    sessionId: sessionId,
                    metadata: metadata.sdkValue,
                    grants: entries.compactMap { $0.sdkValue }
                )
            )
        case .unknown:
            return nil
        }
    }
}

extension WaasGenerated.SessionInfo {
    var sdkValue: RemoteAccessSession? {
        guard let chainId = Int(chainId), chainId > 0, String(chainId) == self.chainId,
              !sessionId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !walletId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !expiresAt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              isEthereumAddressValue(signerAddress),
              grants.entries.allSatisfy({ $0.sdkValue != nil }) else {
            return nil
        }
        return RemoteAccessSession(
            sessionId: sessionId,
            walletId: walletId,
            signerAddress: signerAddress,
            grants: grants.entries.compactMap { $0.sdkValue },
            chainId: chainId,
            expiresAt: expiresAt
        )
    }
}

private func isCanonicalUnsignedDecimal(_ value: String) -> Bool {
    !value.isEmpty
        && value.utf8.allSatisfy { $0 >= 48 && $0 <= 57 }
        && (value == "0" || !value.hasPrefix("0"))
}

func isEthereumAddressValue(_ value: String) -> Bool {
    value.count == 42
        && value.hasPrefix("0x")
        && value.dropFirst(2).allSatisfy { $0.isASCII && $0.isHexDigit }
}

extension TransactionStatusResponse {
    init(waasValue: WaasGenerated.TransactionStatusResponse) {
        self.init(
            status: waasValue.status.sdkValue,
            txnHash: waasValue.txnHash
        )
    }
}

extension WaasGenerated.TransactionStatusResponse {
    var sdkValue: TransactionStatusResponse {
        TransactionStatusResponse(waasValue: self)
    }
}
