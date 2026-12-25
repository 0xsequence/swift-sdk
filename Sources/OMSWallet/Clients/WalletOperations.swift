import Foundation

@available(macOS 12.0, iOS 15.0, *)
extension WalletClient {
    /// Signs an arbitrary message using the wallet's session key.
    ///
    /// - Parameters:
    ///   - network: The `Network` for the signing context (e.g. `.mainnet`, `.polygon`).
    ///   - message: The plaintext message to sign.
    /// - Returns: A hex-encoded signature string.
    /// - Throws: `OMSWalletError` with `validationError` for a message that starts with
    ///   `OMS Wallet reserved message:`, as text or hex encoded; nothing is signed.
    public func signMessage(network: Network, message: String) async throws -> String {
        guard !isReservedMessage(message) else {
            throw OMSWalletError(
                code: .validationError,
                message: "Messages that start with \"\(reservedMessagePrefix)\" are reserved",
                operation: .walletSignMessage
            )
        }
        return try await sign(.walletSignMessage, walletType: .ethereum, network: network.waasChainId, message: message)
    }

    public func signSolanaMessage(message: String) async throws -> String {
        try await sign(.walletSignSolanaMessage, walletType: .solana, network: "", message: message)
    }

    /// Signs EIP-712 typed data.
    ///
    /// - Parameter typedData: The typed data as a JSON value, or as a `.string` holding its JSON
    ///   text, which is sent as it is. A `.number` of 2^53 or more may have been rounded, so it is
    ///   rejected with `validationError`: pass such an integer as a decimal `.string`, `.integer`
    ///   or `.unsignedInteger`. The other typed data signing and verification methods take the same.
    public func signTypedData(network: Network, typedData: JSONValue) async throws -> String {
        try await sign(
            .walletSignTypedData, walletType: .ethereum, network: network.waasChainId, typedData: typedData
        )
    }

    public func isValidMessageSignature(
        network: Network,
        walletAddress: String? = nil,
        message: String,
        signature: String
    ) async throws -> Bool {
        try await verify(
            .walletIsValidMessageSignature, walletType: .ethereum, network: network.waasChainId,
            walletAddress: walletAddress, message: message, signature: signature
        )
    }

    public func isValidSolanaMessageSignature(
        walletAddress: String? = nil,
        message: String,
        signature: String
    ) async throws -> Bool {
        try await verify(
            .walletIsValidSolanaMessageSignature, walletType: .solana,
            walletAddress: walletAddress, message: message, signature: signature
        )
    }

    public func isValidTypedDataSignature(
        network: Network,
        walletAddress: String? = nil,
        typedData: JSONValue,
        signature: String
    ) async throws -> Bool {
        try await verify(
            .walletIsValidTypedDataSignature, walletType: .ethereum, network: network.waasChainId,
            walletAddress: walletAddress, typedData: typedData, signature: signature
        )
    }

    public func signTronMessage(message: String) async throws -> String {
        try await sign(.walletSignTronMessage, walletType: .tron, network: "", message: message)
    }

    public func signTronTypedData(typedData: JSONValue) async throws -> String {
        try await sign(.walletSignTronTypedData, walletType: .tron, network: "", typedData: typedData)
    }

    public func getIdToken(ttlSeconds: UInt32? = nil, customClaims: [String: JSONValue]? = nil) async throws -> String {
        try await runSessionOperation(.walletGetIdToken) {
            let walletId = try await requireActiveWalletId()
            try requireActiveCredential()
            let params = GetIDTokenRequest(
                walletId: walletId,
                ttlSeconds: ttlSeconds,
                customClaims: customClaims?.waasValues
            )

            let response = try await signedClient.getIdToken(params)
            return response.idToken
        }
    }

    public func isValidTronMessageSignature(
        walletAddress: String? = nil,
        message: String,
        signature: String
    ) async throws -> Bool {
        try await verify(
            .walletIsValidTronMessageSignature, walletType: .tron,
            walletAddress: walletAddress, message: message, signature: signature
        )
    }

    public func isValidTronTypedDataSignature(
        walletAddress: String? = nil,
        typedData: JSONValue,
        signature: String
    ) async throws -> Bool {
        try await verify(
            .walletIsValidTronTypedDataSignature, walletType: .tron,
            walletAddress: walletAddress, typedData: typedData, signature: signature
        )
    }

    /// Sends native token from the active Ethereum wallet. While the status is pending, follow up
    /// with `getTransactionStatus(txnId:)`.
    ///
    /// - Parameter onPrepared: Awaited with the `txnId` once the wallet service has prepared the
    ///   transaction and before anything is submitted, so the app can store it. If it throws,
    ///   nothing is sent.
    /// - Returns: The `txnId`, status and, once known, hash. A transaction that failed on chain is
    ///   returned with status `.failed`, not thrown.
    /// - Throws: `OMSWalletError` with `sessionMissing`, `validationError`, `feeOptionNotSelected`,
    ///   `requestFailed` or `httpError` (nothing sent), `transactionExecutionUnconfirmed` (may have
    ///   been sent: check `txnId`, do not send again) or `transactionStatusLookupFailed` (sent).
    public func sendTransaction(
        network: Network,
        to: String,
        value: String,
        selectFeeOption: FeeOptionSelector? = nil,
        mode: TransactionMode = .relayer,
        waitForStatus: Bool = true,
        statusPolling: TransactionStatusPollingOptions = TransactionStatusPollingOptions(),
        onPrepared: (@Sendable (_ txnId: String) async throws -> Void)? = nil
    ) async throws -> SendTransactionResponse {
        try await sendTransaction(
            network: network,
            request: SendTransactionRequest(to: to, value: value, mode: mode),
            selectFeeOption: selectFeeOption,
            waitForStatus: waitForStatus,
            statusPolling: statusPolling,
            onPrepared: onPrepared
        )
    }

