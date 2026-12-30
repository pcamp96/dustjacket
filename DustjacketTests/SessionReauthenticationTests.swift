import XCTest
import SwiftData
@testable import Dustjacket

/// "Sign in again" after the session ended: the queue pauses with every change kept, and only the same
/// Hardcover account can resume it.
@MainActor
final class SessionReauthenticationTests: XCTestCase {
    private var container: ModelContainer?
    private var savedLoggedIn: Any?
    private var savedUserId: Any?

    override func setUp() async throws {
        try await super.setUp()
        resetSharedState()
        let defaults = UserDefaults.standard
        savedLoggedIn = defaults.object(forKey: SessionCleanup.isLoggedInKey)
        savedUserId = defaults.object(forKey: SessionCleanup.signedInUserIdKey)
        defaults.set(true, forKey: SessionCleanup.isLoggedInKey)
    }

    override func tearDown() async throws {
        await waitForQueueToSettle()
        resetSharedState()
        let defaults = UserDefaults.standard
        defaults.set(savedLoggedIn, forKey: SessionCleanup.isLoggedInKey)
        defaults.set(savedUserId, forKey: SessionCleanup.signedInUserIdKey)
        container = nil
        try await super.tearDown()
    }

    private func configured(_ service: TestHardcoverService) throws -> ModelContext {
        let made = try makeInMemoryModelContainer()
        container = made
        let context = made.mainContext
        MutationQueue.shared.configure(service: service, context: context)
        LibraryManager.shared.configure(service: service, context: context)
        return context
    }

    private func persisted(_ context: ModelContext) throws -> [PendingMutation] {
        try context.fetch(FetchDescriptor<PendingMutation>(sortBy: [SortDescriptor(\.createdAt)]))
    }

    private func queueJournal(_ context: ModelContext, bookId: Int = 1) throws {
        context.insert(PendingMutation(mutationType: "insert_reading_journal", payload: try JSONEncoder().encode(
            MutationPayload(bookId: bookId, journalEvent: "started_reading", journalEntry: nil, privacySettingId: 1)
        )))
        try context.save()
    }

    // MARK: - Pausing keeps everything

    func testAnExpiredSessionPausesTheQueueAndKeepsEveryChange() async throws {
        let service = TestHardcoverService()
        let context = try configured(service)
        try queueJournal(context)
        try queueJournal(context, bookId: 2)

        SessionReauthentication.markRequired()
        await MutationQueue.shared.processQueue(userInitiated: true)

        XCTAssertTrue(SessionReauthentication.isRequired)
        XCTAssertTrue(MutationQueue.shared.isPausedForAuthorization)
        XCTAssertTrue(SyncManager.shared.isPausedForAuthorization)
        XCTAssertEqual(try persisted(context).map(\.status), ["pending", "pending"], "Nothing is sent or dropped")
        XCTAssertTrue(service.insertJournalCalls.isEmpty)
        XCTAssertEqual(SyncManager.shared.pendingCount, 2)
    }

    func testThePauseSurvivesARelaunchUntilTheUserSignsInAgain() async throws {
        let service = TestHardcoverService()
        let context = try configured(service)
        try queueJournal(context)
        SessionReauthentication.markRequired()

        // A relaunch configures the queue again.
        MutationQueue.shared.resetState(clearConfiguration: true)
        MutationQueue.shared.configure(service: service, context: context)
        XCTAssertTrue(MutationQueue.shared.isPausedForAuthorization)

        await MutationQueue.shared.resumeAfterReauthorization()
        XCTAssertFalse(SessionReauthentication.isRequired)
        XCTAssertFalse(MutationQueue.shared.isPausedForAuthorization)
        XCTAssertEqual(service.insertJournalCalls.count, 1, "The kept change is sent once the session is back")
        XCTAssertTrue(try persisted(context).isEmpty)
    }

    func testARejectedWriteShowsTheSignInAgainPrompt() async throws {
        let service = TestHardcoverService()
        service.insertJournalError = GraphQLClientError.unauthorized
        let context = try configured(service)
        try queueJournal(context)

        await MutationQueue.shared.processQueue()

        XCTAssertTrue(SessionReauthentication.isRequired)
        XCTAssertEqual(try persisted(context).map(\.status), ["pending"])
    }

    func testNoPromptWhileSignedOut() {
        UserDefaults.standard.set(false, forKey: SessionCleanup.isLoggedInKey)
        SessionReauthentication.markRequired()
        XCTAssertFalse(SessionReauthentication.isRequired, "The sign-in screen handles its own failures")
    }

