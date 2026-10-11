import Foundation
import os

/// "Sign in again" after the Hardcover session ended on its own (`invalid_grant` on refresh, or a token that
/// Hardcover keeps rejecting). Unlike signing out, this keeps the cached library and every queued change:
/// the queue pauses, the app asks the user to sign in with Hardcover again, and the new session is accepted
/// only when it belongs to the same Hardcover account (`me { id }`). Queued changes are never sent to another
/// account.
@MainActor
enum SessionReauthentication {
    /// Survives a relaunch, so the prompt stays until the user signs in again (or signs out).
    static let requiredKey = "sessionReauthenticationRequired"

    static var isRequired: Bool {
        UserDefaults.standard.bool(forKey: requiredKey)
    }

    /// The session ended. Pauses the queue and shows the prompt. Ignored while signed out (for example a
    /// rejected token during the first sign-in, which the sign-in screen handles itself).
    static func markRequired() {
        guard UserDefaults.standard.bool(forKey: SessionCleanup.isLoggedInKey) else { return }
        Logger.auth.notice("Hardcover session ended; waiting for the user to sign in again.")
        UserDefaults.standard.set(true, forKey: requiredKey)
        MutationQueue.shared.pauseForAuthorization()
        SyncManager.shared.refreshStateFromQueue()
    }

    static func clearFlag() {
        UserDefaults.standard.removeObject(forKey: requiredKey)
    }

    // MARK: - Account check

    enum Outcome: Equatable {
        /// Same account: the new session is stored and the queue resumes.
        case resumed
        /// A different account. Nothing was stored and the new sign-in was revoked.
        case differentAccount(username: String)
        /// This device never recorded which account it was signed in to (an install from before that was
        /// stored). The user confirms the account before anything is stored.
        case needsConfirmation(Candidate)
    }

    /// A new session that is not stored yet.
    struct Candidate: Equatable, Sendable {
        let credential: OAuthCredential
        let userId: Int
        let username: String
    }

    /// The steps of a sign-in-again, replaceable in tests.
    struct Steps {
        /// Exchanges the authorization code. Not stored yet.
        var exchange: (_ code: String, _ codeVerifier: String) async throws -> OAuthCredential
        /// `me { id username }` with the new access token, without storing it.
        var fetchUser: (_ accessToken: String) async throws -> HardcoverUser
        /// Stores the credential as the session (`AuthSession.signIn`).
        var store: (_ credential: OAuthCredential) async throws -> Void
        /// Revokes a refresh token that is not kept. Best effort.
        var revoke: (_ refreshToken: String) async -> Void
        /// Clears the pause and sends the queued changes.
        var resume: () async -> Void

        static var live: Steps {
            Steps(
                exchange: { code, verifier in
                    try await AuthSession.shared.exchange(code: code, codeVerifier: verifier)
                },
                fetchUser: { token in
                    try await TokenReplacement.validate(token)
                },
                store: { credential in
                    try await AuthSession.shared.signIn(.oauth(credential))
                },
                revoke: { refreshToken in
                    await AuthSession.shared.revoke(refreshToken: refreshToken)
                },
                resume: {
                    await MutationQueue.shared.resumeAfterReauthorization()
                    await LibraryManager.shared.refreshAll()
                }
            )
        }
    }

    /// Finishes a sign-in-again after the browser step returned an authorization code.
    /// Throws when the code exchange or the account check fails; any new token is revoked then.
    static func complete(
        code: String,
        codeVerifier: String,
        expectedUserId: Int?,
        steps: Steps = .live
    ) async throws -> Outcome {
        let credential = try await steps.exchange(code, codeVerifier)
        let user: HardcoverUser
        do {
            user = try await steps.fetchUser(credential.accessToken)
        } catch {
            await steps.revoke(credential.refreshToken)
            throw error
        }
        let candidate = Candidate(credential: credential, userId: user.id, username: user.username)
        switch TokenReplacement.decision(for: user, signedInUserId: expectedUserId) {
        case .sameAccount:
            try await accept(candidate, steps: steps)
            return .resumed
        case .unknownAccount:
            return .needsConfirmation(candidate)
        case .differentAccount(let username):
            await steps.revoke(credential.refreshToken)
            return .differentAccount(username: username)
        }
    }

    /// Stores the new session for the account it belongs to, then resumes syncing.
    static func accept(_ candidate: Candidate, steps: Steps = .live) async throws {
        do {
            try await steps.store(candidate.credential)
        } catch {
            await steps.revoke(candidate.credential.refreshToken)
            throw error
        }
        UserDefaults.standard.set(candidate.userId, forKey: SessionCleanup.signedInUserIdKey)
        clearFlag()
        await steps.resume()
    }

    /// The user declined an unconfirmed account. The unused sign-in is revoked.
    static func decline(_ candidate: Candidate, steps: Steps = .live) async {
        await steps.revoke(candidate.credential.refreshToken)
    }

    // MARK: - Text

    /// "Your Hardcover session expired. Sign in again to sync 3 changes."
    static func promptMessage(pendingCount: Int) -> String {
        switch pendingCount {
        case 0: return "Your Hardcover session expired. Sign in again to resume syncing."
        case 1: return "Your Hardcover session expired. Sign in again to sync 1 change."
        default: return "Your Hardcover session expired. Sign in again to sync \(pendingCount) changes."
        }
    }

    /// The destructive alternative when the user cannot sign in to the same account.
    static func discardTitle(unsyncedCount: Int) -> String {
        switch unsyncedCount {
        case 0: return "Sign Out"
        case 1: return "Sign Out and Discard 1 Change"
        default: return "Sign Out and Discard \(unsyncedCount) Changes"
        }
    }

    static func differentAccountMessage(username: String) -> String {
        "You signed in as @\(username), which is not the account these changes belong to, so Dustjacket did not switch. Sign in again with your original Hardcover account to sync them, or sign out to discard them and use another account."
    }
}
