import Observation
import SwiftUI

// MARK: - Motion

/// Shared motion choices. Every animation in the app goes through these, so Reduce Motion is respected in one place:
/// movement becomes a short cross-fade.
enum Motion {
    /// State swaps inside a screen: loading to loaded, filters, sections appearing.
    static let standard: Animation = .smooth(duration: 0.35)
    /// Small, direct responses to a tap: buttons, badges, chips.
    static let quick: Animation = .snappy(duration: 0.25)
    /// What every animation becomes with Reduce Motion on.
    static let reduced: Animation = .easeInOut(duration: 0.2)

    static func animation(_ base: Animation = standard, reduceMotion: Bool) -> Animation {
        reduceMotion ? reduced : base
    }

    /// `withAnimation` that respects Reduce Motion. Reads the setting from UIKit, for use outside a view body.
    @MainActor
    static func withMotion<Result>(_ base: Animation = standard, _ body: () throws -> Result) rethrows -> Result {
        try withAnimation(animation(base, reduceMotion: UIAccessibility.isReduceMotionEnabled), body)
    }
}

private struct MotionAnimationModifier<Value: Equatable>: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let base: Animation
    let value: Value

    func body(content: Content) -> some View {
        content.animation(Motion.animation(base, reduceMotion: reduceMotion), value: value)
    }
}

private struct RevealTransitionModifier: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let edge: Edge?

    func body(content: Content) -> some View {
        if reduceMotion {
            content.transition(.opacity)
        } else if let edge {
            content.transition(.move(edge: edge).combined(with: .opacity))
        } else {
            content.transition(.scale(scale: 0.96).combined(with: .opacity))
        }
    }
}

extension View {
    /// `.animation(_:value:)` that falls back to a cross-fade with Reduce Motion on.
    func motionAnimation<Value: Equatable>(_ base: Animation = Motion.standard, value: Value) -> some View {
        modifier(MotionAnimationModifier(base: base, value: value))
    }

    /// Slides in from an edge (or scales in slightly when `edge` is nil) and fades. Only fades with Reduce Motion on.
    func revealTransition(edge: Edge? = nil) -> some View {
        modifier(RevealTransitionModifier(edge: edge))
    }
}

// MARK: - Async button

/// A button for work that takes time. While the action runs, the label becomes a spinner (with optional
/// progress text), the button is disabled so a second tap does nothing, and VoiceOver hears the progress text.
struct AsyncButton<Label: View>: View {
    var role: ButtonRole?
    /// Shown next to the spinner while the action runs, e.g. "Preparing preview…". Nil keeps the label.
    var workingTitle: String?
    /// Also shows the working state when the work was started elsewhere (for example, by a manager).
    var isWorking: Bool
    let action: () async -> Void
    @ViewBuilder var label: () -> Label

    @State private var isRunning = false

    init(
        role: ButtonRole? = nil,
        workingTitle: String? = nil,
        isWorking: Bool = false,
        action: @escaping () async -> Void,
        @ViewBuilder label: @escaping () -> Label
    ) {
        self.role = role
        self.workingTitle = workingTitle
        self.isWorking = isWorking
        self.action = action
        self.label = label
    }

    private var showsWorking: Bool { isRunning || isWorking }

    var body: some View {
        Button(role: role) {
            guard !showsWorking else { return }
            isRunning = true
            Task {
                await action()
                isRunning = false
            }
        } label: {
            HStack(spacing: 8) {
                if showsWorking {
                    ProgressView()
                        .controlSize(.small)
                        .transition(.opacity)
                    if let workingTitle {
                        Text(workingTitle)
                            .transition(.opacity)
                    } else {
                        label()
                    }
                } else {
                    label()
                        .transition(.opacity)
                }
            }
            .motionAnimation(Motion.quick, value: showsWorking)
        }
        .disabled(showsWorking)
        .accessibilityValue(showsWorking ? (workingTitle ?? "In progress") : "")
    }
}

extension AsyncButton where Label == Text {
    init(
        _ title: String,
        role: ButtonRole? = nil,
        workingTitle: String? = nil,
        isWorking: Bool = false,
        action: @escaping () async -> Void
    ) {
        self.init(role: role, workingTitle: workingTitle, isWorking: isWorking, action: action) {
            Text(title)
        }
    }
}

// MARK: - Inline status

/// A spinner with a status line, for a step that is still running ("Checking your [DJ] lists…").
struct WorkingRow: View {
    let title: String
    var detail: String?

