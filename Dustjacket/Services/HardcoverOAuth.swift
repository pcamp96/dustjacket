import CryptoKit
import Foundation
import Security

// MARK: - Configuration

/// Sign in with Hardcover (OAuth 2.0 authorization code + PKCE, public client). See docs/OAUTH.md.
/// Pure and unit-testable: the network goes through an injected `HTTPTransport`.
struct HardcoverOAuth: Sendable {
    struct Endpoints: Sendable, Equatable {
        var issuer: String
        var authorize: URL
        var token: URL
        var revoke: URL

        /// Used when discovery cannot be read.
        static let fallback = Endpoints(
            issuer: "https://api.hardcover.app",
            authorize: URL(string: "https://hardcover.app/oauth2/authorize")!,
            token: URL(string: "https://api.hardcover.app/oauth2/token")!,
            revoke: URL(string: "https://api.hardcover.app/oauth2/revoke")!
        )
    }

    static let clientId = "c4e6943c-26ad-47ee-be93-7ae30e8e65af"
    static let redirectURI = "dustjacket://oauth/callback"
    static let callbackScheme = "dustjacket"
    static let expectedIssuer = "https://api.hardcover.app"
    static let discoveryURL = URL(string: "https://api.hardcover.app/.well-known/oauth-authorization-server")!
    /// Every scope the registered app allows. Hardcover does not imply scopes, so all are requested.
    static let scopes = [
        "read:me", "read:account", "read:catalog", "read:library", "read:journal", "read:lists", "read:goals",
        "write:library", "write:reviews", "write:lists", "write:goals", "write:catalog:append",
        "offline_access", "openid"
    ]

    let transport: any HTTPTransport

    init(transport: any HTTPTransport = URLSession.shared) {
        self.transport = transport
    }

    // MARK: Errors

    enum OAuthError: LocalizedError, Equatable {
        /// The user closed the sign-in sheet.
        case cancelled
        /// The user declined, or Hardcover returned an authorization error.
        case denied(String?)
        /// The callback's `state` did not match the request (possible CSRF). Rejected.
        case invalidState
        /// The callback's `iss` was missing or not Hardcover's (mix-up protection). Rejected.
        case invalidIssuer
        case missingCode
        /// The code or refresh token is no longer valid. For a refresh, the session has ended.
        case invalidGrant
        /// Any other OAuth error response (`error` code and description).
        case server(code: String, description: String?)
        /// The request never reached Hardcover (offline). Safe to try again.
        case notSent
        /// The request may have reached Hardcover but no answer was read (timeout, dropped connection,
        /// 5xx). For a refresh this is ambiguous: the old refresh token may already be spent.
        case ambiguous
        case invalidResponse

        var errorDescription: String? {
            switch self {
            case .cancelled: return "Sign-in was cancelled."
            case .denied(let description): return description ?? "Hardcover did not allow access."
            case .invalidState, .invalidIssuer: return "The sign-in response could not be verified. Please try again."
            case .missingCode: return "Hardcover did not return a sign-in code. Please try again."
            case .invalidGrant: return "Session expired, sign in again."
            case .server(_, let description): return description ?? "Hardcover could not complete sign-in."
            case .notSent: return "Could not reach Hardcover. Check your connection and try again."
            case .ambiguous: return "Hardcover did not answer in time. Please try again."
            case .invalidResponse: return "Hardcover sent an unexpected response."
            }
        }
    }

    // MARK: Discovery

    /// Endpoints from Hardcover's discovery document, or the documented constants when it cannot be read
    /// or names a different issuer.
    func discoverEndpoints() async -> Endpoints {
        var request = URLRequest(url: Self.discoveryURL)
        request.timeoutInterval = 10
        guard let (data, response) = try? await transport.send(request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              json["issuer"] as? String == Self.expectedIssuer,
              let authorize = (json["authorization_endpoint"] as? String).flatMap(URL.init(string:)),
              let token = (json["token_endpoint"] as? String).flatMap(URL.init(string:)),
              authorize.scheme == "https", token.scheme == "https" else {
            return .fallback
        }
        let revoke = (json["revocation_endpoint"] as? String).flatMap(URL.init(string:)) ?? Endpoints.fallback.revoke
        return Endpoints(issuer: Self.expectedIssuer, authorize: authorize, token: token, revoke: revoke)
    }

    // MARK: PKCE

    /// 32 random bytes (256 bits), base64url without padding: a 43-character verifier.
    static func makeCodeVerifier() -> String {
        base64URL(randomBytes(count: 32))
    }

    /// `base64url(SHA256(verifier))` (RFC 7636 S256).
    static func codeChallenge(for verifier: String) -> String {
        base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
    }

    static func makeState() -> String {
        base64URL(randomBytes(count: 16))
    }

    static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private static func randomBytes(count: Int) -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        let status = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        precondition(status == errSecSuccess, "SecRandomCopyBytes failed")
        return Data(bytes)
    }

    // MARK: Authorize

    /// One sign-in attempt: the URL to open plus the secrets to check the callback against.
    struct AuthorizationRequest: Sendable {
        let url: URL
        let state: String
        let codeVerifier: String
    }

