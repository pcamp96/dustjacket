import SwiftUI

/// "Would I like this?": a fit verdict for one book, worked out from the user's own library, with the books
/// that led to it. The score comes from `TasteScorer`; Apple Intelligence writes the explanation.
struct WouldILikeThisView: View {
    let book: Book

    @State private var verdict: TasteVerdict?
    @State private var tasteBook: TasteBook?
    @State private var explanation: VerdictExplanation?
    @State private var isExplaining = false
    @State private var errorMessage: String?
    @State private var addedTick = 0
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var libraryManager = LibraryManager.shared

    private let taste = TasteManager.shared

    var body: some View {
        List {
            Section {
                header
            }

            if let verdict {
                verdictSection(verdict)
                explanationSection(verdict)
                if !verdict.lovedEvidence.isEmpty {
                    Section("Because You Liked") {
                        ForEach(verdict.lovedEvidence) { EvidenceRow(evidence: $0) }
                    }
                    .revealTransition()
                }
                if !verdict.warningEvidence.isEmpty || !watchOuts(verdict).isEmpty {
                    Section("Heads Up") {
                        ForEach(watchOuts(verdict), id: \.self) { note in
                            Label(note, systemImage: "exclamationmark.triangle")
                                .font(.subheadline)
                        }
                        ForEach(verdict.warningEvidence) { EvidenceRow(evidence: $0) }
                    }
                    .revealTransition()
                }
                if verdict.relation == nil {
                    Section {
                        Button {
                            BookActions.setStatus(book, to: .wantToRead)
                            ToastCenter.shared.confirm("Added to Want to Read")
                            addedTick += 1
                        } label: {
                            Label("Add to Want to Read", systemImage: "bookmark")
                        }
                        .disabled(libraryManager.anyBook(withID: book.id)?.statusId != nil)
                    }
                }
            } else if let errorMessage {
                Section {
                    Label(errorMessage, systemImage: "exclamationmark.triangle")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    AsyncButton("Try Again", workingTitle: "Checking…") { await load() }
                }
            } else {
                Section {
                    WorkingRow(
                        title: taste.buildStep?.title ?? "Comparing with your library…",
                        detail: taste.buildStep == .loadingLibrary ? "The first check reads your whole library. Later ones are instant." : nil
                    )
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Would I Like This?")
        .navigationBarTitleDisplayMode(.inline)
        .motionAnimation(value: verdict?.score)
        .motionAnimation(value: explanation)
        .sensoryFeedback(.success, trigger: addedTick)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Done") { dismiss() }
            }
        }
        .task(id: book.id) { await load() }
    }

    private var header: some View {
        HStack(spacing: 14) {
            BookCoverView(url: book.coverURL, width: 54, height: 81, cornerRadius: 6)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(book.title)
                    .font(DustjacketTheme.bookTitleFont)
                    .lineLimit(3)
                if !book.displayAuthor.isEmpty {
                    Text(book.displayAuthor)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func verdictSection(_ verdict: TasteVerdict) -> some View {
        Section {
            VStack(alignment: .leading, spacing: 10) {
                if let relation = verdict.relation {
                    Text(relation.message)
                        .font(.subheadline.weight(.semibold))
                }
                TierBadge(tier: verdict.tier, large: true)
                TasteScoreBar(score: verdict.score, tier: verdict.tier)
                if verdict.isLowConfidence {
                    Text("Rough guess: there isn't much in your library like this yet, or Hardcover has few tags for it.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 4)
        }
        .revealTransition()
    }

    @ViewBuilder
    private func explanationSection(_ verdict: TasteVerdict) -> some View {
        Section {
            if let explanation {
                Text(explanation.reasoning)
                    .font(.body)
                    .fixedSize(horizontal: false, vertical: true)
            } else if isExplaining {
                WorkingRow(title: "Writing an explanation…")
            }
            AIQuotaNotice()
        } header: {
            Text("Why")
        } footer: {
            if let explanation {
                AIEngineFootnote(engine: explanation.engine)
            }
        }
    }

    /// The model's cautions plus the ones worked out in code, without repeats.
    private func watchOuts(_ verdict: TasteVerdict) -> [String] {
        var notes = verdict.watchOuts
        for note in explanation?.watchOuts ?? [] where !notes.contains(where: { TitleMatching.titleSimilarity($0, note) > 0.7 }) {
            notes.append(note)
        }
        return Array(notes.prefix(4))
    }

    private func load() async {
        errorMessage = nil
        do {
            let result = try await taste.verdict(forBookId: book.id)
            verdict = result.verdict
            tasteBook = result.book
            isExplaining = true
            explanation = await taste.explanation(for: result.verdict, book: result.book)
            isExplaining = false
        } catch {
            isExplaining = false
            errorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }
}
