import AuthenticationServices
import SwiftData
import SwiftUI

// MARK: - Browser step

/// The browser part of Sign in with Hardcover, shared by the sign-in screen and "sign in again".
enum HardcoverWebSignIn {
    /// An authorization code and the PKCE verifier it was requested with.
    struct Authorization: Sendable {
        let code: String
        let codeVerifier: String
    }

    /// Opens Hardcover's approval page and returns the validated code, or nil when the user closed the sheet.
    @MainActor
    static func authorize(using session: WebAuthenticationSession) async throws -> Authorization? {
        let endpoints = await AuthSession.shared.authorizeEndpoints()
        let request = HardcoverOAuth.authorizationRequest(endpoints: endpoints)
        let callback: URL
        do {
            // Not ephemeral, so an existing hardcover.app login in Safari is reused.
            callback = try await session.authenticate(
                using: request.url,
                callbackURLScheme: HardcoverOAuth.callbackScheme,
                preferredBrowserSession: .shared
            )
        } catch let error as ASWebAuthenticationSessionError where error.code == .canceledLogin {
            return nil
        }
        do {
            let code = try HardcoverOAuth.authorizationCode(
                from: callback,
                expectedState: request.state,
                expectedIssuer: endpoints.issuer
            )
            return Authorization(code: code, codeVerifier: request.codeVerifier)
        } catch HardcoverOAuth.OAuthError.cancelled {
            return nil
        }
    }

    /// A message for a failed sign-in.
    static func message(for error: Error) -> String {
        if let oauth = error as? HardcoverOAuth.OAuthError {
            switch oauth {
            case .denied:
                return "You didn't allow Dustjacket on Hardcover. Try again and choose Allow."
            case .invalidState, .invalidIssuer:
                return "The sign-in response could not be verified, so it was rejected. Please try again."
            default:
                return oauth.localizedDescription
            }
        }
        if error is URLError {
            return "Could not reach Hardcover. Check your connection and try again."
        }
        return "Couldn't finish signing in. \(error.localizedDescription)"
    }
}

// MARK: - Sign in again

/// One sign-in-again at a time, across every place the prompt is shown.
@MainActor
final class SignInAgainState: ObservableObject {
    static let shared = SignInAgainState()
    @Published var isRunning = false
    private init() {}
}

/// "Sign in with Hardcover" for an expired session. Keeps the queued changes, accepts only the same account,
/// and offers "Sign Out and Discard N Changes" when the user signed in to a different account.
struct SignInAgainButton: View {
    @Environment(\.webAuthenticationSession) private var webAuthenticationSession
    @Environment(\.modelContext) private var modelContext
    @ObservedObject private var state = SignInAgainState.shared
    @ObservedObject private var syncManager = SyncManager.shared

    @State private var errorMessage: String?
    @State private var differentAccount: String?
    @State private var unconfirmed: SessionReauthentication.Candidate?
    @State private var confirmDiscard = false
    @State private var failureCount = 0

    var prominent = true

    private var unsyncedCount: Int { syncManager.pendingCount + syncManager.failedCount }

