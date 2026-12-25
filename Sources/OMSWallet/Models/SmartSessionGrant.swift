import Foundation

/// A permission an owner grants a remote credential's smart session. The wallet service enforces
/// each grant; the SDK checks only the shape of what it sends.
public enum SmartSessionGrant: Equatable, Sendable {
    /// Native token transfers up to `limit` (base units, decimal), shared by every recipient in
    /// `to`. `nil` allows any recipient. Sessions read back always carry a list or `nil`.
    case nativeTransfer(to: [String]?, limit: String)
    case erc20Transfer(token: String, to: String? = nil, limit: String, cumulative: Bool? = nil)
    /// Calls to the method `signature` (an ABI signature such as
    /// `transfer(address to,uint256 amount)`) on contract `to`, with optional parameter constraints.
    case contractCall(to: String, signature: String, params: [ContractCallParamConstraint]? = nil)
    /// EIP-712 signatures of `primaryType` messages under a pinned domain.
    case typedDataSign(TypedDataSignGrant)
    /// A grant kind this SDK version does not know, read from the wallet service. It cannot be
    /// passed to `authorizeRemoteAccess`.
    case unknown(kind: String)

    /// Native token transfers to one recipient.
    public static func nativeTransfer(to recipient: String, limit: String) -> SmartSessionGrant {
        .nativeTransfer(to: [recipient], limit: limit)
    }
}

/// How a constraint compares a value with the one it pins.
public enum SmartSessionRuleOperation: Equatable, Hashable, Sendable {
    case equal
    case notEqual
    case gte
    case lte
    case unknown(String)

    public var wireValue: String {
        switch self {
        case .equal: "equal"
        case .notEqual: "notEqual"
        case .gte: "gte"
        case .lte: "lte"
        case .unknown(let value): value
        }
    }

    public init(wireValue: String) {
        switch wireValue {
        case "equal": self = .equal
        case "notEqual": self = .notEqual
        case "gte": self = .gte
        case "lte": self = .lte
        default: self = .unknown(wireValue)
        }
    }
}

/// A constraint on one ABI parameter of a `contractCall` grant.
public struct ContractCallParamConstraint: Equatable, Sendable {
    /// The parameter's name in the grant's `signature`.
    public let name: String
    /// Its ABI type: `address`, `bool`, `bytes32` or `uintN`.
    public let type: String
    public let operation: SmartSessionRuleOperation
    /// Decimal for `uintN`, `0x` hex for `address` and `bytes32`, `true` or `false` for `bool`.
    public let value: String
    /// Sums the parameter over the session's calls instead of checking each call; `lte` only.
    public let cumulative: Bool?

    public init(
        name: String,
        type: String,
        operation: SmartSessionRuleOperation,
        value: String,
        cumulative: Bool? = nil
    ) {
        self.name = name
        self.type = type
        self.operation = operation
        self.value = value
        self.cumulative = cumulative
    }
}

/// A constraint on one field of an EIP-712 message signed under a `typedDataSign` grant.
public struct TypedDataFieldConstraint: Equatable, Sendable {
    /// Dotted path into the message.
    public let path: String
    public let operation: SmartSessionRuleOperation
    public let value: String
    /// Sums the field over the grant's signatures (per window, with one); `lte` only.
    public let cumulative: Bool?

    public init(path: String, operation: SmartSessionRuleOperation, value: String, cumulative: Bool? = nil) {
        self.path = path
        self.operation = operation
        self.value = value
        self.cumulative = cumulative
    }
}

/// The EIP-712 domain a `typedDataSign` grant pins. A `nil` field means the domain has no such
/// field; it is not a wildcard.
public struct TypedDataDomainPin: Equatable, Sendable {
    public let name: String?
    public let version: String?
    public let chainId: UInt64
    public let verifyingContract: String?
    /// 32 bytes as `0x` hex.
    public let salt: String?

    public init(
        name: String? = nil,
        version: String? = nil,
        chainId: UInt64,
        verifyingContract: String? = nil,
        salt: String? = nil
    ) {
        self.name = name
        self.version = version
        self.chainId = chainId
        self.verifyingContract = verifyingContract
        self.salt = salt
    }
}

/// Anchored windows of `duration` seconds from `start`, each allowing `maxUses` signatures.
public struct SmartSessionUsageWindow: Equatable, Sendable {
    /// The first window's start (ISO-8601), which is also the earliest signing time.
    public let start: String
    /// Seconds.
    public let duration: UInt32
    public let maxUses: UInt32

    public init(start: String, duration: UInt32, maxUses: UInt32) {
        self.start = start
        self.duration = duration
        self.maxUses = maxUses
    }
}

/// The terms of a `typedDataSign` grant.
public struct TypedDataSignGrant: Equatable, Sendable {
    public let domain: TypedDataDomainPin
    /// The EIP-712 `types` object, without `EIP712Domain`.
    public let types: JSONValue
    public let primaryType: String
    public let fields: [TypedDataFieldConstraint]?
    /// Lifetime signature count.
    public let maxUses: UInt32?
    public let window: SmartSessionUsageWindow?

    public init(
        domain: TypedDataDomainPin,
        types: JSONValue,
        primaryType: String,
        fields: [TypedDataFieldConstraint]? = nil,
        maxUses: UInt32? = nil,
        window: SmartSessionUsageWindow? = nil
    ) {
        self.domain = domain
        self.types = types
        self.primaryType = primaryType
        self.fields = fields
        self.maxUses = maxUses
        self.window = window
    }
}
