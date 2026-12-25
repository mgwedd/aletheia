#if canImport(llama)
import Foundation
import llama

/// The real `LocalLLMEngine` — the pinned `ggml-org/llama.cpp` runtime (tag
/// `b11149`, see `project.yml`) driving the seam `LocalLLMEngine.swift`
/// defines, so the rest of the app (grammar-constrained note drafting,
/// swappable LoRA fine-tunes) is built once against a stable contract and
/// gets a working backend the moment this file compiles.
///
/// The C API calls below are compiled against the `llama.h` shipped in the
/// pinned XCFramework (`Packages/LlamaCpp`). The API reshuffles often, so
/// re-verify every symbol here when re-pinning to a newer build.
///
/// Threading: deliberately not actor-isolated. `generate`/`stream` run a
/// blocking, potentially multi-second `llama_decode` loop; hopping onto an
/// actor's executor for that would either tie the actor up for the whole
/// generation or force awkward suspension points mid-C-call. Instead, all
/// model/context/adapter access — load, decode, unload — is funneled onto
/// one private serial `DispatchQueue`, so those pointers are only ever
/// touched from that one queue and two generations can never race each
/// other, without pulling Swift concurrency into a C loop that doesn't
/// suspend. Callers still see a normal `async` seam via checked
/// continuations; a stream's cancellation crosses back in through a small
/// lock-guarded flag, the same pattern `LlamaAssistant` next to this file
/// already uses for its own decode loop.
///
/// `@unchecked Sendable` rests on that split: the pointers are confined to
/// `queue`, and every other mutable property goes through `stateLock`.
final class LlamaEngine: LocalLLMEngine, @unchecked Sendable {
    private let modelURL: URL
    private let adapterURL: URL?
    /// The pinned size of `modelURL`, checked before the weights are loaded.
    /// `nil` skips the check (tests, files with no pin).
    private let expectedModelBytes: Int64?
    /// Loads the weights; replaceable so tests can stop short of the real load.
    private let modelLoader: (URL) -> OpaquePointer?
    /// Asked before each decode; true makes that decode fail, so a test can see
    /// what the engine does next. Always false in the app.
    private let failsDecode: () -> Bool
    /// Metal (all layers on the GPU, flash attention, q8_0 KV cache) or CPU
    /// only. Defaults to `InferenceCompute.usesGPU`; the benchmark sets both.
    let usesGPU: Bool
    /// Threads on the CPU path. Defaults to `InferenceCompute.cpuThreads`;
    /// the benchmark compares other counts.
    let cpuThreads: Int
    /// Whether a prompt keeps the prefix it shares with the last one
    /// (`LlamaPromptCache`). Always on in the app; the benchmark turns it off
    /// to time the old full read.
    let reusesPromptCache: Bool
    /// Whether a grammar-constrained, sampled reply checks the grammar on the
    /// top-k candidates first (`GrammarSampling`). Always on in the app; the
    /// benchmark turns it off to compare against checking the whole vocabulary.
    let checksGrammarOnTopTokens: Bool
    /// The sampling this engine was constructed with. Every `generate`/
    /// `stream` call carries its own `LocalLLMRequest.sampling`, which is
    /// what actually drives decoding — this value only sizes the context
    /// `load()` warms up. A request's own prompt and reply size the window
    /// it actually runs in (`contextOnQueue`).
    private let defaultSampling: LocalLLMSampling
    /// What this Mac can read at once; caps the context window.
    private let budget: ContextBudget
    /// The current context's `n_ctx`; it only grows (see `contextOnQueue`).
    /// Written on `queue`, read from anywhere, so both go through `stateLock`.
    private(set) var contextTokens: Int {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _contextTokens }
        set { stateLock.lock(); _contextTokens = newValue; stateLock.unlock() }
    }
    /// The last request's prompt size in tokens (for tests and diagnostics).
    private(set) var lastPromptTokens: Int {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _lastPromptTokens }
        set { stateLock.lock(); _lastPromptTokens = newValue; stateLock.unlock() }
    }
    /// The last completed generation's run stats (for tests and diagnostics).
    private(set) var lastStats: AIRunStats? {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _lastStats }
        set { stateLock.lock(); _lastStats = newValue; stateLock.unlock() }
    }
    /// How many leading prompt tokens the last request kept from the cache
    /// instead of reading them (see `LlamaPromptCache`).
    private(set) var lastCachedTokens: Int {
        get { stateLock.lock(); defer { stateLock.unlock() }; return _lastCachedTokens }
        set { stateLock.lock(); _lastCachedTokens = newValue; stateLock.unlock() }
    }
    private var _contextTokens = 0
    private var _lastPromptTokens = 0
    private var _lastCachedTokens = 0
    private var _lastStats: AIRunStats?

    /// Requests (and warm-up loads) submitted and not yet finished. Raised on
    /// the caller's thread before the work is queued, so an idle unload that
    /// runs on `queue` always sees work queued ahead of it.
    private var _inFlight = 0
    /// When the engine was last used: a request or load starting or finishing.
    private var _lastUsed = Date()
    /// How many idle unloads have fired (for tests). Counted under `stateLock`.
    var idleUnloads: Int { stateLock.lock(); defer { stateLock.unlock() }; return _idleUnloads }
    private var _idleUnloads = 0

    /// Serializes every touch of `model`/`context`/`adapter`: load, decode,
    /// unload. See the threading note on the type.
    private let queue = DispatchQueue(label: "com.aletheia.llamaEngine", qos: .userInitiated)

    private var model: OpaquePointer?
    private var context: OpaquePointer?
    private var adapter: OpaquePointer?
    /// The tokens in `context`'s KV cache, in position order: the last
    /// prompt and the reply tokens fed back after it. Only tokens a
    /// `llama_decode` accepted are added, so it never claims more than the
    /// cache holds. Queue-confined, like the pointers.
    private var cachedTokens: [llama_token] = []
    /// The loaded model's `replyBans`, as the logit biases that enforce them.
    private var bans: [llama_logit_bias] = []

    private let stateLock = NSLock()
    private var _state: LocalLLMEngineState = .notLoaded

    var state: LocalLLMEngineState {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _state
    }

    private func setState(_ newState: LocalLLMEngineState) {
        stateLock.lock()
        _state = newState
        stateLock.unlock()
    }

    /// A plain base model, no adapter.
    convenience init(
        modelURL: URL, sampling: LocalLLMSampling, budget: ContextBudget = .current,
        usesGPU: Bool = InferenceCompute.usesGPU, cpuThreads: Int = InferenceCompute.cpuThreads,
        reusesPromptCache: Bool = true, checksGrammarOnTopTokens: Bool = true
    ) {
        self.init(modelURL: modelURL, adapterURL: nil, sampling: sampling, budget: budget, usesGPU: usesGPU,
                  cpuThreads: cpuThreads, reusesPromptCache: reusesPromptCache,
                  checksGrammarOnTopTokens: checksGrammarOnTopTokens)
    }

    /// A base model with an optional LoRA adapter layered on it at load time.
    init(
        modelURL: URL,
        adapterURL: URL?,
        expectedModelBytes: Int64? = nil,
        sampling: LocalLLMSampling,
        budget: ContextBudget = .current,
        usesGPU: Bool = InferenceCompute.usesGPU,
        cpuThreads: Int = InferenceCompute.cpuThreads,
        reusesPromptCache: Bool = true,
        checksGrammarOnTopTokens: Bool = true,
        modelLoader: ((URL) -> OpaquePointer?)? = nil,
        failsDecode: @escaping () -> Bool = { false }
    ) {
        self.modelURL = modelURL
        self.adapterURL = adapterURL
        self.expectedModelBytes = expectedModelBytes
        self.usesGPU = usesGPU
        self.cpuThreads = cpuThreads
        self.reusesPromptCache = reusesPromptCache
        self.checksGrammarOnTopTokens = checksGrammarOnTopTokens
        self.modelLoader = modelLoader ?? { Self.loadModel(at: $0, usesGPU: usesGPU) }
        self.failsDecode = failsDecode
        self.defaultSampling = sampling
        self.budget = budget
    }

    /// From a `ModelLoadPlan` — base + optional adapter, already validated
    /// compatible (see `FineTunedModel.swift`) before this is ever built.
    convenience init(plan: ModelLoadPlan, sampling: LocalLLMSampling) {
        self.init(modelURL: plan.baseURL, adapterURL: plan.adapterURL, expectedModelBytes: plan.base.expectedBytes, sampling: sampling)
    }

    deinit {
        // No queue hop needed: nothing else can hold a reference at this
        // point, so there's no concurrent access to serialize against.
        teardownOnQueue()
    }

    // MARK: - LocalLLMEngine

    func load() async throws {
        beginUse()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async { [weak self] in
                guard let self else { continuation.resume(); return }
                defer { self.endUse() }
                do {
                    try self.ensureLoadedOnQueue()
                    // Warm the floor-size context too, so the first request skips it.
                    // Clamped so a small budget can't make the warm-up throw ContextBudgetError.
                    _ = try self.contextOnQueue(
                        promptTokens: 0, replyTokens: min(self.defaultSampling.maxTokens, self.budget.tokens))
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// Marks a request (or load) as started; call before queuing it.
    func beginUse() {
        stateLock.lock()
        _inFlight += 1
        _lastUsed = Date()
        stateLock.unlock()
    }

    /// Marks a request (or load) as finished; the idle clock starts again now.
    func endUse() {
        stateLock.lock()
        _inFlight = max(0, _inFlight - 1)
        _lastUsed = Date()
        stateLock.unlock()
    }

    /// Frees the weights if nothing is in flight and the engine hasn't been
    /// used since `cutoff`. Checked again on `queue`, behind anything already
    /// queued, so a request submitted before the unload runs keeps the model.
    /// The engine stays cached and reloads on its next request.
    func unloadIfIdle(since cutoff: Date) {
        guard isIdle(since: cutoff) else { return }
        queue.async { [weak self] in
            guard let self, self.isIdle(since: cutoff), self.model != nil else { return }
            self.stateLock.lock()
            self._idleUnloads += 1
            self.stateLock.unlock()
            self.teardownOnQueue()
            self.setState(.notLoaded)
        }
    }

    func isIdle(since cutoff: Date) -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _inFlight == 0 && _lastUsed <= cutoff
    }

    func unload() {
        queue.sync {
            teardownOnQueue()
            setState(.notLoaded)
        }
    }

    /// Unloads behind any decode in flight, without blocking the caller's thread.
    func unloadAndWait() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            queue.async {
                self.teardownOnQueue()
                self.setState(.notLoaded)
                continuation.resume()
            }
        }
    }

    func generate(_ request: LocalLLMRequest) async throws -> String {
        let cancelled = LlamaEngineCancellationFlag()
        beginUse()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<String, Error>) in
                queue.async { [weak self] in
                    guard let self else {
                        continuation.resume(throwing: LocalLLMEngineError.generationFailed(
                            "The built-in model engine was deallocated mid-generation."
                        ))
                        return
                    }
                    defer { self.endUse() }
                    do {
                        if cancelled.isCancelled { throw CancellationError() }
                        try self.ensureLoadedOnQueue()
                        if cancelled.isCancelled { throw CancellationError() }
                        let text = try self.decodeOnQueue(
                            request: request,
                            isCancelled: { cancelled.isCancelled },
                            onToken: nil,
                            onStats: nil
                        )
                        if cancelled.isCancelled { throw CancellationError() }
                        continuation.resume(returning: text)
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            cancelled.cancel()
        }
    }

    func stream(_ request: LocalLLMRequest) -> AsyncThrowingStream<String, Error> {
        stream(request, onStats: nil)
    }

    func stream(
        _ request: LocalLLMRequest,
        onStats: (@Sendable (AIRunStats) -> Void)?
    ) -> AsyncThrowingStream<String, Error> {
        let cancelled = LlamaEngineCancellationFlag()
        beginUse()
        return AsyncThrowingStream { continuation in
            // The consumer going away (Stop button, or the Task backing this
            // stream being cancelled) tears the stream down, which fires
            // this — the one signal the decode loop below polls, since it
            // runs on a plain DispatchQueue and has no Task of its own to
            // check `isCancelled` against.
            continuation.onTermination = { _ in cancelled.cancel() }
            queue.async { [weak self] in
                guard let self else { continuation.finish(); return }
                defer { self.endUse() }
                do {
                    try self.ensureLoadedOnQueue()
                    _ = try self.decodeOnQueue(
                        request: request,
                        isCancelled: { cancelled.isCancelled },
                        onToken: { soFar in continuation.yield(soFar) },
                        onStats: onStats
                    )
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
        }
    }

    // MARK: - Load / unload (queue-confined)

    /// The CPU features and backends llama.cpp was built with, for the benchmark.
    static var systemInfo: String { String(cString: llama_print_system_info()) }

    /// On the CPU path the model gets no GPU devices at all (an empty device
    /// list), so Metal is never set up and no layer or op is offloaded to it.
    static func loadModel(at url: URL, usesGPU: Bool) -> OpaquePointer? {
        var params = llama_model_default_params()
        guard !usesGPU else { return llama_model_load_from_file(url.path, params) }
        params.n_gpu_layers = 0
        var noDevices: [ggml_backend_dev_t?] = [nil]
        return noDevices.withUnsafeMutableBufferPointer { devices in
            params.devices = devices.baseAddress
            return llama_model_load_from_file(url.path, params)
        }
    }

    /// Loads weights (and the adapter, if any) unless already `.ready`.
    /// Must only run on `queue`.
    private func ensureLoadedOnQueue() throws {
        if case .ready = state { return }

        setState(.loading)
        do {
            // Before any llama.cpp code runs: on a CPU without AVX2 it would crash.
            if let reason = InferenceCompute.unsupportedReason {
                throw LocalLLMEngineError.unavailable(reason)
            }
            // llama_backend_init() must run exactly once per process; a
            // `static let` initializer runs at most once even if several
            // engines (or reloads) reach this line, and Swift guarantees
            // that init is thread-safe.
            _ = Self.backendInitialized

            if let expectedModelBytes {
                try LlamaModelFile.verifySize(at: modelURL, expectedBytes: expectedModelBytes)
            }

            guard let loadedModel = modelLoader(modelURL) else {
                // A pinned file of the right size was checked when it was
                // downloaded, so this is far more likely memory than damage.
                if expectedModelBytes != nil { throw LocalLLMEngineError.modelDidNotLoad }
                throw LocalLLMEngineError.loadFailed(
                    "Couldn't load the built-in model at \(modelURL.lastPathComponent)."
                )
            }
            model = loadedModel
            Self.liveModels.add(1)
            if let vocab = llama_model_get_vocab(loadedModel) {
                bans = Self.replyBans(
                    tokenCount: llama_vocab_n_tokens(vocab),
                    isControl: { llama_vocab_is_control(vocab, $0) },
                    endsTurn: { llama_vocab_is_eog(vocab, $0) }
                ).map { llama_logit_bias(token: $0, bias: -.infinity) }
            }
            _ = Self.exitGuardInstalled

            if let adapterURL {
                guard let loadedAdapter = llama_adapter_lora_init(loadedModel, adapterURL.path) else {
                    throw LocalLLMEngineError.loadFailed(
                        "Couldn't load the LoRA adapter at \(adapterURL.lastPathComponent)."
                    )
                }
                adapter = loadedAdapter
            }

            setState(.ready)
        } catch {
            teardownOnQueue()
            let reason = (error as? LocalizedError)?.errorDescription ?? "\(error)"
            setState(.failed(reason: reason))
            throw error
        }
    }

    /// The context for a prompt of `promptTokens` plus `replyTokens`, created or
    /// rebuilt only when the stable window it needs is bigger than the current
    /// one (the loaded model is kept; the KV cache is the cost of a bigger
    /// window). Throws `ContextBudgetError` when the prompt can't fit. Must
    /// only run on `queue`.
    private func contextOnQueue(promptTokens: Int, replyTokens: Int) throws -> OpaquePointer {
        guard let model else {
            throw LocalLLMEngineError.generationFailed("The built-in model isn't loaded.")
        }
        let target = try LlamaContextSize.contextTokens(
            promptTokens: promptTokens, replyTokens: replyTokens,
            trainContext: Int(llama_model_n_ctx_train(model)), budget: budget)
        if let context, contextTokens >= target { return context }

        freeContextOnQueue()

        // On the GPU, flash attention and a q8_0 KV cache halve the cache's
        // memory (the limit on a long session) and speed up long-context
        // attention; the quantized V cache needs flash attention. A model or
        // backend that can't do that falls back to the library defaults rather
        // than failing. The CPU path keeps the library defaults.
        var params = llama_context_default_params()
        params.n_ctx = UInt32(target)
        // n_batch is the most tokens one llama_decode takes (the prefill loop
        // feeds the prompt in chunks of it); a big ubatch speeds up prefill
        // on the GPU. 2048 keeps the compute buffer modest.
        params.n_batch = 2048
        params.n_ubatch = 2048
        // With the GPU doing the work, extra CPU threads (and the efficiency
        // cores) only add sync overhead, so use at most half the cores, up to 8.
        // On the CPU path every physical core does the work.
        let threads = Int32(usesGPU
            ? max(1, min(8, ProcessInfo.processInfo.activeProcessorCount / 2))
            : cpuThreads)
        params.n_threads = threads
        params.n_threads_batch = threads
        if !usesGPU { params.op_offload = false }
        var fast = params
        if usesGPU {
            fast.flash_attn_type = LLAMA_FLASH_ATTN_TYPE_ENABLED
            fast.type_k = GGML_TYPE_Q8_0
            fast.type_v = GGML_TYPE_Q8_0
        }
        guard let created = llama_init_from_model(model, fast) ?? llama_init_from_model(model, params) else {
            throw LocalLLMEngineError.outOfMemory
        }

        if let adapter {
            // llama_set_adapters_lora takes a small array of adapters +
            // per-adapter scales (we apply one, at full strength) and
            // returns non-zero if the context rejected the pairing —
            // fail closed rather than silently generating off the base
            // model with the adapter quietly not applied.
            var adapters: [OpaquePointer?] = [adapter]
            var scales: [Float] = [1.0]
            let applied = adapters.withUnsafeMutableBufferPointer { adaptersBuffer in
                scales.withUnsafeMutableBufferPointer { scalesBuffer in
                    llama_set_adapters_lora(created, adaptersBuffer.baseAddress, adaptersBuffer.count, scalesBuffer.baseAddress)
                }
            }
            guard applied == 0 else {
                llama_free(created)
                throw LocalLLMEngineError.loadFailed(
                    "The LoRA adapter couldn't be applied to the loaded model (code \(applied))."
                )
            }
        }
        context = created
        contextTokens = target
        return created
    }

    /// Frees adapter/context/model in dependency order (an adapter is only
    /// valid while its model is alive; a context references its model too).
    /// Must only run on `queue`.
    private func teardownOnQueue() {
        if let adapter {
            llama_adapter_lora_free(adapter)
        }
        adapter = nil
        freeContextOnQueue()
        if let model {
            llama_model_free(model)
            Self.liveModels.add(-1)
        }
        model = nil
        bans = []
    }

    /// Frees the context and its KV cache; the weights stay loaded, and the next
    /// request makes a new one. Must only run on `queue`.
    private func freeContextOnQueue() {
        if let context { llama_free(context) }
        context = nil
        contextTokens = 0
        cachedTokens = []
    }

    /// Decodes `batch`, or throws. After a failed GPU command the context
    /// refuses every later decode, so a failure frees it: trying again then
    /// starts from a new one. The caller must not touch `context` after a
    /// throw. Must only run on `queue`.
    private func decode(_ batch: llama_batch, in context: OpaquePointer) throws {
        if !failsDecode(), llama_decode(context, batch) == 0 { return }
        freeContextOnQueue()
        throw LocalLLMEngineError.generationFailed("The model failed to decode a batch.")
    }

    /// Models loaded right now, across every engine.
    static var liveModelCount: Int { liveModels.value }
    private static let liveModels = LiveModelCounter()

    /// At exit, llama.cpp frees its GPU device and aborts (a crash report) if a
    /// model still holds GPU memory. Quitting unloads every model first; one
    /// still busy when the quit deadline passes ends the process here instead,
    /// after the app's own wind-down. Installed after the first model load, so
    /// it runs before llama.cpp's own exit cleanup (exit runs handlers in
    /// reverse order of registration).
    private static let exitGuardInstalled: Void = {
        atexit {
            if LlamaEngine.liveModelCount > 0 { _exit(0) }
        }
    }()

    /// Guards `llama_backend_init()` to exactly one call for the process's
    /// lifetime, regardless of how many `LlamaEngine` instances exist.
    private static let backendInitialized: Void = { llama_backend_init() }()

    // MARK: - Decoding (queue-confined)

    /// Tokenizes the request (through the model's chat template), builds a sampler chain matching
    /// `request.sampling` (and `request.grammar`, if set), then decodes
    /// token-by-token until end-of-generation or `sampling.maxTokens`.
    /// `onToken`, when given, is called with the growing full text after
    /// every token (for `stream`); `generate` passes `nil` and only reads
    /// the return value. Must only run on `queue`.
    private func decodeOnQueue(
        request: LocalLLMRequest,
        isCancelled: () -> Bool,
        onToken: ((String) -> Void)?,
        onStats: (@Sendable (AIRunStats) -> Void)?
    ) throws -> String {
        guard let model else {
            throw LocalLLMEngineError.generationFailed("The built-in model isn't loaded.")
        }
        guard let vocab = llama_model_get_vocab(model) else {
            throw LocalLLMEngineError.generationFailed("The built-in model has no vocabulary.")
        }

        guard let tokens = LlamaPrompt.tokens(
            model: model, vocab: vocab, system: request.system, turns: request.turns, prompt: request.prompt
        ), !tokens.isEmpty else {
            throw LocalLLMEngineError.generationFailed("Couldn't tokenize the prompt.")
        }

        lastPromptTokens = tokens.count
        // Sized from the real prompt; throws ContextBudgetError rather than cutting it.
        let context = try contextOnQueue(promptTokens: tokens.count, replyTokens: request.sampling.maxTokens)
        // Keep the cached prefix this prompt shares with the last one and read
        // only the rest; anything else starts from an empty cache.
        let memory = llama_get_memory(context)
        var kept = !reusesPromptCache ? 0 : LlamaPromptCache.reusableTokens(
            cached: cachedTokens, prompt: tokens,
            cacheStart: llama_memory_seq_pos_min(memory, 0), slidingWindow: llama_model_n_swa(model))
        if kept > 0, !llama_memory_seq_rm(memory, 0, llama_pos(kept), -1) { kept = 0 }
        if kept == 0 { llama_memory_clear(memory, true) }
        cachedTokens = Array(tokens[..<kept])
        lastCachedTokens = kept

        guard let chain = llama_sampler_chain_init(llama_sampler_chain_default_params()) else {
            throw LocalLLMEngineError.generationFailed("Couldn't create a sampler chain.")
        }
        defer { llama_sampler_free(chain) }

        // First, so no later sampler can pick a banned token (see `replyBans`).
        if !bans.isEmpty, let ban = bans.withUnsafeBufferPointer({
            llama_sampler_init_logit_bias(llama_vocab_n_tokens(vocab), Int32($0.count), $0.baseAddress)
        }) {
            llama_sampler_chain_add(chain, ban)
        }

        // A grammar constrains the logits *before* the terminal sampler picks
        // a token, so it's added first in the chain — the same ordering
        // llama.h's own sampling-API doc comment uses for top_k/top_p ahead
        // of the terminal greedy/dist sampler.
        var grammarIndex: Int32?
        if let grammar = request.grammar {
            grammarIndex = llama_sampler_chain_n(chain)
            guard let grammarSampler = llama_sampler_init_grammar(vocab, grammar.gbnf, "root") else {
                throw LocalLLMEngineError.generationFailed(
                    "The \"\(grammar.label)\" grammar failed to parse."
                )
            }
            llama_sampler_chain_add(chain, grammarSampler)
        }

        // Apply top-k before repeat penalties when sampling so the penalty pass
        // only scans the top candidates instead of a 128k–256k vocabulary (see
        // llama.h's note on llama_sampler_init_penalties). Grammar still runs
        // first above so top-k only keeps grammar-valid tokens.
        var topKIndex: Int32?
        if !request.sampling.isGreedy, let topK = llama_sampler_init_top_k(GrammarSampling.topK) {
            topKIndex = llama_sampler_chain_n(chain)
            llama_sampler_chain_add(chain, topK)
        }
        // The grammar right before top-k: check it on the top-k first.
        var screen: GrammarSampling?
        if checksGrammarOnTopTokens, let grammarIndex, topKIndex == grammarIndex + 1 {
            screen = GrammarSampling(chain: chain, grammarIndex: grammarIndex, vocabSize: Int(llama_vocab_n_tokens(vocab)))
        }

        // Apply repeat penalty when enabled (> 1.0) so 3B/8B models don't get
        // stuck repeating bullet items on clinical notes and digests.
        if request.sampling.repeatPenalty > 1.0 && request.sampling.repeatLastN > 0 {
            if let penalties = llama_sampler_init_penalties(
                llama_vocab_n_tokens(vocab),
                Int32(request.sampling.repeatLastN),
                Float(request.sampling.repeatPenalty),
                0.0,
                0.0
            ) {
                llama_sampler_chain_add(chain, penalties)
            }
        }

        if request.sampling.isGreedy {
            // Clinical notes default to greedy: reproducible output for the
            // same transcript (see LocalLLMSampling.deterministic).
            llama_sampler_chain_add(chain, llama_sampler_init_greedy())
        } else {
            llama_sampler_chain_add(chain, llama_sampler_init_temp(Float(request.sampling.temperature)))
            // 0xFFFFFFFF is LLAMA_DEFAULT_SEED (a random seed each call);
            // used verbatim since the macro isn't imported into Swift.
            let seed = request.sampling.seed ?? 0xFFFFFFFF
            llama_sampler_chain_add(chain, llama_sampler_init_dist(seed))
        }

        var output = UTF8Accumulator()
        let maxTokens = max(1, request.sampling.maxTokens)

        // `llama_batch_get_one` stores the token pointer inside the batch it
        // returns, and that pointer has to stay valid until the *next*
        // `llama_decode`. Swift's inout-to-pointer bridging (`&tokens`,
        // `&next`) only guarantees a pointer for the duration of the single
        // call it's passed to, so pointing a batch at a local and decoding it
        // a loop iteration later would read freed stack memory. Back both the
        // prompt and each subsequent single token with one stable heap buffer
        // the batch can safely reference across iterations.
        // Only the tokens after the kept prefix are read.
        let unread = tokens[kept...]
        let promptCount = unread.count
        let tokenStore = UnsafeMutablePointer<llama_token>.allocate(capacity: max(promptCount, 1))
        defer { tokenStore.deallocate() }
        unread.withUnsafeBufferPointer { src in
            tokenStore.update(from: src.baseAddress!, count: promptCount)
        }
        let readStart = DispatchTime.now().uptimeNanoseconds
        var readEnd: UInt64?
        // llama_decode takes at most n_batch tokens: feed the prompt in chunks,
        // keeping the last one for the loop below, which samples from it.
        let chunk = Int(llama_n_batch(context))
        let parts = (promptCount + chunk - 1) / chunk
        var offset = 0
        while promptCount - offset > chunk {
            if isCancelled() { return output.text }
            var report = AIRunStats()
            report.prefill = PrefillProgress(part: offset / chunk + 1, total: parts)
            onStats?(report)
            try decode(llama_batch_get_one(tokenStore + offset, Int32(chunk)), in: context)
            cachedTokens.append(contentsOf: UnsafeBufferPointer(start: tokenStore + offset, count: chunk))
            offset += chunk
        }
        var lastReport = AIRunStats()
        lastReport.prefill = PrefillProgress(part: parts, total: parts)
        onStats?(lastReport)
        var batch = llama_batch_get_one(tokenStore + offset, Int32(promptCount - offset))

        var produced = 0
        var finished = false
        while produced < maxTokens {
            if isCancelled() { break }
            try decode(batch, in: context)
            cachedTokens.append(contentsOf: UnsafeBufferPointer(start: batch.token, count: Int(batch.n_tokens)))
            if readEnd == nil {
                // The GPU runs the prompt asynchronously: wait for it, so the
                // read time is the prompt's and not the first token's.
                llama_synchronize(context)
                readEnd = DispatchTime.now().uptimeNanoseconds
                var done = AIRunStats()
                done.prefill = PrefillProgress(part: parts, total: parts, complete: true)
                onStats?(done)
            }
            // llama_sampler_sample applies the whole chain (grammar included)
            // to the last token's logits, picks one, and feeds it back to
            // every sampler in the chain (including the grammar's own
            // state) in one call — no separate "accept" step needed.
            let next = screen?.sample(logits: llama_get_logits_ith(context, -1))
                ?? llama_sampler_sample(chain, context, -1)
            if llama_vocab_is_eog(vocab, next) { finished = true; break }
            output.append(piece(for: next, vocab: vocab))
            produced += 1
            onToken?(output.text)
            // Reuse the same stable storage for the single next token, so the
            // batch keeps pointing at live memory for the decode above on the
            // following iteration.
            tokenStore.pointee = next
            batch = llama_batch_get_one(tokenStore, 1)
        }
        if let readEnd, !isCancelled() {
            let writeEnd = DispatchTime.now().uptimeNanoseconds
            var stats = AIRunStats(
                promptTokens: promptCount,
                promptNanos: Int(readEnd &- readStart),
                outputTokens: produced,
                outputNanos: Int(writeEnd &- readEnd)
            )
            stats.cachedPromptTokens = kept
            stats.reusedPrefix = kept > 0
            stats.reachedReplyLimit = !finished && produced >= maxTokens
            lastStats = stats
            onStats?(stats)
        }
        return output.text
    }

    /// The tokens a reply may never contain: every control token except those
    /// that end the turn. A reply is plain text. MedGemma opens a hidden
    /// reasoning span with a control token (`<unused94>`) on its own; let
    /// through, its reasoning was shown as the answer, tag and all, and used
    /// up a summary's length limit before the summary began.
    static func replyBans(
        tokenCount: Int32, isControl: (llama_token) -> Bool, endsTurn: (llama_token) -> Bool
    ) -> [llama_token] {
        (0..<tokenCount).filter { isControl($0) && !endsTurn($0) }
    }

    /// Detokenizes a single token to its bytes, as plain text. They can end
    /// part-way through a character (see `UTF8Accumulator`).
    private func piece(for token: llama_token, vocab: OpaquePointer) -> [UInt8] {
        var buffer = [CChar](repeating: 0, count: 256)
        let count = llama_token_to_piece(vocab, token, &buffer, Int32(buffer.count), 0, false)
        guard count > 0 else { return [] }
        return buffer[0..<Int(count)].map { UInt8(bitPattern: $0) }
    }
}

/// Counts loaded models across engines, from any thread.
private final class LiveModelCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.lock(); defer { lock.unlock() }; return count }
    func add(_ delta: Int) { lock.lock(); count += delta; lock.unlock() }
}

