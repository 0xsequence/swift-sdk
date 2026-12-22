import Foundation
import CryptoKit

@available(macOS 12.0, iOS 15.0, *)
final class RequestUtils {
    static func buildWalletRequestPreimage(
        endpoint: String,
        nonce: String,
        scope: String,
        payload: String
    ) -> String {
        return "POST /v1/Waas\(endpoint)\nnonce: \(nonce)\nscope: \(scope)\n\n\(payload)"
    }
    
    static func buildWalletSignatureHeader(
        alg: SigningAlgorithm,
        scope: String,
        cred: String,
        nonce: String,
        sig: String
    ) -> String {
        return "alg=\"\(alg.wireValue)\", scope=\"\(scope)\", cred=\"\(cred)\", nonce=\(nonce), sig=\"\(sig)\""
    }
    
    static func hashEmailAuthAnswer(
        challenge: String,
        code: String
    ) -> String {
        let inputData = Data("\(challenge)\(code)".utf8)
        let hashed = SHA256.hash(data: inputData)
        return base64UrlEncode(Data(hashed))
    }
}

enum OidcIdToken {
    static func expiresAtEpochSeconds(_ idToken: String) throws -> Int64 {
        let payload = try parsePayload(idToken)
        guard let value = payload["exp"] else {
            throw invalid("OIDC ID token is missing an exp claim.")
        }
        guard let expiration = epochSeconds(from: value) else {
            throw invalid("OIDC ID token exp claim is invalid.")
        }
        return expiration
    }

    private static func invalid(_ message: String) -> OMSWalletError {
        OMSWalletError(code: .validationError, message: message)
    }

    static func handleHash(_ idToken: String) -> String {
        let digest = SHA256.hash(data: Data(idToken.utf8))
        return base64UrlEncode(Data(digest))
    }

    private static func parsePayload(_ idToken: String) throws -> [String: Any] {
        let parts = idToken.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count >= 2 else {
            throw invalid("OIDC ID token must contain header and payload sections.")
        }
        guard let data = base64UrlDecode(String(parts[1])),
              let object = try? JSONSerialization.jsonObject(with: data),
              let payload = object as? [String: Any] else {
            throw invalid("OIDC ID token payload is invalid.")
        }
        return payload
    }

    private static func epochSeconds(from value: Any) -> Int64? {
        if let value = value as? Int64 {
            return value
        }
        if let value = value as? Int {
            return Int64(value)
        }
        if let value = value as? UInt64, value <= UInt64(Int64.max) {
            return Int64(value)
        }
        if let value = value as? Double,
           value.isFinite,
           value.rounded(.towardZero) == value,
           value >= Double(Int64.min),
           value < Double(Int64.max) {
            return Int64(value)
        }
        if let value = value as? String {
            return Int64(value)
        }
        return nil
    }
}
