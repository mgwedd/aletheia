import Foundation

/// Lifecycle state of the embedded local-LLM engine.
enum LocalLLMEngineState: Equatable {
    /// The runtime isn't in this build, or no model is present.
    case unavailable(reason: String)
    /// Available, but weights aren't loaded into memory yet.
    case notLoaded
    /// Loading weights.
    case loading
    /// Loaded and able to answer.
    case ready
    /// A load or generation failed.
    case failed(reason: String)

    var isReady: Bool { self == .ready }
}

/// Errors surfaced by a local-LLM engine. All are non-fatal: the request fails
/// with a message (or a fix, for a missing model) rather than crashing.
enum LocalLLMEngineError: LocalizedError, Equatable {
    case unavailable(String)
    case loadFailed(String)
    case generationFailed(String)
    /// Context allocation failed because the system is out of memory for the requested window.
    case outOfMemory
    /// The downloaded model file is the right size but the runtime couldn't load
    /// it: most likely too little free memory, less likely a damaged file.
    case modelDidNotLoad
    /// The built-in model's weights aren't on this Mac yet: a setup step the
    /// AI-engine alert offers to fix with a Download button.
    case modelNotDownloaded

    var errorDescription: String? {
        switch self {
        case .modelNotDownloaded:
            return "The AI model isn't downloaded yet. Download it in Settings › AI and models."
        case .outOfMemory:
            return "There isn't enough free memory to run the AI model right now. Close other apps and try again, or choose MedGemma 1.5 4B, which needs less memory, in Settings › AI and models."
        case .modelDidNotLoad:
            return "The AI model couldn't be loaded, most likely because this Mac is low on free memory. Close other apps and try again. If it keeps happening, use Re-download or choose another model in Settings › AI and models."
        case .unavailable(let reason),
             .loadFailed(let reason),
             .generationFailed(let reason):
            return reason
        }
    }
}

/// The embedded local-LLM engine seam: a self-contained, lifecycle-managed
/// abstraction over an on-device model.
///
/// The rest of the app talks to this — never the llama.cpp C API directly — so
/// the runtime, GBNF-constrained decoding, and fine-tuned / LoRA models can
/// evolve behind a stable contract. A build without the runtime linked gets
/// `UnavailableLocalLLMEngine`, which fails clearly instead of crashing.
protocol LocalLLMEngine: AnyObject {
    /// Current lifecycle state.
    var state: LocalLLMEngineState { get }

    /// Load weights into memory. Idempotent and safe to call before `generate`;
    /// `generate`/`stream` may also load lazily.
    func load() async throws

    /// Release weights/context and return to `.notLoaded` (or stay
    /// `.unavailable`). Safe to call when nothing is loaded.
    func unload()

    /// Generate a full completion for `request`.
    func generate(_ request: LocalLLMRequest) async throws -> String

    /// Stream the growing *full text so far* (cumulative, not deltas) for
    /// `request`, so callers render one uniform shape regardless of backend.
    func stream(_ request: LocalLLMRequest) -> AsyncThrowingStream<String, Error>

    /// Like `stream(_:)`, and also hands `onStats` the run's token counts and
    /// prefill/decode durations when generation finishes.
    func stream(
        _ request: LocalLLMRequest,
        onStats: (@Sendable (AIRunStats) -> Void)?
    ) -> AsyncThrowingStream<String, Error>
}

extension LocalLLMEngine {
    /// Default streaming: run the batch `generate` and emit the whole answer
    /// once. The real engine overrides this with token-by-token streaming.
    func stream(_ request: LocalLLMRequest) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    continuation.yield(try await generate(request))
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func stream(
        _ request: LocalLLMRequest,
        onStats: (@Sendable (AIRunStats) -> Void)?
    ) -> AsyncThrowingStream<String, Error> {
        stream(request)
    }
}

/// The engine used when the llama runtime isn't compiled into this build — the
/// production and preview tiers, and any build before the package is pinned.
/// Every operation fails with a clear, non-fatal error so callers degrade
/// gracefully (the app keeps working; the built-in model simply isn't offered).
final class UnavailableLocalLLMEngine: LocalLLMEngine {
    private let reason: String

    init(reason: String = "The built-in model isn't included in this build.") {
        self.reason = reason
    }

    var state: LocalLLMEngineState { .unavailable(reason: reason) }

    func load() async throws { throw LocalLLMEngineError.unavailable(reason) }

    func unload() {}

    func generate(_ request: LocalLLMRequest) async throws -> String {
        throw LocalLLMEngineError.unavailable(reason)
    }

    func stream(_ request: LocalLLMRequest) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { $0.finish(throwing: LocalLLMEngineError.unavailable(reason)) }
    }
}

/// Composition root for the local-LLM engine. Returns the real `LlamaEngine`
/// only when the llama runtime is linked (`#if canImport(llama)`); otherwise a
/// graceful `UnavailableLocalLLMEngine`. The `LlamaCpp` package is linked in
/// every tier (see `project.yml`); whether the engine is *offered* is gated by
/// `EmbeddedLlamaFeatureModule`.
enum LocalLLMEngineFactory {
    static func make(
        modelURL: URL,
        sampling: LocalLLMSampling = .deterministic
    ) -> LocalLLMEngine {
        #if canImport(llama)
        return LlamaEngine(modelURL: modelURL, sampling: sampling)
        #else
        return UnavailableLocalLLMEngine()
        #endif
    }

    /// Build an engine for a `ModelLoadPlan` — a base model, optionally with a LoRA
    /// adapter. Compatibility is already enforced when the plan is constructed, so
    /// this only routes the base weights (and, on-device, the adapter) to the
    /// runtime. Routes to either the real engine (when the package is linked) or a stub.
    static func make(
        plan: ModelLoadPlan,
        sampling: LocalLLMSampling = .deterministic
    ) -> LocalLLMEngine {
        #if canImport(llama)
        return LlamaEngine(plan: plan, sampling: sampling)
        #else
        return make(modelURL: plan.baseURL, sampling: sampling)
        #endif
    }
}
