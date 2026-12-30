import SwiftUI

struct ReviewEditorView: View {
    let bookTitle: String
    @State private var reviewText: String
    @State private var hasSpoilers: Bool
    var onSave: (String, Bool) -> Void

    @Environment(\.dismiss) private var dismiss
    private let savedText: String
    private let savedSpoilers: Bool

    init(bookTitle: String, reviewText: String, hasSpoilers: Bool = false, onSave: @escaping (String, Bool) -> Void) {
        self.bookTitle = bookTitle
        self.onSave = onSave
        savedText = reviewText
        savedSpoilers = hasSpoilers
        _reviewText = State(initialValue: reviewText)
        _hasSpoilers = State(initialValue: hasSpoilers)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                TextEditor(text: $reviewText)
                    .frame(minHeight: 200)
                    .padding(8)
                    .background(.quaternary.opacity(0.5))
                    .clipShape(RoundedRectangle(cornerRadius: 8))

                Toggle(isOn: $hasSpoilers) {
                    Label("Contains Spoilers", systemImage: "eye.slash")
                        .font(.subheadline)
                }

                Spacer()

                Button {
                    onSave(reviewText, hasSpoilers)
                    dismiss()
                } label: {
                    Text("Save Review")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                }
                .buttonStyle(.borderedProminent)
                .disabled(reviewText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding()
            .navigationTitle("Review: \(bookTitle)")
            .navigationBarTitleDisplayMode(.inline)
            .cancelKeepingTypedText(hasChanges: reviewText != savedText || hasSpoilers != savedSpoilers)
        }
        .presentationDetents([.medium, .large])
    }
}
