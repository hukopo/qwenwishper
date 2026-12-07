import Foundation
import MLX
import MLXHuggingFace
import MLXLMCommon
import Tokenizers

func loadLocalTextModel(from directory: URL) async throws -> ModelContainer {
    try await loadModelContainer(from: directory, using: #huggingFaceTokenizerLoader())
}

/// Rewrites text using the loaded Qwen model container.
/// Runs on the MLX default device (GPU/Metal on Apple Silicon).
func rewriteText(
    modelContainer: ModelContainer,
    inputText: String,
    locale: Locale,
    mode: RewriteMode,
    systemPromptOverride: String = "",
    log: @escaping @Sendable (String) -> Void
) async throws -> RewriteResultPayload {
    log("MLXTextRewriter entered.")
    let startedAt = ContinuousClock.now

    let resolvedSystemPrompt = systemPromptOverride.isEmpty
        ? RewritePromptBuilder.systemPrompt(mode: mode, locale: locale)
        : systemPromptOverride
    seed(UInt64(Date.timeIntervalSinceReferenceDate * 1000))
    let blocks = TranscriptBlocks.split(inputText[...])
    log("MLXTextRewriter preparing \(blocks.count) block(s). sourceLength=\(inputText.count)")
    var rewritten = ""
    var previousBlock: Substring?
    for block in blocks {
        let source = block.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !source.isEmpty else { continue }
        let input = UserInput(
            chat: [.system(resolvedSystemPrompt), .user(RewritePromptBuilder.userPrompt(for: source))],
            additionalContext: ["enable_thinking": false]
        )
        let lmInput = try await modelContainer.prepare(input: input)
        let stream = try await modelContainer.generate(
            input: lmInput,
            parameters: GenerateParameters(maxTokens: outputTokenLimit(source), temperature: 0.2, topP: 0.95)
        )
        let text = try await completeModelText(stream, failure: AppFailure.rewriteFailed)
        if let previousBlock, previousBlock.last?.isWhitespace == true || block.first?.isWhitespace == true {
            rewritten += "\n\n"
        }
        rewritten += text
        previousBlock = block
    }

    guard !rewritten.isEmpty else {
        throw AppFailure.rewriteFailed("The language model returned an empty response.")
    }
    log("MLXTextRewriter sanitized output length=\(rewritten.count)")

    return RewriteResultPayload(
        sourceText: inputText,
        rewrittenText: rewritten,
        latency: startedAt.duration(to: .now)
    )
}

func translateText(
    modelContainer: ModelContainer,
    inputText: String,
    targetLanguage: TranslationTargetLanguage,
    log: @escaping @Sendable (String) -> Void
) async throws -> RewriteResultPayload {
    log("MLXTextTranslator entered.")
    let startedAt = ContinuousClock.now

    let prompt = """
    Translate the following transcript into \(targetLanguage.title). Output only the translation.

    "\(inputText)"
    """

    let input = UserInput(
        chat: [.user(prompt)],
        additionalContext: ["enable_thinking": false]
    )
    log("MLXTextTranslator preparing model input. sourceLength=\(inputText.count)")

    let lmInput = try await modelContainer.prepare(input: input)
    let stream = try await modelContainer.generate(
        input: lmInput,
        parameters: GenerateParameters(maxTokens: outputTokenLimit(inputText), temperature: 0)
    )

    let translated = try await completeModelText(stream, failure: AppFailure.translationFailed)
    return RewriteResultPayload(
        sourceText: inputText,
        rewrittenText: translated,
        latency: startedAt.duration(to: .now)
    )
}

private func outputTokenLimit(_ source: String) -> Int {
    max(256, min(1_024, source.utf8.count))
}

private func completeModelText(
    _ stream: AsyncStream<Generation>,
    failure: (String) -> AppFailure
) async throws -> String {
    var output = ""
    var endedNormally = false
    for await generation in stream {
        output += generation.chunk ?? ""
        if case .stop? = generation.info?.stopReason { endedNormally = true }
    }
    try Task.checkCancellation()
    guard endedNormally else {
        throw failure("The language model stopped before completing its response.")
    }
    let text = RewritePromptBuilder.sanitizeModelOutput(output)
    guard !text.isEmpty else { throw failure("The language model returned an empty response.") }
    return text
}
