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
    let input = UserInput(chat: [
        .system(resolvedSystemPrompt),
        .user(RewritePromptBuilder.userPrompt(for: inputText))
    ])
    log("MLXTextRewriter preparing model input. sourceLength=\(inputText.count)")

    seed(UInt64(Date.timeIntervalSinceReferenceDate * 1000))
    let lmInput = try await modelContainer.prepare(input: input)
    log("MLXTextRewriter model input prepared.")
    let stream = try await modelContainer.generate(
        input: lmInput,
        parameters: GenerateParameters(maxTokens: 256, temperature: 0.2, topP: 0.95)
    )
    log("MLXTextRewriter generation stream opened.")

    var output = ""
    for await generation in stream {
        output += generation.chunk ?? ""
    }
    log("MLXTextRewriter generation finished. rawLength=\(output.count)")

    let rewritten = RewritePromptBuilder.sanitizeModelOutput(output)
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
    let maxTokens = max(96, min(512, inputText.count * 2))
    let stream = try await modelContainer.generate(
        input: lmInput,
        parameters: GenerateParameters(maxTokens: maxTokens, temperature: 0)
    )

    var output = ""
    for await generation in stream {
        output += generation.chunk ?? ""
    }

    let translated = RewritePromptBuilder.sanitizeModelOutput(output)
    guard !translated.isEmpty else {
        throw AppFailure.translationFailed("The translation model returned an empty response.")
    }

    return RewriteResultPayload(
        sourceText: inputText,
        rewrittenText: translated,
        latency: startedAt.duration(to: .now)
    )
}
