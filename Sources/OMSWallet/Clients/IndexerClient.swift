import Foundation

private let indexerGatewayWebRPCHeaderValue = "webrpc@v0.31.2;gen-swift@v0.1.2;sequence-indexer@v0.4.0"
private let solanaIndexerGatewayWebRPCHeaderValue = "webrpc@v0.31.2;gen-swift@v0.1.2;solana-indexer-gateway@v1"
private let tronIndexerGatewayWebRPCHeaderValue = "webrpc@v0.31.2;gen-swift@v0.1.2;tron-indexer-gateway@v1"

/// Shared by the Solana and Tron indexer gateways, which take the same balance filter.
private struct GatewayBalancesFilter: Encodable {
    let accountAddresses: [String]
    let omitNativeBalances: Bool?
    let contractWhitelist: [String]?
    let contractBlacklist: [String]?
}

private struct GetSolanaBalancesRequest: Encodable {
    let networks: [SolanaNetwork]
    let filter: GatewayBalancesFilter
    let omitMetadata: Bool
}

private struct GetSolanaBalancesResponse: Decodable {
    let balances: [SolanaBalance]
    let errors: [SolanaNetworkError]
}

private struct GetTronBalancesRequest: Encodable {
    let networks: [TronNetwork]
    let filter: GatewayBalancesFilter
    let omitMetadata: Bool
}

private struct GetTronBalancesResponse: Decodable {
    let balances: [TronBalance]
    let errors: [TronNetworkError]
}

/// One network's part of an IndexerGateway answer. Only a network that failed, with an
/// `errorReason`, may leave out its `results`.
private struct GatewayGroup<Result: Decodable>: Decodable {
    let chainId: Int64
    let results: [Result]
    let errorReason: String?

    private enum CodingKeys: String, CodingKey {
        case chainId
        case results
        case errorReason
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        chainId = try container.decode(Int64.self, forKey: .chainId)
        errorReason = try container.decodeIfPresent(String.self, forKey: .errorReason)
        results = (errorReason ?? "").isEmpty
            ? try container.decode([Result].self, forKey: .results)
            : try container.decodeIfPresent([Result].self, forKey: .results) ?? []
    }
}

/// A native balance row, or the reason the gateway could not read it.
private struct GatewayNativeRow: Decodable {
    let balance: NativeTokenBalance?
    let errorReason: String?

    private enum CodingKeys: String, CodingKey {
        case errorReason
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        errorReason = try container.decodeIfPresent(String.self, forKey: .errorReason)
        balance = (errorReason ?? "").isEmpty ? try NativeTokenBalance(from: decoder) : nil
    }
}

private struct GetTokenBalancesDetailsResponse: Decodable {
    let page: TokenBalancesPage?
    let nativeBalances: [GatewayGroup<GatewayNativeRow>]
    let balances: [GatewayGroup<ContractTokenBalance>]
}

private struct GetTransactionHistoryResponse: Decodable {
    let page: TokenBalancesPage?
    let transactions: [GatewayGroup<Transaction>]
}

@available(macOS 12.0, iOS 15.0, *)
public final class IndexerClient: Sendable {
    private let publishableKey: PublishableKeyHolder
    private let environment: OMSWalletEnvironment
    private let client: HttpClient
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    internal convenience init(
        publishableKey: String,
        environment: OMSWalletEnvironment,
        client: HttpClient = HttpClient()
    ) {
        self.init(publishableKey: PublishableKeyHolder(publishableKey), environment: environment, client: client)
    }

    internal init(
        publishableKey: PublishableKeyHolder,
        environment: OMSWalletEnvironment,
        client: HttpClient = HttpClient()
    ) {
        self.publishableKey = publishableKey
        self.environment = environment
        self.client = client
        self.encoder = JSONEncoder()
        self.decoder = JSONDecoder()
    }

