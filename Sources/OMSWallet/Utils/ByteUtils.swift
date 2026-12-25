import Foundation

class ByteUtils {
    /// Converts a byte array to a lowercase hexadecimal string.
    /// - Parameter data: The bytes to encode.
    /// - Returns: A hex string, e.g. `[0xDE, 0xAD]` → `"dead"`.
    public static func bytesToHex(data: [UInt8]) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }
}

func base64UrlEncode(_ data: Data) -> String {
    data.base64EncodedString()
        .replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_")
        .replacingOccurrences(of: "=", with: "")
}

func base64UrlDecode(_ value: String) -> Data? {
    var base64 = value
        .replacingOccurrences(of: "-", with: "+")
        .replacingOccurrences(of: "_", with: "/")
    let padding = (4 - base64.count % 4) % 4
    base64.append(String(repeating: "=", count: padding))
    return Data(base64Encoded: base64)
}
