import Foundation

public enum OMSWalletErrorCode: String, Sendable {
    case httpError = "OMS_HTTP_ERROR"
    case invalidResponse = "OMS_INVALID_RESPONSE"
    case requestFailed = "OMS_REQUEST_FAILED"
    case authCommitmentConsumed = "OMS_AUTH_COMMITMENT_CONSUMED"
    case sessionMissing = "OMS_SESSION_MISSING"
    case sessionExpired = "OMS_SESSION_EXPIRED"
    case walletSelectionStale = "OMS_WALLET_SELECTION_STALE"
    case walletSelectionUnavailable = "OMS_WALLET_SELECTION_UNAVAILABLE"
    case walletSelectionInFlight = "OMS_WALLET_SELECTION_IN_FLIGHT"
    case transactionExecutionUnconfirmed = "OMS_TRANSACTION_EXECUTION_UNCONFIRMED"
    case transactionStatusLookupFailed = "OMS_TRANSACTION_STATUS_LOOKUP_FAILED"
    case validationError = "OMS_VALIDATION_ERROR"
    case storageError = "OMS_STORAGE_ERROR"
    case attestationVerificationFailed = "OMS_ATTESTATION_VERIFICATION_FAILED"
    case walletAddressAlreadyImported = "OMS_WALLET_ADDRESS_ALREADY_IMPORTED"
    /// `createWallet`, `claimWallet`, an import or `authorizeRemoteAccess` failed after the request
    /// may have reached the wallet service, so the wallet or access may exist. Check with
    /// `listWallets()` or `listAccess()` before trying again.
    case walletOutcomeUnconfirmed = "OMS_WALLET_OUTCOME_UNCONFIRMED"
    /// Linking or unlinking an account needs a sign-in less than 10 minutes old. Sign in again,
    /// then retry.
    case stepUpRequired = "OMS_STEP_UP_REQUIRED"
    /// The project's guard co-signer refused the transaction or signature.
    case guardRejected = "OMS_GUARD_REJECTED"
    /// The project's guard co-signer could not be reached; nothing was signed or sent.
    case guardUnavailable = "OMS_GUARD_UNAVAILABLE"
    /// The wallet service answered that the guest's saved wallet is gone or no longer owned by this
    /// device's guest key, for example after the guest was upgraded on another device. An account
    /// may own the wallet already, so offer account sign-in first; `deleteGuestAccount()` starts a
    /// new guest.
    case guestWalletUnreachable = "OMS_GUEST_WALLET_UNREACHABLE"
    /// No fee option was chosen for an unsponsored transaction, or `.firstAvailable` found none
    /// covered by the wallet's balance. Nothing was sent.
    case feeOptionNotSelected = "OMS_FEE_OPTION_NOT_SELECTED"
    /// The emailed code is wrong. The pending sign-in or link stays: try the code again.
    case codeIncorrect = "OMS_CODE_INCORRECT"
    /// The emailed code expired or had too many attempts: send a new one.
    case codeExpired = "OMS_CODE_EXPIRED"
    /// The user cancelled at the sign-in provider.
    case signInCancelled = "OMS_SIGN_IN_CANCELLED"
}

