import CryptoKit
import Foundation

/// SHA-256 file hashing for .catcut media references.
/// The hash is what lets the app detect a moved/changed media file on relink.
public enum MediaHash {
    public static func sha256Hex(of data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    public static func sha256Hex(of url: URL) throws -> String {
        try sha256Hex(of: Data(contentsOf: url))
    }
}