    /// Sends a transaction with calldata from the active Ethereum wallet. While the status is
    /// pending, follow up with `getTransactionStatus(txnId:)`.
    ///
    /// - Parameter onPrepared: Awaited with the `txnId` once the wallet service has prepared the
    ///   transaction and before anything is submitted, so the app can store it. If it throws,
    ///   nothing is sent.
    /// - Returns: The `txnId`, status and, once known, hash. A transaction that failed on chain is
    ///   returned with status `.failed`, not thrown.
    /// - Throws: `OMSWalletError` with `sessionMissing`, `validationError`, `feeOptionNotSelected`,
    ///   `requestFailed` or `httpError` (nothing sent), `transactionExecutionUnconfirmed` (may have
    ///   been sent: check `txnId`, do not send again) or `transactionStatusLookupFailed` (sent).
    public func sendTransaction(
        network: Network,
        request: SendTransactionRequest,
        selectFeeOption: FeeOptionSelector? = nil,
        waitForStatus: Bool = true,
        statusPolling: TransactionStatusPollingOptions = TransactionStatusPollingOptions(),
        onPrepared: (@Sendable (_ txnId: String) async throws -> Void)? = nil
    ) async throws -> SendTransactionResponse {
        try await runSessionOperation(.walletSendTransaction) {
            try requireAddressChecksum(request.to, field: "to")
            let wallet = try await signingWallet(.ethereum)
            // Empty data is no data.
            let data = request.data?.isEmpty == true ? nil : request.data
            if data != nil, data != "0x" {
                try requireNotCallingItself(request.to, wallet: wallet)
            }
            let prepared = try await signedClient.prepareEthereumTransaction(
                PrepareEthereumTransactionRequest(
                    network: network.waasChainId,
                    walletId: wallet.walletId,
                    to: request.to,
                    value: request.value,
                    data: data,
                    mode: request.mode.waasValue
                )
            )
            return try await execute(
                feeBalanceNetwork: .ethereum(network),
                prepareResponse: prepared,
                feeOptionSelector: selectFeeOption,
                waitForStatus: waitForStatus,
                statusPolling: statusPolling,
                wallet: wallet,
                onPrepared: onPrepared
            )
        }
    }

    /// Sends SOL or an SPL token from the active Solana wallet. While the status is pending, follow
    /// up with `getTransactionStatus(txnId:)`.
    ///
    /// - Parameter onPrepared: Awaited with the `txnId` once the wallet service has prepared the
    ///   transaction and before anything is submitted, so the app can store it. If it throws,
    ///   nothing is sent.
    /// - Returns: The `txnId`, status and, once known, hash. A transaction that failed on chain is
    ///   returned with status `.failed`, not thrown.
    /// - Throws: `OMSWalletError` with `sessionMissing`, `validationError`, `feeOptionNotSelected`,
    ///   `requestFailed` or `httpError` (nothing sent), `transactionExecutionUnconfirmed` (may have
    ///   been sent: check `txnId`, do not send again) or `transactionStatusLookupFailed` (sent).
    public func sendSolanaTransfer(
        network: SolanaNetwork,
        asset: String,
        to: String,
        amount: String,
        selectFeeOption: FeeOptionSelector? = nil,
        mode: TransactionMode = .relayer,
        waitForStatus: Bool = true,
        statusPolling: TransactionStatusPollingOptions = TransactionStatusPollingOptions(),
        onPrepared: (@Sendable (_ txnId: String) async throws -> Void)? = nil
    ) async throws -> SendTransactionResponse {
        try await runSessionOperation(.walletSendSolanaTransfer) {
            let wallet = try await signingWallet(.solana)
            try requireNotCallingItself(asset, wallet: wallet)
            let prepared = try await signedClient.prepareSolanaTransfer(
                PrepareSolanaTransferRequest(
                    network: network.rawValue,
                    walletId: wallet.walletId,
                    asset: asset,
                    recipient: SolanaRecipient(address: to),
                    amount: amount,
                    mode: mode.waasValue
                )
            )
            return try await execute(
                feeBalanceNetwork: .solana(network),
                prepareResponse: prepared,
                feeOptionSelector: selectFeeOption,
                waitForStatus: waitForStatus,
                statusPolling: statusPolling,
                wallet: wallet,
                onPrepared: onPrepared
            )
        }
    }

