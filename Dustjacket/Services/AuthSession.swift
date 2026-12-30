import Foundation
import os
import Security

// MARK: - Credential

/// What the Keychain holds for the signed-in account.
enum Credential: Codable, Sendable, Equatable {
    case oauth(OAuthCredential)
    /// A personal access token stored by an older version. Still read and used until Hardcover rejects it;
    /// the app no longer offers a way to enter one.
    case personalToken(String)

    var bearerToken: String {
        switch self {
        case .oauth(let credential): return credential.accessToken
        case .personalToken(let token): return token
        }
    }

    var isOAuth: Bool {
        if case .oauth = self { return true }
        return false
    }
}

struct OAuthCredential: Codable, Sendable, Equatable {
    var accessToken: String
    var refreshToken: String
    var expiresAt: Date
    var scopes: [String]

    /// Builds a credential from a token response. A response without a new refresh token keeps the old one.
    init(response: HardcoverOAuth.TokenResponse, previousRefreshToken: String? = nil, now: Date = .now) throws {
        guard let refresh = response.refresh_token ?? previousRefreshToken, !refresh.isEmpty else {
            throw HardcoverOAuth.OAuthError.invalidResponse
        }
        accessToken = response.access_token
        refreshToken = refresh
        // Hardcover's access tokens last a week. Without `expires_in`, assume an hour so a refresh happens early.
        expiresAt = now.addingTimeInterval(response.expires_in ?? 3600)
        scopes = (response.scope ?? "").split(separator: " ").map(String.init)
    }

    init(accessToken: String, refreshToken: String, expiresAt: Date, scopes: [String]) {
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.expiresAt = expiresAt
        self.scopes = scopes
    }
}

// MARK: - Storage

protocol CredentialStore: Sendable {
    /// Nil when signed out. Throws when the credential can't be read now, as while the iPhone is locked.
    func load() throws -> Credential?
    func save(_ credential: Credential) throws
    func delete()
}

/// The credential as JSON in one Keychain item. A bare token saved by an older version (the
/// `hardcover_bearer_token` item) is read as `.personalToken` and migrated to the new item.
struct KeychainCredentialStore: CredentialStore {
    static let account = "hardcover_credential"

    func load() throws -> Credential? {
        if let data = try KeychainManager.loadData(account: Self.account),
           let credential = try? JSONDecoder().decode(Credential.self, from: data) {
            return credential
        }
        guard let legacy = try KeychainManager.loadToken(), let token = TokenInput.normalized(legacy) else { return nil }
        let migrated = Credential.personalToken(token)
        if (try? save(migrated)) != nil {
            KeychainManager.deleteToken()
        }
        return migrated
    }

    func save(_ credential: Credential) throws {
        try KeychainManager.save(data: try JSONEncoder().encode(credential), account: Self.account)
    }

    func delete() {
        KeychainManager.delete(account: Self.account)
        KeychainManager.deleteToken()
    }
}

// MARK: - Token provider

/// Where `GraphQLClient` gets its bearer token.
protocol BearerTokenProvider: Sendable {
    /// A token that is valid now (refreshed first when it is about to expire), or nil when signed out.
    func validAccessToken() async throws -> String?
    /// Called once after Hardcover rejected `rejected` (401). Returns a different token to retry with,
    /// or nil when there is nothing better (a personal token, or signed out).
    func tokenAfterUnauthorized(rejected: String) async throws -> String?
    /// Hardcover rejected `rejected` for good: after the one refresh and retry (OAuth), or at once (a
    /// personal token). The session needs the user to sign in again.
    func tokenRejected(_ rejected: String) async
}

/// A fixed token, for validating a pasted token and for the live tests.
struct StaticTokenProvider: BearerTokenProvider {
    let token: @Sendable () -> String?
    func validAccessToken() async throws -> String? { token() }
    func tokenAfterUnauthorized(rejected: String) async throws -> String? { nil }
    func tokenRejected(_ rejected: String) async {}
}

// MARK: - Session