    /// Returns native and token balances of an EVM address. Check `errors` for networks that did
    /// not answer. Throws `OMSWalletError` with `httpError`, `requestFailed` or `invalidResponse`.
    /// An address that is not `0x` and 40 hex digits throws `validationError`.
    public func getBalances(_ params: GetBalancesParams) async throws -> BalancesResult {
        try await runOMSWalletOperation(.indexerGetBalances) {
            try requireEvmWalletAddress(params.walletAddress)
            let chainScope = chainScope(networks: params.networks, networkType: params.networkType)
            let request = GetTokenBalancesDetailsRequest(
                chainIds: chainScope.chainIds,
                networkType: chainScope.networkType,
                filter: TokenBalancesFilter(
                    accountAddresses: [params.walletAddress],
                    contractStatus: params.contractStatus,
                    contractWhitelist: nonEmpty(params.contractAddresses),
                    omitNativeBalances: false,
                    omitPrices: params.omitPrices,
                    tokenIDs: nonEmpty(params.tokenIds)
                ),
                omitMetadata: !params.includeMetadata,
                page: requestPage(params.page)
            )

            let response = try await postJson(
                operation: .indexerGetBalances,
                path: "/GetTokenBalancesDetails",
                request: request,
                responseType: GetTokenBalancesDetailsResponse.self
            )

            return BalancesResult(
                status: response.statusCode,
                page: response.payload.page,
                nativeBalances: flatten(response.payload.nativeBalances).compactMap(\.balance),
                balances: flatten(response.payload.balances),
                errors: networkErrors(
                    failures(response.payload.nativeBalances, rowReason: \.errorReason)
                        + failures(response.payload.balances)
                )
            )
        }
    }

    /// Returns the transaction history of an EVM address. Check `errors` for networks that did not
    /// answer. Throws as `getBalances(_:)` does.
    public func getTransactionHistory(_ params: GetTransactionHistoryParams) async throws -> TransactionHistoryResult {
        try await runOMSWalletOperation(.indexerGetTransactionHistory) {
            try requireEvmWalletAddress(params.walletAddress)
            let chainScope = chainScope(networks: params.networks, networkType: params.networkType)
            let request = GetTransactionHistoryRequest(
                chainIds: chainScope.chainIds,
                networkType: chainScope.networkType,
                filter: TransactionHistoryFilter(
                    accountAddresses: [params.walletAddress],
                    contractAddresses: nonEmpty(params.contractAddresses),
                    transactionHashes: nonEmpty(params.transactionHashes),
                    metaTransactionIDs: nonEmpty(params.metaTransactionIds),
                    fromBlock: params.fromBlock,
                    toBlock: params.toBlock,
                    tokenID: params.tokenId,
                    omitPrices: params.omitPrices
                ),
                includeMetadata: params.includeMetadata,
                metadataOptions: params.metadataOptions,
                page: requestPage(params.page)
            )

            let response = try await postJson(
                operation: .indexerGetTransactionHistory,
                path: "/GetTransactionHistory",
                request: request,
                responseType: GetTransactionHistoryResponse.self
            )

            return TransactionHistoryResult(
                status: response.statusCode,
                page: response.payload.page,
                transactions: flatten(response.payload.transactions),
                errors: networkErrors(failures(response.payload.transactions))
            )
        }
    }

    /// Returns SOL and SPL balances of a Solana address. Throws `OMSWalletError` with `httpError`,
    /// `requestFailed` or `invalidResponse`.
    public func getSolanaBalances(_ params: GetSolanaBalancesParams) async throws -> SolanaBalancesResult {
        try await runOMSWalletOperation(.indexerGetSolanaBalances) {
            let request = GetSolanaBalancesRequest(
                networks: params.networks,
                filter: GatewayBalancesFilter(
                    accountAddresses: [params.walletAddress],
                    omitNativeBalances: params.omitNativeBalances,
                    contractWhitelist: nonEmpty(params.mintAddresses),
                    contractBlacklist: nonEmpty(params.excludedMintAddresses)
                ),
                omitMetadata: !params.includeMetadata
            )
            let response = try await postJson(
                operation: .indexerGetSolanaBalances,
                baseUrl: environment.solanaIndexerGatewayUrl,
                path: "/GetTokenBalancesDetails",
                request: request,
                responseType: GetSolanaBalancesResponse.self,
                webRPCHeaderValue: solanaIndexerGatewayWebRPCHeaderValue
            )
            return SolanaBalancesResult(
                status: response.statusCode,
                balances: response.payload.balances,
                errors: response.payload.errors
            )
        }
    }