    /// Sends TRX or calls a Tron contract with raw `data`.
    ///
    /// - Parameter maxBurn: The most TRX, in sun (decimal), the transaction may burn for energy
    ///   and bandwidth. The wallet service quotes within it or refuses; nothing is sent when the
    ///   quote does not confirm the cap.
    /// - Parameter onPrepared: Awaited with the `txnId` once the wallet service has prepared the
    ///   transaction and before anything is submitted, so the app can store it. If it throws,
    ///   nothing is sent.
    /// - Returns: The `txnId`, status and, once known, hash. A transaction that failed on chain is
    ///   returned with status `.failed`, not thrown.
    /// - Throws: `OMSWalletError` with `sessionMissing`, `validationError`, `feeOptionNotSelected`,
    ///   `requestFailed` or `httpError` (nothing sent), `transactionExecutionUnconfirmed` (may have
    ///   been sent: check `txnId`, do not send again) or `transactionStatusLookupFailed` (sent).
    public func sendTronTransaction(
        network: TronNetwork,
        to: String,
        value: String = "0",
        data: String? = nil,
        maxBurn: String? = nil,
        selectFeeOption: FeeOptionSelector? = nil,
        waitForStatus: Bool = true,
        statusPolling: TransactionStatusPollingOptions = TransactionStatusPollingOptions(),
        onPrepared: (@Sendable (_ txnId: String) async throws -> Void)? = nil
    ) async throws -> SendTransactionResponse {
        try await runSessionOperation(.walletSendTronTransaction) {
            let wallet = try await signingWallet(.tron)
            // Without `data`, or with empty data, the field is omitted (a TRX transfer). Any other
            // value, even "0x", makes this a contract call.
            let data = data?.isEmpty == true ? nil : data
            if data != nil {
                try requireNotCallingItself(to, wallet: wallet)
            }
            let prepared = try await signedClient.prepareTronTransaction(
                PrepareTronTransactionRequest(
                    network: network.rawValue,
                    walletId: wallet.walletId,
                    to: to,
                    value: value,
                    data: data,
                    mode: TransactionMode.native.waasValue,
                    maxBurn: try tronMaxBurnRequest(maxBurn)
                )
            )
            try requireTronMaxBurnFits(prepared, maxBurn: maxBurn)
            return try await execute(
                feeBalanceNetwork: .tron(network),
                prepareResponse: prepared,
                feeOptionSelector: selectFeeOption,
                waitForStatus: waitForStatus,
                statusPolling: statusPolling,
                wallet: wallet,
                onPrepared: onPrepared
            )
        }
    }

    /// Calls a Tron contract method. `maxBurn` caps the TRX burned, as for `sendTronTransaction`.
    ///
    /// - Parameter onPrepared: Awaited with the `txnId` once the wallet service has prepared the
    ///   transaction and before anything is submitted, so the app can store it. If it throws,
    ///   nothing is sent.
    /// - Returns: The `txnId`, status and, once known, hash. A transaction that failed on chain is
    ///   returned with status `.failed`, not thrown.
    /// - Throws: `OMSWalletError` with `sessionMissing`, `validationError`, `feeOptionNotSelected`,
    ///   `requestFailed` or `httpError` (nothing sent), `transactionExecutionUnconfirmed` (may have
    ///   been sent: check `txnId`, do not send again) or `transactionStatusLookupFailed` (sent).
    public func callTronContract(
        network: TronNetwork,
        contractAddress: String,
        method: String,
        args: [AbiArg]? = nil,
        maxBurn: String? = nil,
        selectFeeOption: FeeOptionSelector? = nil,
        waitForStatus: Bool = true,
        statusPolling: TransactionStatusPollingOptions = TransactionStatusPollingOptions(),
        onPrepared: (@Sendable (_ txnId: String) async throws -> Void)? = nil
    ) async throws -> SendTransactionResponse {
        try await runSessionOperation(.walletCallTronContract) {
            let wallet = try await signingWallet(.tron)
            try requireContractMethodName(method)
            try requireNotCallingItself(contractAddress, wallet: wallet)
            let prepared = try await signedClient.prepareTronContractCall(
                PrepareTronContractCallRequest(
                    network: network.rawValue,
                    walletId: wallet.walletId,
                    contract: contractAddress,
                    method: method,
                    args: args?.map { $0.waasValue },
                    mode: TransactionMode.native.waasValue,
                    maxBurn: try tronMaxBurnRequest(maxBurn)
                )
            )
            try requireTronMaxBurnFits(prepared, maxBurn: maxBurn)
            return try await execute(
                feeBalanceNetwork: .tron(network),
                prepareResponse: prepared,
                feeOptionSelector: selectFeeOption,
                waitForStatus: waitForStatus,
                statusPolling: statusPolling,
                wallet: wallet,
                onPrepared: onPrepared
            )
        }
    }

    /// Calls a contract method from the active Ethereum wallet. While the status is pending, follow
    /// up with `getTransactionStatus(txnId:)`.
    ///
    /// - Parameter onPrepared: Awaited with the `txnId` once the wallet service has prepared the
    ///   transaction and before anything is submitted, so the app can store it. If it throws,
    ///   nothing is sent.
    /// - Returns: The `txnId`, status and, once known, hash. A transaction that failed on chain is
    ///   returned with status `.failed`, not thrown.
    /// - Throws: `OMSWalletError` with `sessionMissing`, `validationError`, `feeOptionNotSelected`,
    ///   `requestFailed` or `httpError` (nothing sent), `transactionExecutionUnconfirmed` (may have
    ///   been sent: check `txnId`, do not send again) or `transactionStatusLookupFailed` (sent).
    public func callContract(
        network: Network,
        contractAddress: String,
        method: String,
        args: [AbiArg]? = nil,
        selectFeeOption: FeeOptionSelector? = nil,
        mode: TransactionMode = .relayer,
        waitForStatus: Bool = true,
        statusPolling: TransactionStatusPollingOptions = TransactionStatusPollingOptions(),
        onPrepared: (@Sendable (_ txnId: String) async throws -> Void)? = nil
    ) async throws -> SendTransactionResponse {
        try await runSessionOperation(.walletCallContract) {
            try requireAddressChecksum(contractAddress, field: "contractAddress")
            for (index, arg) in (args ?? []).enumerated() {
                try requireAddressChecksums(type: arg.type, value: arg.value, field: "args[\(index)]")
            }
            let wallet = try await signingWallet(.ethereum)
            try requireContractMethodName(method)
            try requireNotCallingItself(contractAddress, wallet: wallet)
            let prepareResponse = try await signedClient.prepareEthereumContractCall(
                PrepareEthereumContractCallRequest(
                    network: network.waasChainId,
                    walletId: wallet.walletId,
                    contract: contractAddress,
                    method: method,
                    args: args?.map { $0.waasValue },
                    mode: mode.waasValue
                )
            )

            return try await self.execute(
                feeBalanceNetwork: .ethereum(network),
                prepareResponse: prepareResponse,
                feeOptionSelector: selectFeeOption,
                waitForStatus: waitForStatus,
                statusPolling: statusPolling,
                wallet: wallet,
                onPrepared: onPrepared
            )
        }
    }