public enum OMSWalletOperation: String, Sendable {
    case pendingWalletSelection = "wallet.pendingWalletSelection"
    case pendingWalletSelectionSelectWallet = "wallet.pendingWalletSelection.selectWallet"
    case pendingWalletSelectionCreateAndSelectWallet = "wallet.pendingWalletSelection.createAndSelectWallet"
    case pendingWalletSelectionClaimAndSelectWallet = "wallet.pendingWalletSelection.claimAndSelectWallet"
    case walletStartEmailAuth = "wallet.startEmailAuth"
    case walletCompleteEmailAuth = "wallet.completeEmailAuth"
    case walletSignInWithOidcIdToken = "wallet.signInWithOidcIdToken"
    case walletStartOIDCRedirectAuth = "wallet.startOidcRedirectAuth"
    case walletHandleOIDCRedirectCallback = "wallet.handleOidcRedirectCallback"
    case walletUseWallet = "wallet.useWallet"
    case walletCreateWallet = "wallet.createWallet"
    case walletClaimWallet = "wallet.claimWallet"
    case walletImportWallet = "wallet.importWallet"
    case walletGetImportRecipientKey = "wallet.getWalletImportRecipientKey"
    case walletImportEncryptedWallet = "wallet.importEncryptedWallet"
    case walletListWallets = "wallet.listWallets"
    case walletSignOut = "wallet.signOut"
    case walletSignInAsGuest = "wallet.signInAsGuest"
    case walletDeleteGuestAccount = "wallet.deleteGuestAccount"
    case walletListAccounts = "wallet.listAccounts"
    case walletStartEmailLink = "wallet.startEmailLink"
    case walletCompleteEmailLink = "wallet.completeEmailLink"
    case walletLinkOidcIdToken = "wallet.linkOidcIdToken"
    case walletStartOIDCRedirectLink = "wallet.startOidcRedirectLink"
    case walletHandleOIDCRedirectLinkCallback = "wallet.handleOidcRedirectLinkCallback"
    case walletUnlinkAccount = "wallet.unlinkAccount"
    case walletListAccess = "wallet.listAccess"
    case walletListAccessPage = "wallet.listAccessPage"
    case walletListAccessPages = "wallet.listAccessPages"
    case walletInspectRemoteCredential = "wallet.inspectRemoteCredential"
    case walletAuthorizeRemoteAccess = "wallet.authorizeRemoteAccess"
    case walletGetRemoteAccessSession = "wallet.getRemoteAccessSession"
    case walletGetRemoteAccessSessionUsage = "wallet.getRemoteAccessSessionUsage"
    case walletGetIdToken = "wallet.getIdToken"
    case walletRevokeAccess = "wallet.revokeAccess"
    case walletSignMessage = "wallet.signMessage"
    case walletSignSolanaMessage = "wallet.signSolanaMessage"
    case walletSignTypedData = "wallet.signTypedData"
    case walletIsValidMessageSignature = "wallet.isValidMessageSignature"
    case walletIsValidSolanaMessageSignature = "wallet.isValidSolanaMessageSignature"
    case walletIsValidTypedDataSignature = "wallet.isValidTypedDataSignature"
    case walletSignTronMessage = "wallet.signTronMessage"
    case walletSignTronTypedData = "wallet.signTronTypedData"
    case walletIsValidTronMessageSignature = "wallet.isValidTronMessageSignature"
    case walletIsValidTronTypedDataSignature = "wallet.isValidTronTypedDataSignature"
    case walletSendTransaction = "wallet.sendTransaction"
    case walletSendSolanaTransfer = "wallet.sendSolanaTransfer"
    case walletSendTronTransaction = "wallet.sendTronTransaction"
    case walletCallTronContract = "wallet.callTronContract"
    case walletCallContract = "wallet.callContract"
    case walletExecute = "wallet.execute"
    case walletGetTransactionStatus = "wallet.getTransactionStatus"
    case walletTransactionStatus = "wallet.transactionStatus"
    case indexerGetBalances = "indexer.getBalances"
    case indexerGetSolanaBalances = "indexer.getSolanaBalances"
    case indexerGetTronBalances = "indexer.getTronBalances"
    case indexerGetTransactionHistory = "indexer.getTransactionHistory"
}

public enum OMSWalletUpstreamService: String, Sendable {
    case waas = "waas"
    case indexer = "indexer"
}

public struct OMSWalletUpstreamError: Equatable, Sendable {
    public let service: OMSWalletUpstreamService
    public let name: String?
    public let code: String?
    public let message: String?
    /// The service's reason for this error, when it gives one, for example why a request was invalid.
    public let cause: String?
    public let status: Int?

    init(
        service: OMSWalletUpstreamService,
        name: String? = nil,
        code: String? = nil,
        message: String? = nil,
        cause: String? = nil,
        status: Int? = nil
    ) {
        self.service = service
        self.name = name
        self.code = code
        self.message = message
        self.cause = cause
        self.status = status
    }
}

