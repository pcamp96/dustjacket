import SwiftUI

/// Enter a new Hardcover token for the signed-in account. Unlike signing out, this keeps every queued change.
struct ReplaceTokenView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @ObservedObject private var syncManager = SyncManager.shared

    @State private var token = ""
    @State private var isValidating = false
    @State private var errorMessage: String?
    @State private var confirmUnknownAccount: (token: String, user: HardcoverUser)?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text("Use a new token for the same Hardcover account. Your \(syncManager.pendingCount) queued changes are kept and sent once the token is accepted.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Button {
                        openURL(TokenInput.tokenPageURL)
                    } label: {
                        Label("Open Hardcover Token Page", systemImage: "safari")
                    }
                }

                Section {
                    SecureField("API token", text: $token)
                        .textContentType(.password)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                    PasteButton(payloadType: String.self) { strings in
                        if let pasted = strings.first { token = pasted }
                    }
                    if let errorMessage {
                        Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                } footer: {
                    Text("Your token is stored in the iOS Keychain on this device.")
                }
            }
            .navigationTitle("Replace Token")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if isValidating {
                        ProgressView()
                    } else {
                        Button("Save") { Task { await save() } }
                            .disabled(TokenInput.normalized(token) == nil)
                    }
                }
            }
            .confirmationDialog(
                "Use this account?",
                isPresented: Binding(
                    get: { confirmUnknownAccount != nil },
                    set: { if !$0 { confirmUnknownAccount = nil } }
                ),
                titleVisibility: .visible,
                presenting: confirmUnknownAccount
            ) { pending in
                Button("Use @\(pending.user.username)") {
                    Task {
                        await apply(pending.token, user: pending.user)
                    }
                }
                Button("Cancel", role: .cancel) {}
            } message: { pending in
                Text("Dustjacket could not confirm which account it was signed in to. Queued changes will be sent to @\(pending.user.username). Only continue if that is your account.")
            }
        }
    }

    private func save() async {
        guard let cleanToken = TokenInput.normalized(token) else { return }
        isValidating = true
        errorMessage = nil
        defer { isValidating = false }

        let user: HardcoverUser
        do {
            user = try await TokenReplacement.validate(cleanToken)
        } catch {
            errorMessage = error is URLError
                ? "Could not reach Hardcover. Check your connection and try again."
                : "Hardcover did not accept this token. Copy the whole token from your Hardcover API settings and try again."
            return
        }

        switch TokenReplacement.decision(for: user, signedInUserId: SessionCleanup.signedInUserId) {
        case .sameAccount:
            await apply(cleanToken, user: user)
        case .unknownAccount:
            confirmUnknownAccount = (cleanToken, user)
        case .differentAccount(let username):
            errorMessage = "This token is for @\(username), a different account. To switch accounts, sign out in Settings. Queued changes are discarded when you sign out."
        }
    }

    private func apply(_ token: String, user: HardcoverUser) async {
        do {
            try await TokenReplacement.apply(token, user: user)
            dismiss()
        } catch {
            errorMessage = "The token could not be saved to the Keychain. Try again."
        }
    }
}
