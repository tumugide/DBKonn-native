// Checks an update archive's EdDSA signature against the public key the built
// app will check it with, which is what Sparkle does before installing. This
// catches a SPARKLE_PRIVATE_KEY that does not match SUPublicEDKey. Without the
// check, such a release would ship an update that no installed copy accepts.
//
//     swift scripts/verify-update-signature.swift <archive> <signature> <public-key>
//
// The signature and key are base64, as `sign_update` prints and Info.plist
// holds them.

import CryptoKit
import Foundation

let args = CommandLine.arguments
guard args.count == 4 else {
    FileHandle.standardError.write(Data("usage: verify-update-signature.swift <archive> <signature> <public-key>\n".utf8))
    exit(2)
}
guard let signature = Data(base64Encoded: args[2]),
      let keyData = Data(base64Encoded: args[3]),
      let publicKey = try? Curve25519.Signing.PublicKey(rawRepresentation: keyData)
else {
    FileHandle.standardError.write(Data("error: the signature or public key is not valid base64 Ed25519\n".utf8))
    exit(2)
}

let archive = try Data(contentsOf: URL(fileURLWithPath: args[1]), options: .mappedIfSafe)
guard publicKey.isValidSignature(signature, for: archive) else {
    FileHandle.standardError.write(Data("""
        error: \(args[1]) is not signed by the app's SUPublicEDKey. The Sparkle private key \
        does not match SPARKLE_PUBLIC_KEY in project.yml.\n
        """.utf8))
    exit(1)
}
print("Update signature matches the app's SUPublicEDKey.")
