import CryptoKit
import Foundation

/// "Sign in with ChatGPT" for open source apps. The owner approves it on OpenAI's
/// page, and requests count toward their plan. This is OpenAI's documented way:
/// the app registers itself there once and gets its own client ID.
/// https://developers.openai.com/siwc/token-sharing-open-source/sign-in
struct ChatGPTPlan: Codable, Equatable, Sendable {
    var client: String
    var access: String
    var refresh: String?
    var identity: String?
    var expires: Date

    static let issuer = "https://auth.openai.com", resource = "https://api.openai.com/v1"
    static let newcomer = "dynamic_agent_client", needed = "chatgpt.tokens.use.direct"
    static let scope = "openid profile email offline_access resource.invoke chatgpt.tokens.use.direct"

    static func address(callback: String, state: String, nonce: String, verifier: String, host: String, returning: ChatGPTPlan?) -> URL {
        var fields = [("client_id", returning?.client ?? newcomer), ("ext_agent_host_id", host), ("response_type", "code"),
                      ("redirect_uri", callback), ("scope", scope), ("resource", resource), ("state", state), ("nonce", nonce),
                      ("code_challenge_method", "S256"), ("code_challenge", challenge(verifier))]
        if let returning { if let identity = returning.identity { fields.append(("id_token_hint", identity)) } } else { fields.append(("agent_name_hint", "Kestrel")) }
        var url = URLComponents(string: issuer + "/api/accounts/authorize")!
        url.percentEncodedQuery = form(fields)
        return url.url!
    }
    static func challenge(_ verifier: String) -> String { Data(SHA256.hash(data: Data(verifier.utf8))).base64URL }
    static func form(_ fields: [(String, String)]) -> String {
        let plain = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        return fields.map { $0.0 + "=" + ($0.1.addingPercentEncoding(withAllowedCharacters: plain) ?? "") }.joined(separator: "&")
    }
    /// What came back to the phone after the owner approved.
    static func code(_ fields: [String: String], state: String) throws -> (code: String, client: String) {
        guard fields["state"] == state else { throw GlideError.account("Sign-in didn’t match this request. Try again.") }
        guard let code = fields["code"], !code.isEmpty else { throw GlideError.account("Sign-in wasn’t approved.") }
        guard let client = fields["client_id"], !client.isEmpty, client != newcomer else { throw GlideError.account("ChatGPT didn’t finish registering this app. Try again.") }
        return (code, client)
    }
    static func read(_ data: Data, client: String, before: ChatGPTPlan? = nil, at date: Date = Date()) throws -> Self {
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any], let access = json["access_token"] as? String, !access.isEmpty else {
            throw GlideError.account("ChatGPT didn’t finish the sign-in. Try again.")
        }
        if let scope = json["scope"] as? String, !scope.split(separator: " ").contains(Substring(needed)) {
            throw GlideError.account("ChatGPT didn’t allow this app to use your plan.")
        }
        return Self(client: client, access: access, refresh: json["refresh_token"] as? String ?? before?.refresh,
                    identity: json["id_token"] as? String ?? before?.identity, expires: date.addingTimeInterval(json["expires_in"] as? Double ?? 3600))
    }
    /// The answer to this sign-in and no other.
    func carries(nonce: String) -> Bool {
        guard let identity else { return false }
        let parts = identity.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, let data = Data(base64URL: String(parts[1])), let claims = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return false }
        let audience = claims["aud"] as? [String] ?? (claims["aud"] as? String).map { [$0] } ?? []
        return claims["nonce"] as? String == nonce && claims["iss"] as? String == Self.issuer && audience.contains(client)
    }
}
extension Data {
    var base64URL: String { base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "") }
    init?(base64URL text: String) {
        var text = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while text.count % 4 != 0 { text += "=" }
        self.init(base64Encoded: text)
    }
}

/// Holds the sign-in and renews it. A refresh token works once, so renewals wait
/// for each other.
actor ChatGPTPlanDesk {
    static let shared = ChatGPTPlanDesk()
    private let slot = ProviderKind.chatGPT.rawValue
    private var renewal: Task<ChatGPTPlan, Error>?
    private let http = URLSession(configuration: .ephemeral)

    var plan: ChatGPTPlan? { ProviderVault.data(slot).flatMap { try? JSONDecoder().decode(ChatGPTPlan.self, from: $0) } }
    /// Stays the same for this phone, and says nothing about it.
    static func host() throws -> String {
        if let data = ProviderVault.data("host"), let known = String(data: data, encoding: .utf8) { return known }
        let new = "urn:uuid:" + UUID().uuidString.lowercased()
        try ProviderVault.write(Data(new.utf8), "host")
        return new
    }
    func finish(code: String, client: String, verifier: String, callback: String, nonce: String) async throws {
        let data = try await post([("grant_type", "authorization_code"), ("client_id", client), ("code", code), ("code_verifier", verifier),
                                   ("redirect_uri", callback), ("resource", ChatGPTPlan.resource)])
        let plan = try ChatGPTPlan.read(data, client: client)
        guard plan.carries(nonce: nonce) else { throw GlideError.account("Sign-in didn’t match this request. Try again.") }
        try ProviderVault.write(try JSONEncoder().encode(plan), slot)
    }
    /// `rejected` is a token the service just turned down.
    func token(rejected: String? = nil) async throws -> String {
        guard let plan else { throw ProviderFault(kind: .key, code: "signed-out") }
        if plan.access != rejected, plan.expires.timeIntervalSinceNow > 120 { return plan.access }
        if let renewal { return try await renewal.value.access }
        let task = Task { try await renew(plan) }
        renewal = task
        defer { renewal = nil }
        return try await task.value.access
    }
    private func renew(_ plan: ChatGPTPlan) async throws -> ChatGPTPlan {
        guard let refresh = plan.refresh else { throw ProviderFault(kind: .key, code: "no-refresh") }
        let data: Data
        do { data = try await post([("grant_type", "refresh_token"), ("client_id", plan.client), ("refresh_token", refresh), ("resource", ChatGPTPlan.resource)]) } catch let fault as ProviderFault where fault.kind == .key {
            try? ProviderVault.clear(slot)
            throw fault
        }
        let next = try ChatGPTPlan.read(data, client: plan.client, before: plan)
        // Signed out meanwhile: don't bring it back.
        guard ProviderVault.data(slot) != nil else { throw ProviderFault(kind: .key, code: "signed-out") }
        try ProviderVault.write(try JSONEncoder().encode(next), slot)
        return next
    }
    private func post(_ fields: [(String, String)]) async throws -> Data {
        var request = URLRequest(url: URL(string: ChatGPTPlan.issuer + "/api/accounts/oauth/token")!, timeoutInterval: 20)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data(ChatGPTPlan.form(fields).utf8)
        let (data, response) = try await http.data(for: request)
        switch (response as? HTTPURLResponse)?.statusCode ?? 0 {
        case 200: return data
        case 400, 401, 403: throw ProviderFault(kind: .key, code: "sign-in")
        case let status: throw ProviderFault(kind: .service, code: "HTTP \(status)")
        }
    }
}
