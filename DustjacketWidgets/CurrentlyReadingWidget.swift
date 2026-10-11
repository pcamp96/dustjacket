import SwiftUI
import WidgetKit

/// Home Screen widget: the books you are reading, with progress. Small shows one book, medium up to three.
struct CurrentlyReadingWidget: Widget {
    let kind = "CurrentlyReadingWidget"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: ReadingTimelineProvider()) { entry in
            CurrentlyReadingView(snapshot: entry.snapshot)
                .containerBackground(.fill.tertiary, for: .widget)
        }
        .configurationDisplayName("Currently Reading")
        .description("See your current books and how far you have got.")
        .supportedFamilies([.systemSmall, .systemMedium])
    }
}

struct CurrentlyReadingView: View {
    @Environment(\.widgetFamily) private var family
    let snapshot: WidgetSnapshot

    var body: some View {
        if snapshot.currentlyReading.isEmpty {
            EmptyReadingView()
        } else if family == .systemSmall, let book = snapshot.featured {
            SmallReadingView(book: book)
                .widgetURL(DustjacketDeepLink.bookURL(id: book.id))
        } else {
            MediumReadingView(books: Array(snapshot.currentlyReading.prefix(3)))
        }
    }
}

private struct SmallReadingView: View {
    let book: WidgetSnapshot.Reading

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Spacer(minLength: 0)
            Text(book.title)
                .font(.headline)
                .lineLimit(3)
                .minimumScaleFactor(0.8)
            Text(book.author)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer(minLength: 0)
            ProgressRow(fraction: book.progressFraction, label: book.progressLabel)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct MediumReadingView: View {
    let books: [WidgetSnapshot.Reading]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(books) { book in
                // Each row opens its own book.
                Link(destination: DustjacketDeepLink.bookURL(id: book.id)) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(book.title)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                        ProgressRow(fraction: book.progressFraction, label: book.progressLabel)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct EmptyReadingView: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Image(systemName: "book.closed")
                .foregroundStyle(.secondary)
            Text("Nothing in progress")
                .font(.headline)
            Text("Start a book in Dustjacket to see it here.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// A progress bar with a label. Books with an unknown total show only the label.
struct ProgressRow: View {
    let fraction: Double?
    let label: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            if let fraction {
                ProgressView(value: fraction)
                    .tint(.primary)
            }
            if let label {
                Text(label)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
    }
}
