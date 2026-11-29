(import qualified_global_projection.provider as provider)
(import qualified_global_projection.provider.answer)
(import qualified_global_projection.provider.state as renamed)

(define (peek [value : (& i64)]) : i64
  (deref value))

(define (peek-text [value : (& str)]) : i64
  (length value))

(define (main) : i64
  (+
    (peek (& provider.answer))
    (peek (& qualified_global_projection.provider.answer))
    (peek (& answer))
    (peek (& provider.state.payload.score))
    (peek (& qualified_global_projection.provider.state.payload.score))
    provider.state.payload.score
    qualified_global_projection.provider.state.payload.score
    (peek (& renamed.payload.score))
    (peek-text (& provider.state.payload.text))))