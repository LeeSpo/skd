# CodeEditLanguages (trimmed)

Source: https://github.com/CodeEditApp/CodeEditLanguages at 0.1.20
(`331d5dbc5fc8513be5848fce8a2a312908f36a11`), MIT licensed.

skd highlights code with TextMate grammars in `rust-core`, so this copy keeps only the
language metadata and detection that CodeEditSourceEditor needs (comments, indentation,
file-type detection). Changes from upstream:

- `Package.swift` drops the `CodeLanguagesContainer` binary target, the `Resources`
  query bundle, the docs and the tests.
- `CodeLanguage.swift` no longer imports `CodeLanguages_Container`; `tsLanguage` is
  always `nil` and `resourceURL` is `nil`.

Every other file is byte-for-byte upstream. When CodeEditSourceEditor moves to a new
CodeEditLanguages version, copy the new sources and reapply the two changes above.