    /// Returns TRX and TRC-20 balances of a Tron address. Throws `OMSWalletError` with `httpError`,
    /// `requestFailed` or `invalidResponse`.
    public func getTronBalances(_ params: GetTronBalancesParams) async throws -> TronBalancesResult {
        try await runOMSWalletOperation(.indexerGetTronBalances) {
            let request = GetTronBalancesRequest(
                networks: params.networks,
                filter: GatewayBalancesFilter(
                    accountAddresses: [params.walletAddress],
                    omitNativeBalances: params.omitNativeBalances,
                    contractWhitelist: nonEmpty(params.contractAddresses),
                    contractBlacklist: nonEmpty(params.excludedContractAddresses)
                ),
                omitMetadata: !params.includeMetadata
            )
            let response = try await postJson(
                operation: .indexerGetTronBalances,
                baseUrl: environment.tronIndexerGatewayUrl,
                path: "/GetTokenBalancesDetails",
                request: request,
                responseType: GetTronBalancesResponse.self,
                webRPCHeaderValue: tronIndexerGatewayWebRPCHeaderValue
            )
            return TronBalancesResult(
                status: response.statusCode,
                balances: response.payload.balances,
                errors: response.payload.errors
            )
        }
    }

    private func postJson<Request: Encodable, Response: Decodable>(
        operation: OMSWalletOperation,
        baseUrl: String? = nil,
        path: String,
        request: Request,
        responseType: Response.Type,
        webRPCHeaderValue: String = indexerGatewayWebRPCHeaderValue
    ) async throws -> (statusCode: Int, payload: Response) {
        let bodyData = try encoder.encode(request)
        let bodyString = String(data: bodyData, encoding: .utf8) ?? "{}"

        let response: HttpResponse
        do {
            response = try await client.postJson(
                baseUrl: baseUrl ?? environment.indexerGatewayUrl,
                path: path,
                body: bodyString,
                headers: defaultHeaders(webRPCHeaderValue: webRPCHeaderValue)
            )
        } catch let error as CancellationError {
            throw error
        } catch let error as HttpError {
            guard case .transport = error else {
                throw error
            }
            let upstreamError = indexerTransportUpstreamError(error)
            throw OMSWalletError(
                code: .requestFailed,
                message: upstreamError.message ?? error.localizedDescription,
                operation: operation,
                retryable: true,
                upstreamError: upstreamError,
                underlyingError: error
            )
        } catch {
            let upstreamError = indexerTransportUpstreamError(error)
            throw OMSWalletError(
                code: .requestFailed,
                message: upstreamError.message ?? error.localizedDescription,
                operation: operation,
                retryable: true,
                upstreamError: upstreamError,
                underlyingError: error
            )
        }
        try validateSuccessResponse(response, operation: operation)

        do {
            return (
                statusCode: response.statusCode,
                payload: try decoder.decode(responseType, from: response.body)
            )
        } catch {
            let message = "Invalid JSON response from \(operation.rawValue)"
            throw OMSWalletError(
                code: .invalidResponse,
                message: message,
                operation: operation,
                status: response.statusCode,
                upstreamError: OMSWalletUpstreamError(
                    service: .indexer,
                    message: message,
                    status: response.statusCode
                ),
                underlyingError: error
            )
        }
    }

    private func chainScope(
        networks: [Network]?,
        networkType: IndexerNetworkType?
    ) -> (chainIds: [Int]?, networkType: IndexerNetworkType?) {
        if let networks, !networks.isEmpty {
            return (chainIds: networks.map(\.id), networkType: nil)
        }
        return (chainIds: nil, networkType: networkType ?? .mainnets)
    }

    private func requestPage(_ page: TokenBalancesPageRequest?) -> TokenBalancesPageRequest {
        TokenBalancesPageRequest(
            page: page?.page ?? 0,
            column: page?.column,
            before: page?.before,
            after: page?.after,
            sort: page?.sort,
            pageSize: page?.pageSize ?? 40
        )
    }

    private func defaultHeaders(webRPCHeaderValue: String) -> [String: String] {
        [
            "Api-Key": publishableKey.current,
            "Accept": "application/json",
            "Webrpc": webRPCHeaderValue
        ]
    }

    private func validateSuccessResponse(
        _ response: HttpResponse,
        operation: OMSWalletOperation
    ) throws {
        guard (200...299).contains(response.statusCode) else {
            let fallbackMessage = "\(operation.rawValue) failed with HTTP \(response.statusCode)"
            let upstreamError = indexerResponseUpstreamError(
                from: response.body,
                status: response.statusCode,
                fallbackMessage: fallbackMessage
            )
            let isUnreadable = response.statusCode >= 500
                && (try? JSONSerialization.jsonObject(with: response.body)) as? [String: Any] == nil
            let message = isUnreadable
                ? unreadableResponseMessage(status: response.statusCode)
                : upstreamError.message ?? fallbackMessage
            throw OMSWalletError(
                code: .httpError,
                message: messageWithKeyHint(message, status: response.statusCode),
                operation: operation,
                status: response.statusCode,
                retryable: response.statusCode >= 500,
                upstreamError: upstreamError
            )
        }
    }
}

