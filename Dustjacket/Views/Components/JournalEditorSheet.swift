import SwiftUI

struct JournalEditorSheet: View {
    let bookTitle: String
    /// The book's own privacy, or nil when it isn't known.
    let bookPrivacy: Int?
    var onSave: (String, String, Int) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var selectedEvent = "note"
    @State private var entryText = ""
    /// Nil until the person picks one here.
    @State private var pickedPrivacy: Int?

    private var isPrivateBook: Bool { bookPrivacy == PrivacyDefaults.privateId }
    private var privacy: Int {
        isPrivateBook ? PrivacyDefaults.privateId : pickedPrivacy ?? PrivacyDefaults.startingJournalPrivacy(bookPrivacy: bookPrivacy)
    }

    private let events = [
        ("started", "Started Reading"),
        ("paused", "Paused"),
        ("finished", "Finished"),
        ("note", "Note")
    ]

    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                // Event type
                Picker("Event", selection: $selectedEvent) {
                    ForEach(events, id: \.0) { event in
                        Text(event.1).tag(event.0)
                    }
                }
                .pickerStyle(.segmented)

                // Note text
                TextEditor(text: $entryText)
                    .frame(minHeight: 120)
                    .padding(8)
                    .background(.quaternary.opacity(0.5))
                    .clipShape(RoundedRectangle(cornerRadius: 8))

                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Who can see this")
                            .accessibilityHidden(!isPrivateBook)
                        Spacer()
                        VisibilityPicker(selection: Binding(get: { privacy }, set: { pickedPrivacy = $0 }), isAlwaysPrivate: isPrivateBook)
                            .labelsHidden()
                    }
                    if privacy == PrivacyDefaults.publicId {
                        Text("Anyone on Hardcover can see this entry.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }

                Spacer()

                Button {
                    onSave(selectedEvent, entryText, privacy)
                    dismiss()
                } label: {
                    Text("Save Entry")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                }
                .buttonStyle(.borderedProminent)
            }
            .padding()
            .navigationTitle("Journal Entry")
            .navigationBarTitleDisplayMode(.inline)
            .cancelKeepingTypedText(hasChanges: !entryText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .presentationDetents([.medium])
    }
}
