import SwiftUI

/// What Dustjacket has learned about the user's taste: the summary (editable), the tags and authors behind
/// verdicts, and a rebuild. Reached from You > Reading.
struct TasteProfileView: View {
    @State private var showSummaryEditor = false
    private let taste = TasteManager.shared
    private let status = IntelligenceStatus.shared

    var body: some View {
        List {
            if let profile = taste.profile {
                summarySection(profile)
                tagsSection(title: "You Gravitate To", tags: profile.topTags(positive: true, limit: 12), positive: true)
                tagsSection(title: "You Tend to Avoid", tags: profile.topTags(positive: false, limit: 8), positive: false)
                authorsSection(profile)
                detailsSection(profile)
            } else if let step = taste.buildStep {
                Section {
                    progressRow(step)
                }
            } else {
                Section {
                    ContentUnavailableView {
                        Label("No Taste Profile Yet", systemImage: "books.vertical")
                    } description: {
                        Text(taste.lastError ?? "Dustjacket reads your ratings, reviews and finished books to learn what you like.")
                    } actions: {
                        AsyncButton("Build My Profile", workingTitle: "Building…") {
                            await taste.prepareProfile(forceRebuild: true)
                        }
                        .buttonStyle(.borderedProminent)
                    }
                }
                .listRowBackground(Color.clear)
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Your Taste")
        .motionAnimation(value: taste.profile?.builtAt)
        .motionAnimation(value: taste.buildStep)
        .sheet(isPresented: $showSummaryEditor) {
            NavigationStack {
                TasteSummaryEditor(initialText: taste.profile?.summary ?? "") { text in
                    taste.setUserSummary(text)
                }
            }
        }
        .task {
            status.refresh()
            await taste.prepareProfile()
        }
        .refreshable {
            await taste.prepareProfile(forceRebuild: true)
        }
    }

    @ViewBuilder
    private func progressRow(_ step: TasteManager.BuildStep) -> some View {
        if case .readingReviews(let done, let total) = step {
            CountedProgressView(title: step.title, completed: done, total: total, detail: "On this iPhone, with Apple Intelligence")
        } else {
            WorkingRow(title: step.title)
        }
    }

    private func summarySection(_ profile: TasteProfile) -> some View {
        Section {
            if let summary = profile.summary {
                Text(summary)
                    .font(.body)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text("Rate or review a few more books and Dustjacket will describe your taste here.")
                    .foregroundStyle(.secondary)
            }
            Button("Edit Summary", systemImage: "pencil") { showSummaryEditor = true }
            if status.anyAvailable {
                AsyncButton(workingTitle: "Writing…", isWorking: taste.buildStep == .summarizing) {
                    await taste.regenerateSummary()
                } label: {
                    Label("Rewrite with Apple Intelligence", systemImage: "arrow.clockwise")
                }
            }
            AIQuotaNotice()
        } header: {
            Text("Summary")
        } footer: {
            Text(profile.userSummary != nil
                 ? "You wrote this summary. Verdicts use it as context."
                 : "Verdicts use this summary as context. Edit it if it misses something.")
        }
    }

    @ViewBuilder
    private func tagsSection(title: String, tags: [TagAffinity], positive: Bool) -> some View {
        if !tags.isEmpty {
            Section(title) {
                ForEach(tags, id: \.name) { tag in
                    HStack {
                        Text(tag.name)
                        Spacer()
                        ProgressView(value: abs(tag.affinity))
                            .tint(positive ? .green : .orange)
                            .frame(width: 80)
                            .accessibilityHidden(true)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityValue(strength(tag.affinity))
                }
            }
        }
    }

    @ViewBuilder
    private func authorsSection(_ profile: TasteProfile) -> some View {
        let favorites = favoriteAuthors(profile)
        if !favorites.isEmpty {
            Section("Favorite Authors") {
                ForEach(favorites, id: \.self) { Text($0) }
            }
        }
    }

    private func detailsSection(_ profile: TasteProfile) -> some View {
        Section {
            LabeledContent("Books with a signal", value: "\(profile.signalBooks.count)")
            LabeledContent("Reviews read", value: "\(profile.reviewTraits.count)")
            LabeledContent("Updated", value: profile.builtAt.formatted(.relative(presentation: .named)))
            AsyncButton("Rebuild from Hardcover", workingTitle: taste.buildStep?.title ?? "Rebuilding…", isWorking: taste.isBuilding) {
                await taste.prepareProfile(forceRebuild: true)
            }
            if let error = taste.lastError {
                Text(error)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        } footer: {
            if !profile.hasUsefulSignal {
                Text("Rate at least \(TasteProfileBuilder.minimumSignalBooks) books for confident verdicts.")
            } else if let reason = status.unavailableReason {
                Text("\(reason) Verdicts still work, without written explanations.")
            } else {
                Text("Reviews are read on this iPhone. Summaries and explanations use Apple Intelligence on Private Cloud Compute when available, which doesn't store your data.")
            }
        }
    }

    private func favoriteAuthors(_ profile: TasteProfile) -> [String] {
        let names = Dictionary(
            profile.signalBooks.flatMap(\.book.authors).map { (TasteProfileBuilder.foldedAuthor($0), $0) },
            uniquingKeysWith: { first, _ in first }
        )
        return profile.authorAffinity
            .filter { $0.value > 0.35 }
            .sorted { $0.value > $1.value }
            .prefix(8)
            .compactMap { names[$0.key] }
    }

    private func strength(_ affinity: Double) -> String {
        switch abs(affinity) {
        case 0.6...: return "Strong"
        case 0.35..<0.6: return "Moderate"
        default: return "Slight"
        }
    }
}

private struct TasteSummaryEditor: View {
    let onSave: (String) -> Void
    @State private var text: String
    @Environment(\.dismiss) private var dismiss
    private let savedText: String

    init(initialText: String, onSave: @escaping (String) -> Void) {
        savedText = initialText
        self.onSave = onSave
        _text = State(initialValue: initialText)
    }

    var body: some View {
        Form {
            Section {
                TextEditor(text: $text)
                    .frame(minHeight: 180)
            } footer: {
                Text("Describe what you like and don't like in your own words. Leave it empty to use the generated summary.")
            }
        }
        .navigationTitle("Your Taste")
        .navigationBarTitleDisplayMode(.inline)
        .cancelKeepingTypedText(hasChanges: text != savedText)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") {
                    onSave(text)
                    dismiss()
                }
            }
        }
    }
}