public struct OMSWalletError: Error, LocalizedError, @unchecked Sendable {
    public let code: OMSWalletErrorCode
    public let operation: OMSWalletOperation?
    public let status: Int?
    public let txnId: String?
    public let retryable: Bool?
    public let upstreamError: OMSWalletUpstreamError?
    public let underlyingError: (any Error)?
    private let message: String

    init(
        code: OMSWalletErrorCode,
        message: String,
        operation: OMSWalletOperation? = nil,
        status: Int? = nil,
        txnId: String? = nil,
        retryable: Bool? = nil,
        upstreamError: OMSWalletUpstreamError? = nil,
        underlyingError: (any Error)? = nil
    ) {
        self.code = code
        self.message = message
        self.operation = operation
        self.status = status
        self.txnId = txnId
        self.retryable = retryable
        self.upstreamError = upstreamError
        self.underlyingError = underlyingError
    }

    public var errorDescription: String? {
        message
    }
}

private let publishableKeyHint = "Check the publishable key in the OMS Dashboard. It must have no allowed origins, "
    + "because this SDK sends no origin."

/// `message`, followed for HTTP 401 by what to check.
func messageWithKeyHint(_ message: String, status: Int?) -> String {
    guard status == 401 else {
        return message
    }
    return "\(message)\(message.hasSuffix(".") ? "" : ".") \(publishableKeyHint)"
}

func unreadableResponseMessage(status: Int) -> String {
    "Unreadable response from the wallet service (HTTP \(status)). If this repeats, check the publishable key."
}

extension OMSWalletError {
    static func walletSelectionUnavailable(
        operation: OMSWalletOperation? = nil
    ) -> OMSWalletError {
        OMSWalletError(
            code: .walletSelectionUnavailable,
            message: "Selected wallet is not one of the available options.",
            operation: operation
        )
    }

    static func walletSelectionStale(
        operation: OMSWalletOperation? = nil
    ) -> OMSWalletError {
        OMSWalletError(
            code: .walletSelectionStale,
            message: "Pending wallet selection is no longer active.",
            operation: operation
        )
    }

    static func sessionMissing(
        operation: OMSWalletOperation? = nil
    ) -> OMSWalletError {
        OMSWalletError(
            code: .sessionMissing,
            message: "No authenticated wallet session. Sign in first with startEmailAuth(email:) or signInAsGuest().",
            operation: operation
        )
    }

    static func noEmailSignInInProgress() -> OMSWalletError {
        OMSWalletError(
            code: .sessionMissing,
            message: "No email sign-in in progress. Call startEmailAuth(email:) first."
        )
    }

    static func sessionExpired(
        operation: OMSWalletOperation? = nil
    ) -> OMSWalletError {
        OMSWalletError(
            code: .sessionExpired,
            message: "No active credential.",
            operation: operation
        )
    }

    static func walletSelectionInFlight(
        operation: OMSWalletOperation? = nil
    ) -> OMSWalletError {
        OMSWalletError(
            code: .walletSelectionInFlight,
            message: "Pending wallet selection is already processing.",
            operation: operation
        )
    }

    static func storageError(
        message: String,
        operation: OMSWalletOperation? = nil,
        underlyingError: (any Error)? = nil
    ) -> OMSWalletError {
        OMSWalletError(
            code: .storageError,
            message: message,
            operation: operation,
            underlyingError: underlyingError
        )
    }
}

/// Runs a callback the app passed in. An error it throws is a `validationError` with that error as
/// `underlyingError`; cancellation passes through.
func runAppCallback<T>(_ callback: () async throws -> T) async throws -> T {
    do {
        return try await callback()
    } catch let error as CancellationError {
        throw error
    } catch {
        throw OMSWalletError(code: .validationError, message: error.localizedDescription, underlyingError: error)
    }
}

