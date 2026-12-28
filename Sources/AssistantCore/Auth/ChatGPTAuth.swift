import Foundation

public struct ChatGPTAccount: Codable, Sendable, Equatable, Identifiable {
    /// Issued by OpenAI during sign-in and bound to one user and workspace.
    public let clientID: String
    public var subject: String?
    public var email: String?
    public var name: String?
    public var scopes: [String] = []
    var accessToken: String?
    var refreshToken: String?
    var idToken: String?
    var expiresAt: Date?
    /// Set while a rotated ID token has been stored but not yet verified.
    var needsIdentityCheck = false

    public var id: String { clientID }
    public var label: String { email ?? name ?? "ChatGPT account" }
    public var isSignedIn: Bool { refreshToken != nil || (accessToken != nil && (expiresAt ?? .distantPast) > Date()) }
    public var canUsePlan: Bool { isSignedIn && scopes.contains(ChatGPTAuth.planScope) }
}

public struct ChatGPTAccounts: Codable, Sendable, Equatable {
    public var accounts: [ChatGPTAccount] = []
    public var activeID: String?

    public init() {}
    public var active: ChatGPTAccount? { accounts.first { $0.clientID == activeID } }
}

public protocol SecretStore: Sendable {
    func read(_ name: String) throws -> Data?
    func write(_ data: Data?, name: String) throws
}