    func testPromptText() {
        XCTAssertEqual(SessionReauthentication.promptMessage(pendingCount: 3),
                       "Your Hardcover session expired. Sign in again to sync 3 changes.")
        XCTAssertEqual(SessionReauthentication.promptMessage(pendingCount: 1),
                       "Your Hardcover session expired. Sign in again to sync 1 change.")
        XCTAssertEqual(SessionReauthentication.discardTitle(unsyncedCount: 4), "Sign Out and Discard 4 Changes")
        XCTAssertEqual(SessionReauthentication.discardTitle(unsyncedCount: 1), "Sign Out and Discard 1 Change")
    }

    func testIntentRepliesSayTheChangeSyncsAfterSigningIn() {
        XCTAssertEqual(IntentSyncNote.text(pausedForSignIn: false), "")
        XCTAssertTrue(IntentSyncNote.text(pausedForSignIn: true).contains("sign in again"))
    }

    // MARK: - Same account only

    private final class StepLog {
        var stored: [OAuthCredential] = []
        var revoked: [String] = []
        var resumed = 0
    }

    private func steps(
        user: HardcoverUser,
        log: StepLog,
        fetchError: Error? = nil,
        storeError: Error? = nil
    ) -> SessionReauthentication.Steps {
        SessionReauthentication.Steps(
            exchange: { code, verifier in
                XCTAssertEqual(code, "code-1")
                XCTAssertEqual(verifier, "verifier-1")
                return OAuthCredential(accessToken: "hc_at_new", refreshToken: "hc_rt_new", expiresAt: .now.addingTimeInterval(3600), scopes: [])
            },
            fetchUser: { token in
                XCTAssertEqual(token, "hc_at_new", "The account is checked with the new token before it is stored")
                if let fetchError { throw fetchError }
                return user
            },
            store: { credential in
                if let storeError { throw storeError }
                log.stored.append(credential)
            },
            revoke: { log.revoked.append($0) },
            resume: { log.resumed += 1 }
        )
    }

    func testTheSameAccountIsStoredAndSyncingResumes() async throws {
        UserDefaults.standard.set(true, forKey: SessionReauthentication.requiredKey)
        let log = StepLog()
        let outcome = try await SessionReauthentication.complete(
            code: "code-1", codeVerifier: "verifier-1", expectedUserId: 7,
            steps: steps(user: makeUser(id: 7), log: log)
        )
        XCTAssertEqual(outcome, .resumed)
        XCTAssertEqual(log.stored.map(\.refreshToken), ["hc_rt_new"])
        XCTAssertTrue(log.revoked.isEmpty)
        XCTAssertEqual(log.resumed, 1)
        XCTAssertFalse(SessionReauthentication.isRequired)
        XCTAssertEqual(SessionCleanup.signedInUserId, 7)
    }

    func testADifferentAccountIsRefusedAndItsSignInRevoked() async throws {
        UserDefaults.standard.set(true, forKey: SessionReauthentication.requiredKey)
        let log = StepLog()
        let outcome = try await SessionReauthentication.complete(
            code: "code-1", codeVerifier: "verifier-1", expectedUserId: 7,
            steps: steps(user: makeUser(id: 8, username: "someone"), log: log)
        )
        XCTAssertEqual(outcome, .differentAccount(username: "someone"))
        XCTAssertTrue(log.stored.isEmpty, "Never stored, so queued changes cannot reach another account")
        XCTAssertEqual(log.revoked, ["hc_rt_new"])
        XCTAssertEqual(log.resumed, 0)
        XCTAssertTrue(SessionReauthentication.isRequired, "Still waiting for the right account")
    }

    func testAnUnknownAccountNeedsConfirmationBeforeAnythingIsStored() async throws {
        let log = StepLog()
        let outcome = try await SessionReauthentication.complete(
            code: "code-1", codeVerifier: "verifier-1", expectedUserId: nil,
            steps: steps(user: makeUser(id: 9, username: "maybe"), log: log)
        )
        guard case .needsConfirmation(let candidate) = outcome else { return XCTFail("Expected a confirmation") }
        XCTAssertEqual(candidate.username, "maybe")
        XCTAssertTrue(log.stored.isEmpty)

        try await SessionReauthentication.accept(candidate, steps: steps(user: makeUser(id: 9), log: log))
        XCTAssertEqual(log.stored.count, 1)
        XCTAssertEqual(SessionCleanup.signedInUserId, 9)
    }