    /// Returns the current execution status for a prepared or submitted transaction.
    ///
    /// - Parameter txnId: The transaction ID returned by the wallet API prepare/execute flow.
    /// - Returns: The current transaction status and transaction hash when available.
    public func getTransactionStatus(txnId: String) async throws -> TransactionStatusResponse {
        try await runSessionOperation(.walletGetTransactionStatus) {
            _ = try await requireActiveWalletId()
            try requireActiveCredential()
            return try await signedClient.transactionStatus(
                TransactionStatusRequest(txnId: txnId)
            ).sdkValue
        }
    }

    /// WaaS codes with which an Execute is refused before anything is submitted, on every network:
    /// the credential middleware's refusals (7201, 7202, 7203, 7205, 7206, 7207), and InvalidRequest
    /// (7200), TransactionNotFound (7308), InvalidFeeOption (7310), GuardRejected (7315) and
    /// GuardUnavailable (7316), which WaaS raises only before it claims the transaction as pending.
    /// After the claim WaaS answers only TransactionBroadcastFailed (7311) or, for EVM,
    /// TransactionSimulationFailed (7314). TransactionExpired (7309) is left out: WaaS also returns
    /// it for a transaction an earlier Execute already claimed.
    static let executeRefusedBeforeSubmissionCodes: Set<Int> = [
        7200, 7201, 7202, 7203, 7205, 7206, 7207, 7308, 7310, 7315, 7316
    ]
    /// Waits before each resend of an unconfirmed Execute; all fit well inside WaaS's 30-minute
    /// re-send window.
    static let executeResendBackoffSeconds: [TimeInterval] = [1, 2, 4]

    /// The session and wallet a signing or sending call started with.
    private struct WalletScope: Sendable {
        let session: SessionState
        let walletId: String
        let address: String
    }

    /// The active wallet of `type`, with a signer that holds the session's key.
    private func signingWallet(_ type: WalletType) async throws -> WalletScope {
        let wallet = try await requireActiveWalletType(type)
        let scope = WalletScope(
            session: withSessionLock { current },
            walletId: wallet.id.trimmingCharacters(in: .whitespacesAndNewlines),
            address: wallet.address
        )
        try requireActiveCredential()
        return scope
    }

    /// A wallet's calls to itself can change who controls it, so they are refused.
    private func requireNotCallingItself(_ contract: String, wallet: WalletScope) throws {
        // WaaS accepts an Ethereum address with or without "0x", in any case.
        func comparable(_ address: String) -> Substring {
            let address = address.lowercased()
            return address.hasPrefix("0x") ? address.dropFirst(2) : address[...]
        }
        guard comparable(contract) != comparable(wallet.address) else {
            throw OMSWalletError(
                code: .validationError,
                message: "The active wallet cannot call itself; nothing was sent"
            )
        }
    }

    private func sign(
        _ operation: OMSWalletOperation,
        walletType: WalletType,
        network: String,
        message: String
    ) async throws -> String {
        try await runSessionOperation(operation) {
            let wallet = try await signingWallet(walletType)
            return try await signedClient.signMessage(
                SignMessageRequest(network: network, walletId: wallet.walletId, message: message)
            ).signature
        }
    }

    private func sign(
        _ operation: OMSWalletOperation,
        walletType: WalletType,
        network: String,
        typedData: JSONValue
    ) async throws -> String {
        try await runSessionOperation(operation) {
            let wallet = try await signingWallet(walletType)
            return try await signedClient.signTypedData(
                SignTypedDataRequest(network: network, walletId: wallet.walletId, typedData: try typedData.waasTypedData())
            ).signature
        }
    }

    private func verify(
        _ operation: OMSWalletOperation,
        walletType: WalletType,
        network: String? = nil,
        walletAddress: String?,
        message: String,
        signature: String
    ) async throws -> Bool {
        try await runOMSWalletOperation(operation) {
            let walletAddress = try await verificationWalletAddress(walletAddress, walletType: walletType)
            return try await publicClient.isValidMessageSignature(
                IsValidMessageSignatureRequest(
                    network: network,
                    networkFamily: walletType.networkFamily,
                    walletAddress: walletAddress,
                    message: message,
                    signature: signature
                )
            ).isValid
        }
    }

    private func verify(
        _ operation: OMSWalletOperation,
        walletType: WalletType,
        network: String? = nil,
        walletAddress: String?,
        typedData: JSONValue,
        signature: String
    ) async throws -> Bool {
        try await runOMSWalletOperation(operation) {
            let walletAddress = try await verificationWalletAddress(walletAddress, walletType: walletType)
            return try await publicClient.isValidTypedDataSignature(
                IsValidTypedDataSignatureRequest(
                    network: network,
                    networkFamily: walletType.networkFamily,
                    walletAddress: walletAddress,
                    typedData: try typedData.waasTypedData(),
                    signature: signature
                )
            ).isValid
        }
    }