    var body: some View {
        HStack(spacing: 12) {
            ProgressView()
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.subheadline)
                    .contentTransition(.opacity)
                if let detail {
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .contentTransition(.opacity)
                }
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }
}

/// "12 of 37" with a determinate bar. The numbers roll as they change.
struct CountedProgressView: View {
    let title: String
    let completed: Int
    let total: Int
    var detail: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(title)
                    .font(.subheadline)
                Spacer()
                Text("\(completed) of \(total)")
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .contentTransition(.numericText(value: Double(completed)))
            }
            ProgressView(value: Double(min(completed, total)), total: Double(max(total, 1)))
            if let detail {
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .contentTransition(.opacity)
            }
        }
        .motionAnimation(Motion.quick, value: completed)
        .padding(.vertical, 2)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue("\(completed) of \(total)" + (detail.map { ", \($0)" } ?? ""))
    }
}

// MARK: - Skeletons

/// Placeholder rows shown while a list loads for the first time.
struct SkeletonBookRows: View {
    var count = 6

    var body: some View {
        ForEach(0..<count, id: \.self) { _ in
            HStack(spacing: 12) {
                RoundedRectangle(cornerRadius: 4)
                    .fill(.quaternary)
                    .frame(width: 44, height: 66)
                VStack(alignment: .leading, spacing: 6) {
                    Text("A book title placeholder")
                        .font(.body.weight(.semibold))
                    Text("Author name")
                        .font(.subheadline)
                }
            }
            .padding(.vertical, 2)
        }
        .redacted(reason: .placeholder)
        .accessibilityHidden(true)
    }
}

/// Placeholder cover cards shown while the library loads for the first time.
struct SkeletonBookGrid: View {
    var count = 9
    private let columns = [GridItem(.adaptive(minimum: 110, maximum: 170), spacing: 16)]

    var body: some View {
        LazyVGrid(columns: columns, alignment: .leading, spacing: 20) {
            ForEach(0..<count, id: \.self) { _ in
                VStack(alignment: .leading, spacing: 6) {
                    RoundedRectangle(cornerRadius: 8)
                        .fill(.quaternary)
                        .aspectRatio(2 / 3, contentMode: .fit)
                    Text("Book title")
                        .font(.caption.bold())
                    Text("Author")
                        .font(.caption2)
                }
            }
        }
        .redacted(reason: .placeholder)
        .accessibilityHidden(true)
    }
}

/// The first-load state for a whole screen: a status line above placeholder content.
struct LoadingPlaceholder<Placeholder: View>: View {
    let title: String
    @ViewBuilder var placeholder: () -> Placeholder

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                WorkingRow(title: title)
                    .padding(.horizontal)
                placeholder()
            }
            .padding(.vertical)
        }
        .scrollDisabled(true)
        .accessibilityElement(children: .contain)
    }
}

// MARK: - Toasts

/// A brief, non-blocking confirmation ("Marked as Read"). Shown at the top of the screen for a moment.
struct Toast: Identifiable, Equatable {
    enum Style: Equatable {
        case success
        case info
        case error
    }

    let id = UUID()
    let message: String
    let systemImage: String
    var detail: String?
    var style: Style = .success
}

/// Shows one toast at a time. Writes are queued, so a toast after a change says it was saved on this device
/// and, when offline, that it will sync later.
@MainActor
@Observable
final class ToastCenter {
    static let shared = ToastCenter()

    private(set) var current: Toast?
    private var dismissTask: Task<Void, Never>?

    func show(_ toast: Toast, duration: Duration = .seconds(2.2)) {
        dismissTask?.cancel()
        Motion.withMotion(Motion.quick) { current = toast }
        AccessibilityNotification.Announcement(toast.detail.map { "\(toast.message). \($0)" } ?? toast.message).post()
        dismissTask = Task { [weak self] in
            try? await Task.sleep(for: duration)
            guard !Task.isCancelled else { return }
            self?.dismiss(id: toast.id)
        }
    }

    /// A confirmation for a change that was saved locally and queued for Hardcover.
    func confirm(_ message: String, systemImage: String = "checkmark.circle.fill") {
        let offline = !NetworkMonitor.shared.isConnected
        show(Toast(
            message: message,
            systemImage: systemImage,
            detail: offline ? "Will sync when you're online" : nil,
            style: .success
        ))
    }