/// "Sign in with ChatGPT" for locally run personal and open-source apps, with optional plan usage.
/// https://developers.openai.com/siwc/token-sharing-open-source
///
/// The user signs in and consents in their own browser. The app never sees a password and never reads
/// credentials belonging to ChatGPT, Codex or a browser.
public actor ChatGPTAuth {
    public static let planScope = "chatgpt.tokens.use.direct"
    public static let usageSettingsURL = URL(string: "https://chatgpt.com/settings/usage")!
    static let appName = "Desktop Assistant"
    static let resource = "https://api.openai.com/v1"
    static let scope = "openid profile email offline_access resource.invoke \(planScope)"
    private static let storeName = "chatgpt-accounts"

    private let issuer: String
    private let http: HTTPClient
    private let store: any SecretStore
    private let hostID: String
    private let openBrowser: @Sendable (URL) async -> Bool
    private var saved: ChatGPTAccounts?
    private var refreshing: Task<String, Error>?

    public init(store: any SecretStore, hostID: String, http: HTTPClient = HTTPClient(), issuer: String = "https://auth.openai.com", openBrowser: @escaping @Sendable (URL) async -> Bool) {
        self.store = store
        self.hostID = hostID
        self.http = http
        self.issuer = issuer
        self.openBrowser = openBrowser
    }

    public func accounts() throws -> ChatGPTAccounts {
        if let saved { return saved }
        let loaded = try store.read(Self.storeName).map { try JSONDecoder().decode(ChatGPTAccounts.self, from: $0) } ?? ChatGPTAccounts()
        saved = loaded
        return loaded
    }

    private func save(_ accounts: ChatGPTAccounts) throws {
        try store.write(try JSONEncoder().encode(accounts), name: Self.storeName)
        saved = accounts
    }

    private func upsert(_ account: ChatGPTAccount, makeActive: Bool) throws {
        var all = try accounts()
        if let index = all.accounts.firstIndex(where: { $0.clientID == account.clientID }) { all.accounts[index] = account } else { all.accounts.append(account) }
        if makeActive { all.activeID = account.clientID }
        try save(all)
    }

    public func select(_ clientID: String) throws {
        var all = try accounts()
        guard all.accounts.contains(where: { $0.clientID == clientID }) else { return }
        all.activeID = clientID
        try save(all)
    }

    // MARK: Sign in

    /// Reuses the active account's registration unless a different account is requested.
    @discardableResult
    public func signIn(differentAccount: Bool = false) async throws -> ChatGPTAccount {
        let previous = differentAccount ? nil : try accounts().active
        let endpoints = try await discover()
        let state = PKCE.randomToken(), nonce = PKCE.randomToken(), pkce = PKCE()
        let listener = try LoopbackListener(state: state)
        try await listener.start()
        defer { listener.stop() }

        var query = [
            "client_id": previous?.clientID ?? "dynamic_agent_client",
            "ext_agent_host_id": hostID,
            "response_type": "code",
            "redirect_uri": listener.redirectURI,
            "scope": Self.scope,
            "resource": Self.resource,
            "state": state,
            "nonce": nonce,
            "code_challenge_method": "S256",
            "code_challenge": pkce.challenge,
        ]
        if let previous {
            query["login_hint"] = previous.email
            // Signed in but without plan permission means consent was declined earlier; ask for it again.
            if previous.isSignedIn, !previous.canUsePlan { query["prompt"] = "consent" }
        } else {
            query["agent_name_hint"] = Self.appName
        }
        guard await openBrowser(URL(string: endpoints.authorize + "?" + Self.form(query))!) else {
            throw ProviderError(code: "browser_unavailable", message: "Your browser couldn’t be opened.")
        }

        let callback = try await listener.callback()
        if let issuer = callback["iss"], issuer != self.issuer { throw Self.incomplete }
        if let error = callback["error"] {
            throw ProviderError(code: error, message: error == "access_denied" ? "Sign-in was cancelled. Nothing was connected." : "ChatGPT couldn’t complete sign-in (\(error)).")
        }
        let clientID = callback["client_id"] ?? previous?.clientID
        guard let code = callback["code"], !code.isEmpty, let clientID, clientID != "dynamic_agent_client",
              clientID.range(of: "^[A-Za-z0-9_-]{1,200}$", options: .regularExpression) != nil,
              previous == nil || previous?.clientID == clientID else { throw Self.incomplete }

        // Keep the registration even if the one-time code fails, so a retry doesn't register the app again.
        var account = previous ?? ChatGPTAccount(clientID: clientID)
        if previous == nil { try upsert(account, makeActive: false) }

        let tokens = try await tokenRequest(endpoints.token, [
            "grant_type": "authorization_code", "client_id": clientID, "code": code, "code_verifier": pkce.verifier,
            "redirect_uri": listener.redirectURI, "resource": Self.resource,
        ])
        guard let idToken = tokens["id_token"]?.stringValue else { throw Self.incomplete }
        let identity = try await verify(idToken, endpoints: endpoints, clientID: clientID, nonce: nonce)
        guard previous?.subject == nil || previous?.subject == identity.subject else {
            throw ProviderError(code: "account_mismatch", message: "That was a different ChatGPT account. Choose “Use a different account” to add it.")
        }
        try apply(tokens, to: &account)
        account.idToken = idToken
        (account.subject, account.email, account.name) = (identity.subject, identity.email, identity.name)
        try upsert(account, makeActive: true)
        return account
    }

    private static let incomplete = ProviderError(code: "registration_incomplete", message: "ChatGPT didn’t complete sign-in. Try again.")

    private func apply(_ tokens: JSONValue, to account: inout ChatGPTAccount) throws {
        guard let access = tokens["access_token"]?.stringValue, tokens["token_type"]?.stringValue?.lowercased() == "bearer",
              let lifetime = tokens["expires_in"]?.doubleValue, lifetime > 0 else { throw Self.incomplete }
        account.accessToken = access
        account.expiresAt = Date().addingTimeInterval(lifetime)
        account.refreshToken = tokens["refresh_token"]?.stringValue ?? account.refreshToken
        if let scope = tokens["scope"]?.stringValue { account.scopes = scope.split(separator: " ").map(String.init) }
    }

    // MARK: Tokens

    /// A valid access token for the active account, refreshed when close to expiry.
    public func accessToken() async throws -> String {
        guard let account = try accounts().active, account.isSignedIn else {
            throw ProviderError(code: "signed_out", message: "Sign in with ChatGPT to use your plan.", recovery: .signIn)
        }
        guard account.scopes.contains(Self.planScope) else {
            throw ProviderError(code: "plan_not_granted", message: "This sign-in doesn’t include permission to use your ChatGPT plan. Sign in again and allow it, or use an API key.", recovery: .signIn)
        }
        if let token = account.accessToken, let expiry = account.expiresAt, expiry.timeIntervalSinceNow > 300, !account.needsIdentityCheck { return token }
        // Refresh tokens rotate, so concurrent callers must share one refresh.
        if let refreshing { return try await refreshing.value }
        let task = Task { try await refresh(account) }
        refreshing = task
        defer { refreshing = nil }
        return try await task.value
    }

    private func refresh(_ original: ChatGPTAccount) async throws -> String {
        var account = original
        let endpoints = try await discover()
        if !account.needsIdentityCheck {
            guard let refreshToken = account.refreshToken else {
                throw ProviderError(code: "signed_out", message: "Your ChatGPT sign-in expired. Sign in again.", recovery: .signIn)
            }
            let tokens: JSONValue
            do {
                tokens = try await tokenRequest(endpoints.token, [
                    "grant_type": "refresh_token", "client_id": account.clientID, "refresh_token": refreshToken, "resource": Self.resource,
                ])
            } catch let error as ProviderError where Self.terminalRefreshCodes.contains(error.code ?? "") {
                account.accessToken = nil
                account.refreshToken = nil
                try upsert(account, makeActive: false)
                throw ProviderError(code: error.code, message: "Your ChatGPT sign-in expired or was disconnected. Sign in again.", recovery: .signIn)
            }
            try apply(tokens, to: &account)
            if let idToken = tokens["id_token"]?.stringValue {
                account.idToken = idToken
                account.needsIdentityCheck = true
            }
            // The old refresh token is already spent, so save its replacement before anything else can fail.
            try upsert(account, makeActive: false)
        }
        if account.needsIdentityCheck, let idToken = account.idToken {
            let identity = try await verify(idToken, endpoints: endpoints, clientID: account.clientID, nonce: nil)
            guard identity.subject == account.subject else {
                throw ProviderError(code: "account_mismatch", message: "ChatGPT returned a different account. Sign in again.", recovery: .signIn)
            }
            account.needsIdentityCheck = false
            try upsert(account, makeActive: false)
        }
        guard let token = account.accessToken else { throw Self.incomplete }
        return token
    }

    private static let terminalRefreshCodes: Set<String> = [
        "invalid_grant", "invalid_refresh_token", "token_expired", "refresh_token_expired", "refresh_token_invalidated", "refresh_token_reused",
    ]

    /// Clears local tokens in every case. Returns false if OpenAI didn't confirm that the session was revoked.
    public func signOut() async throws -> Bool {
        guard var account = try accounts().active else { return true }
        let refreshToken = account.refreshToken
        account.accessToken = nil
        account.refreshToken = nil
        account.idToken = nil
        account.expiresAt = nil
        account.needsIdentityCheck = false
        try upsert(account, makeActive: true)
        guard let refreshToken else { return true }
        guard let revoke = try? await discover().revoke else { return false }
        for attempt in 0..<2 {
            if attempt > 0 { try? await Task.sleep(for: .milliseconds(400)) }
            let request = Self.formRequest(revoke, ["token": refreshToken, "token_type_hint": "refresh_token", "client_id": account.clientID])
            if let (_, response) = try? await http.session.data(for: request), (response as? HTTPURLResponse)?.statusCode == 200 { return true }
        }
        return false
    }

    /// The live list of models, and speeds, that this account may use.
    public func models() async throws -> [ModelInfo] {
        var request = URLRequest(url: URL(string: Self.resource + "/models")!)
        request.setValue("Bearer \(try await accessToken())", forHTTPHeaderField: "Authorization")
        return try ModelCatalog.parsePlanCatalog(try await http.json(request, isPlan: true))
    }

    // MARK: OpenID Connect

    private struct Endpoints { let authorize, token, revoke, keys: String }
    private var endpoints: Endpoints?

    private func discover() async throws -> Endpoints {
        if let endpoints { return endpoints }
        let json = try await http.json(URLRequest(url: URL(string: issuer + "/.well-known/openid-configuration")!))
        func endpoint(_ key: String) throws -> String {
            guard let value = json[key]?.stringValue, value.hasPrefix(issuer + "/") else {
                throw ProviderError(code: "discovery_failed", message: "ChatGPT’s sign-in configuration couldn’t be verified.", retryable: true)
            }
            return value
        }
        guard json["issuer"]?.stringValue == issuer else {
            throw ProviderError(code: "discovery_failed", message: "ChatGPT’s sign-in configuration couldn’t be verified.", retryable: true)
        }
        let found = Endpoints(authorize: try endpoint("authorization_endpoint"), token: try endpoint("token_endpoint"), revoke: try endpoint("revocation_endpoint"), keys: try endpoint("jwks_uri"))
        endpoints = found
        return found
    }

    private func verify(_ idToken: String, endpoints: Endpoints, clientID: String, nonce: String?) async throws -> IDTokenVerifier.Identity {
        let keys = try await http.json(URLRequest(url: URL(string: endpoints.keys)!))
        return try IDTokenVerifier.verify(idToken, keys: keys, issuer: issuer, audience: clientID, nonce: nonce)
    }

    private func tokenRequest(_ url: String, _ fields: [String: String]) async throws -> JSONValue {
        try await http.json(Self.formRequest(url, fields))
    }

    private static func formRequest(_ url: String, _ fields: [String: String]) -> URLRequest {
        var request = URLRequest(url: URL(string: url)!)
        request.httpMethod = "POST"
        request.timeoutInterval = 30
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(form(fields).utf8)
        return request
    }

    static func form(_ fields: [String: String]) -> String {
        let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        return fields.sorted { $0.key < $1.key }
            .map { "\($0.key)=\($0.value.addingPercentEncoding(withAllowedCharacters: unreserved)!)" }.joined(separator: "&")
    }
}