    private func isCurrent(_ scope: WalletScope) -> Bool {
        withSessionLock { current === scope.session }
            && walletId.trimmingCharacters(in: .whitespacesAndNewlines) == scope.walletId
    }

    private func requireCurrent(_ scope: WalletScope) throws {
        guard isCurrent(scope) else {
            throw OMSWalletError(code: .sessionMissing, message: "Active wallet session changed")
        }
    }

    /// Sends `Execute` and resends it, with the same `txnId`, while its outcome is unknown: no WaaS
    /// answer (transport failure or timeout), TransactionBroadcastFailed (7311), or a 5xx. WaaS never
    /// executes one `txnId` twice. A first answer that refuses the transaction before submission, or
    /// TransactionSimulationFailed (7314), is thrown as it is; any other end is
    /// `transactionExecutionUnconfirmed` with the `txnId`. Nothing is sent, and no resend is made,
    /// once the session or the active wallet of `scope` changed.
    private func executeWithResends(_ request: ExecuteRequest, scope: WalletScope) async throws -> ExecuteResponse {
        try requireCurrent(scope)
        var lastUnconfirmed: (any Error)?
        for attempt in 0...Self.executeResendBackoffSeconds.count {
            if attempt > 0 {
                await executeResendDelay(Self.executeResendBackoffSeconds[attempt - 1])
                guard !Task.isCancelled, isCurrent(scope) else {
                    break
                }
            }
            // The first send is checked again once it has its turn behind other signed requests.
            let sendRecord = RequestSendRecord { [weak self] in
                attempt > 0 || self?.isCurrent(scope) == true
            }
            do {
                return try await RequestSendRecord.$current.withValue(sendRecord) {
                    try await signedClient.execute(request)
                }
            } catch let error as CancellationError {
                if attempt == 0 {
                    throw error
                }
                break
            } catch {
                let webRPCError = error as? WebRPCError
                // Codes of 0 and up come from WaaS; negative ones are the client's own failures.
                let waasCode = webRPCError.flatMap { $0.code >= 0 ? $0.code : nil }
                if attempt == 0 {
                    // It failed before it was sent (signing failed, or its deadline passed while it
                    // waited for its turn), so WaaS never saw it.
                    if sendRecord.failedBeforeSending {
                        try requireCurrent(scope)
                        throw error
                    }
                    // Nothing was submitted; on 7314 WaaS closed the transaction as failed.
                    if let waasCode,
                       waasCode == WebRPCErrorKind.transactionSimulationFailed.code
                        || Self.executeRefusedBeforeSubmissionCodes.contains(waasCode) {
                        throw error
                    }
                }
                lastUnconfirmed = error
                // Any other WaaS answer is final for this txnId, and after an earlier send it settles
                // only this request, since that send may still land.
                if let waasCode, waasCode != WebRPCErrorKind.transactionBroadcastFailed.code,
                   (webRPCError?.status ?? 0) < 500 {
                    break
                }
            }
        }
        let sdkError = toOMSWalletError(
            lastUnconfirmed ?? CancellationError(),
            operation: .walletExecute
        )
        throw OMSWalletError(
            code: .transactionExecutionUnconfirmed,
            message: "Transaction execution failed before status could be confirmed",
            operation: .walletExecute,
            status: sdkError.status,
            txnId: request.txnId,
            retryable: false,
            upstreamError: sdkError.upstreamError,
            underlyingError: sdkError
        )
    }

    private func execute(
        feeBalanceNetwork: FeeBalanceNetwork,
        prepareResponse: PrepareResponse,
        feeOptionSelector: FeeOptionSelector?,
        waitForStatus: Bool,
        statusPolling: TransactionStatusPollingOptions,
        wallet: WalletScope,
        onPrepared: (@Sendable (String) async throws -> Void)?
    ) async throws -> SendTransactionResponse {
        if waitForStatus {
            try validateTransactionStatusPollingOptions(statusPolling)
        }
        // Nothing is submitted yet: an error here stops the transaction.
        if let onPrepared {
            try await runAppCallback { try await onPrepared(prepareResponse.txnId) }
        }
        let feeOptionSelection = try await selectFeeOption(
            feeBalanceNetwork: feeBalanceNetwork,
            prepareResponse: prepareResponse,
            feeOptionSelector: feeOptionSelector,
            walletAddress: wallet.address
        )

        let executeRequest = ExecuteRequest(
            txnId: prepareResponse.txnId,
            feeOption: feeOptionSelection?.waasValue
        )

        let executeResponse = try await executeWithResends(executeRequest, scope: wallet)
        if !waitForStatus {
            return SendTransactionResponse(
                txnId: prepareResponse.txnId,
                status: executeResponse.status.sdkValue,
                statusResolution: .notRequested
            )
        }

        let statusResult = try await waitForTransactionStatus(
            txnId: prepareResponse.txnId,
            fallbackStatus: executeResponse.status.sdkValue,
            options: statusPolling
        )
        let response = SendTransactionResponse(
            txnId: prepareResponse.txnId,
            status: statusResult.response.status,
            txnHash: statusResult.response.txnHash,
            statusResolution: statusResult.resolution
        )

        if response.statusResolution == .timedOut {
            return response
        }

        if isSubmittedTransactionResult(response) {
            return response
        }

        if response.status == .pending || response.status == .failed {
            return response
        }

        throw OMSWalletError(
            code: .requestFailed,
            message: "Transaction failed with status: \(response.status).",
            retryable: false
        )
    }

