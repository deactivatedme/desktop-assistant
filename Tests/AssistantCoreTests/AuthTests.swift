import Foundation
import Security
import Synchronization
import Testing
@testable import AssistantCore

/// A stand-in for auth.openai.com that signs real RS256 ID tokens with a throwaway key.
private final class Issuer: Sendable {
    let server: StubServer
    let nonce = Mutex("")
    let subject = Mutex("user-1")
    let scope = Mutex(ChatGPTAuth.scope)
    let refreshError = Mutex<String?>(nil)
    let keysAvailable = Mutex(true)
    let authorizeQuery = Mutex<[String: String]>([:])
    let store = MemoryStore()

    init() throws {
        var error: Unmanaged<CFError>?
        let key = SecKeyCreateRandomKey([kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeySizeInBits: 2048] as CFDictionary, &error)!
        nonisolated(unsafe) let privateKey = key
        let der = SecKeyCopyExternalRepresentation(SecKeyCopyPublicKey(key)!, nil)! as Data
        // PKCS#1: SEQUENCE header (4 bytes), INTEGER header (4 bytes), 0x00 + 256-byte modulus, then the 3-byte exponent.
        let jwks: JSONValue = ["keys": [["kty": "RSA", "kid": "k1", "alg": "RS256", "n": .string(der[9..<265].base64URL), "e": .string(der.suffix(3).base64URL)]]]

        nonisolated(unsafe) weak var weakSelf: Issuer?
        server = StubServer { request, _ in
            let me = weakSelf!, issuer = "https://\(request.url.host()!)"
            func idToken(_ audience: String) -> JSONValue {
                let now = Int(Date().timeIntervalSince1970)
                let claims: JSONValue = ["iss": .string(issuer), "aud": .string(audience), "sub": .string(me.subject.withLock { $0 }), "email": "me@example.com", "iat": .int(now), "exp": .int(now + 3600), "nonce": .string(me.nonce.withLock { $0 })]
                let head: JSONValue = ["alg": "RS256", "kid": "k1"]
                let input = "\(try! head.data().base64URL).\(try! claims.data().base64URL)"
                let signature = SecKeyCreateSignature(privateKey, .rsaSignatureMessagePKCS1v15SHA256, Data(input.utf8) as CFData, nil)! as Data
                return .string("\(input).\(signature.base64URL)")
            }
            switch request.url.path() {
            case "/.well-known/openid-configuration":
                return .json(["issuer": .string(issuer), "authorization_endpoint": .string(issuer + "/authorize"), "token_endpoint": .string(issuer + "/token"), "revocation_endpoint": .string(issuer + "/revoke"), "jwks_uri": .string(issuer + "/jwks")])
            case "/jwks": return me.keysAvailable.withLock { $0 } ? .json(jwks) : .init(status: 503)
            case "/revoke": return .init()
            case "/token":
                if request.form["grant_type"] == "refresh_token", let code = me.refreshError.withLock({ $0 }) { return .json(["error": .string(code)], status: 400) }
                let first = request.form["grant_type"] == "authorization_code"
                return .json([
                    "access_token": first ? "access-1" : "access-2", "refresh_token": first ? "refresh-1" : "refresh-2", "token_type": "Bearer",
                    // The first token is already inside the refresh window.
                    "expires_in": first ? 60 : 3600, "scope": .string(me.scope.withLock { $0 }), "id_token": idToken(request.form["client_id"]!),
                ])
            default: return .init(status: 404)
            }
        }
        weakSelf = self
    }

