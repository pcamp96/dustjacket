import AuthenticationServices
import SwiftUI

/// Sign in with Hardcover is the only way to sign in, in every build. A personal access token stored by an
/// older version is still read from the Keychain (`KeychainCredentialStore`) until Hardcover rejects it; then
/// the app asks the user to sign in again (`SessionReauthentication`).
struct LoginView: View {
    @State private var isSigningIn = false
    @State private var oauthError: String?
    @State private var notice: String?
    @State private var failureCount = 0

    @Environment(\.webAuthenticationSession) private var webAuthenticationSession

    var hardcoverService: HardcoverServiceProtocol
    var onSuccess: (HardcoverUser) -> Void

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    VStack(spacing: 12) {
                        Image(systemName: "book.closed.fill")
                            .font(.system(size: 56))
                            .foregroundStyle(.tint)
                            // A gentle pulse while Hardcover's page is open, so the screen never looks stuck.
                            .symbolEffect(.pulse, isActive: isSigningIn)
                            .accessibilityHidden(true)
                        Text("Dustjacket")
                            .font(.system(.largeTitle, design: .serif, weight: .bold))
                        Text("Your Hardcover library, in your pocket.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                }
                .listRowBackground(Color.clear)

                Section {
                    if let notice {
                        Label(notice, systemImage: "info.circle")
                            .font(.footnote)
                            .revealTransition()
                    }
                    Button {
                        Task { await signInWithHardcover() }
                    } label: {
                        HStack(spacing: 8) {
                            Spacer()
                            if isSigningIn {
                                ProgressView()
                                    .transition(.opacity)
                            }
                            Text(isSigningIn ? "Signing in…" : "Sign in with Hardcover")
                                .bold()
                                .contentTransition(.opacity)
                            Spacer()
                        }
                        .padding(.vertical, 4)
                        .motionAnimation(Motion.quick, value: isSigningIn)
                    }
                    .buttonStyle(.glassProminent)
                    .disabled(isSigningIn)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets())

                    if let oauthError {
                        Label(oauthError, systemImage: "exclamationmark.triangle.fill")
                            .font(.footnote)
                            .foregroundStyle(.red)
                            .revealTransition()
                    }
                } footer: {
                    Text("Opens Hardcover so you can approve Dustjacket. Your sign-in is stored in the iOS Keychain on this device.")
                }

            }
            .navigationTitle("Welcome")
            .navigationBarTitleDisplayMode(.inline)
            .motionAnimation(value: oauthError)
            .motionAnimation(value: notice)
            .sensoryFeedback(.error, trigger: failureCount)
            .onAppear {
                if let stored = SessionCleanup.authNotice {
                    notice = stored
                    SessionCleanup.authNotice = nil
                }
            }
        }
    }

    // MARK: - Sign in with Hardcover (OAuth)

    private func signInWithHardcover() async {
        isSigningIn = true
        oauthError = nil
        notice = nil
        defer { isSigningIn = false }

        let auth = AuthSession.shared
        do {
            guard let authorization = try await HardcoverWebSignIn.authorize(using: webAuthenticationSession) else {
                return // The user closed the sheet. Not an error.
            }
            try await auth.completeSignIn(code: authorization.code, codeVerifier: authorization.codeVerifier)
            let user = try await hardcoverService.validateToken()
            onSuccess(user)
        } catch {
            if !(error is HardcoverOAuth.OAuthError) {
                // Signed in on Hardcover but the account could not be read: don't keep a half-finished session.
                await auth.signOut()
            }
            oauthError = HardcoverWebSignIn.message(for: error)
            failureCount += 1
        }
    }
}
