import AppKit
import CodeEditLanguages
import CodeEditSourceEditor
import SwiftUI

package enum EditorThemeChoice: String, CaseIterable, Codable {
    case oneDark, light

    package var title: String { self == .oneDark ? "One Dark" : "Light" }
}

package struct EditorOptions: Codable, Equatable {
    package var theme: EditorThemeChoice = .oneDark
    package var fontFamily: String?
    package var fontSize: Double = 14
    package var tabSize: Int = 2
    package var lineNumbers = true
    package var wordWrap = true
    package var highlightActiveLine = true
    package var foldGutter = true
    package var bracketMatching = true

    package init() {}
}

@MainActor
package struct CodeEditor: View {
    @Binding private var text: String
    @Binding private var findVisible: Bool
    @State private var state = SourceEditorState()
    @State private var highlightProvider: TextMateHighlightProvider?
    private let language: CodeLanguage
    private let options: EditorOptions
    private let editable: Bool

    package init(text: Binding<String>, filename: String, options: EditorOptions, editable: Bool,
                 findVisible: Binding<Bool>,
                 makeTextMateSession: (@Sendable () -> any TextMateDocumentSession)? = nil) {
        _text = text
        _findVisible = findVisible
        _highlightProvider = State(initialValue: makeTextMateSession.map { TextMateHighlightProvider(makeSession: $0) })
        language = .detectLanguageFrom(url: URL(fileURLWithPath: filename),
                                       prefixBuffer: String(text.wrappedValue.prefix(512)))
        self.options = options
        self.editable = editable
    }

    package var body: some View {
        let font = options.fontFamily.flatMap { NSFont(name: $0, size: options.fontSize) }
            ?? NSFont.monospacedSystemFont(ofSize: options.fontSize, weight: .regular)
        SourceEditor($text, language: language,
                     configuration: SourceEditorConfiguration(
                        appearance: .init(theme: theme, font: font, wrapLines: options.wordWrap,
                                          tabWidth: options.tabSize,
                                          bracketPairEmphasis: options.bracketMatching ? .flash : nil),
                        behavior: .init(isEditable: editable, indentOption: .spaces(count: options.tabSize)),
                        peripherals: .init(showGutter: options.lineNumbers, showMinimap: false,
                                           showFoldingRibbon: options.foldGutter)),
                     state: $state,
                     highlightProviders: highlightProvider.map { [$0] })
        .preferredColorScheme(options.theme == .oneDark ? .dark : .light)
        .onChange(of: findVisible, initial: true) { _, visible in state.findPanelVisible = visible }
        .onChange(of: state.findPanelVisible) { _, visible in
            if let visible { findVisible = visible }
        }
    }

    private var theme: EditorTheme {
        let dark = options.theme == .oneDark
        let foreground = dark ? color(0xabb2bf) : color(0x24292f)
        let text = EditorTheme.Attribute(color: foreground)
        let accent = EditorTheme.Attribute(color: dark ? color(0xc678dd) : color(0x8250df))
        let type = EditorTheme.Attribute(color: dark ? color(0xe5c07b) : color(0x953800))
        let literal = EditorTheme.Attribute(color: dark ? color(0x98c379) : color(0x116329))
        let symbol = EditorTheme.Attribute(color: dark ? color(0x61afef) : color(0x0550ae))
        let muted = EditorTheme.Attribute(color: dark ? color(0x828997) : color(0x57606a))
        return EditorTheme(text: text, insertionPoint: foreground, invisibles: muted,
                           background: dark ? color(0x282c34) : color(0xffffff),
                           lineHighlight: options.highlightActiveLine
                               ? (dark ? color(0x2f333d) : color(0xf6f8fa))
                               : color(0x000000).withAlphaComponent(0),
                           selection: dark ? color(0x3e526e) : color(0xb6d7fe),
                           keywords: accent, commands: symbol, types: type, attributes: type,
                           variables: symbol, values: type, numbers: accent, strings: literal,
                           characters: literal, comments: muted)
    }

    private func color(_ rgb: UInt32) -> NSColor {
        NSColor(srgbRed: CGFloat((rgb >> 16) & 255) / 255,
                green: CGFloat((rgb >> 8) & 255) / 255, blue: CGFloat(rgb & 255) / 255, alpha: 1)
    }
}
