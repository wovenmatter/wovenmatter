import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

/// Sealing: each synced secret (provider API keys, GitHub credentials, the MCP gateway's values and sign-ins,
/// model server keys and browser cookies) is sealed separately
/// for every machine with that machine's public key (HPKE, X25519 with
/// ChaCha20-Poly1305), so only that machine can open its copy.
public enum Sealing {
  static let suite = HPKE.Ciphersuite.Curve25519_SHA256_ChachaPoly
  static let info = Data("Woven Matter sealed secret".utf8)

  public static func seal(_ plaintext: Data, name: String, for publicKey: Curve25519.KeyAgreement.PublicKey) throws -> Data {
    var sender = try HPKE.Sender(recipientKey: publicKey, ciphersuite: suite, info: info)
    let sealed = try sender.seal(plaintext, authenticating: Data(name.utf8))
    return sender.encapsulatedKey + sealed
  }

  public static func open(_ sealed: Data, name: String, with privateKey: Curve25519.KeyAgreement.PrivateKey) throws -> Data {
    guard sealed.count > 32 else { throw LibraryError(.invalid, "A sealed secret is too short.") }
    var recipient = try HPKE.Recipient(privateKey: privateKey, ciphersuite: suite, info: info,
                                       encapsulatedKey: sealed.prefix(32))
    return try recipient.open(sealed.dropFirst(32), authenticating: Data(name.utf8))
  }
}
