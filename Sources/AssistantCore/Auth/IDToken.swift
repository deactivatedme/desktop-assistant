import CryptoKit
import Foundation
import Security

extension Data {
    var base64URL: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    init?(base64URL text: String) {
        let base64 = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        self.init(base64Encoded: base64 + String(repeating: "=", count: (4 - base64.count % 4) % 4))
    }
}

struct PKCE {
    let verifier: String
    var challenge: String { Data(SHA256.hash(data: Data(verifier.utf8))).base64URL }

    static func randomToken() -> String {
        var generator = SystemRandomNumberGenerator()
        return Data((0..<32).map { _ in UInt8.random(in: .min ... .max, using: &generator) }).base64URL
    }

    init() { verifier = Self.randomToken() }
}

/// Verifies an OpenID Connect ID token's RS256 signature and claims.
struct IDTokenVerifier {
    struct Identity: Equatable {
        let subject: String
        let email: String?
        let name: String?
    }

    static func verify(_ token: String, keys: JSONValue, issuer: String, audience: String, nonce: String?, now: Date = Date()) throws -> Identity {
        let invalid = ProviderError(code: "invalid_id_token", message: "The ChatGPT identity couldn’t be verified. Sign in again.", recovery: .signIn)
        let parts = token.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 3,
              let header = Data(base64URL: parts[0]).flatMap({ try? JSONValue(parsing: $0) }),
              let claims = Data(base64URL: parts[1]).flatMap({ try? JSONValue(parsing: $0) }),
              let signature = Data(base64URL: parts[2]),
              header["alg"]?.stringValue == "RS256" else { throw invalid }
        guard let jwk = keys["keys"]?.arrayValue?.first(where: { $0["kty"]?.stringValue == "RSA" && $0["kid"]?.stringValue == header["kid"]?.stringValue }),
              let modulus = jwk["n"]?.stringValue.flatMap({ Data(base64URL: $0) }),
              let exponent = jwk["e"]?.stringValue.flatMap({ Data(base64URL: $0) }),
              let key = rsaKey(modulus: modulus, exponent: exponent) else {
            throw ProviderError(code: "identity_verification_unavailable", message: "ChatGPT’s signing key isn’t available right now. Try again shortly.", retryable: true)
        }
        guard SecKeyVerifySignature(key, .rsaSignatureMessagePKCS1v15SHA256, Data("\(parts[0]).\(parts[1])".utf8) as CFData, signature as CFData, nil) else { throw invalid }

        let audiences = claims["aud"]?.arrayValue?.compactMap(\.stringValue) ?? [claims["aud"]?.stringValue].compactMap { $0 }
        let party = claims["azp"]?.stringValue
        let tolerance: TimeInterval = 60
        guard claims["iss"]?.stringValue == issuer, audiences.contains(audience),
              party == nil ? audiences.count == 1 : party == audience,
              let expiry = claims["exp"]?.doubleValue, expiry + tolerance > now.timeIntervalSince1970,
              let issued = claims["iat"]?.doubleValue, issued - tolerance < now.timeIntervalSince1970,
              nonce == nil || claims["nonce"]?.stringValue == nonce,
              let subject = claims["sub"]?.stringValue, !subject.isEmpty else { throw invalid }
        return Identity(subject: subject, email: claims["email"]?.stringValue, name: claims["name"]?.stringValue)
    }

    /// Security.framework imports RSA keys as PKCS#1 DER: SEQUENCE { INTEGER n, INTEGER e }.
    private static func rsaKey(modulus: Data, exponent: Data) -> SecKey? {
        func tagged(_ tag: UInt8, _ content: Data) -> Data {
            var length = Data()
            if content.count < 128 {
                length.append(UInt8(content.count))
            } else {
                let bytes = withUnsafeBytes(of: UInt32(content.count).bigEndian) { Data($0.drop { $0 == 0 }) }
                length.append(0x80 | UInt8(bytes.count))
                length.append(bytes)
            }
            return Data([tag]) + length + content
        }
        func integer(_ value: Data) -> Data {
            let trimmed = Data(value.drop { $0 == 0 })
            return tagged(0x02, (trimmed.first ?? 0) >= 0x80 ? Data([0]) + trimmed : trimmed)
        }
        let attributes = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPublic] as CFDictionary
        return SecKeyCreateWithData(tagged(0x30, integer(modulus) + integer(exponent)) as CFData, attributes, nil)
    }
}
