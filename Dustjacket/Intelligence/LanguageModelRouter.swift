import Foundation
import FoundationModels
import Observation



/// Apple Intelligence availability and Private Cloud Compute quota, for the UI.
///
/// PCC rules from WWDC26 (session 319): check `isAvailable` before offering a feature; quota is per user per
/// day on their iCloud account; show a persistent label when nearing or over the limit (not an alert), and
/// offer `limitIncreaseSuggestion`. Xcode's "Simulate Apple Foundation Models Availability" option fakes
/// both quota states.
@MainActor
@Observable
final class IntelligenceStatus {
    static let shared = IntelligenceStatus()

    enum Quota: Equatable {
        case normal
        case nearingLimit
        case limitReached
        case notApplicable
    }

    private(set) var onDeviceAvailable = false
    private(set) var cloudAvailable = false
    private(set) var quota: Quota = .notApplicable
    private(set) var canRaiseLimit = false
    /// Why on-device generation is unavailable, for Settings and empty states.
    private(set) var unavailableReason: String?

    var anyAvailable: Bool { onDeviceAvailable || cloudAvailable }
    /// The cloud model can take a request right now.
    var cloudUsable: Bool { cloudAvailable && quota != .limitReached }
    /// Image input needs iOS 27 (cloud, or on-device on iOS 27).
    var imageInputAvailable: Bool {
        if #available(iOS 27, *) { return cloudUsable || onDeviceAvailable }
        return false
    }

    private init() {
        refresh()
    }

    func refresh() {
        switch SystemLanguageModel.default.availability {
        case .available:
            onDeviceAvailable = true
            unavailableReason = nil
        case .unavailable(let reason):
            onDeviceAvailable = false
            switch reason {
            case .deviceNotEligible:
                unavailableReason = "This iPhone doesn't support Apple Intelligence."
            case .appleIntelligenceNotEnabled:
                unavailableReason = "Turn on Apple Intelligence in Settings to use this."
            case .modelNotReady:
                unavailableReason = "Apple Intelligence is still getting ready. Try again soon."
            @unknown default:
                unavailableReason = "Apple Intelligence isn't available right now."
            }
        @unknown default:
            onDeviceAvailable = false
            unavailableReason = "Apple Intelligence isn't available right now."
        }

        if #available(iOS 27, *) {
            refreshCloud()
        } else {
            cloudAvailable = false
            quota = .notApplicable
            canRaiseLimit = false
        }
    }

    /// The build carries the Private Cloud Compute entitlement (`DJ_PCC_ENABLED` in project.yml). Without it,
    /// FoundationModels ends the app with a fatal error on the first cloud request instead of throwing.
    static let cloudEntitled: Bool = {
        let value = Bundle.main.object(forInfoDictionaryKey: "DJPrivateCloudComputeEnabled") as? String
        return value?.uppercased() == "YES"
    }()

    @available(iOS 27, *)
    private func refreshCloud() {
        guard Self.cloudEntitled else {
            cloudAvailable = false
            quota = .notApplicable
            canRaiseLimit = false
            return
        }
        let model = PrivateCloudComputeLanguageModel()
        cloudAvailable = model.isAvailable
        guard cloudAvailable else {
            quota = .notApplicable
            canRaiseLimit = false
            return
        }
        let usage = model.quotaUsage
        if usage.isLimitReached {
            quota = .limitReached
        } else if case .belowLimit(let info) = usage.status, info.isApproachingLimit {
            quota = .nearingLimit
        } else {
            quota = .normal
        }
        canRaiseLimit = usage.limitIncreaseSuggestion != nil
    }

    /// Shows the system's options for a higher limit (iCloud+).
    func showLimitIncreaseOptions() {
        if #available(iOS 27, *), Self.cloudEntitled {
            PrivateCloudComputeLanguageModel().quotaUsage.limitIncreaseSuggestion?.show()
        }
    }
}

/// Creates sessions on the right model and runs a request with fallback from cloud to device.
@MainActor
enum LanguageModelRouter {
    /// Runs `body` on the preferred engine, then on the other one if the first is unavailable, over quota or
    /// fails. Each attempt gets a fresh session, so nothing leaks between requests.
    static func run<Output: Sendable>(
        prefer: AIEngine,
        allowFallback: Bool = true,
        instructions: String,
        _ body: @MainActor (LanguageModelSession, AIEngine) async throws -> Output
    ) async throws -> (Output, AIEngine) {
        let status = IntelligenceStatus.shared
        status.refresh()
        let order: [AIEngine] = prefer == .cloud ? [.cloud, .onDevice] : [.onDevice, .cloud]
        var lastError: AIError?
        for engine in allowFallback ? order : [prefer] {
            guard let session = makeSession(engine: engine, instructions: instructions) else {
                ShelfLog.note("\(engine) model unavailable, skipping")
                lastError = lastError ?? .unavailable(status.unavailableReason ?? "Apple Intelligence isn't available.")
                continue
            }
            do {
                let output = try await body(session, engine)
                if engine == .cloud { status.refresh() }
                return (output, engine)
            } catch {
                let mapped = map(error, engine: engine)
                ShelfLog.note("\(engine) request failed: \(error); \(mapped.allowsFallback ? "trying the other model" : "stopping")")
                lastError = mapped
                if engine == .cloud { status.refresh() }
                guard mapped.allowsFallback else { throw mapped }
            }
        }
        throw lastError ?? AIError.unavailable("Apple Intelligence isn't available.")
    }

    static func makeSession(engine: AIEngine, instructions: String) -> LanguageModelSession? {
        switch engine {
        case .onDevice:
            guard IntelligenceStatus.shared.onDeviceAvailable else { return nil }
            return LanguageModelSession(model: SystemLanguageModel.default, instructions: instructions)
        case .cloud:
            if #available(iOS 27, *) {
                guard IntelligenceStatus.shared.cloudUsable else { return nil }
                return LanguageModelSession(model: PrivateCloudComputeLanguageModel(), instructions: instructions)
            }
            return nil
        }
    }

    static func map(_ error: Error, engine: AIEngine) -> AIError {
        if let aiError = error as? AIError { return aiError }
        if engine == .cloud, IntelligenceStatus.shared.quota == .limitReached { return .quotaReached }
        if let generationError = error as? LanguageModelSession.GenerationError {
            switch generationError {
            case .exceededContextWindowSize:
                return .contextTooLarge
            case .guardrailViolation, .refusal:
                return .declined
            case .assetsUnavailable:
                return .unavailable("Apple Intelligence is still getting ready. Try again soon.")
            case .rateLimited:
                return engine == .cloud ? .quotaReached : .failed("Too many requests at once. Try again in a moment.")
            default:
                return .failed(generationError.localizedDescription)
            }
        }
        return .failed(error.localizedDescription)
    }

    /// Approximate characters per token for English prose, for trimming prompts to fit.
    static let charactersPerToken = 4
}
