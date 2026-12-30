import SwiftUI

/// Cancel for a sheet with typed text. Asks first when something would be lost.
struct DiscardingCancelButton: View {
    let hasChanges: Bool
    @Environment(\.dismiss) private var dismiss
    @State private var isAsking = false

    var body: some View {
        Button("Cancel") {
            if hasChanges { isAsking = true } else { dismiss() }
        }
        .alert("Discard Changes?", isPresented: $isAsking) {
            Button("Discard", role: .destructive) { dismiss() }
            Button("Keep Editing", role: .cancel) {}
        } message: {
            Text("What you typed won't be saved.")
        }
    }
}

extension View {
    /// Puts Cancel in the toolbar. While there are changes, it asks first and swiping the sheet down does nothing.
    func cancelKeepingTypedText(hasChanges: Bool) -> some View {
        interactiveDismissDisabled(hasChanges)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    DiscardingCancelButton(hasChanges: hasChanges)
                }
            }
    }
}