/// The one owner of the signed-in credential. Every API caller (UI, offline queue, App Intents) uses this
/// instance through `AppEnvironment`'s client, so refresh-token rotation happens in exactly one place.
///
/// Refresh tokens rotate on every use and reusing one revokes the whole chain, so:
/// - only one refresh runs at a time; concurrent callers wait for the same task;
/// - the new pair is saved to the Keychain before any waiter gets the new token;
/// - a refresh whose outcome is unknown is never retried automatically. The old pair is kept, and the next
///   attempt waits out `ambiguousRefreshCooldown`. If that attempt gets `invalid_grant`, the session ends.
///
/// When the session ends on its own (`invalid_grant`, or a token Hardcover keeps rejecting), the dead
/// credential is removed and `onSessionExpired` runs. The app does not sign out: it pauses the offline queue,
/// keeps every queued change and the cached library, and asks the user to sign in again
/// (`SessionReauthentication`). The new session is accepted only for the same Hardcover account.
actor AuthSession: BearerTokenProvider {
    static let shared = AuthSession(store: KeychainCredentialStore(), oauth: HardcoverOAuth())

    enum AuthError: LocalizedError, Equatable {
        /// The refresh token was rejected. The user has to sign in again; queued changes are kept.
        case sessionExpired
        /// A refresh failed in a way that may have reached Hardcover; it is not retried right away.
        case refreshUnavailable
        /// The credential can't be read, as while the iPhone is locked (a Siri request). It isn't a sign-out:
        /// nothing is sent or removed, and the next call reads it again.
        case credentialUnreadable

        var errorDescription: String? {
            switch self {
            case .sessionExpired: return AuthSession.sessionExpiredMessage
            case .refreshUnavailable: return "Couldn't renew your Hardcover sign-in. Dustjacket will try again shortly."
            case .credentialUnreadable: return "Unlock your iPhone so Dustjacket can use your Hardcover sign-in."
            }
        }
    }

    static let sessionExpiredMessage = "Your Hardcover session expired. Sign in again."
    /// Refresh this long before the access token expires.
    static let refreshLeeway: TimeInterval = 300
    static let ambiguousRefreshCooldown: TimeInterval = 30

    private let store: any CredentialStore
    private let oauth: HardcoverOAuth
    private let now: @Sendable () -> Date
    private var cached: Credential?
    private var loaded = false
    private var refreshTask: Task<OAuthCredential, Error>?
    private var noRefreshBefore: Date?
    private var endpoints: HardcoverOAuth.Endpoints?
    /// Bumped by every sign-in and sign-out (also from outside the actor, see `noteSignedOut`), so a
    /// refresh that finishes after the session changed never writes its tokens back.
    private nonisolated let epoch = OSAllocatedUnfairLock(initialState: 0)
    private var cachedEpoch = 0

    /// Runs on the main actor after the session ended on its own (`invalid_grant`, or a token Hardcover keeps
    /// rejecting). The app pauses syncing and asks the user to sign in again; it does not sign out.
    private var onSessionExpired: (@MainActor @Sendable () -> Void)?

    init(store: any CredentialStore, oauth: HardcoverOAuth, now: @escaping @Sendable () -> Date = { .now }) {
        self.store = store
        self.oauth = oauth
        self.now = now
    }

    func setSessionExpiredHandler(_ handler: @escaping @MainActor @Sendable () -> Void) {
        onSessionExpired = handler
    }

    // MARK: Reading

    var credential: Credential? {
        try? currentCredential()
    }

    var hasCredential: Bool { credential != nil }

    private func currentCredential() throws -> Credential? {
        let current = epoch.withLock { $0 }
        if !loaded || cachedEpoch != current {
            cached = try readStore()
            loaded = true
            cachedEpoch = current
        }
        return cached
    }

    private func readStore() throws -> Credential? {
        do {
            return try store.load()
        } catch {
            Logger.auth.notice("The sign-in can't be read now: \(error.localizedDescription, privacy: .public)")
            throw AuthError.credentialUnreadable
        }
    }

    func validAccessToken() async throws -> String? {
        guard let credential = try currentCredential() else { return nil }
        switch credential {
        case .personalToken(let token):
            return token
        case .oauth(let oauthCredential):
            guard oauthCredential.expiresAt.timeIntervalSince(now()) <= Self.refreshLeeway else {
                return oauthCredential.accessToken
            }
            do {
                return try await refresh().accessToken
            } catch AuthError.refreshUnavailable where oauthCredential.expiresAt > now() {
                // Not expired yet: keep using it while the refresh is on hold.
                return oauthCredential.accessToken
            }
        }
    }

    func tokenAfterUnauthorized(rejected: String) async throws -> String? {
        guard case .oauth(let oauthCredential) = try currentCredential() else { return nil }
        // Another caller refreshed while this request was in flight.
        if oauthCredential.accessToken != rejected { return oauthCredential.accessToken }
        return try await refresh().accessToken
    }

    /// The stored token was rejected for good. Removes it (revoking an OAuth refresh token, best effort, so no
    /// live authorization is left behind) and asks the app to get a new session. A token that is no longer
    /// the stored one (a refresh or a new sign-in happened meanwhile) is ignored.
    func tokenRejected(_ rejected: String) async {
        guard let credential = try? currentCredential(), credential.bearerToken == rejected else { return }
        let rejectedEpoch = epoch.withLock { $0 }
        await endSession(expectedEpoch: rejectedEpoch)
        if case .oauth(let oauthCredential) = credential {
            let endpoints = await resolvedEndpoints()
            await oauth.revoke(token: oauthCredential.refreshToken, endpoints: endpoints)
        }
    }

    // MARK: Refresh

    /// Single-flight refresh. Waiters share one network call and get the new pair only after it is saved.
    func refresh() async throws -> OAuthCredential {
        if let refreshTask { return try await refreshTask.value }
        guard case .oauth(let current) = try currentCredential() else { throw GraphQLClientError.noToken }
        if let noRefreshBefore, now() < noRefreshBefore { throw AuthError.refreshUnavailable }

        // A refresh token works once. Don't spend it while its replacement couldn't be saved.
        _ = try readStore()

        let startEpoch = epoch.withLock { $0 }
        let task = Task { try await self.performRefresh(current: current, startEpoch: startEpoch) }
        refreshTask = task
        defer {
            if refreshTask == task { refreshTask = nil }
        }
        return try await task.value
    }

    /// The one network refresh. Errors are mapped here, so every waiter sees the same outcome.
    private func performRefresh(current: OAuthCredential, startEpoch: Int) async throws -> OAuthCredential {
        do {
            let endpoints = await resolvedEndpoints()
            let response = try await oauth.refresh(refreshToken: current.refreshToken, endpoints: endpoints)
            let renewed = try OAuthCredential(response: response, previousRefreshToken: current.refreshToken, now: now())
            try persistRefreshed(renewed, startEpoch: startEpoch)
            noRefreshBefore = nil
            return renewed
        } catch HardcoverOAuth.OAuthError.invalidGrant {
            await endSession(expectedEpoch: startEpoch)
            throw AuthError.sessionExpired
        } catch HardcoverOAuth.OAuthError.notSent {
            // Never reached Hardcover: the refresh token is unspent, so a later call may try again at once.
            throw URLError(.notConnectedToInternet)
        } catch GraphQLClientError.noToken {
            throw GraphQLClientError.noToken
        } catch {
            // Unknown outcome (timeout, 5xx, unreadable 200, or a Keychain write that failed). Keep the old
            // pair and do not retry automatically for a while.
            Logger.auth.error("Token refresh outcome unknown: \(String(describing: error), privacy: .public)")
            noRefreshBefore = now().addingTimeInterval(Self.ambiguousRefreshCooldown)
            throw AuthError.refreshUnavailable
        }
    }

    private func persistRefreshed(_ renewed: OAuthCredential, startEpoch: Int) throws {
        // Signed out (or in again) meanwhile: the new pair belongs to a session that no longer exists.
        guard epoch.withLock({ $0 }) == startEpoch else { throw GraphQLClientError.noToken }
        try store.save(.oauth(renewed))
        cached = .oauth(renewed)
        loaded = true
        cachedEpoch = startEpoch
    }

    private func resolvedEndpoints() async -> HardcoverOAuth.Endpoints {
        if let endpoints { return endpoints }
        let discovered = await oauth.discoverEndpoints()
        endpoints = discovered
        return discovered
    }

    private func endSession(expectedEpoch: Int) async {
        guard epoch.withLock({ $0 }) == expectedEpoch else { return }
        clearLocally()
        if let onSessionExpired {
            await MainActor.run { onSessionExpired() }
        }
    }

    // MARK: Sign in and out

    /// Stores a new credential (after OAuth sign-in or a pasted token).
    func signIn(_ credential: Credential) throws {
        epoch.withLock { $0 += 1 }
        refreshTask?.cancel()
        refreshTask = nil
        noRefreshBefore = nil
        try store.save(credential)
        cached = credential
        loaded = true
        cachedEpoch = epoch.withLock { $0 }
    }

    /// Exchanges an authorization code and stores the OAuth credential.
    func completeSignIn(code: String, codeVerifier: String) async throws {
        try signIn(.oauth(try await exchange(code: code, codeVerifier: codeVerifier)))
    }

    /// Exchanges an authorization code without storing the result. Signing in again after the session expired
    /// checks the account first (`SessionReauthentication`) and stores the credential with `signIn` only when it
    /// is the same account. The exchange is not a refresh, so it does not touch the stored pair.
    func exchange(code: String, codeVerifier: String) async throws -> OAuthCredential {
        let endpoints = await resolvedEndpoints()
        let response = try await oauth.exchange(code: code, codeVerifier: codeVerifier, endpoints: endpoints)
        return try OAuthCredential(response: response, now: now())
    }

    /// Revokes a refresh token that was never stored (a sign-in for the wrong account). Best effort.
    func revoke(refreshToken: String) async {
        let endpoints = await resolvedEndpoints()
        await oauth.revoke(token: refreshToken, endpoints: endpoints)
    }

    /// Revokes the refresh token (best effort), then clears the Keychain. `SessionCleanup` runs after.
    func signOut() async {
        let credential = try? currentCredential()
        clearLocally()
        if case .oauth(let oauthCredential) = credential {
            let endpoints = await resolvedEndpoints()
            await oauth.revoke(token: oauthCredential.refreshToken, endpoints: endpoints)
        }
    }

    private func clearLocally() {
        epoch.withLock { $0 += 1 }
        refreshTask?.cancel()
        refreshTask = nil
        noRefreshBefore = nil
        store.delete()
        cached = nil
        loaded = true
        cachedEpoch = epoch.withLock { $0 }
    }

    /// For synchronous sign-out paths (`SessionCleanup`): the store was cleared there, so drop the cache and
    /// make any refresh in flight discard its result.
    nonisolated func noteSignedOut() {
        epoch.withLock { $0 += 1 }
    }

    /// Endpoints for the browser step, from discovery.
    func authorizeEndpoints() async -> HardcoverOAuth.Endpoints {
        await resolvedEndpoints()
    }
}
