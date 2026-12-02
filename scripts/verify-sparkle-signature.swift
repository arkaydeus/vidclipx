// Sparkle 2.10.1's sign_update --verify loads a private key from Keychain.
// Release verification needs only the configured public key.
import CryptoKit
import Foundation

enum VerificationError: Error {
    case invalidPublicKey
    case missingOrMalformedAppcastSignature
    case signatureMismatch
}

// Sparkle appends an XML comment containing the signature and signed byte count.
// Verify the exact bytes preceding the comment without reserializing the XML.
func signedAppcast(_ data: Data) throws -> (Data, String) {
    let marker = Data("<!-- sparkle-signatures:\n".utf8)
    guard let footer = data.range(of: marker, options: .backwards),
          let comment = String(data: data[footer.upperBound...], encoding: .utf8),
          let fields = comment.wholeMatch(of: #/edSignature: ([A-Za-z0-9+/=]+)\nlength: ([0-9]+)\n-->\n?/#),
          Int(fields.2) == footer.lowerBound else {
        throw VerificationError.missingOrMalformedAppcastSignature
    }
    return (data[..<footer.lowerBound], String(fields.1))
}

func verify(publicKey: String, path: String, detachedSignature: String?) throws {
    guard let key = Data(base64Encoded: publicKey) else {
        throw VerificationError.invalidPublicKey
    }
    let verifier = try Curve25519.Signing.PublicKey(rawRepresentation: key)
    let data = try Data(contentsOf: URL(fileURLWithPath: path), options: .mappedIfSafe)
    let (content, encodedSignature) = try detachedSignature.map { (data, $0) } ?? signedAppcast(data)
    guard let signature = Data(base64Encoded: encodedSignature),
          verifier.isValidSignature(signature, for: content) else {
        throw VerificationError.signatureMismatch
    }
}

do {
    let args = CommandLine.arguments
    guard args.count == 3 || args.count == 4 else {
        FileHandle.standardError.write(Data("usage: swift verify-sparkle-signature.swift PUBLIC_KEY FILE [SIGNATURE]\n".utf8))
        exit(2)
    }
    try verify(publicKey: args[1], path: args[2], detachedSignature: args.count > 3 ? args[3] : nil)
} catch {
    FileHandle.standardError.write(Data("Sparkle signature verification failed: \(error)\n".utf8))
    exit(1)
}