    var body: some View {
        Group {
            if prominent {
                button.buttonStyle(.glassProminent)
            } else {
                button.buttonStyle(.bordered)
            }
        }
        .disabled(state.isRunning)
        .sensoryFeedback(.error, trigger: failureCount)
        .alert(
            "Couldn't Sign In",
            isPresented: Binding(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } }),
            presenting: errorMessage
        ) { _ in
            Button("OK", role: .cancel) {}
        } message: { message in
            Text(message)
        }
        .alert(
            "Different Hardcover Account",
            isPresented: Binding(get: { differentAccount != nil }, set: { if !$0 { differentAccount = nil } }),
            presenting: differentAccount
        ) { _ in
            Button(SessionReauthentication.discardTitle(unsyncedCount: unsyncedCount), role: .destructive) {
                confirmDiscard = true
            }
            Button("Cancel", role: .cancel) {}
        } message: { username in
            Text(SessionReauthentication.differentAccountMessage(username: username))
        }
        .confirmationDialog(
            "Use This Account?",
            isPresented: Binding(get: { unconfirmed != nil }, set: { if !$0 { unconfirmed = nil } }),
            titleVisibility: .visible,
            presenting: unconfirmed
        ) { candidate in
            Button("Use @\(candidate.username)") {
                Task { await accept(candidate) }
            }
            Button("Cancel", role: .cancel) {
                Task { await SessionReauthentication.decline(candidate) }
            }
        } message: { candidate in
            Text("Dustjacket could not confirm which account it was signed in to. Your queued changes will be sent to @\(candidate.username). Only continue if that is your account.")
        }
        .confirmationDialog(
            "Discard Unsynced Changes?",
            isPresented: $confirmDiscard,
            titleVisibility: .visible
        ) {
            Button(SessionReauthentication.discardTitle(unsyncedCount: unsyncedCount), role: .destructive) {
                Task {
                    await AuthSession.shared.signOut()
                    SessionCleanup.signOut(context: modelContext)
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Signing out removes your cached library and the changes that have not reached Hardcover. You can then sign in with any account.")
        }
    }

    private var button: some View {
        Button {
            Task { await signInAgain() }
        } label: {
            HStack(spacing: 8) {
                if state.isRunning {
                    ProgressView()
                        .transition(.opacity)
                }
                Text(state.isRunning ? "Signing in…" : "Sign in with Hardcover")
                    .bold()
                    .contentTransition(.opacity)
            }
            .frame(maxWidth: .infinity)
            .motionAnimation(Motion.quick, value: state.isRunning)
        }
    }

    private func signInAgain() async {
        guard !state.isRunning else { return }
        state.isRunning = true
        defer { state.isRunning = false }
        do {
            guard let authorization = try await HardcoverWebSignIn.authorize(using: webAuthenticationSession) else {
                return // Closed the sheet. Not an error.
            }
            let outcome = try await SessionReauthentication.complete(
                code: authorization.code,
                codeVerifier: authorization.codeVerifier,
                expectedUserId: SessionCleanup.signedInUserId
            )
            switch outcome {
            case .resumed:
                ToastCenter.shared.show(Toast(message: "Signed in again", systemImage: "checkmark.circle.fill",
                                              detail: "Syncing your changes"))
            case .differentAccount(let username):
                differentAccount = username
                failureCount += 1
            case .needsConfirmation(let candidate):
                unconfirmed = candidate
            }
        } catch {
            errorMessage = HardcoverWebSignIn.message(for: error)
            failureCount += 1
        }
    }

    private func accept(_ candidate: SessionReauthentication.Candidate) async {
        do {
            try await SessionReauthentication.accept(candidate)
            ToastCenter.shared.show(Toast(message: "Signed in again", systemImage: "checkmark.circle.fill",
                                          detail: "Syncing your changes"))
        } catch {
            errorMessage = "The new sign-in could not be saved to the Keychain. Try again."
            failureCount += 1
        }
    }
}

// MARK: - Banner

/// The persistent, non-blocking prompt shown above every tab while the session needs signing in again.
/// It slides down from the top when the session expires and slides away once the user has signed in again.
struct SessionExpiredBanner: View {
    @ObservedObject private var syncManager = SyncManager.shared

    var body: some View {
        VStack(spacing: 0) {
            if syncManager.isPausedForAuthorization {
                SessionExpiredBannerContent(pendingCount: syncManager.pendingCount)
                    .revealTransition(edge: .top)
            }
        }
        .motionAnimation(value: syncManager.isPausedForAuthorization)
    }
}

/// The banner's content, separate from `SyncManager` so it can be previewed.
struct SessionExpiredBannerContent: View {
    let pendingCount: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label {
                Text(SessionReauthentication.promptMessage(pendingCount: pendingCount))
                    .font(.subheadline)
                    .fixedSize(horizontal: false, vertical: true)
                    .contentTransition(.numericText(value: Double(pendingCount)))
            } icon: {
                Image(systemName: "person.crop.circle.badge.exclamationmark")
                    .foregroundStyle(.orange)
                    .symbolEffect(.wiggle, options: .nonRepeating)
            }
            SignInAgainButton()
        }
        .padding(14)
        .glassEffect(.regular, in: .rect(cornerRadius: 20))
        .padding(.horizontal)
        .padding(.bottom, 4)
        .motionAnimation(Motion.quick, value: pendingCount)
        .accessibilityElement(children: .contain)
    }
}

#Preview("Session expired banner") {
    VStack {
        SessionExpiredBannerContent(pendingCount: 3)
        Spacer()
    }
}