    func testAFailedAccountCheckRevokesTheUnusedSignIn() async throws {
        let log = StepLog()
        do {
            _ = try await SessionReauthentication.complete(
                code: "code-1", codeVerifier: "verifier-1", expectedUserId: 7,
                steps: steps(user: makeUser(id: 7), log: log, fetchError: URLError(.timedOut))
            )
            XCTFail("Expected the error")
        } catch {
            XCTAssertTrue(error is URLError)
        }
        XCTAssertTrue(log.stored.isEmpty)
        XCTAssertEqual(log.revoked, ["hc_rt_new"])
    }

    // MARK: - AuthSession

    private func oauthCredential(access: String = "hc_at_old", refresh: String = "hc_rt_old") -> Credential {
        .oauth(OAuthCredential(accessToken: access, refreshToken: refresh, expiresAt: .now.addingTimeInterval(3600), scopes: []))
    }

    func testATokenRejectedAfterTheRefreshEndsTheSessionWithoutSigningOut() async throws {
        let store = InMemoryCredentialStore(oauthCredential())
        let transport = RoutingTransport.oauth(graphQL: { _ in .json(401, "{}") }) { _ in
            .json(200, #"{"access_token":"hc_at_new","refresh_token":"hc_rt_new","expires_in":604800}"#)
        }
        let session = AuthSession(store: store, oauth: HardcoverOAuth(transport: transport))
        let ended = expectation(description: "sign in again requested")
        await session.setSessionExpiredHandler { ended.fulfill() }
        let client = GraphQLClient(session: transport, rateLimiter: FakeClock().limiter(), auth: session)

        do {
            let _: [UserIDRow] = try await client.execute(query: "{ me { id } }", variables: nil, responseKeyPath: "me", responseType: [UserIDRow].self)
            XCTFail("Expected unauthorized")
        } catch GraphQLClientError.unauthorized {}

        await fulfillment(of: [ended], timeout: 2)
        XCTAssertNil(try store.load(), "The rejected credential is removed")
        XCTAssertEqual(transport.tokenRequestCount, 1, "Still exactly one refresh")
        let revoked = transport.requests.filter { $0.url?.path == "/oauth2/revoke" }.map { RoutingTransport.form($0)["token"] }
        XCTAssertEqual(revoked, ["hc_rt_new"], "The unused refresh token is revoked")
    }

    func testARejectedPersonalTokenAsksForOAuthSignIn() async throws {
        // Release builds keep a personal token found in the Keychain until it fails, then ask to sign in again.
        let store = InMemoryCredentialStore(.personalToken("pat"))
        let transport = RoutingTransport.oauth(graphQL: { _ in .json(401, "{}") }) { _ in .json(500, "") }
        let session = AuthSession(store: store, oauth: HardcoverOAuth(transport: transport))
        let ended = expectation(description: "sign in again requested")
        await session.setSessionExpiredHandler { ended.fulfill() }
        let client = GraphQLClient(session: transport, rateLimiter: FakeClock().limiter(), auth: session)

        do {
            let _: [UserIDRow] = try await client.execute(query: "{ me { id } }", variables: nil, responseKeyPath: "me", responseType: [UserIDRow].self)
            XCTFail("Expected unauthorized")
        } catch GraphQLClientError.unauthorized {}

        await fulfillment(of: [ended], timeout: 2)
        XCTAssertNil(try store.load())
        XCTAssertEqual(transport.tokenRequestCount, 0)
    }

    func testAStaleRejectionDoesNotEndANewerSession() async throws {
        let store = InMemoryCredentialStore(oauthCredential(access: "hc_at_current"))
        let transport = RoutingTransport.oauth { _ in .json(500, "") }
        let session = AuthSession(store: store, oauth: HardcoverOAuth(transport: transport))
        await session.tokenRejected("hc_at_older")
        XCTAssertNotNil(try store.load(), "A rejection of a token that is no longer stored changes nothing")
    }

    func testSigningInAgainDoesNotStoreUntilAccepted() async throws {
        let store = InMemoryCredentialStore(nil)
        let transport = RoutingTransport.oauth { _ in
            .json(200, #"{"access_token":"hc_at_x","refresh_token":"hc_rt_x","expires_in":604800}"#)
        }
        let session = AuthSession(store: store, oauth: HardcoverOAuth(transport: transport))
        let credential = try await session.exchange(code: "c", codeVerifier: "v")
        XCTAssertEqual(credential.refreshToken, "hc_rt_x")
        XCTAssertNil(try store.load(), "The exchange alone stores nothing")
        try await session.signIn(.oauth(credential))
        XCTAssertNotNil(try store.load())
    }
}

private struct UserIDRow: Decodable { let id: Int }
