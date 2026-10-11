import SwiftUI

struct ActivityView: View {
    @StateObject private var activityManager = ActivityManager.shared

    var body: some View {
        Group {
            if activityManager.isLoading && activityManager.activities.isEmpty {
                List {
                    WorkingRow(title: "Loading activity…")
                    SkeletonBookRows()
                }
                .listStyle(.plain)
                .transition(.opacity)
            } else if activityManager.activities.isEmpty {
                ContentUnavailableView {
                    Label(
                        activityManager.errorMessage == nil ? "No Activity Yet" : "Could Not Load Activity",
                        systemImage: activityManager.errorMessage == nil ? "clock.arrow.circlepath" : "exclamationmark.triangle"
                    )
                } description: {
                    Text(activityManager.errorMessage ?? "Your recent library changes will appear here as you add and read books.")
                } actions: {
                    if activityManager.errorMessage != nil {
                        AsyncButton("Try Again", workingTitle: "Loading…", isWorking: activityManager.isLoading) {
                            await activityManager.fetchActivities()
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }
                .transition(.opacity)
            } else {
                List(activityManager.activities) { activity in
                    HStack(spacing: 12) {
                        BookCoverView(url: activity.bookCoverURL, width: 40, height: 60, cornerRadius: 4)

                        VStack(alignment: .leading, spacing: 3) {
                            if let title = activity.bookTitle {
                                Text(title)
                                    .font(.subheadline.bold())
                                    .lineLimit(2)
                            }
                            Text(activity.event)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            if let date = HardcoverDateFormat.isoDate(from: activity.createdAt) {
                                Text(date, style: .relative)
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                            }
                        }
                    }
                    .padding(.vertical, 2)
                    .accessibilityElement(children: .combine)
                }
                .listStyle(.plain)
            }
        }
        .navigationTitle("Activity")
        .motionAnimation(value: activityManager.isLoading && activityManager.activities.isEmpty)
        .motionAnimation(value: activityManager.activities.count)
        .task {
            await activityManager.fetchActivities()
        }
        .refreshable {
            await activityManager.fetchActivities()
        }
    }
}
