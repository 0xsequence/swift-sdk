import Foundation

/// An identity OMS Wallet authenticates: an email, an OIDC or OAuth 2.0 subject, or a device key.
public struct OMSWalletIdentity: Codable, Equatable, Hashable, Sendable {
    /// `email`, `oidc`, `oauth2`, `device`, or another type a newer wallet service reports.
    public let type: String
    /// The issuer of an `oidc` or `oauth2` identity.
    public let issuer: String?
    public let subject: String

    public init(type: String, issuer: String? = nil, subject: String) {
        self.type = type
        self.issuer = issuer
        self.subject = subject
    }
}

/// An identity linked to a wallet. Every linked identity has full owner rights on it.
public struct LinkedAccount: Equatable, Sendable {
    public let identity: OMSWalletIdentity
    public let walletId: String
    public let email: String?
    /// When the identity was linked (ISO-8601); the wallet service reports the zero time for
    /// accounts older than the field.
    public let linkedAt: String
    /// Whether this is the signed-in identity.
    public let isCaller: Bool

    public init(identity: OMSWalletIdentity, walletId: String, email: String? = nil, linkedAt: String, isCaller: Bool) {
        self.identity = identity
        self.walletId = walletId
        self.email = email
        self.linkedAt = linkedAt
        self.isCaller = isCaller
    }
}

extension WaasGenerated.Identity {
    var sdkValue: OMSWalletIdentity {
        OMSWalletIdentity(
            type: type.wireValue,
            issuer: iss.flatMap { $0.isEmpty ? nil : $0 },
            subject: sub
        )
    }
}

extension OMSWalletIdentity {
    var waasValue: WaasGenerated.Identity {
        get throws {
            let identityType = WaasGenerated.IdentityType(wireValue: type)
            if case .unknown = identityType {
                throw OMSWalletError(code: .validationError, message: "Unsupported identity type: \(type)")
            }
            guard !subject.isEmpty else {
                throw OMSWalletError(code: .validationError, message: "identity.subject is required")
            }
            return WaasGenerated.Identity(type: identityType, iss: issuer, sub: subject)
        }
    }
}

extension WaasGenerated.Account {
    var sdkValue: LinkedAccount {
        LinkedAccount(
            identity: identity.sdkValue,
            walletId: walletId,
            email: email.flatMap { $0.isEmpty ? nil : $0 },
            linkedAt: linkedAt,
            isCaller: isCaller
        )
    }
}
