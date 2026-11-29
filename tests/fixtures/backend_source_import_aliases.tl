(import stdlib.string as text)
(import stdlib.string.string-length as size)
(import stdlib.arena)
(import stdlib.core_macros as logic)

(define (qualified-length [_arena : arena.Arena] [value : (& value str)]) : i64
  (text.string-length value))

(define (view-identity [value : (& value str)]) : (& value str)
  value)

(define (view-at-register-boundary
  [_a : i64]
  [_b : i64]
  [_c : i64]
  [_d : i64]
  [_e : i64]
  [value : (& value str)]
  [expected : char]) : bool
  (let
    [returned (view-identity value)]
    (and (= (size returned) 3) (= (text.string-ref returned 0) expected))))

(cfg
  linux
  (define selected-target : i64
    41))
(cfg
  windows
  (define selected-target : i64
    43))

(define (main) : i64
  (if (and
    (=
      (qualified-length
        (unsafe
          (arena.from-raw-handle 0))
        "abc")
      3)
    (= (size "ok") 2)
    (view-at-register-boundary 1 2 3 4 5 "abc" 'a')
    (logic.or false true)
    (= (text.string-length "import") 6)
    (cfg linux (= selected-target 41) (= selected-target 43)))
    42
    1))