    private func selectFeeOption(
        feeBalanceNetwork: FeeBalanceNetwork,
        prepareResponse: PrepareResponse,
        feeOptionSelector: FeeOptionSelector?,
        walletAddress: String
    ) async throws -> FeeOptionSelection? {
        let feeOptions = prepareResponse.feeOptions.map { $0.sdkValue }
        guard !prepareResponse.sponsored else {
            if let feeOptionSelector {
                _ = try await runAppCallback { try await feeOptionSelector([FeeOptionWithBalance]()) }
            }
            return nil
        }

        guard !feeOptions.isEmpty else {
            throw OMSWalletError(code: .validationError, message: "No fee options are available for this transaction.")
        }

        guard let feeOptionSelector else {
            return FeeOptionSelection(feeOption: feeOptions[0], index: 0)
        }

        let options = await feeOptionsWithBalances(
            feeOptions,
            network: feeBalanceNetwork,
            walletAddress: walletAddress
        )
        let feeOptionSelection = try await runAppCallback { try await feeOptionSelector(options) }

        guard let feeOptionSelection else {
            throw OMSWalletError(
                code: .feeOptionNotSelected,
                message: feeOptionSelector.isFirstAvailable
                    ? "No offered fee option is covered by the balance found for this wallet. Nothing was sent. If the wallet has funds, try again."
                    : "No fee option was selected. Nothing was sent.",
                retryable: false
            )
        }

        return feeOptionSelection
    }

    /// Pairs each fee option with what the indexer finds of its token; a failed lookup finds nothing.
    private func feeOptionsWithBalances(
        _ feeOptions: [FeeOption],
        network: FeeBalanceNetwork,
        walletAddress: String
    ) async -> [FeeOptionWithBalance] {
        let find: (FeeOption) -> FeeBalance
        switch network {
        case .ethereum(let network):
            find = await ethereumFeeBalances(network: network, walletAddress: walletAddress, feeOptions: feeOptions)
        case .solana(let network):
            find = await solanaFeeBalances(network: network, walletAddress: walletAddress, feeOptions: feeOptions)
        case .tron(let network):
            find = await tronFeeBalances(network: network, walletAddress: walletAddress, feeOptions: feeOptions)
        }
        return feeOptions.enumerated().map { index, feeOption in
            let found = find(feeOption)
            return FeeOptionWithBalance(
                feeOption: feeOption,
                selection: FeeOptionSelection(feeOption: feeOption, index: UInt32(index)),
                balance: found.balance,
                available: formatTokenAmount(found.raw, decimals: found.decimals),
                availableRaw: found.raw,
                decimals: found.decimals
            )
        }
    }

    private func ethereumFeeBalances(
        network: Network,
        walletAddress: String,
        feeOptions: [FeeOption]
    ) async -> (FeeOption) -> FeeBalance {
        let balances = try? await indexerClient.getBalances(
            GetBalancesParams(
                walletAddress: walletAddress,
                networks: [network],
                contractAddresses: uniqued(feeOptions.compactMap { normalizedAddress($0.token.contractAddress) }),
                includeMetadata: false
            )
        )
        return { feeOption in
            let balance: TokenBalance?
            if feeOption.token.isNativeToken {
                balance = balances?.nativeBalances.first { $0.chainId == Int64(network.id) }.map(TokenBalance.native)
            } else {
                balance = normalizedAddress(feeOption.token.contractAddress).flatMap { address in
                    balances?.balances.first { normalizedAddress($0.contractAddress) == address }
                }.map(TokenBalance.contract)
            }
            return FeeBalance(balance: balance, raw: balance?.balance, decimals: feeOption.token.balanceDecimals)
        }
    }

    private func solanaFeeBalances(
        network: SolanaNetwork,
        walletAddress: String,
        feeOptions: [FeeOption]
    ) async -> (FeeOption) -> FeeBalance {
        let balances = try? await indexerClient.getSolanaBalances(
            GetSolanaBalancesParams(
                walletAddress: walletAddress,
                networks: [network],
                includeMetadata: false,
                omitNativeBalances: !feeOptions.contains { $0.token.isNativeToken },
                mintAddresses: gatewayFeeTokenAddresses(feeOptions)
            )
        )
        var native: GatewayFeeBalance?
        var byAddress: [String: GatewayFeeBalance] = [:]
        for balance in balances?.balances ?? [] where balance.network == network {
            switch balance {
            case .native:
                native = native ?? GatewayFeeBalance(balance: balance.balance, decimals: balance.decimals)
            case .fungibleToken(let value):
                byAddress[value.mintAddress] = GatewayFeeBalance(balance: balance.balance, decimals: balance.decimals)
            }
        }
        return gatewayFeeBalanceLookup(native: native, byAddress: byAddress)
    }

    private func tronFeeBalances(
        network: TronNetwork,
        walletAddress: String,
        feeOptions: [FeeOption]
    ) async -> (FeeOption) -> FeeBalance {
        let balances = try? await indexerClient.getTronBalances(
            GetTronBalancesParams(
                walletAddress: walletAddress,
                networks: [network],
                includeMetadata: false,
                omitNativeBalances: !feeOptions.contains { $0.token.isNativeToken },
                contractAddresses: gatewayFeeTokenAddresses(feeOptions)
            )
        )
        var native: GatewayFeeBalance?
        var byAddress: [String: GatewayFeeBalance] = [:]
        for balance in balances?.balances ?? [] where balance.network == network {
            switch balance {
            case .native:
                native = native ?? GatewayFeeBalance(balance: balance.balance, decimals: balance.decimals)
            case .fungibleToken(let value):
                byAddress[value.contractAddress] = GatewayFeeBalance(balance: balance.balance, decimals: balance.decimals)
            }
        }
        return gatewayFeeBalanceLookup(native: native, byAddress: byAddress)
    }

