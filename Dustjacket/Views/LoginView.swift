import AuthenticationServices
import SwiftUI

struct LoginView: View {
    @State private var token = ""
    @State private var isValidating = false
    @State private var isSigningIn = false
    @State private var errorMessage: String?
    @State private var oauthError: String?
    @State private var notice: String?
    @State private var failureCount = 0
    @State private var showTokenHelp = false
    @State private var showTokenEntry = false

    @Environment(\.openURL) private var openURL
    @Environment(\.webAuthenticationSession) private var webAuthenticationSession

    var hardcoverService: HardcoverServiceProtocol
    var onSuccess: (HardcoverUser) -> Void

    private var canSignIn: Bool {
        !isValidating && !isSigningIn && TokenInput.normalized(token) != nil
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    VStack(spacing: 12) {
                        Image(systemName: "book.closed.fill")
                            .font(.system(size: 56))
                            .foregroundStyle(.tint)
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
                    }
                    Button {
                        Task { await signInWithHardcover() }
                    } label: {
                        HStack {
                            Spacer()
                            if isSigningIn {
                                ProgressView()
                            } else {
                                Text("Sign in with Hardcover").bold()
                            }
                            Spacer()
                        }
                        .padding(.vertical, 4)
                    }
                    .buttonStyle(.glassProminent)
                    .disabled(isSigningIn || isValidating)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets())

                    if let oauthError {
                        Label(oauthError, systemImage: "exclamationmark.triangle.fill")
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                } footer: {
                    Text("Opens Hardcover so you can approve Dustjacket. Your sign-in is stored in the iOS Keychain on this device.")
                }

                Section {
                    DisclosureGroup("Use a personal access token instead", isExpanded: $showTokenEntry) {
                        tokenEntry
                    }
                }
            }
            .navigationTitle("Welcome")
            .navigationBarTitleDisplayMode(.inline)
            .sheet(isPresented: $showTokenHelp) {
                TokenInfoSheet()
            }
            .sensoryFeedback(.error, trigger: failureCount)
            .onAppear {
                if let stored = SessionCleanup.authNotice {
                    notice = stored
                    SessionCleanup.authNotice = nil
                }
            }
        }
    }

    @ViewBuilder
    private var tokenEntry: some View {
        Text("Create a token on Hardcover, then paste it here.")
            .font(.footnote)
            .foregroundStyle(.secondary)

        Button {
            openURL(TokenInput.tokenPageURL)
        } label: {
            Label("Open Hardcover Token Page", systemImage: "safari")
        }

        Button {
            showTokenHelp = true
        } label: {
            Label("How do I find my token?", systemImage: "questionmark.circle")
        }

        SecureField("API token", text: $token)
            .textContentType(.password)
            .autocorrectionDisabled()
            .textInputAutocapitalization(.never)
            .accessibilityHint("Paste the token from Hardcover")

        PasteButton(payloadType: String.self) { strings in
            if let pasted = strings.first {
                token = pasted
            }
        }

        if let errorMessage {
            Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                .font(.footnote)
                .foregroundStyle(.red)
        }

        Button {
            Task { await signInWithToken() }
        } label: {
            HStack {
                Spacer()
                if isValidating {
                    ProgressView()
                } else {
                    Text("Sign In with Token").bold()
                }
                Spacer()
            }
        }
        .disabled(!canSignIn)
    }

    // MARK: - Sign in with Hardcover (OAuth)

    private func signInWithHardcover() async {
        isSigningIn = true
        oauthError = nil
        notice = nil
        defer { isSigningIn = false }

        let auth = AuthSession.shared
        do {
            let endpoints = await auth.authorizeEndpoints()
            let request = HardcoverOAuth.authorizationRequest(endpoints: endpoints)
            let callback: URL
            do {
                // Not ephemeral, so an existing hardcover.app login in Safari is reused.
                callback = try await webAuthenticationSession.authenticate(
                    using: request.url,
                    callbackURLScheme: HardcoverOAuth.callbackScheme,
                    preferredBrowserSession: .shared
                )
            } catch let error as ASWebAuthenticationSessionError where error.code == .canceledLogin {
                return // The user closed the sheet. Not an error.
            }
            let code = try HardcoverOAuth.authorizationCode(
                from: callback,
                expectedState: request.state,
                expectedIssuer: endpoints.issuer
            )
            try await auth.completeSignIn(code: code, codeVerifier: request.codeVerifier)
            let user = try await hardcoverService.validateToken()
            onSuccess(user)
        } catch HardcoverOAuth.OAuthError.cancelled {
            return
        } catch {
            if !(error is HardcoverOAuth.OAuthError) {
                // Signed in on Hardcover but the account could not be read: don't keep a half-finished session.
                await auth.signOut()
            }
            oauthError = Self.message(for: error)
            failureCount += 1
        }
    }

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

    // MARK: - Personal access token

    private func signInWithToken() async {
        guard let cleanToken = TokenInput.normalized(token) else {
            errorMessage = "Paste your token from Hardcover. It should not contain spaces."
            failureCount += 1
            return
        }

        isValidating = true
        errorMessage = nil
        defer { isValidating = false }

        do {
            try await AuthSession.shared.signIn(.personalToken(cleanToken))
            let user = try await hardcoverService.validateToken()
            onSuccess(user)
        } catch {
            await AuthSession.shared.signOut()
            if error is URLError {
                errorMessage = "Could not reach Hardcover. Check your connection and try again."
            } else {
                errorMessage = "Hardcover did not accept this token. Copy the whole token from your Hardcover API settings and try again."
            }
            failureCount += 1
        }
    }
}

// MARK: - Token Help

private struct TokenInfoSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL

    var body: some View {
        NavigationStack {
            List {
                Section("Steps") {
                    step(1, "Sign in to **hardcover.app** in your browser.")
                    step(2, "Open **Account Settings**, then **Hardcover API**.")
                    step(3, "Copy the token shown on that page.")
                    step(4, "Return here and tap **Paste**, or paste it into the field.")
                }

                Section {
                    Button {
                        openURL(TokenInput.tokenPageURL)
                    } label: {
                        Label("Open Hardcover Token Page", systemImage: "safari")
                    }
                } footer: {
                    Text("Most people should use Sign in with Hardcover instead. A personal token also works: it lets Dustjacket read and update your own library, and you can reset it at any time from Hardcover.")
                }
            }
            .navigationTitle("Get Your Token")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }

    private func step(_ number: Int, _ text: LocalizedStringKey) -> some View {
        Label {
            Text(text)
        } icon: {
            Text("\(number)")
                .font(.caption.bold())
                .frame(width: 24, height: 24)
                .background(.quaternary, in: Circle())
        }
    }
}
