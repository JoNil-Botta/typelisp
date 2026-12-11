## Lexer and reader (#7363)

Mark 8 declarations. Each carries an `Err` string or a `token.SourceError`,
so a discard loses a lex or read failure.

| Module | Count | Declarations | Rationale |
| --- | ---: | --- | --- |
| `lex` | 6 | `ResultTokens`, `ResultSpannedTokens`, `ResultLexIntoSpanned`, `ResultLexChar`, `ResultMaybeLexCharLiteral`, `ResultStringLiteral` | Preserve lex errors. `ResultMaybeLexCharLiteral` combines absence (`No`) with an error. |
| `read` | 2 | `ResultSexpr`, `ResultSpannedSexpr` | Preserve read errors. |

Exclusions:

- `LexerInternOwner` is an intern capability and `LexPosition` a cursor.
- `SexprView`, `SpannedSexpr` and `SpannedSexprView` are syntax values.

`tests/tlci/lex-read-must-use.cases` checks discarded and handled lexer and
reader results through source imports.
