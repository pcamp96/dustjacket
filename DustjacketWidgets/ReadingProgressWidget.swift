import SwiftUI
import WidgetKit

/// Lock Screen widget: progress for the featured book, the one read most recently.
struct ReadingProgressWidget: Widget {
    let kind = "ReadingProgressWidget"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: ReadingTimelineProvider()) { entry in
            ReadingProgressAccessoryView(snapshot: entry.snapshot)
                .containerBackground(.fill.tertiary, for: .widget)
        }
        .configurationDisplayName("Reading Progress")
        .description("Progress for the book you are reading on your Lock Screen.")
        .supportedFamilies([.accessoryCircular, .accessoryRectangular])
    }
}

struct ReadingProgressAccessoryView: View {
    @Environment(\.widgetFamily) private var family
    let snapshot: WidgetSnapshot

    var body: some View {
        if let book = snapshot.featured {
            Group {
                switch family {
                case .accessoryCircular:
                    Gauge(value: book.progressFraction ?? 0) {
                        Image(systemName: "book")
                    } currentValueLabel: {
                        Text(percentText(book.progressFraction))
                    }
                    .gaugeStyle(.accessoryCircularCapacity)
                    // Lets the system tint the gauge in the tinted Lock Screen styles.
                    .widgetAccentable()
                default:
                    VStack(alignment: .leading, spacing: 2) {
                        Text(book.title)
                            .font(.headline)
                            .lineLimit(1)
                        if let fraction = book.progressFraction {
                            ProgressView(value: fraction)
                                .widgetAccentable()
                        }
                        Text(book.progressLabel ?? book.author)
                            .font(.caption)
                            .lineLimit(1)
                    }
                }
            }
            .widgetURL(DustjacketDeepLink.bookURL(id: book.id))
        } else {
            switch family {
            case .accessoryCircular:
                Image(systemName: "book.closed")
            default:
                Text("Nothing in progress")
                    .font(.headline)
            }
        }
    }

    private func percentText(_ fraction: Double?) -> String {
        guard let fraction else { return "--" }
        return "\(Int((fraction * 100).rounded()))%"
    }
}
