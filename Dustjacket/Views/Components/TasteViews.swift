import SwiftUI

// Shared pieces for "Would I like this?", the shelf scan and the taste profile.

extension TasteTier {
    var color: Color {
        switch self {
        case .wheelhouse: return .green
        case .worthATry: return .teal
        case .coinFlip: return .orange
        case .notForYou: return .secondary
        }
    }
}

/// "Great fit" with its icon, tinted by tier. `large` is the headline on the verdict screen.
struct TierBadge: View {
    let tier: TasteTier
    var large = false

    var body: some View {
        Label(large ? tier.title : tier.shortTitle, systemImage: tier.systemImage)
            .font(large ? .title3.weight(.semibold) : .caption.weight(.semibold))
            .foregroundStyle(tier.color)
            .labelStyle(.titleAndIcon)
            .accessibilityLabel(tier.title)
    }
}

/// A 0–100 fit bar with the number beside it.
struct TasteScoreBar: View {
    let score: Int
    let tier: TasteTier

    var body: some View {
        HStack(spacing: 10) {
            ProgressView(value: Double(score), total: 100)
                .tint(tier.color)
            Text("\(score)")
                .font(.subheadline.monospacedDigit().weight(.semibold))
                .foregroundStyle(.secondary)
                .contentTransition(.numericText(value: Double(score)))
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Fit score")
        .accessibilityValue("\(score) out of 100")
    }
}

/// A library book cited as evidence. Opens the book when it is in the library.
struct EvidenceRow: View {
    let evidence: VerdictEvidence
    @ObservedObject private var libraryManager = LibraryManager.shared

    var body: some View {
        if let book = libraryManager.anyBook(withID: evidence.bookId) {
            NavigationLink {
                BookDetailView(book: book)
            } label: {
                content
            }
        } else {
            content
        }
    }

    private var content: some View {
        HStack(spacing: 12) {
            BookCoverView(url: evidence.coverURL, width: 36, height: 54, cornerRadius: 4)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(evidence.title)
                    .font(.system(.subheadline, design: .serif, weight: .semibold))
                    .lineLimit(2)
                Text("You \(evidence.relationText)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                let traits = evidence.statusId == ReadingStatus.didNotFinish.rawValue || (evidence.rating ?? 5) < 3
                    ? evidence.disliked : evidence.liked
                if !traits.isEmpty {
                    Text(traits.prefix(3).joined(separator: " · "))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// Private Cloud Compute quota, shown persistently where a request would spend it (WWDC26 guidance: a
/// label, not an alert, plus the system's option to raise the limit).
struct AIQuotaNotice: View {
    private let status = IntelligenceStatus.shared

    var body: some View {
        switch status.quota {
        case .nearingLimit:
            notice("You're close to today's Apple Intelligence limit.", tint: .orange)
        case .limitReached:
            notice("You've reached today's Apple Intelligence limit. Dustjacket will use the on-device model where it can.", tint: .red)
        case .normal, .notApplicable:
            EmptyView()
        }
    }

    private func notice(_ text: String, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(text, systemImage: "gauge.with.dots.needle.67percent")
                .font(.footnote)
                .foregroundStyle(tint)
            if status.canRaiseLimit {
                Button("Show Options") { status.showLimitIncreaseOptions() }
                    .font(.footnote.weight(.semibold))
            }
        }
    }
}

/// "Written by Apple Intelligence" style footnote for a result.
struct AIEngineFootnote: View {
    let engine: AIEngine?
    var subject = "Explanation"

    var body: some View {
        Group {
            switch engine {
            case .cloud?:
                Text("\(subject) by Apple Intelligence on Private Cloud Compute. Your library isn't stored.")
            case .onDevice?:
                Text("\(subject) by Apple Intelligence on this iPhone.")
            case nil:
                Text("\(subject) from your ratings and tags. Apple Intelligence isn't available on this iPhone.")
            }
        }
        .font(.caption)
        .foregroundStyle(.secondary)
    }
}