/// A thread-safe one-way "stop" flag for a single `stream(_:)` call — the
/// same small pattern `LlamaAssistant` uses for its own streaming decode
/// loop, kept private and duplicated here (rather than shared) since each
/// file has its own copy.
private final class LlamaEngineCancellationFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return flag
    }
    func cancel() {
        lock.lock()
        flag = true
        lock.unlock()
    }
}
/// Samples a grammar-constrained reply the way the chain does, without running
/// the grammar over the whole vocabulary for every token.
///
/// The chain applies the bans, the grammar (every token in the vocabulary,
/// about 262k for Gemma, checked against the grammar's state: most of a note's
/// time per token), then top-k, then the rest. When every one of the top-k
/// candidates is allowed by the grammar, those same k candidates come out of
/// the chain's order too: the grammar only removes tokens below them. So this
/// takes top-k first and checks only those k against the grammar. If all pass,
/// the rest of the chain runs on exactly the candidates the chain would have
/// had; if any fails, the token is sampled the chain's way from the start. The
/// reply is the same, token for token and for the same seed (two candidates
/// with exactly equal logits may be ordered differently, as in any sort).
/// Every sampler then accepts the token, as `llama_sampler_sample` does.
///
/// Queue-confined, with the engine that made it; one per request.
final class GrammarSampling {
    static let topK: Int32 = 40