    /// After a refresh the user asked for. The books on screen stay, so without this a failure looks like success.
    func refreshFailed(_ error: String?) {
        guard error != nil else { return }
        let offline = !NetworkMonitor.shared.isConnected
        show(Toast(
            message: offline ? "You're offline" : "Couldn't refresh",
            systemImage: "wifi.exclamationmark",
            detail: "Showing what's saved on this iPhone",
            style: .error
        ))
    }

    func dismiss(id: UUID? = nil) {
        guard id == nil || current?.id == id else { return }
        Motion.withMotion(Motion.quick) { current = nil }
    }
}

struct ToastView: View {
    let toast: Toast

    private var tint: Color {
        switch toast.style {
        case .success: return .green
        case .info: return .accentColor
        case .error: return .red
        }
    }

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: toast.systemImage)
                .font(.title3)
                .foregroundStyle(tint)
                .symbolEffect(.bounce, value: toast.id)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(toast.message)
                    .font(.subheadline.weight(.semibold))
                if let detail = toast.detail {
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .glassEffect(.regular, in: Capsule())
        .accessibilityElement(children: .combine)
    }
}

private struct ToastHostModifier: ViewModifier {
    @State private var center = ToastCenter.shared

    func body(content: Content) -> some View {
        content.overlay(alignment: .top) {
            ZStack {
                if let toast = center.current {
                    ToastView(toast: toast)
                        .id(toast.id)
                        .padding(.top, 8)
                        .revealTransition(edge: .top)
                        .onTapGesture { center.dismiss() }
                }
            }
        }
    }
}

extension View {
    /// Shows `ToastCenter` confirmations over this view.
    func toastHost() -> some View {
        modifier(ToastHostModifier())
    }
}

// MARK: - Previews

#Preview("Async button") {
    List {
        AsyncButton("Preview migration", workingTitle: "Checking your [DJ] lists…") {
            try? await Task.sleep(for: .seconds(3))
        }
        AsyncButton("Always working", workingTitle: "Preparing preview…", isWorking: true) {}
        AsyncButton(role: .destructive) {
            try? await Task.sleep(for: .seconds(2))
        } label: {
            Label("Delete old lists", systemImage: "trash")
        }
    }
}

#Preview("Progress and placeholders") {
    List {
        Section("Working") {
            WorkingRow(title: "Looking up editions…", detail: "The Fellowship of the Ring")
        }
        Section("Counted") {
            CountedProgressView(title: "Applying changes", completed: 12, total: 37, detail: "Dune")
        }
        Section("Skeleton") {
            SkeletonBookRows(count: 3)
        }
    }
}

#Preview("Toast") {
    VStack(spacing: 16) {
        ToastView(toast: Toast(message: "Marked as Read", systemImage: "checkmark.circle.fill"))
        ToastView(toast: Toast(message: "Progress saved", systemImage: "book.pages", detail: "Will sync when you're online"))
        ToastView(toast: Toast(message: "Couldn't apply 2 changes", systemImage: "exclamationmark.triangle.fill", style: .error))
    }
    .padding()
}

// MARK: - Confirmation text

extension ReadingStatus {
    /// The toast shown after the status changes.
    var confirmation: String {
        switch self {
        case .wantToRead: return "Added to Want to Read"
        case .currentlyReading: return "Marked as Currently Reading"
        case .read: return "Marked as Read"
        case .paused: return "Marked as Paused"
        case .didNotFinish: return "Marked as Did Not Finish"
        case .ignored: return "Marked as Ignored"
        }
    }
}

// MARK: - Cover zoom

/// Opens a book with the iOS zoom transition from the cover that was tapped. `source` must be unique on the
/// screen (the same book can appear in two carousels), so it carries the section as well as the book id.
struct BookZoomRoute: Hashable {
    let book: Book
    let source: String

    init(_ book: Book, in section: String) {
        self.book = book
        self.source = "\(section)-\(book.id)"
    }
}

extension View {
    /// Pushes `BookDetailView` for a `BookZoomRoute`, zooming from the cover marked with `bookZoomSource`.
    /// With Reduce Motion on, iOS replaces the zoom with a cross-fade itself.
    func bookZoomDestination(in namespace: Namespace.ID) -> some View {
        navigationDestination(for: BookZoomRoute.self) { route in
            BookDetailView(book: route.book)
                .navigationTransition(.zoom(sourceID: route.source, in: namespace))
        }
    }

    /// Marks this view as the cover a `BookZoomRoute` zooms from.
    func bookZoomSource(_ route: BookZoomRoute, in namespace: Namespace.ID) -> some View {
        matchedTransitionSource(id: route.source, in: namespace)
    }
}
