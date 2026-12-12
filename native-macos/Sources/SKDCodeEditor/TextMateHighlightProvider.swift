import CodeEditLanguages
@preconcurrency import CodeEditSourceEditor
import CodeEditTextView
import Foundation

package enum TextMateTokenKind: Sendable {
    case include, keyword, boolean, `repeat`, conditional, tag, comment
    case variable, property, function, number, string, type
    case parameter, typeAlternate, variableBuiltin, keywordReturn, keywordFunction

    var captureName: CaptureName {
        switch self {
        case .include: .include
        case .keyword: .keyword
        case .boolean: .boolean
        case .repeat: .repeat
        case .conditional: .conditional
        case .tag: .tag
        case .comment: .comment
        case .variable: .variable
        case .property: .property
        case .function: .function
        case .number: .number
        case .string: .string
        case .type: .type
        case .parameter: .parameter
        case .typeAlternate: .typeAlternate
        case .variableBuiltin: .variableBuiltin
        case .keywordReturn: .keywordReturn
        case .keywordFunction: .keywordFunction
        }
    }
}

package struct TextMateHighlightToken: Sendable {
    package let location: Int
    package let length: Int
    package let kind: TextMateTokenKind

    package init(location: Int, length: Int, kind: TextMateTokenKind) {
        self.location = location
        self.length = length
        self.kind = kind
    }
}

package protocol TextMateDocumentSession: AnyObject, Sendable {
    func setText(_ text: String)
    func applyEdit(location: Int, oldLength: Int, newText: String) -> NSRange
    func queryHighlights(location: Int, length: Int) -> [TextMateHighlightToken]
}

@MainActor
package final class TextMateHighlightProvider: HighlightProviding {
    private let makeSession: @Sendable () -> any TextMateDocumentSession
    // Lazy so the throwaway providers SwiftUI builds on every CodeEditor init stay free.
    private lazy var worker = DispatchQueue(label: "com.spo.skd.textmate", qos: .userInitiated)
    private var session: (any TextMateDocumentSession)?
    private var generation = 0
    private var knownUTF16Length = 0

    package init(makeSession: @Sendable @escaping () -> any TextMateDocumentSession) {
        self.makeSession = makeSession
    }

    private func ensureSession() -> any TextMateDocumentSession {
        if let session { return session }
        let created = makeSession()
        session = created
        return created
    }

    package func setUp(textView: TextView, codeLanguage: CodeLanguage) {
        let activeSession = ensureSession()
        let fullText = textView.string
        knownUTF16Length = textView.textStorage.length
        generation &+= 1
        worker.async {
            activeSession.setText(fullText)
        }
    }

    package func applyEdit(
        textView: TextView,
        range: NSRange,
        delta: Int,
        completion: @escaping @MainActor (Result<IndexSet, Error>) -> Void
    ) {
        let activeSession = ensureSession()
        let nsString = textView.textStorage.string as NSString
        let newDocLength = nsString.length
        let newEditLength = max(0, range.length + delta)
        generation &+= 1

        let canApplyIncremental = range.location >= 0
            && range.length >= 0
            && range.location + newEditLength <= newDocLength
            && knownUTF16Length - range.length + newEditLength == newDocLength

        if canApplyIncremental {
            let replacement = newEditLength > 0
                ? nsString.substring(with: NSRange(location: range.location, length: newEditLength))
                : ""
            knownUTF16Length = newDocLength
            let editLocation = range.location
            let oldLength = range.length
            // Enqueue on the serial worker synchronously so edits and queries reach the
            // session in exactly the order the text view issued them.
            worker.async {
                let invalidRange = activeSession.applyEdit(
                    location: editLocation,
                    oldLength: oldLength,
                    newText: replacement
                )
                let invalidated = Self.clamp(invalidRange, toLength: newDocLength)
                Task { @MainActor in
                    completion(.success(IndexSet(integersIn: invalidated)))
                }
            }
        } else {
            let fullText = nsString as String
            knownUTF16Length = newDocLength
            worker.async {
                activeSession.setText(fullText)
                Task { @MainActor in
                    completion(.success(IndexSet(integersIn: 0..<newDocLength)))
                }
            }
        }
    }

    package func queryHighlightsFor(
        textView: TextView,
        range: NSRange,
        completion: @escaping @MainActor (Result<[HighlightRange], Error>) -> Void
    ) {
        let activeSession = ensureSession()
        let currentLength = textView.textStorage.length
        let syncText: String?
        if knownUTF16Length != currentLength {
            knownUTF16Length = currentLength
            syncText = textView.string
        } else {
            syncText = nil
        }
        let queryGeneration = generation
        let queryRange = Self.clamp(range, toLength: currentLength)
        guard queryRange.length > 0 else {
            completion(.success([]))
            return
        }

        worker.async { [weak self] in
            if let syncText {
                activeSession.setText(syncText)
            }
            let tokens = activeSession.queryHighlights(
                location: queryRange.location,
                length: queryRange.length
            )
            let highlights = Self.makeHighlightRanges(tokens: tokens, within: queryRange)
            Task { @MainActor in
                // Every edit bumps `generation`, so a match means the text is unchanged.
                guard let self, queryGeneration == self.generation,
                      self.knownUTF16Length == currentLength else {
                    completion(.failure(HighlightProvidingError.operationCancelled))
                    return
                }
                completion(.success(highlights))
            }
        }
    }

    nonisolated static func makeHighlightRanges(
        tokens: [TextMateHighlightToken],
        within queryRange: NSRange
    ) -> [HighlightRange] {
        var result: [HighlightRange] = []
        result.reserveCapacity(tokens.count)
        var lastEnd = queryRange.location
        let maxEnd = queryRange.location + queryRange.length

        for token in tokens {
            guard token.length > 0 else { continue }
            let start = max(token.location, lastEnd)
            let end = min(token.location + token.length, maxEnd)
            guard end > start else { continue }
            result.append(HighlightRange(
                range: NSRange(location: start, length: end - start),
                capture: token.kind.captureName
            ))
            lastEnd = end
        }
        return result
    }

    nonisolated private static func clamp(_ range: NSRange, toLength length: Int) -> NSRange {
        guard length > 0, range.location != NSNotFound else {
            return NSRange(location: 0, length: 0)
        }
        let start = min(max(0, range.location), length)
        let end = min(max(start, range.location + max(0, range.length)), length)
        return NSRange(location: start, length: end - start)
    }
}