    /// Plays the part of the user's browser: consents, then follows the redirect to the loopback listener.
    func auth(callback: @escaping @Sendable (inout [String: String]) -> Void = { _ in }) -> ChatGPTAuth {
        ChatGPTAuth(store: store, hostID: "urn:uuid:test", http: server.client, issuer: server.baseURL.absoluteString) { [self] url in
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!
            let query = Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value!) })
            authorizeQuery.withLock { $0 = query }
            nonce.withLock { $0 = query["nonce"]! }
            var reply = ["code": "code-1", "state": query["state"]!, "client_id": query["client_id"] == "dynamic_agent_client" ? "oaiapp_1" : query["client_id"]!]
            callback(&reply)
            let target = URL(string: query["redirect_uri"]! + "?" + ChatGPTAuth.form(reply))!
            Task { _ = try? await URLSession.shared.data(from: target) }
            return true
        }
    }

    func tokenRequests(_ grant: String) -> [[String: String]] { server.requests.filter { $0.url.path() == "/token" }.map(\.form).filter { $0["grant_type"] == grant } }
}

struct AuthTests {
    @Test func signsInWithPKCEAndVerifiesIdentity() async throws {
        let issuer = try Issuer(), auth = issuer.auth()
        let account = try await auth.signIn()
        #expect(account.clientID == "oaiapp_1" && account.email == "me@example.com" && account.canUsePlan)

        let query = issuer.authorizeQuery.withLock { $0 }
        #expect(query["client_id"] == "dynamic_agent_client" && query["agent_name_hint"] == "Desktop Assistant" && query["ext_agent_host_id"] == "urn:uuid:test")
        #expect(query["code_challenge_method"] == "S256" && query["resource"] == "https://api.openai.com/v1")
        #expect(query["redirect_uri"]?.hasPrefix("http://127.0.0.1:") == true && query["redirect_uri"]?.hasSuffix("/auth/callback") == true)
        let exchange = try #require(issuer.tokenRequests("authorization_code").first)
        #expect(exchange["client_id"] == "oaiapp_1" && exchange["code"] == "code-1" && exchange["redirect_uri"] == query["redirect_uri"])
        #expect(exchange["code_verifier"]?.count == 43)

        // Signing in again reuses the registration instead of creating another app.
        _ = try await auth.signIn()
        let again = issuer.authorizeQuery.withLock { $0 }
        #expect(again["client_id"] == "oaiapp_1" && again["agent_name_hint"] == nil && again["login_hint"] == "me@example.com" && again["prompt"] == nil)
        #expect(try await auth.accounts().accounts.count == 1)
    }

    @Test func refreshesOnceAndPersistsTheRotatedToken() async throws {
        let issuer = try Issuer(), auth = issuer.auth()
        try await auth.signIn()
        async let a = auth.accessToken()
        async let b = auth.accessToken()
        #expect(try await [a, b] == ["access-2", "access-2"])
        #expect(issuer.tokenRequests("refresh_token").count == 1)
        // A relaunched app continues with the stored replacement.
        #expect(try await issuer.auth().accessToken() == "access-2")
        #expect(issuer.tokenRequests("refresh_token").count == 1)
    }

    @Test func keyOutageDuringRefreshDoesNotLoseTheSession() async throws {
        let issuer = try Issuer(), auth = issuer.auth()
        try await auth.signIn()
        issuer.keysAvailable.withLock { $0 = false }
        let error = await #expect(throws: ProviderError.self) { try await auth.accessToken() }
        #expect(error?.retryable == true)
        issuer.keysAvailable.withLock { $0 = true }
        #expect(try await auth.accessToken() == "access-2")
        #expect(issuer.tokenRequests("refresh_token").count == 1)
    }

    @Test func revokedSessionAsksForSignIn() async throws {
        let issuer = try Issuer(), auth = issuer.auth()
        try await auth.signIn()
        issuer.refreshError.withLock { $0 = "refresh_token_invalidated" }
        let error = await #expect(throws: ProviderError.self) { try await auth.accessToken() }
        #expect(error?.recovery == .signIn)
        #expect(try await auth.accounts().active?.isSignedIn == false)
    }

