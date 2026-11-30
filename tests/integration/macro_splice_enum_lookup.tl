;; Enum lookups across macro splices: every generated module below defines an
;; enum named `Choice`, and the root module defines enums between the splices.
;; Each lookup must see the program as it is after the splice before it, so an
;; enum index that outlived a splice would miss a variant or pick another
;; module's `Choice`.
(import stdlib.comptime)

(defmacro (choice-family [T : type]) : Module
  (let
    [name : comptime.Expr
      (comptime.expr-var
        (comptime.string-append "generated.choice_family." (type-key T)))]
    `(begin
      (module ,name)
      (defenum Choice
        (Nothing)
        (Holding ,T))
      (define (held-or [choice : Choice] [fallback : ,T]) : ,T
        (match choice
          [(Nothing) fallback]
          [(Holding value) value])))))

(defenum Choice
  (Off)
  (On i64))

(import (choice-family i64) as ints)

(defenum Late
  (Early)
  (After i64))

(import (choice-family bool) as flags)

(define (root-value [choice : Choice]) : i64
  (match choice
    [(Off) 0]
    [(On value) value]))

(define (late-value [late : Late]) : i64
  (match late
    [(Early) 0]
    [(After value) value]))

(define (main) : i64
  (+
    (ints.held-or (ints.Holding 30) 0)
    (ints.held-or (ints.Nothing) 4)
    (root-value (On 3))
    (late-value (After 3))
    (if (flags.held-or (flags.Holding true) false)
      2
      0)
    (if (flags.held-or (flags.Nothing) false)
      100
      0)))