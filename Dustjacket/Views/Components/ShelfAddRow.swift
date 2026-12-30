import SwiftUI

/// A book found on the user's own shelf, ready to add to their copies: a tick box, the book, the edition
/// Dustjacket picked from the spine and why. Tapping the row ticks it; the menu changes the edition or the book.
struct ShelfAddRow: View {
    let item: ShelfItem
    let pick: ShelfScanManager.EditionPick?
    /// Editions are still on their way. Otherwise a book without one waits for the user to ask.
    let isScanWorking: Bool
    let isSelected: Bool
    let isAdded: Bool
    var isHighlighted = false
    var onToggle: () -> Void
    var onChangeEdition: () -> Void
    var onWrongBook: () -> Void
    var onFindEditions: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Button(action: onToggle) {
                HStack(spacing: 12) {
                    checkmark
                    BookCoverView(url: edition?.coverURL ?? item.match?.coverURL, width: 40, height: 60, cornerRadius: 4)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(item.match?.title ?? item.guess.title)
                            .font(.system(.subheadline, design: .serif, weight: .semibold))
                            .lineLimit(2)
                        if let authors = item.match?.authors, !authors.isEmpty {
                            Text(authors.joined(separator: ", "))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        editionLine
                        Label(item.positionText, systemImage: "mappin.and.ellipse")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(isAdded || edition == nil)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(isSelected ? .isSelected : [])
            .accessibilityHint(isAdded ? "" : "Double-tap to \(isSelected ? "skip" : "add") this book")

            if !isAdded {
                Menu {
                    Button("Change Edition", systemImage: "books.vertical", action: onChangeEdition)
                        .disabled(item.match == nil)
                    Button("Wrong Book?", systemImage: "magnifyingglass", action: onWrongBook)
                    if !isScanWorking, pick == .failed || pick == nil {
                        Button("Find Missing Editions", systemImage: "arrow.clockwise", action: onFindEditions)
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                        .frame(width: 32, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("Options for \(item.match?.title ?? item.guess.title)")
            }
        }
    }

    private var edition: Edition? {
        if case .chosen(let choice) = pick { return choice.edition }
        return nil
    }

    @ViewBuilder
    private var checkmark: some View {
        if isAdded {
            Image(systemName: "checkmark.seal.fill")
                .font(.title2)
                .foregroundStyle(.green)
                .accessibilityLabel("Added")
        } else {
            Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                .font(.title2)
                .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                .opacity(edition == nil ? 0.35 : 1)
                .contentTransition(.symbolEffect(.replace))
                .accessibilityHidden(true)
        }
    }

    @ViewBuilder
    private var editionLine: some View {
        switch pick {
        case .chosen(let choice):
            VStack(alignment: .leading, spacing: 1) {
                let details = Self.details(of: choice.edition)
                if !details.isEmpty {
                    Text(details)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Text(isAdded ? "Added to your copies" : choice.confidence.label)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(isAdded ? .green : color(for: choice.confidence))
            }
        case nil where !isScanWorking:
            Text("No edition picked yet")
                .font(.caption)
                .foregroundStyle(.secondary)
        case .loading, nil:
            HStack(spacing: 6) {
                ProgressView().controlSize(.mini)
                Text("Finding the edition…")
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        case .noEditions:
            Text("Hardcover lists no editions of this book")
                .font(.caption)
                .foregroundStyle(.secondary)
        case .failed:
            Text("Couldn't load editions")
                .font(.caption)
                .foregroundStyle(.orange)
        }
    }

    private func color(for confidence: ShelfEditionChooser.Confidence) -> Color {
        switch confidence {
        case .matchesSpine: return .green
        case .bestGuess: return .secondary
        case .chosenByYou: return .accentColor
        }
    }

    /// "Hardback · Tor · 2014".
    static func details(of edition: Edition) -> String {
        [edition.format?.rawValue, edition.publisher, edition.releaseYear.map(String.init)]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
            .joined(separator: " · ")
    }
}
