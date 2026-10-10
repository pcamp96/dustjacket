import SwiftUI

struct LoginView: View {
    @State private var token = ""
    @State private var isValidating = false
    @State private var errorMessage: String?
    @State private var failureCount = 0
    @State private var showTokenHelp = false

    @Environment(\.openURL) private var openURL

    var hardcoverService: HardcoverServiceProtocol
    var onSuccess: (HardcoverUser) -> Void

    private var canSignIn: Bool {
        !isValidating && TokenInput.normalized(token) != nil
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
                    Text("Dustjacket signs in with a Hardcover API token. Create one on Hardcover, then paste it here.")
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
                } header: {
                    Text("Get a token")
                }

                Section {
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
                        Task { await signIn() }
                    } label: {
                        HStack {
                            Spacer()
                            if isValidating {
                                ProgressView()
                            } else {
                                Text("Sign In").bold()
                            }
                            Spacer()
                        }
                    }
                    .disabled(!canSignIn)
                } header: {
                    Text("Connect")
                } footer: {
                    Text("Your token is stored in the iOS Keychain on this device.")
                }
            }
            .navigationTitle("Welcome")
            .navigationBarTitleDisplayMode(.inline)
            .sheet(isPresented: $showTokenHelp) {
                TokenInfoSheet()
            }
            .sensoryFeedback(.error, trigger: failureCount)
        }
    }

    private func signIn() async {
        guard let cleanToken = TokenInput.normalized(token) else {
            errorMessage = "Paste your token from Hardcover. It should not contain spaces."
            failureCount += 1
            return
        }

        isValidating = true
        errorMessage = nil
        defer { isValidating = false }

        do {
            try KeychainManager.save(token: cleanToken)
            let user = try await hardcoverService.validateToken()
            onSuccess(user)
        } catch {
            KeychainManager.deleteToken()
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
                    Text("Why a token? Hardcover does not offer sign-in with a password for third-party apps yet. The token lets Dustjacket read and update your own library. You can reset it at any time from Hardcover.")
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
