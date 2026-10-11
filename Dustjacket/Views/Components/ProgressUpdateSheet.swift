import SwiftUI
import UIKit

enum ProgressMode: String, CaseIterable {
    case pages = "Pages"
    case time = "Time"
    case percent = "Percent"
}

/// A progress value as the user entered it. Percentages are converted to pages or seconds before they are saved.
enum ProgressUpdate {
    case pages(Int)
    case percent(Double)
    case seconds(Int)
}

/// Enters progress for the open read. Offers only the units the book can support: pages or time, and percent when a total is known.
struct ProgressUpdateSheet: View {
    let bookTitle: String
    let totalPages: Int?
    let totalSeconds: Int?
    let isAudiobook: Bool
    var onSave: (ProgressUpdate) -> Void
    var onMarkFinished: (() -> Void)?

    @Environment(\.dismiss) private var dismiss
    @State private var mode: ProgressMode
    @State private var pages: Int
    @State private var percent: Double
    @State private var hours: Int
    @State private var minutes: Int

    init(
        bookTitle: String,
        totalPages: Int?,
        totalSeconds: Int? = nil,
        isAudiobook: Bool = false,
        currentPage: Int = 0,
        currentPercent: Double = 0,
        currentSeconds: Int = 0,
        onSave: @escaping (ProgressUpdate) -> Void,
        onMarkFinished: (() -> Void)? = nil
    ) {
        self.bookTitle = bookTitle
        self.totalPages = totalPages
        self.totalSeconds = totalSeconds
        self.isAudiobook = isAudiobook
        self.onSave = onSave
        self.onMarkFinished = onMarkFinished

        let hasTotal = isAudiobook ? totalSeconds != nil : totalPages != nil
        let initialMode: ProgressMode
        if isAudiobook {
            initialMode = currentSeconds > 0 || !hasTotal ? .time : .percent
        } else if currentPage > 0 || !hasTotal {
            initialMode = .pages
        } else {
            initialMode = .percent
        }

        _mode = State(initialValue: initialMode)
        _pages = State(initialValue: currentPage)
        _percent = State(initialValue: Self.initialPercent(
            currentPercent: currentPercent,
            currentPage: currentPage,
            totalPages: totalPages,
            currentSeconds: currentSeconds,
            totalSeconds: totalSeconds,
            isAudiobook: isAudiobook
        ))
        _hours = State(initialValue: currentSeconds / 3600)
        _minutes = State(initialValue: (currentSeconds % 3600) / 60)
    }

    /// The percent to start from. A local update clears the server percent, so it is derived from the
    /// current pages (or time) when needed. Starting at 0 would let a small nudge move progress backwards.
    static func initialPercent(
        currentPercent: Double,
        currentPage: Int,
        totalPages: Int?,
        currentSeconds: Int,
        totalSeconds: Int?,
        isAudiobook: Bool
    ) -> Double {
        var value = currentPercent
        if value <= 0 {
            if isAudiobook, let totalSeconds, totalSeconds > 0 {
                value = Double(currentSeconds) / Double(totalSeconds) * 100
            } else if !isAudiobook, let totalPages, totalPages > 0 {
                value = Double(currentPage) / Double(totalPages) * 100
            }
        }
        return min(max(value.rounded(), 0), 100)
    }

    /// Percent needs a known total. Without one, the sheet offers only pages or time.
    private var availableModes: [ProgressMode] {
        if isAudiobook {
            return totalSeconds != nil ? [.time, .percent] : [.time]
        }
        return totalPages != nil ? [.pages, .percent] : [.pages]
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Progress type", selection: $mode) {
                        ForEach(availableModes, id: \.self) { option in
                            Text(option.rawValue).tag(option)
                        }
                    }
                    .pickerStyle(.segmented)
                    .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
                }

                Section {
                    inputForMode
                } footer: {
                    Text(footerText)
                }

                Section {
                    Button {
                        save(currentUpdate)
                    } label: {
                        Text("Save Progress")
                            .frame(maxWidth: .infinity)
                            .fontWeight(.semibold)
                    }
                    .disabled(!canSave)

                    if let onMarkFinished {
                        Button {
                            onMarkFinished()
                            UINotificationFeedbackGenerator().notificationOccurred(.success)
                            dismiss()
                        } label: {
                            Label("Mark as Finished", systemImage: "checkmark.circle")
                                .frame(maxWidth: .infinity)
                        }
                    }
                }
            }
            .navigationTitle(bookTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    // MARK: - Inputs

    @ViewBuilder
    private var inputForMode: some View {
        switch mode {
        case .pages:
            LabeledContent("Current page") {
                TextField("Page", value: $pages, format: .number)
                    .keyboardType(.numberPad)
                    .multilineTextAlignment(.trailing)
                    .accessibilityLabel("Current page")
            }
        case .time:
            HStack {
                Stepper("Hours \(hours)", value: $hours, in: 0...99)
                Stepper("Minutes \(minutes)", value: $minutes, in: 0...59)
            }
            LabeledContent("Listened") {
                Text(String(format: "%d h %02d m", hours, minutes))
                    .monospacedDigit()
            }
        case .percent:
            VStack(alignment: .leading, spacing: 8) {
                LabeledContent("Complete") {
                    Text("\(Int(percent.rounded()))%")
                        .monospacedDigit()
                }
                Slider(value: $percent, in: 0...100, step: 1)
                    .accessibilityLabel("Percent complete")
                    .accessibilityValue("\(Int(percent.rounded())) percent")
            }
        }
    }

    private var footerText: String {
        switch mode {
        case .pages:
            if let totalPages { return "Of \(totalPages) pages" }
            return "Page count unknown for this edition."
        case .time:
            if let totalSeconds {
                let total = totalSeconds / 60
                return "Audio length \(total / 60) h \(total % 60) m"
            }
            return "Audio length unknown for this edition."
        case .percent:
            if isAudiobook, let totalSeconds {
                return "Converted to listening time using the \(totalSeconds / 3600) h audio length."
            }
            if let totalPages {
                return "Converted to pages using the \(totalPages)-page count."
            }
            return ""
        }
    }

    private var canSave: Bool {
        switch mode {
        case .pages: return pages >= 0
        case .time: return hours > 0 || minutes > 0
        case .percent: return true
        }
    }

    private var currentUpdate: ProgressUpdate {
        switch mode {
        case .pages: return .pages(pages)
        case .percent: return .percent(percent)
        case .time: return .seconds(hours * 3600 + minutes * 60)
        }
    }

    private func save(_ update: ProgressUpdate) {
        onSave(update)
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        dismiss()
    }
}
