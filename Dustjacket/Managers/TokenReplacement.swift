import Foundation

/// Checks that a new sign-in belongs to the signed-in
/// account before it replaces a rejected one, so writes queued meanwhile are kept and never sent to another
/// account.
@MainActor
enum TokenReplacement {
    enum Decision: Equatable {
        /// Same account as the one signed in. Save the token and resume the queue.
        case sameAccount
        /// The account this device was signed in to is not known (an install from before it was stored).
        /// Ask the user to confirm the account before saving.
        case unknownAccount(username: String)
        /// A different account. Queued writes belong to the signed-in account, so this token is refused.
        case differentAccount(username: String)
    }

    /// Compares the account behind the new token with the signed-in one.
    static func decision(for user: HardcoverUser, signedInUserId: Int?) -> Decision {
        guard let signedInUserId else { return .unknownAccount(username: user.username) }
        return user.id == signedInUserId ? .sameAccount : .differentAccount(username: user.username)
    }

    /// Checks the token against Hardcover (`me`) without touching the stored one. A fixed-token client: it never
    /// refreshes and never touches `AuthSession`.
    static func validate(_ token: String) async throws -> HardcoverUser {
        let client = GraphQLClient(tokenProvider: { token })
        return try await HardcoverService(client: client).validateToken()
    }

}