    private let chain: UnsafeMutablePointer<llama_sampler>
    private let grammarIndex: Int32
    private let vocabSize: Int
    private let candidates: UnsafeMutablePointer<llama_token_data>
    /// Tokens sampled, and how many needed the whole-vocabulary check (for tests).
    private(set) var sampled = 0
    private(set) var fullChecks = 0

    init(chain: UnsafeMutablePointer<llama_sampler>, grammarIndex: Int32, vocabSize: Int) {
        self.chain = chain
        self.grammarIndex = grammarIndex
        self.vocabSize = vocabSize
        candidates = .allocate(capacity: vocabSize)
    }

    deinit { candidates.deallocate() }

    /// The next token from the last decoded position's `logits`, accepted by every sampler.
    func sample(logits: UnsafeMutablePointer<Float>?) -> llama_token? {
        guard let logits else { return nil }
        sampled += 1
        let count = llama_sampler_chain_n(chain)
        var array = fill(logits)
        // The bans, as the chain runs them.
        for i in 0..<grammarIndex { llama_sampler_apply(llama_sampler_chain_get(chain, i), &array) }
        let grammar = llama_sampler_chain_get(chain, grammarIndex)
        let topK = llama_sampler_chain_get(chain, grammarIndex + 1)
        llama_sampler_apply(topK, &array)
        llama_sampler_apply(grammar, &array)
        if (0..<array.size).contains(where: { array.data[$0].logit == -Float.infinity }) {
            // The grammar ruled out one of the top-k: the chain's way, from the start.
            fullChecks += 1
            array = fill(logits)
            for i in 0..<grammarIndex { llama_sampler_apply(llama_sampler_chain_get(chain, i), &array) }
            llama_sampler_apply(grammar, &array)
            llama_sampler_apply(topK, &array)
        }
        for i in (grammarIndex + 2)..<count { llama_sampler_apply(llama_sampler_chain_get(chain, i), &array) }
        guard array.selected >= 0, array.selected < array.size else { return nil }
        let token = array.data[Int(array.selected)].id
        llama_sampler_accept(chain, token)
        return token
    }

    private func fill(_ logits: UnsafeMutablePointer<Float>) -> llama_token_data_array {
        for id in 0..<vocabSize {
            candidates[id] = llama_token_data(id: llama_token(id), logit: logits[id], p: 0)
        }
        return llama_token_data_array(data: candidates, size: vocabSize, selected: -1, sorted: false)
    }
}

#endif