    @Test func declinedPlanUsageIsNotTreatedAsAccess() async throws {
        let issuer = try Issuer(), auth = issuer.auth()
        issuer.scope.withLock { $0 = "openid profile email offline_access" }
        let account = try await auth.signIn()
        #expect(account.isSignedIn && !account.canUsePlan)
        let error = await #expect(throws: ProviderError.self) { try await auth.accessToken() }
        #expect(error?.code == "plan_not_granted")
        _ = try? await auth.signIn()
        #expect(issuer.authorizeQuery.withLock { $0["prompt"] } == "consent")
    }

    @Test func rejectsDeniedMismatchedAndForgedCallbacks() async throws {
        let issuer = try Issuer()
        let denied = await #expect(throws: ProviderError.self) { try await issuer.auth { $0 = ["error": "access_denied", "state": $0["state"]!] }.signIn() }
        #expect(denied?.code == "access_denied")
        await #expect(throws: ProviderError.self) { try await issuer.auth { $0["iss"] = "https://evil.test" }.signIn() }
        await #expect(throws: ProviderError.self) { try await issuer.auth { $0["client_id"] = nil }.signIn() }

        // A callback with the wrong state is ignored, so sign-in keeps waiting until the user cancels.
        let auth = issuer.auth { $0["state"] = "forged" }
        let task = Task { try await auth.signIn() }
        try await Task.sleep(for: .milliseconds(300))
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(issuer.tokenRequests("authorization_code").isEmpty)
    }

    @Test func anotherUserCannotReplaceTheSavedAccount() async throws {
        let issuer = try Issuer(), auth = issuer.auth()
        try await auth.signIn()
        issuer.subject.withLock { $0 = "user-2" }
        let error = await #expect(throws: ProviderError.self) { try await auth.signIn() }
        #expect(error?.code == "account_mismatch")
        #expect(try await auth.accounts().active?.subject == "user-1")
    }

    @Test func signOutRevokesAndForgetsTokens() async throws {
        let issuer = try Issuer(), auth = issuer.auth()
        try await auth.signIn()
        #expect(try await auth.signOut())
        #expect(issuer.server.requests.last?.form["token"] == "refresh-1")
        let data = try issuer.store.read("chatgpt-accounts")
        let stored = String(decoding: try #require(data), as: UTF8.self)
        #expect(!stored.contains("refresh-1") && !stored.contains("access-1") && stored.contains("oaiapp_1"))
    }

    @Test func rejectsTamperedTokens() async throws {
        let issuer = try Issuer()
        _ = try await issuer.auth().signIn()
        let active = try await issuer.auth().accounts().active
        let account = try #require(active)
        let keys = try await issuer.server.client.json(URLRequest(url: issuer.server.baseURL.appending(path: "jwks")))
        let base = issuer.server.baseURL.absoluteString, token = try #require(account.idToken), nonce = issuer.nonce.withLock { $0 }
        func verify(_ token: String, audience: String = "oaiapp_1", nonce: String?, now: Date = Date()) throws {
            _ = try IDTokenVerifier.verify(token, keys: keys, issuer: base, audience: audience, nonce: nonce, now: now)
        }
        try verify(token, nonce: nonce)
        #expect(throws: ProviderError.self) { try verify(token, audience: "someone-else", nonce: nonce) }
        #expect(throws: ProviderError.self) { try verify(token, nonce: "other") }
        #expect(throws: ProviderError.self) { try verify(token, nonce: nonce, now: Date().addingTimeInterval(7200)) }
        var parts = token.components(separatedBy: ".")
        parts[1] = try (["sub": "admin"] as JSONValue).data().base64URL
        #expect(throws: ProviderError.self) { try verify(parts.joined(separator: "."), nonce: nonce) }
        parts = token.components(separatedBy: ".")
        parts[0] = try (["alg": "none", "kid": "k1"] as JSONValue).data().base64URL
        #expect(throws: ProviderError.self) { try verify(parts.joined(separator: "."), nonce: nonce) }
    }
}