    /// Non-native fee token addresses to request from the Solana or Tron indexer gateway.
    private func gatewayFeeTokenAddresses(_ feeOptions: [FeeOption]) -> [String] {
        uniqued(
            feeOptions
                .filter { !$0.token.isNativeToken }
                .compactMap { normalizedBase58Address($0.token.contractAddress) }
        )
    }

    private func gatewayFeeBalanceLookup(
        native: GatewayFeeBalance?,
        byAddress: [String: GatewayFeeBalance]
    ) -> (FeeOption) -> FeeBalance {
        { feeOption in
            let found = feeOption.token.isNativeToken
                ? native
                : normalizedBase58Address(feeOption.token.contractAddress).flatMap { byAddress[$0] }
            return FeeBalance(raw: found?.balance, decimals: found?.decimals ?? feeOption.token.decimals.map(Int.init))
        }
    }

    private func waitForTransactionStatus(
        txnId: String,
        fallbackStatus: TransactionStatus,
        options: TransactionStatusPollingOptions
    ) async throws -> (
        response: TransactionStatusResponse,
        resolution: TransactionStatusResolution
    ) {
        let timeoutMs = options.timeoutMs ?? Self.defaultTransactionStatusPollTimeoutMs
        // A clock that setting the device's time does not move and that runs while the device sleeps.
        let deadlineMs = monotonicTimeMs() + Double(timeoutMs)
        var lastStatus = TransactionStatusResponse(status: fallbackStatus)
        var completedPolls = 0

        while true {
            do {
                lastStatus = try await signedClient.transactionStatus(
                    TransactionStatusRequest(txnId: txnId)
                ).sdkValue
            } catch let error as CancellationError {
                throw error
            } catch {
                let sdkError = toOMSWalletError(error, operation: .walletTransactionStatus)
                throw OMSWalletError(
                    code: .transactionStatusLookupFailed,
                    message: "Transaction was submitted, but status polling failed",
                    operation: .walletTransactionStatus,
                    status: sdkError.status,
                    txnId: txnId,
                    retryable: true,
                    upstreamError: sdkError.upstreamError,
                    underlyingError: sdkError
                )
            }
            completedPolls += 1

            if lastStatus.status == .executed
                || lastStatus.status == .failed
                || hasTransactionHash(lastStatus.txnHash) {
                return (lastStatus, .resolved)
            }

            let pollDelayMs = transactionStatusPollDelayMs(
                completedPolls: completedPolls,
                options: options
            )
            let remainingMs = deadlineMs - monotonicTimeMs()
            if remainingMs <= 0 {
                return (lastStatus, .timedOut)
            }

            let sleepMs = min(Double(pollDelayMs), remainingMs)
            try await Task.sleep(nanoseconds: UInt64(sleepMs * 1_000_000))
        }
    }

    private func transactionStatusPollDelayMs(
        completedPolls: Int,
        options: TransactionStatusPollingOptions
    ) -> UInt64 {
        let fastPollCount = options.fastPollCount ?? Self.defaultFastTransactionStatusPollCount
        if completedPolls < fastPollCount {
            return options.fastIntervalMs ?? Self.defaultFastTransactionStatusPollIntervalMs
        }
        return options.intervalMs ?? Self.defaultTransactionStatusPollIntervalMs
    }

    private func monotonicTimeMs() -> Double {
        Double(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1_000_000
    }

    private func validateTransactionStatusPollingOptions(
        _ options: TransactionStatusPollingOptions
    ) throws {
        if options.intervalMs == 0 {
            throw OMSWalletError(code: .validationError, message: "intervalMs must be greater than zero")
        }
        if options.fastIntervalMs == 0 {
            throw OMSWalletError(code: .validationError, message: "fastIntervalMs must be greater than zero")
        }
        if let fastPollCount = options.fastPollCount, fastPollCount < 0 {
            throw OMSWalletError(code: .validationError, message: "fastPollCount must not be negative")
        }
    }

    private func isSubmittedTransactionResult(_ response: SendTransactionResponse) -> Bool {
        response.status == .executed || hasTransactionHash(response.txnHash)
    }

    private func hasTransactionHash(_ txnHash: String?) -> Bool {
        guard let txnHash = txnHash?.trimmingCharacters(in: .whitespacesAndNewlines) else {
            return false
        }
        return !txnHash.isEmpty
    }

    /// Returns `walletAddress` when given (it must not be blank); otherwise the active wallet's address, which must be of
    /// `walletType`. Verification never sends a wallet ID.
    private func verificationWalletAddress(_ walletAddress: String?, walletType: WalletType) async throws -> String {
        if let walletAddress {
            guard !walletAddress.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                throw OMSWalletError(code: .validationError, message: "walletAddress must not be empty")
            }
            if walletType == .ethereum {
                try requireEvmWalletAddress(walletAddress)
            }
            return walletAddress
        }
        return try await requireActiveWalletType(walletType).address
    }