private func indexerTransportUpstreamError(_ error: any Error) -> OMSWalletUpstreamError {
    if let httpError = error as? HttpError,
       case .transport(let underlyingError) = httpError {
        return OMSWalletUpstreamError(
            service: .indexer,
            name: String(describing: type(of: underlyingError)),
            message: underlyingError.localizedDescription
        )
    }

    return OMSWalletUpstreamError(
        service: .indexer,
        name: String(describing: type(of: error)),
        message: error.localizedDescription
    )
}

private func indexerResponseUpstreamError(
    from body: Data,
    status: Int,
    fallbackMessage: String
) -> OMSWalletUpstreamError {
    guard
        let payload = try? JSONSerialization.jsonObject(with: body) as? [String: Any]
    else {
        return OMSWalletUpstreamError(
            service: .indexer,
            message: fallbackMessage,
            status: status
        )
    }

    return OMSWalletUpstreamError(
        service: .indexer,
        name: stringField(payload, "name") ?? stringField(payload, "error"),
        code: stringOrNumberField(payload, "code"),
        message: stringField(payload, "message") ?? stringField(payload, "msg") ?? fallbackMessage,
        cause: stringField(payload, "cause").flatMap { $0.isEmpty ? nil : $0 },
        status: status
    )
}

private struct TokenBalancesFilter: Encodable {
    let accountAddresses: [String]
    let contractStatus: ContractVerificationStatus?
    let contractWhitelist: [String]?
    let omitNativeBalances: Bool
    let omitPrices: Bool?
    let tokenIDs: [String]?
}

private struct GetTokenBalancesDetailsRequest: Encodable {
    let chainIds: [Int]?
    let networkType: IndexerNetworkType?
    let filter: TokenBalancesFilter
    let omitMetadata: Bool
    let page: TokenBalancesPageRequest
}

private struct TransactionHistoryFilter: Encodable {
    let accountAddresses: [String]
    let contractAddresses: [String]?
    let transactionHashes: [String]?
    let metaTransactionIDs: [String]?
    let fromBlock: Int?
    let toBlock: Int?
    let tokenID: String?
    let omitPrices: Bool?
}

private struct GetTransactionHistoryRequest: Encodable {
    let chainIds: [Int]?
    let networkType: IndexerNetworkType?
    let filter: TransactionHistoryFilter
    let includeMetadata: Bool
    let metadataOptions: MetadataOptions?
    let page: TokenBalancesPageRequest
}

private func flatten<Result>(_ groups: [GatewayGroup<Result>]) -> [Result] {
    groups.flatMap(\.results)
}

/// The reasons one group reports: its own, then those of its rows.
private func failures<Result>(
    _ groups: [GatewayGroup<Result>],
    rowReason: (Result) -> String? = { _ in nil }
) -> [(chainId: Int64, reason: String?)] {
    groups.flatMap { group in
        ([group.errorReason] + group.results.map(rowReason)).map { (group.chainId, $0) }
    }
}

/// One error for each distinct network and reason, in response order.
private func networkErrors(_ failures: [(chainId: Int64, reason: String?)]) -> [IndexerNetworkError] {
    var errors: [IndexerNetworkError] = []
    for case let (chainId, reason?) in failures where !reason.isEmpty {
        if !errors.contains(where: { $0.chainId == chainId && $0.reason == reason }) {
            errors.append(IndexerNetworkError(chainId: chainId, reason: reason))
        }
    }
    return errors
}

private func nonEmpty<T>(_ values: [T]?) -> [T]? {
    guard let values, !values.isEmpty else {
        return nil
    }
    return values
}

private func stringField(_ payload: [String: Any], _ key: String) -> String? {
    let value = payload[key]
    return value as? String
}

private func stringOrNumberField(_ payload: [String: Any], _ key: String) -> String? {
    switch payload[key] {
    case let value as String:
        return value
    case let value as Int:
        return String(value)
    case let value as NSNumber:
        return value.stringValue
    default:
        return nil
    }
}