@available(macOS 12.0, iOS 15.0, *)
func runOMSWalletOperation<T>(
    _ operation: OMSWalletOperation,
    _ body: () async throws -> T
) async throws -> T {
    do {
        return try await body()
    } catch let error as CancellationError {
        throw error
    } catch {
        throw toOMSWalletError(error, operation: operation)
    }
}

@available(macOS 12.0, iOS 15.0, *)
func runOMSWalletOperation<T>(
    _ operation: OMSWalletOperation,
    _ body: () throws -> T
) throws -> T {
    do {
        return try body()
    } catch {
        throw toOMSWalletError(error, operation: operation)
    }
}

func toOMSWalletError(_ error: any Error, operation: OMSWalletOperation) -> OMSWalletError {
    if let omsError = error as? OMSWalletError {
        if omsError.operation == operation || omsError.isNestedTransactionBoundary {
            return omsError
        }
        return OMSWalletError(
            code: omsError.code,
            message: omsError.localizedDescription,
            operation: operation,
            status: omsError.status,
            txnId: omsError.txnId,
            retryable: omsError.retryable,
            upstreamError: omsError.upstreamError,
            // A local error has no operation yet: naming it must not nest a copy of itself.
            underlyingError: omsError.operation == nil ? omsError.underlyingError : omsError
        )
    }

    if let webRPCError = error as? WebRPCError {
        return webRPCError.toOMSWalletError(operation: operation)
    }

    if let unconfirmed = error as? WalletOutcomeUnconfirmedError {
        let upstream = toOMSWalletError(unconfirmed.underlying, operation: operation)
        return OMSWalletError(
            code: .walletOutcomeUnconfirmed,
            message: unconfirmed.message,
            operation: operation,
            status: upstream.status,
            retryable: false,
            upstreamError: upstream.upstreamError,
            underlyingError: unconfirmed.underlying
        )
    }

    if let transportError = error as? WebRPCTransportError {
        if let end = SessionEndedBeforeSending(rawValue: transportError.message) {
            return toOMSWalletError(end.error, operation: operation)
        }
        if transportError.message.hasPrefix(SigningFailedBeforeSending.transportPrefix) {
            return .storageError(
                message: transportError.message,
                operation: operation,
                underlyingError: transportError
            )
        }
        if let attestationMessage = transportError.attestationVerificationMessage {
            return OMSWalletError(
                code: .attestationVerificationFailed,
                message: attestationMessage,
                operation: operation,
                retryable: false,
                underlyingError: transportError
            )
        }
        let status = UnattestedFailure.status(of: transportError)
        return OMSWalletError(
            code: .requestFailed,
            message: transportError.message,
            operation: operation,
            status: status,
            retryable: status.map { $0 == 429 || $0 >= 500 } ?? true,
            upstreamError: transportError.toWaasUpstreamError(status: status),
            underlyingError: transportError
        )
    }

    if let httpError = error as? HttpError {
        return httpError.toOMSWalletError(operation: operation)
    }

    if error is DecodingError {
        return OMSWalletError(
            code: .invalidResponse,
            message: error.localizedDescription,
            operation: operation,
            underlyingError: error
        )
    }

    if error is KeychainManager.KeychainError || error is AppleKeychainP256CredentialSigner.SignerError {
        return .storageError(
            message: error.localizedDescription,
            operation: operation,
            underlyingError: error
        )
    }

    return OMSWalletError(
        code: .validationError,
        message: error.localizedDescription,
        operation: operation,
        underlyingError: error
    )
}

/// Names WaaS's refusals of an emailed code; any other error is returned as it is. `startCall` is
/// the method that sends a new code.
func emailCodeError(_ error: any Error, operation: OMSWalletOperation, startCall: String) -> any Error {
    guard let webRPCError = error as? WebRPCError else {
        return error
    }
    let code: OMSWalletErrorCode
    let message: String
    switch webRPCError.kind {
    case .answerIncorrect:
        code = .codeIncorrect
        message = "The code is incorrect. Check it and try again."
    case .challengeExpired, .tooManyAttempts:
        code = .codeExpired
        message = "This code can no longer be used. Call \(startCall) to send a new one."
    default:
        return error
    }
    let failure = toOMSWalletError(webRPCError, operation: operation)
    return OMSWalletError(
        code: code,
        message: message,
        operation: operation,
        status: failure.status,
        retryable: false,
        upstreamError: failure.upstreamError,
        underlyingError: webRPCError
    )
}