    /// Checks the session (expiring it if due) before the stored wallet type; the address shape is
    /// not checked.
    @discardableResult
    func requireActiveWalletType(_ type: WalletType) async throws -> Wallet {
        _ = try await requireActiveWalletId()
        guard let activeWallet else {
            throw OMSWalletError.sessionMissing()
        }
        guard activeWallet.type == type else {
            throw OMSWalletError(
                code: .validationError,
                message: "An active \(type.displayName) wallet is required"
            )
        }
        return activeWallet
    }
}

private extension WalletType {
    var networkFamily: WaasGenerated.NetworkFamily {
        switch self {
        case .solana: .solana
        case .tron: .tron
        case .ethereum, .unknown: .evm
        }
    }

    var displayName: String {
        switch self {
        case .ethereum: "Ethereum"
        case .solana: "Solana"
        case .tron: "Tron"
        case .unknown(let value): value
        }
    }
}

// Mirrors the wallet service: it builds the signature from the argument types and accepts only a
// bare function name.
private let reservedMessagePrefix = "OMS Wallet reserved message:"

/// Whether `message`, or the bytes it hex encodes, start with `reservedMessagePrefix`.
private func isReservedMessage(_ message: String) -> Bool {
    let prefix = Array(reservedMessagePrefix.utf8)
    if message.utf8.starts(with: prefix) {
        return true
    }
    let digits = Array(message.utf8.dropFirst(2))
    guard message.hasPrefix("0x"), digits.count.isMultiple(of: 2),
          digits.allSatisfy({ Character(UnicodeScalar($0)).isHexDigit }) else {
        return false
    }
    let hexPrefix = prefix.flatMap { String(format: "%02x", $0).utf8 }
    return String(decoding: digits, as: UTF8.self).lowercased().utf8.starts(with: hexPrefix)
}

private func requireContractMethodName(_ method: String) throws {
    let isBareName = method.utf8.first.map { $0 == 95 || isASCIILetter($0) } == true
        && method.utf8.allSatisfy { $0 == 95 || isASCIILetter($0) || ($0 >= 48 && $0 <= 57) }
    guard isBareName else {
        throw OMSWalletError(
            code: .validationError,
            message: "method must be a function name such as 'transfer', not a signature; got '\(method)'"
        )
    }
}

private func isASCIILetter(_ byte: UInt8) -> Bool {
    (byte >= 65 && byte <= 90) || (byte >= 97 && byte <= 122)
}

private extension FeeToken {
    var isNativeToken: Bool {
        type.caseInsensitiveCompare("native") == .orderedSame
            || ((contractAddress?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
                && (tokenId?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true))
    }

    var balanceDecimals: Int? {
        decimals.map(Int.init) ?? (isNativeToken ? 18 : nil)
    }
}

private enum FeeBalanceNetwork {
    case ethereum(Network)
    case solana(SolanaNetwork)
    case tron(TronNetwork)
}

private func normalizedAddress(_ address: String?) -> String? {
    guard let trimmed = address?.trimmingCharacters(in: .whitespacesAndNewlines),
          !trimmed.isEmpty else {
        return nil
    }
    return trimmed.lowercased()
}

/// What was found of one fee option's token. `balance` is set for Ethereum only.
private struct FeeBalance {
    var balance: TokenBalance?
    let raw: String?
    let decimals: Int?
}

/// A Solana or Tron fee token balance in base units.
private struct GatewayFeeBalance {
    let balance: String
    let decimals: Int
}

/// Removes duplicates, keeping the first occurrence of each value.
private func uniqued(_ values: [String]) -> [String] {
    var seen = Set<String>()
    return values.filter { seen.insert($0).inserted }
}

private func normalizedBase58Address(_ address: String?) -> String? {
    guard let trimmed = address?.trimmingCharacters(in: .whitespacesAndNewlines),
          !trimmed.isEmpty else {
        return nil
    }
    return trimmed
}

/// `value` base units as a decimal amount, or `nil` when it cannot be formatted.
private func formatTokenAmount(_ value: String?, decimals: Int?) -> String? {
    guard let value, let decimals else { return nil }
    return try? formatUnits(value: value, decimals: decimals)
}

/// Validates a `maxBurn` cap: a positive decimal number of sun, without leading zeros.
func tronMaxBurnRequest(_ maxBurn: String?) throws -> String? {
    guard let maxBurn else {
        return nil
    }
    guard isCanonicalUnsignedDecimal(maxBurn), maxBurn != "0" else {
        throw OMSWalletError(code: .validationError, message: "maxBurn must be a positive decimal number of sun")
    }
    return maxBurn
}

/// WaaS applied the cap only if the quote carries `maxBurn`; an enclave without the feature ignores
/// the request field. Nothing has been sent yet, so a quote that does not prove the cap stops here.
func requireTronMaxBurnFits(_ prepared: PrepareResponse, maxBurn: String?) throws {
    guard let maxBurn else {
        return
    }
    guard let quoted = prepared.maxBurn, isCanonicalUnsignedDecimal(quoted) else {
        throw OMSWalletError(code: .invalidResponse, message: "WaaS did not confirm the maxBurn cap; nothing was sent")
    }
    // Both are canonical decimals: the longer is larger, and equal lengths compare as text.
    if quoted.count > maxBurn.count || (quoted.count == maxBurn.count && quoted > maxBurn) {
        throw OMSWalletError(
            code: .invalidResponse,
            message: "WaaS quoted a worst-case burn of \(quoted) sun, above the maxBurn cap of \(maxBurn); nothing was sent"
        )
    }
}
