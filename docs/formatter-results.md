# Formatter result handling

The six formatter lexer and CST results transferred from #7363 to #7461
carry source errors. The rules and CLI results also require callers to
acknowledge recoverable failures.

| Result enum | Producer | Consumer and reason for `(:must-use)` |
| --- | --- | --- |
| `ResultFormatTokenStream` | `format-lex-mode-result`, `format-lex-result` | Strict CST parsing and lint baseline tokenization need lexical errors. Editor recovery handles its fallback explicitly. |
| `ResultFmtMaybeCharEnd` | `fmt-char-close-error`, `fmt-scan-apostrophe-char-end-result` | The lexer treats `No` as a quote prefix, `Ok` as a character literal, and `Err` as malformed character syntax. |
| `ResultFormatCst` | `parse-format-tokens-result`, `parse-format-source-result` | Rendering needs to propagate source parse errors. |
| `ResultFormatParsedCst` | `fmt-parse-one-primary-result`, `fmt-parse-projection-suffix-result`, `fmt-parse-one-result` | Prefix and sequence parsing need errors from individual forms. |
| `ResultFormatParsedCstList` | `fmt-parse-seq-result` | Delimited forms and the top-level parser need errors from nested forms. |
| `ResultFormatParseSeqEnd` | `fmt-parse-seq-into-result` | The sequence parser uses the closing offset and propagates errors for malformed or unclosed sequences. |
| `ResultFormatString` | `format-rules-render-source-width-result` | CLI, editor, and expansion consumers handle source errors before using rendered text. |
| `ResultFmtConfig` | `fmt-config-from` | CLI dispatch reports invalid input and options. |
| `ResultFmtWrite` | `fmt-try-write-formatted-file` | The CLI reports a destination write failure and returns a failing status. |

`parse-format-tokens-result` ignores the final cursor only after the
sequence succeeds. The parse error still propagates through `try`.
`FormatParsedCst` and `FormatParsedCstList` are successful parse payloads.
`FormatCst`, `FormatToken`, and `FmtConfig` are syntax or configuration
values. All five are unmarked.