    static func authorizationRequest(
        endpoints: Endpoints = .fallback,
        state: String = makeState(),
        codeVerifier: String = makeCodeVerifier()
    ) -> AuthorizationRequest {
        var components = URLComponents(url: endpoints.authorize, resolvingAgainstBaseURL: false)!
        components.queryItems = [
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "client_id", value: clientId),
            URLQueryItem(name: "redirect_uri", value: redirectURI),
            URLQueryItem(name: "scope", value: scopes.joined(separator: " ")),
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "code_challenge", value: codeChallenge(for: codeVerifier)),
            URLQueryItem(name: "code_challenge_method", value: "S256")
        ]
        // URLComponents leaves `+` and `:` alone; encode the space as %20 (it already does).
        return AuthorizationRequest(url: components.url!, state: state, codeVerifier: codeVerifier)
    }

    // MARK: Callback

    /// Validates `dustjacket://oauth/callback?code=..&state=..&iss=..` and returns the code.
    /// The state must match, and `iss` must be Hardcover's (RFC 9207), checked before anything else is trusted.
    static func authorizationCode(from callback: URL, expectedState: String, expectedIssuer: String = expectedIssuer) throws -> String {
        guard let components = URLComponents(url: callback, resolvingAgainstBaseURL: false),
              callback.scheme == callbackScheme, components.host == "oauth", components.path == "/callback" else {
            throw OAuthError.invalidResponse
        }
        let items = Dictionary((components.queryItems ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { first, _ in first })
        guard let state = items["state"], constantTimeEquals(state, expectedState) else {
            throw OAuthError.invalidState
        }
        guard items["iss"] == expectedIssuer else {
            throw OAuthError.invalidIssuer
        }
        if let error = items["error"] {
            if error == "access_denied" { throw OAuthError.denied(items["error_description"]) }
            throw OAuthError.server(code: error, description: items["error_description"])
        }
        guard let code = items["code"], !code.isEmpty else { throw OAuthError.missingCode }
        return code
    }

    private static func constantTimeEquals(_ a: String, _ b: String) -> Bool {
        let x = Array(a.utf8), y = Array(b.utf8)
        guard x.count == y.count else { return false }
        return zip(x, y).reduce(0) { $0 | ($1.0 ^ $1.1) } == 0
    }

    // MARK: Tokens

    struct TokenResponse: Decodable, Sendable, Equatable {
        let access_token: String
        let refresh_token: String?
        let expires_in: Double?
        let scope: String?
        let token_type: String?
    }

    /// Exchanges the authorization code for tokens.
    func exchange(code: String, codeVerifier: String, endpoints: Endpoints = .fallback) async throws -> TokenResponse {
        try await tokenRequest(endpoints.token, form: [
            "grant_type": "authorization_code",
            "code": code,
            "redirect_uri": Self.redirectURI,
            "client_id": Self.clientId,
            "code_verifier": codeVerifier
        ])
    }

    /// Exchanges a refresh token for a new pair. Refresh tokens rotate: the old one is spent once this succeeds.
    func refresh(refreshToken: String, endpoints: Endpoints = .fallback) async throws -> TokenResponse {
        try await tokenRequest(endpoints.token, form: [
            "grant_type": "refresh_token",
            "refresh_token": refreshToken,
            "client_id": Self.clientId
        ])
    }

    /// Best effort. Hardcover answers 200 even for an unknown token.
    func revoke(token: String, endpoints: Endpoints = .fallback) async {
        var request = Self.formRequest(endpoints.revoke, form: ["token": token, "client_id": Self.clientId])
        request.timeoutInterval = 10
        _ = try? await transport.send(request)
    }

    private func tokenRequest(_ url: URL, form: [String: String]) async throws -> TokenResponse {
        let request = Self.formRequest(url, form: form)
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await transport.send(request)
        } catch {
            throw Self.isNotSent(error) ? OAuthError.notSent : OAuthError.ambiguous
        }
        guard let http = response as? HTTPURLResponse else { throw OAuthError.invalidResponse }
        if http.statusCode >= 500 { throw OAuthError.ambiguous }
        guard (200...299).contains(http.statusCode) else {
            // `{"error":"invalid_grant"}` (checked live on 2026-10-10 with an invalid code and refresh token).
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            let code = json?["error"] as? String ?? "http_\(http.statusCode)"
            if code == "invalid_grant" { throw OAuthError.invalidGrant }
            throw OAuthError.server(code: code, description: json?["error_description"] as? String)
        }
        do {
            let decoded = try JSONDecoder().decode(TokenResponse.self, from: data)
            guard !decoded.access_token.isEmpty else { throw OAuthError.invalidResponse }
            return decoded
        } catch {
            // A 200 whose body could not be read: the grant was probably used. Treat as ambiguous.
            throw OAuthError.ambiguous
        }
    }

    private static func formRequest(_ url: URL, form: [String: String]) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.timeoutInterval = 30
        request.httpBody = Data(formEncode(form).utf8)
        return request
    }

    static func formEncode(_ form: [String: String]) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return form.sorted { $0.key < $1.key }
            .map { "\($0.key)=\($0.value.addingPercentEncoding(withAllowedCharacters: allowed) ?? "")" }
            .joined(separator: "&")
    }

    /// Failures raised before a connection was opened.
    static func isNotSent(_ error: Error) -> Bool {
        let codes: Set<URLError.Code> = [.notConnectedToInternet, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed, .dataNotAllowed, .internationalRoamingOff]
        if let urlError = error as? URLError { return codes.contains(urlError.code) }
        let ns = error as NSError
        return ns.domain == NSURLErrorDomain && codes.contains(URLError.Code(rawValue: ns.code))
    }
}
