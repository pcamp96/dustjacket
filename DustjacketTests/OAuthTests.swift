import XCTest
@testable import Dustjacket

/// Sign in with Hardcover, per docs/OAUTH.md. All network goes through `RoutingTransport`.
final class OAuthTests: XCTestCase {
    // MARK: - PKCE

    func testCodeChallengeMatchesRFC7636TestVector() {
        // RFC 7636 Appendix B.
        XCTAssertEqual(
            HardcoverOAuth.codeChallenge(for: "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"),
            "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM"
        )
    }

    func testCodeVerifierHas256BitsAndIsBase64URL() {
        let verifier = HardcoverOAuth.makeCodeVerifier()
        XCTAssertEqual(verifier.count, 43, "32 random bytes, base64url without padding")
        XCTAssertNil(verifier.rangeOfCharacter(from: CharacterSet(charactersIn: "+/=")))
        XCTAssertNotEqual(verifier, HardcoverOAuth.makeCodeVerifier())
    }

    // MARK: - Authorize URL

    func testAuthorizeURLParameters() throws {
        let request = HardcoverOAuth.authorizationRequest(state: "s123", codeVerifier: "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk")
        let components = try XCTUnwrap(URLComponents(url: request.url, resolvingAgainstBaseURL: false))
        XCTAssertEqual(components.scheme, "https")
        XCTAssertEqual(components.host, "hardcover.app")
        XCTAssertEqual(components.path, "/oauth2/authorize")
        let items = Dictionary(uniqueKeysWithValues: (components.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        XCTAssertEqual(items["response_type"], "code")
        XCTAssertEqual(items["client_id"], "c4e6943c-26ad-47ee-be93-7ae30e8e65af")
        XCTAssertEqual(items["redirect_uri"], "dustjacket://oauth/callback")
        XCTAssertEqual(items["state"], "s123")
        XCTAssertEqual(items["code_challenge"], "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
        XCTAssertEqual(items["code_challenge_method"], "S256")
        let scopes = Set((items["scope"] ?? "").split(separator: " ").map(String.init))
        XCTAssertEqual(scopes, Set([
            "read:me", "read:account", "read:catalog", "read:library", "read:journal", "read:lists", "read:goals",
            "write:library", "write:reviews", "write:lists", "write:goals", "write:catalog:append", "offline_access", "openid"
        ]))
        XCTAssertEqual(request.state, "s123")
    }

    // MARK: - Callback validation

    private func callback(_ query: String) -> URL {
        URL(string: "dustjacket://oauth/callback?\(query)")!
    }

    func testValidCallbackReturnsCode() throws {
        let code = try HardcoverOAuth.authorizationCode(
            from: callback("code=abc&state=s1&iss=https%3A%2F%2Fapi.hardcover.app"), expectedState: "s1"
        )
        XCTAssertEqual(code, "abc")
    }

    func testWrongStateIsRejected() {
        XCTAssertThrowsError(try HardcoverOAuth.authorizationCode(
            from: callback("code=abc&state=other&iss=https%3A%2F%2Fapi.hardcover.app"), expectedState: "s1"
        )) { XCTAssertEqual($0 as? HardcoverOAuth.OAuthError, .invalidState) }
        XCTAssertThrowsError(try HardcoverOAuth.authorizationCode(
            from: callback("code=abc&iss=https%3A%2F%2Fapi.hardcover.app"), expectedState: "s1"
        )) { XCTAssertEqual($0 as? HardcoverOAuth.OAuthError, .invalidState) }
    }

    func testWrongOrMissingIssuerIsRejected() {
        XCTAssertThrowsError(try HardcoverOAuth.authorizationCode(
            from: callback("code=abc&state=s1&iss=https%3A%2F%2Fevil.example"), expectedState: "s1"
        )) { XCTAssertEqual($0 as? HardcoverOAuth.OAuthError, .invalidIssuer) }
        XCTAssertThrowsError(try HardcoverOAuth.authorizationCode(
            from: callback("code=abc&state=s1"), expectedState: "s1"
        )) { XCTAssertEqual($0 as? HardcoverOAuth.OAuthError, .invalidIssuer) }
    }

    func testErrorResponseIsReported() {
        XCTAssertThrowsError(try HardcoverOAuth.authorizationCode(
            from: callback("error=access_denied&error_description=No%20thanks&state=s1&iss=https%3A%2F%2Fapi.hardcover.app"),
            expectedState: "s1"
        )) { XCTAssertEqual($0 as? HardcoverOAuth.OAuthError, .denied("No thanks")) }
        XCTAssertThrowsError(try HardcoverOAuth.authorizationCode(
            from: callback("error=server_error&state=s1&iss=https%3A%2F%2Fapi.hardcover.app"), expectedState: "s1"
        )) { XCTAssertEqual($0 as? HardcoverOAuth.OAuthError, .server(code: "server_error", description: nil)) }
        XCTAssertThrowsError(try HardcoverOAuth.authorizationCode(
            from: callback("state=s1&iss=https%3A%2F%2Fapi.hardcover.app"), expectedState: "s1"
        )) { XCTAssertEqual($0 as? HardcoverOAuth.OAuthError, .missingCode) }
        XCTAssertThrowsError(try HardcoverOAuth.authorizationCode(
            from: URL(string: "dustjacket://book/1?code=abc&state=s1&iss=https%3A%2F%2Fapi.hardcover.app")!, expectedState: "s1"
        ))
    }

    // MARK: - Token exchange and refresh

    func testTokenExchangeSendsPKCEFormAndDecodes() async throws {
        let transport = RoutingTransport { request in
            .json(200, #"{"access_token":"hc_at_1","refresh_token":"hc_rt_1","expires_in":604800,"scope":"read:me write:library","token_type":"Bearer"}"#)
        }
        let response = try await HardcoverOAuth(transport: transport).exchange(code: "the code", codeVerifier: "v")
        XCTAssertEqual(response.access_token, "hc_at_1")
        XCTAssertEqual(response.refresh_token, "hc_rt_1")
        XCTAssertEqual(response.expires_in, 604800)

        let request = try XCTUnwrap(transport.requests.first)
        XCTAssertEqual(request.url?.absoluteString, "https://api.hardcover.app/oauth2/token")
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/x-www-form-urlencoded")
        let form = RoutingTransport.form(request)
        XCTAssertEqual(form["grant_type"], "authorization_code")
        XCTAssertEqual(form["code"], "the code")
        XCTAssertEqual(form["redirect_uri"], "dustjacket://oauth/callback")
        XCTAssertEqual(form["client_id"], HardcoverOAuth.clientId)
        XCTAssertEqual(form["code_verifier"], "v")

        let credential = try OAuthCredential(response: response, now: Date(timeIntervalSince1970: 0))
        XCTAssertEqual(credential.expiresAt, Date(timeIntervalSince1970: 604800))
        XCTAssertEqual(credential.scopes, ["read:me", "write:library"])
    }

    func testRefreshDecodingAndErrorMapping() async throws {
        let ok = RoutingTransport { _ in .json(200, #"{"access_token":"hc_at_2","refresh_token":"hc_rt_2","expires_in":10}"#) }
        let refreshed = try await HardcoverOAuth(transport: ok).refresh(refreshToken: "hc_rt_1")
        XCTAssertEqual(refreshed.refresh_token, "hc_rt_2")
        let form = RoutingTransport.form(try XCTUnwrap(ok.requests.first))
        XCTAssertEqual(form["grant_type"], "refresh_token")
        XCTAssertEqual(form["refresh_token"], "hc_rt_1")
        XCTAssertEqual(form["client_id"], HardcoverOAuth.clientId)

        // Live shape (2026-10-10): 400 {"error":"invalid_grant"}.
        await assertOAuthError(.invalidGrant) { _ in .json(400, #"{"error":"invalid_grant"}"#) }
        await assertOAuthError(.ambiguous) { _ in .json(502, "bad gateway") }
        await assertOAuthError(.ambiguous) { _ in .failure(URLError(.timedOut)) }
        await assertOAuthError(.notSent) { _ in .failure(URLError(.notConnectedToInternet)) }
        await assertOAuthError(.server(code: "invalid_client", description: "nope")) { _ in
            .json(401, #"{"error":"invalid_client","error_description":"nope"}"#)
        }
    }

    private func assertOAuthError(
        _ expected: HardcoverOAuth.OAuthError,
        file: StaticString = #filePath, line: UInt = #line,
        _ route: @escaping @Sendable (URLRequest) -> RoutingTransport.Reply
    ) async {
        do {
            _ = try await HardcoverOAuth(transport: RoutingTransport(route)).refresh(refreshToken: "x")
            XCTFail("Expected \(expected)", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? HardcoverOAuth.OAuthError, expected, file: file, line: line)
        }
    }

    // MARK: - Auth session

    private func expiringCredential(access: String = "hc_at_old", refresh: String = "hc_rt_old", expiresIn: TimeInterval = 60) -> Credential {
        .oauth(OAuthCredential(accessToken: access, refreshToken: refresh, expiresAt: Date.now.addingTimeInterval(expiresIn), scopes: []))
    }

    func testFreshTokenIsUsedWithoutRefreshing() async throws {
        let store = InMemoryCredentialStore(expiringCredential(access: "hc_at_fresh", expiresIn: 3600))
        let transport = RoutingTransport.oauth { _ in .json(500, "") }
        let session = AuthSession(store: store, oauth: HardcoverOAuth(transport: transport))
        let token = try await session.validAccessToken()
        XCTAssertEqual(token, "hc_at_fresh")
        XCTAssertEqual(transport.tokenRequestCount, 0)
    }

    func testConcurrentCallersShareOneRefresh() async throws {
        let store = InMemoryCredentialStore(expiringCredential())
        let transport = RoutingTransport.oauth(delay: .milliseconds(150)) { _ in
            .json(200, #"{"access_token":"hc_at_new","refresh_token":"hc_rt_new","expires_in":604800}"#)
        }
        let session = AuthSession(store: store, oauth: HardcoverOAuth(transport: transport))

        let tokens = try await withThrowingTaskGroup(of: String?.self) { group in
            for _ in 0..<10 { group.addTask { try await session.validAccessToken() } }
            var all: [String?] = []
            for try await token in group { all.append(token) }
            return all
        }

        XCTAssertEqual(transport.tokenRequestCount, 1, "N concurrent callers produce one network refresh")
        XCTAssertEqual(Set(tokens.compactMap { $0 }), ["hc_at_new"])
        XCTAssertEqual(tokens.count, 10)
    }

    func testRotatedRefreshTokenIsPersistedBeforeUseAndUsedNext() async throws {
        let store = InMemoryCredentialStore(expiringCredential())
        let counter = Counter()
        let transport = RoutingTransport.oauth { _ in
            let n = counter.next()
            return .json(200, #"{"access_token":"hc_at_\#(n)","refresh_token":"hc_rt_\#(n)","expires_in":60}"#)
        }
        let session = AuthSession(store: store, oauth: HardcoverOAuth(transport: transport))

        let first = try await session.refresh()
        // Persisted before the waiter got it.
        XCTAssertEqual(store.savedRefreshTokens, ["hc_rt_1"])
        XCTAssertEqual(first.refreshToken, "hc_rt_1")

        _ = try await session.refresh()
        let sent = transport.tokenRequests.map { RoutingTransport.form($0)["refresh_token"] }
        XCTAssertEqual(sent, ["hc_rt_old", "hc_rt_1"], "Each refresh uses the newest saved token, never one twice")
        XCTAssertEqual(store.savedRefreshTokens, ["hc_rt_1", "hc_rt_2"])
    }

    @MainActor
    func testInvalidGrantSignsOut() async throws {
        let store = InMemoryCredentialStore(expiringCredential())
        let transport = RoutingTransport.oauth { _ in .json(400, #"{"error":"invalid_grant"}"#) }
        let session = AuthSession(store: store, oauth: HardcoverOAuth(transport: transport))
        let expired = expectation(description: "session expired handler")
        await session.setSessionExpiredHandler { expired.fulfill() }

        do {
            _ = try await session.validAccessToken()
            XCTFail("Expected sessionExpired")
        } catch {
            XCTAssertEqual(error as? AuthSession.AuthError, .sessionExpired)
        }
        await fulfillment(of: [expired], timeout: 2)
        XCTAssertNil(try store.load())
        let has = await session.hasCredential
        XCTAssertFalse(has)
    }

    func testAmbiguousRefreshIsNotRetriedAutomatically() async throws {
        let store = InMemoryCredentialStore(expiringCredential(expiresIn: 60))
        let transport = RoutingTransport.oauth { _ in .failure(URLError(.timedOut)) }
        let session = AuthSession(store: store, oauth: HardcoverOAuth(transport: transport))

        // Not expired yet: the old access token keeps working while the refresh is on hold.
        let first = try await session.validAccessToken()
        XCTAssertEqual(first, "hc_at_old")
        let second = try await session.validAccessToken()
        XCTAssertEqual(second, "hc_at_old")
        XCTAssertEqual(transport.tokenRequestCount, 1, "An unknown outcome is not retried right away")
        guard case .oauth(let kept)? = try store.load() else { return XCTFail("Credential lost") }
        XCTAssertEqual(kept.refreshToken, "hc_rt_old", "Old pair kept")
        XCTAssertTrue(store.saves.isEmpty)
    }

    func testUnauthorizedRefreshesOnceAndRetriesOnce() async throws {
        let store = InMemoryCredentialStore(expiringCredential(access: "hc_at_old", expiresIn: 3600))
        let graphQLCalls = Counter()
        let transport = RoutingTransport.oauth(graphQL: { request in
            let n = graphQLCalls.next()
            let bearer = request.value(forHTTPHeaderField: "Authorization")
            if n == 1 {
                XCTAssertEqual(bearer, "Bearer hc_at_old")
                return .json(401, "{}")
            }
            XCTAssertEqual(bearer, "Bearer hc_at_new")
            return .json(200, #"{"data":{"me":[{"id":7}]}}"#)
        }) { _ in
            .json(200, #"{"access_token":"hc_at_new","refresh_token":"hc_rt_new","expires_in":604800}"#)
        }
        let session = AuthSession(store: store, oauth: HardcoverOAuth(transport: transport))
        let client = GraphQLClient(session: transport, rateLimiter: FakeClock().limiter(), auth: session)

        let me: [IDRow] = try await client.execute(query: "{ me { id } }", variables: nil, responseKeyPath: "me", responseType: [IDRow].self)

        XCTAssertEqual(me.first?.id, 7)
        XCTAssertEqual(graphQLCalls.value, 2)
        XCTAssertEqual(transport.tokenRequestCount, 1)
    }

    func testSecond401AfterRefreshIsUnauthorized() async throws {
        let store = InMemoryCredentialStore(expiringCredential(expiresIn: 3600))
        let transport = RoutingTransport.oauth(graphQL: { _ in .json(401, "{}") }) { _ in
            .json(200, #"{"access_token":"hc_at_new","refresh_token":"hc_rt_new","expires_in":604800}"#)
        }
        let session = AuthSession(store: store, oauth: HardcoverOAuth(transport: transport))
        let client = GraphQLClient(session: transport, rateLimiter: FakeClock().limiter(), auth: session)
        do {
            let _: [IDRow] = try await client.execute(query: "{ me { id } }", variables: nil, responseKeyPath: "me", responseType: [IDRow].self)
            XCTFail("Expected unauthorized")
        } catch GraphQLClientError.unauthorized {
            XCTAssertEqual(transport.graphQLRequestCount, 2, "One retry only")
            XCTAssertEqual(transport.tokenRequestCount, 1, "One refresh only")
        }
    }

    func testPersonalToken401DoesNotRefresh() async throws {
        let store = InMemoryCredentialStore(.personalToken("pat"))
        let transport = RoutingTransport.oauth(graphQL: { _ in .json(401, "{}") }) { _ in .json(500, "") }
        let session = AuthSession(store: store, oauth: HardcoverOAuth(transport: transport))
        let client = GraphQLClient(session: transport, rateLimiter: FakeClock().limiter(), auth: session)
        do {
            let _: [IDRow] = try await client.execute(query: "{ me { id } }", variables: nil, responseKeyPath: "me", responseType: [IDRow].self)
            XCTFail("Expected unauthorized")
        } catch GraphQLClientError.unauthorized {
            XCTAssertEqual(transport.graphQLRequestCount, 1)
            XCTAssertEqual(transport.tokenRequestCount, 0)
        }
    }

    func testSignOutRevokesRefreshTokenAndClears() async throws {
        let store = InMemoryCredentialStore(expiringCredential(refresh: "hc_rt_live", expiresIn: 3600))
        let transport = RoutingTransport.oauth { _ in .json(200, "") }
        let session = AuthSession(store: store, oauth: HardcoverOAuth(transport: transport))
        await session.signOut()
        let revoke = try XCTUnwrap(transport.requests.first { $0.url?.path == "/oauth2/revoke" })
        let form = RoutingTransport.form(revoke)
        XCTAssertEqual(form["token"], "hc_rt_live")
        XCTAssertEqual(form["client_id"], HardcoverOAuth.clientId)
        XCTAssertNil(try store.load())
    }

    // MARK: - Migration

    func testStoredPersonalTokenMigratesToCredential() throws {
        let store = KeychainCredentialStore()
        store.delete()
        defer { store.delete() }
        try KeychainManager.save(token: "legacy-pat")

        XCTAssertEqual(try store.load(), .personalToken("legacy-pat"))
        XCTAssertNil(try KeychainManager.loadToken(), "The old item is moved, not copied")
        XCTAssertEqual(try store.load(), .personalToken("legacy-pat"), "Still there on the next read")
    }

    func testCredentialRoundTripsThroughKeychain() throws {
        let store = KeychainCredentialStore()
        store.delete()
        defer { store.delete() }
        let credential = Credential.oauth(OAuthCredential(accessToken: "a", refreshToken: "r", expiresAt: Date(timeIntervalSince1970: 100), scopes: ["read:me"]))
        try store.save(credential)
        XCTAssertEqual(try store.load(), credential)
        try store.save(.personalToken("newer"))
        XCTAssertEqual(try store.load(), .personalToken("newer"), "Saving again replaces it")
    }

    // MARK: - Locked iPhone

    func testAnUnreadableKeychainItemIsNotAMissingOne() throws {
        XCTAssertNil(try KeychainManager.value(status: errSecItemNotFound, result: nil))
        XCTAssertThrowsError(try KeychainManager.value(status: errSecInteractionNotAllowed, result: nil))
    }

    @MainActor
    func testALockedIPhoneDoesNotEndTheSession() async throws {
        let store = InMemoryCredentialStore(expiringCredential(access: "hc_at_ok", expiresIn: 3600))
        let transport = RoutingTransport.oauth(graphQL: { _ in .json(200, #"{"data":{"me":[{"id":7}]}}"#) }) { _ in .json(500, "") }
        let session = AuthSession(store: store, oauth: HardcoverOAuth(transport: transport))
        let expired = expectation(description: "session expired handler")
        expired.isInverted = true
        await session.setSessionExpiredHandler { expired.fulfill() }
        let client = GraphQLClient(session: transport, rateLimiter: FakeClock().limiter(), auth: session)

        store.isLocked = true
        do {
            let _: [IDRow] = try await client.execute(query: "{ me { id } }", variables: nil, responseKeyPath: "me", responseType: [IDRow].self)
            XCTFail("Expected credentialUnreadable")
        } catch {
            XCTAssertEqual(error as? AuthSession.AuthError, .credentialUnreadable)
            XCTAssertEqual(MutationQueue.classify(error, mutationType: "insert_user_book"), .notSent)
        }
        XCTAssertEqual(transport.graphQLRequestCount, 0)
        await fulfillment(of: [expired], timeout: 0.2)

        store.isLocked = false
        let me: [IDRow] = try await client.execute(query: "{ me { id } }", variables: nil, responseKeyPath: "me", responseType: [IDRow].self)
        XCTAssertEqual(me.first?.id, 7, "The same session works once unlocked")
    }

    func testALockedIPhoneDoesNotSpendTheRefreshToken() async throws {
        let store = InMemoryCredentialStore(expiringCredential(expiresIn: 3600))
        let transport = RoutingTransport.oauth { _ in
            .json(200, #"{"access_token":"hc_at_new","refresh_token":"hc_rt_new","expires_in":604800}"#)
        }
        let session = AuthSession(store: store, oauth: HardcoverOAuth(transport: transport))
        let read = try await session.validAccessToken()
        XCTAssertNotNil(read, "Read before locking")

        store.isLocked = true
        do {
            _ = try await session.refresh()
            XCTFail("Expected credentialUnreadable")
        } catch {
            XCTAssertEqual(error as? AuthSession.AuthError, .credentialUnreadable)
        }
        XCTAssertEqual(transport.tokenRequestCount, 0)

        store.isLocked = false
        let renewed = try await session.refresh()
        XCTAssertEqual(renewed.refreshToken, "hc_rt_new")
    }

    func testGoingOfflineAfterA401IsNotAnExpiredSession() async throws {
        let store = InMemoryCredentialStore(expiringCredential(expiresIn: 3600))
        let transport = RoutingTransport.oauth(graphQL: { _ in .json(401, "{}") }) { _ in .failure(URLError(.notConnectedToInternet)) }
        let session = AuthSession(store: store, oauth: HardcoverOAuth(transport: transport))
        let client = GraphQLClient(session: transport, rateLimiter: FakeClock().limiter(), auth: session)
        do {
            let _: [IDRow] = try await client.execute(query: "{ me { id } }", variables: nil, responseKeyPath: "me", responseType: [IDRow].self)
            XCTFail("Expected an offline error")
        } catch {
            XCTAssertEqual((error as? URLError)?.code, .notConnectedToInternet)
            XCTAssertEqual(MutationQueue.classify(error, mutationType: "insert_user_book"), .notSent)
        }
        let kept = await session.hasCredential
        XCTAssertTrue(kept)
    }

    // MARK: - Routing and queue

    func testDeepLinkRouterIgnoresOAuthCallbacks() {
        let url = URL(string: "dustjacket://oauth/callback?code=1&state=2")!
        XCTAssertTrue(DustjacketDeepLink.isOAuthCallback(url))
        XCTAssertNil(DustjacketDeepLink.bookID(from: url))
        XCTAssertFalse(DustjacketDeepLink.isOAuthCallback(DustjacketDeepLink.bookURL(id: 3)))
    }

    func testQueueClassifiesAuthErrors() {
        XCTAssertEqual(MutationQueue.classify(AuthSession.AuthError.sessionExpired, mutationType: "insert_user_book"), .unauthorized)
        XCTAssertEqual(MutationQueue.classify(AuthSession.AuthError.refreshUnavailable, mutationType: "insert_reading_journal"), .notSent)
        XCTAssertFalse(MutationQueue.mayHaveApplied(AuthSession.AuthError.refreshUnavailable))
    }
}

// MARK: - Helpers

private struct IDRow: Decodable { let id: Int }

final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func next() -> Int { lock.withLock { count += 1; return count } }
}

final class InMemoryCredentialStore: CredentialStore, @unchecked Sendable {
    private let lock = NSLock()
    private var credential: Credential?
    private(set) var saves: [Credential] = []
    private var locked = false
    /// Reads and saves fail, as in the Keychain while the iPhone is locked.
    var isLocked: Bool {
        get { lock.withLock { locked } }
        set { lock.withLock { locked = newValue } }
    }

    init(_ credential: Credential?) {
        self.credential = credential
    }

    var savedRefreshTokens: [String] {
        lock.withLock {
            saves.compactMap { if case .oauth(let c) = $0 { c.refreshToken } else { nil } }
        }
    }

    func load() throws -> Credential? {
        try lock.withLock {
            if locked { throw KeychainError.unreadable(errSecInteractionNotAllowed) }
            return credential
        }
    }
    func save(_ credential: Credential) throws {
        try lock.withLock {
            if locked { throw KeychainError.saveFailed(errSecInteractionNotAllowed) }
            self.credential = credential
            saves.append(credential)
        }
    }
    func delete() { lock.withLock { credential = nil } }
}

/// Answers each request with a closure, and records every request.
final class RoutingTransport: HTTPTransport, @unchecked Sendable {
    enum Reply {
        case json(Int, String)
        case failure(Error)
    }

    private let lock = NSLock()
    private let route: @Sendable (URLRequest) -> Reply
    private let delay: Duration?
    private var recorded: [URLRequest] = []

    init(delay: Duration? = nil, _ route: @escaping @Sendable (URLRequest) -> Reply) {
        self.delay = delay
        self.route = route
    }

    /// Discovery answers 404 (so the fallback endpoints are used), the token endpoint uses `token`, the
    /// revoke endpoint answers 200, and GraphQL uses `graphQL`.
    static func oauth(
        delay: Duration? = nil,
        graphQL: @escaping @Sendable (URLRequest) -> Reply = { _ in .json(500, "") },
        token: @escaping @Sendable (URLRequest) -> Reply
    ) -> RoutingTransport {
        RoutingTransport(delay: delay) { request in
            switch request.url?.path {
            case "/.well-known/oauth-authorization-server": return .json(404, "")
            case "/oauth2/token": return token(request)
            case "/oauth2/revoke": return .json(200, "")
            default: return graphQL(request)
            }
        }
    }

    var requests: [URLRequest] { lock.withLock { recorded } }
    var tokenRequests: [URLRequest] { requests.filter { $0.url?.path == "/oauth2/token" } }
    var tokenRequestCount: Int { tokenRequests.count }
    var graphQLRequestCount: Int { requests.filter { $0.url?.path == "/v1/graphql" }.count }

    func send(_ request: URLRequest) async throws -> (Data, URLResponse) {
        lock.withLock { recorded.append(request) }
        if let delay, request.url?.path == "/oauth2/token" { try await Task.sleep(for: delay) }
        switch route(request) {
        case .failure(let error):
            throw error
        case .json(let status, let body):
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
            return (Data(body.utf8), response)
        }
    }

    static func form(_ request: URLRequest) -> [String: String] {
        let body = request.httpBody.flatMap { String(data: $0, encoding: .utf8) } ?? ""
        var result: [String: String] = [:]
        for pair in body.split(separator: "&") {
            let parts = pair.split(separator: "=", maxSplits: 1).map(String.init)
            guard let key = parts.first else { continue }
            result[key] = (parts.count > 1 ? parts[1] : "").removingPercentEncoding
        }
        return result
    }
}
