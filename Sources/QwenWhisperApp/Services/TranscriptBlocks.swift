import Foundation

enum TranscriptBlocks {
    static let maxCharacters = 720
    private static let sentenceEndings: Set<Character> = [".", "!", "?", "…", "。", "！", "？"]

    static func split(_ text: Substring) -> [Substring] {
        var remaining = text
        var blocks: [Substring] = []
        while !remaining.isEmpty {
            let end = blockEnd(in: remaining)
            blocks.append(remaining[..<end])
            remaining = remaining[end...]
        }
        return blocks
    }

    static func blockEnd(in text: Substring) -> String.Index {
        guard let limit = text.index(text.startIndex, offsetBy: maxCharacters, limitedBy: text.endIndex),
              limit < text.endIndex else { return text.endIndex }

        let preferredStart = text.index(limit, offsetBy: -(maxCharacters / 2))
        let preferred = text[preferredStart..<limit]
        if let sentenceEnd = preferred.indices.last(where: { index in
            (sentenceEndings.contains(text[index]) && text[text.index(after: index)].isWhitespace)
                || text[index].isNewline
        }) {
            return text.index(after: sentenceEnd)
        }
        if text[limit].isWhitespace { return limit }
        if let space = preferred.lastIndex(where: \.isWhitespace) { return text.index(after: space) }
        return limit
    }
}

struct LiveTranscriptTranslation {
    private var translatedCharacters = 0
    private var committedTranslations: [String] = []
    private var draftSource = ""
    private var draftTranslation = ""

    // Confirmed speech is an append-only prefix. Keep its last block open so it can
    // pick up context from the next words without retranslating the stable prefix.
    mutating func update(
        confirmedText: String,
        transcript: String,
        translate: (String) async throws -> String
    ) async throws -> String {
        var remaining = confirmedText.dropFirst(translatedCharacters)
        while !remaining.isEmpty {
            let end = TranscriptBlocks.blockEnd(in: remaining)
            guard end < remaining.endIndex else { break }
            let block = remaining[..<end]
            let source = block.trimmingCharacters(in: .whitespacesAndNewlines)
            if !source.isEmpty {
                committedTranslations.append(try await translate(source))
            }
            translatedCharacters += block.count
            remaining = remaining[end...]
        }

        let tail = transcript.dropFirst(translatedCharacters)
        if tail != draftSource {
            var translations: [String] = []
            for block in TranscriptBlocks.split(tail) {
                let source = block.trimmingCharacters(in: .whitespacesAndNewlines)
                if !source.isEmpty {
                    translations.append(try await translate(source))
                }
            }
            draftSource = String(tail)
            draftTranslation = translations.joined(separator: " ")
        }
        let draft = draftTranslation.isEmpty ? [] : [draftTranslation]
        return (committedTranslations + draft).joined(separator: " ")
    }
}