private extension WebRPCError {
    func toOMSWalletError(operation: OMSWalletOperation) -> OMSWalletError {
        let normalizedStatus = normalizedStatus
        let (code, status, retryable) = classification(status: normalizedStatus)
        return OMSWalletError(
            code: code,
            message: detailedMessage(status: normalizedStatus),
            operation: operation,
            status: status,
            retryable: retryable,
            upstreamError: toWaasUpstreamError(status: normalizedStatus),
            underlyingError: self
        )
    }

    private func classification(
        status: Int?
    ) -> (code: OMSWalletErrorCode, status: Int?, retryable: Bool?) {
        if kind == .addressAlreadyImported || error == "AddressAlreadyImported" {
            return (.walletAddressAlreadyImported, 409, false)
        }
        if kind == .commitmentConsumed {
            return (.authCommitmentConsumed, status, false)
        }
        if kind == .stepUpRequired {
            return (.stepUpRequired, status, false)
        }
        if kind == .guardRejected {
            return (.guardRejected, status, false)
        }
        if kind == .guardUnavailable {
            return (.guardUnavailable, status, true)
        }
        if isHttpWebRPCError(status: status) {
            return (.httpError, status, status.map { $0 >= 500 } ?? false)
        }
        if kind == .webrpcBadResponse || (kind == .unknown && code == WebRPCErrorKind.unknown.code) {
            return (.invalidResponse, status, nil)
        }
        // 7206 after the SDK's own resends: a nonce or account conflict a later attempt can clear.
        return (.requestFailed, status, kind == .preconditionFailed || (status.map { $0 >= 500 } ?? true))
    }

    private var normalizedStatus: Int? {
        if error == "WebrpcRequestFailed",
           code == WebRPCErrorKind.webrpcRequestFailed.code,
           status == 400 {
            return nil
        }
        return status
    }

    private var normalizedCode: String {
        if error == "WebrpcBadResponse", code == WebRPCErrorKind.unknown.code {
            return String(WebRPCErrorKind.webrpcBadResponse.code)
        }
        return String(code)
    }

    private var normalizedMessage: String {
        if error == "WebrpcBadResponse", code == WebRPCErrorKind.unknown.code {
            return "bad response"
        }
        return message
    }

    /// The message apps see: the service's generic text with its reason. `upstreamError` keeps the
    /// two apart.
    private func detailedMessage(status: Int?) -> String {
        if error == "WebrpcBadResponse", let status, status >= 500 {
            return unreadableResponseMessage(status: status)
        }
        var message = normalizedMessage
        if let serviceCause, serviceCause != message {
            message += ": \(serviceCause)"
        }
        // These are about the session credential, not the publishable key.
        return (7201...7207).contains(code) || kind == .stepUpRequired
            ? message
            : messageWithKeyHint(message, status: status)
    }

    private func toWaasUpstreamError(status: Int?) -> OMSWalletUpstreamError {
        OMSWalletUpstreamError(
            service: .waas,
            name: error,
            code: normalizedCode,
            message: normalizedMessage,
            cause: serviceCause,
            status: status
        )
    }

    /// Only errors the service sent (code 0 and up) carry its reason in `cause`: the client's own
    /// transport errors (negative codes) put local details there, such as an unparsable response body.
    private var serviceCause: String? {
        code >= 0 && !cause.isEmpty ? cause : nil
    }

