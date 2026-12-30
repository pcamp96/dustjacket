import SwiftUI

/// Who can see a new journal entry or goal (Hardcover privacy ids: 1 Public, 2 Followers, 3 Private).
/// Private unless the person chooses otherwise.
enum PrivacyDefaults {
    static let publicId = 1
    static let privateId = 3
    static let journalPrivacyKey = "defaultJournalPrivacyId"

    /// The choice in Settings.
    static var journalPrivacyId: Int {
        let stored = UserDefaults.standard.integer(forKey: journalPrivacyKey)
        return stored == 0 ? privateId : stored
    }

    /// What a new entry starts with. Private too when the book's own privacy isn't known, because it could be private.
    static func startingJournalPrivacy(bookPrivacy: Int?) -> Int {
        guard let bookPrivacy, bookPrivacy != privateId else { return privateId }
        return journalPrivacyId
    }
}

/// The "Who can see this" row.
struct VisibilityPicker: View {
    @Binding var selection: Int
    /// On a private book there is nothing to choose.
    var isAlwaysPrivate = false

    var body: some View {
        if isAlwaysPrivate {
            LabeledContent("Who can see this", value: "Private")
        } else {
            Picker("Who can see this", selection: $selection) {
                Text("Public").tag(PrivacyDefaults.publicId)
                Text("Followers").tag(2)
                Text("Private").tag(PrivacyDefaults.privateId)
            }
        }
    }
}
