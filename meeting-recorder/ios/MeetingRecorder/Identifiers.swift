import CryptoKit
import Foundation

enum SHA256Identifier {
    static func make(_ namespace: String, _ value: Data) -> String {
        SHA256.hash(data: Data(namespace.utf8) + value).map { String(format: "%02x", $0) }.joined()
    }
}