    private func isHttpWebRPCError(status: Int?) -> Bool {
        guard let status, status >= 400 && status <= 599 else {
            return false
        }

        switch kind {
        case .webrpcBadRoute,
             .webrpcBadMethod,
             .webrpcBadRequest,
             .webrpcBadResponse,
             .webrpcServerPanic,
             .webrpcInternalError:
            return true
        default:
            return error == "WebrpcBadResponse"
        }
    }
}

private extension HttpError {
    func toOMSWalletError(operation: OMSWalletOperation) -> OMSWalletError {
        switch self {
        case .invalidResponse:
            return OMSWalletError(
                code: .invalidResponse,
                message: "OMS response was invalid.",
                operation: operation,
                underlyingError: self
            )
        case .transport(let error):
            return OMSWalletError(
                code: .requestFailed,
                message: error.localizedDescription,
                operation: operation,
                retryable: true,
                upstreamError: OMSWalletUpstreamError(
                    service: .indexer,
                    name: String(describing: type(of: error)),
                    message: error.localizedDescription
                ),
                underlyingError: self
            )
        case .invalidUrl, .encodingFailed:
            return OMSWalletError(
                code: .validationError,
                message: localizedDescription,
                operation: operation,
                underlyingError: self
            )
        }
    }
}

private extension WebRPCTransportError {
    var attestationVerificationMessage: String? {
        guard message.hasPrefix(WalletImportAttestationError.transportPrefix) else {
            return nil
        }
        let detail = String(message.dropFirst(WalletImportAttestationError.transportPrefix.count))
        return detail.isEmpty ? "WaaS attestation verification failed" : detail
    }

    func toWaasUpstreamError(status: Int?) -> OMSWalletUpstreamError {
        OMSWalletUpstreamError(
            service: .waas,
            name: "WebrpcRequestFailed",
            code: String(WebRPCErrorKind.webrpcRequestFailed.code),
            message: message,
            status: status
        )
    }
}

/// `error`, when it is WaaS's own word that it refused the request: codes of 0 and up come from WaaS
/// (negative ones are the client's own failures), and a 5xx settles nothing.
func waasRefusal(_ error: any Error) -> WebRPCError? {
    (error as? WebRPCError).flatMap { $0.code >= 0 && $0.status < 500 ? $0 : nil }
}

/// A request that creates something on WaaS and failed without saying whether it did.
struct WalletOutcomeUnconfirmedError: Error {
    let message: String
    let underlying: any Error
}

/// Sends a request that creates something. Unless it was refused or never received, a failure is
/// thrown as `WalletOutcomeUnconfirmedError` with `message`. A refusal is WaaS's own word or any
/// HTTP 4xx, which the edge answers before WaaS. A 7206 is not one: WaaS stores a wallet before it
/// grants the caller access, and that grant can fail with 7206. An answer that fails attestation
/// keeps that error.
func reportingUnconfirmedOutcome<T>(_ message: String, _ send: () async throws -> T) async throws -> T {
    let sendRecord = RequestSendRecord()
    do {
        return try await RequestSendRecord.$current.withValue(sendRecord) {
            try await send()
        }
    } catch let error as CancellationError {
        throw error
    } catch let error as WebRPCTransportError where error.attestationVerificationMessage != nil {
        throw error
    } catch {
        let webRPCError = error as? WebRPCError
        let status = webRPCError?.status
            ?? (error as? WebRPCTransportError).flatMap(UnattestedFailure.status(of:))
        let isRefused = webRPCError?.kind != .preconditionFailed
            && (waasRefusal(error) != nil || status.map { (400..<500).contains($0) } == true)
        guard isRefused || sendRecord.neverSent else {
            throw WalletOutcomeUnconfirmedError(message: message, underlying: error)
        }
        // A 4xx that is not WaaS's own answer is reported as on an attested call.
        if let webRPCError, webRPCError.code < 0, (400..<500).contains(webRPCError.status) {
            throw UnattestedFailure.error(status: webRPCError.status)
        }
        throw error
    }
}

private extension OMSWalletError {
    var isNestedTransactionBoundary: Bool {
        code == .transactionExecutionUnconfirmed || code == .transactionStatusLookupFailed
    }
}
