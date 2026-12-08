import CryptoKit
import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(65)
}

final class Enclosures: NSObject, XMLParserDelegate {
    var signatures: [(String, String)] = []
    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String]) {
        guard elementName == "enclosure", let url = attributes["url"],
              let signature = attributes["sparkle:edSignature"] else { return }
        signatures.append((URL(string: url)!.lastPathComponent, signature))
    }
}
let folder = URL(fileURLWithPath: CommandLine.arguments[1])
let encodedKey = CommandLine.arguments.count > 2 ? CommandLine.arguments[2] : "fuIqCE9IUmecB8Hjj44IcBz2XrVX/fMxenjhsTJIglI="
let key = try Curve25519.Signing.PublicKey(rawRepresentation: Data(base64Encoded: encodedKey)!)
let delegate = Enclosures()
let parser = XMLParser(contentsOf: folder.appending(path: "appcast.xml"))!
parser.delegate = delegate
guard parser.parse(), !delegate.signatures.isEmpty else { fail("No signed update enclosures") }
for (name, signature) in delegate.signatures {
    let data = try Data(contentsOf: folder.appending(path: name), options: .mappedIfSafe)
    guard let signature = Data(base64Encoded: signature), key.isValidSignature(signature, for: data) else {
        fail("Invalid update signature: \(name)")
    }
}
// The assembled update's index is signed by its first line; the pieces it
// names in the pack must match the hashes it signs.
var assembled = ""
let indexURL = folder.appending(path: "assembly.json")
if FileManager.default.fileExists(atPath: indexURL.path) {
    let data = try Data(contentsOf: indexURL)
    guard let newline = data.firstIndex(of: 0x0A), let signature = Data(base64Encoded: data[..<newline]),
          key.isValidSignature(signature, for: data[data.index(after: newline)...]),
          let index = try JSONSerialization.jsonObject(with: data[data.index(after: newline)...]) as? [String: Any],
          let pack = (index["pack"] as? String).flatMap(URL.init(string:))?.lastPathComponent else {
        fail("Invalid assembled update index signature")
    }
    let packData = try Data(contentsOf: folder.appending(path: pack), options: .mappedIfSafe)
    for name in ["manifest", "feed"] {
        guard let piece = index[name] as? [String: Any], let offset = piece["offset"] as? Int,
              let length = piece["length"] as? Int, let sha = piece["sha256"] as? String,
              offset >= 0, length > 0, offset + length <= packData.count,
              SHA256.hash(data: packData[offset ..< offset + length]).map({ String(format: "%02x", $0) }).joined() == sha else {
            fail("Assembled update \(name) differs from its index")
        }
    }
    assembled = " and the assembled update index"
}
print("Verified Ed25519 signatures for \(delegate.signatures.count) update archive(s)\(assembled).")
