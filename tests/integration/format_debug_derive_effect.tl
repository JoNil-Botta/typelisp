(import stdlib.comptime)
(import stdlib.debug)
(import stdlib.format)
(import stdlib.string)

(defstruct Safe
  (n i64))

(defstruct Leaf
  (p (Ptr i64)))

(defenum Loop
  (Empty)
  (Again (Box Loop))
  (Hit Leaf))

(defstruct Hooked
  (n i64))

(defstruct ContainsHook
  (child (Box Hooked)))

(unsafe
  ;; lint-allow: function-name-case -- the hook name includes its nominal type.
  (define (debug-Hooked
    [_v : (& v Hooked)]
    [sink : (&mut s format.Formatter)]
    [_ctx : format.DebugContext]) : format.FormatResult
    (format.formatter-result sink)))

(import (stdlib.debug.derive ContainsHook) as contains-hook)
(import (stdlib.debug.derive (type (&mut r Loop))) as mutable)
(import (stdlib.debug.derive Loop) as first)
(import (stdlib.debug.derive (type (& s Loop))) as shared)
(import (stdlib.debug.derive Loop) as again)
(import (stdlib.debug.derive Safe) as safe)
(import (stdlib.debug.derive (type (& s Safe))) as safe-ref)

(defmacro (marked? [registration : Module]) : bool
  (let
    [owner : String (comptime.module-name registration)]
    (comptime.expr-bool
      (comptime.module-value? owner "debug-root-requires-unsafe"))))

(define (main) : i64
  (let
    [v : Loop Loop.Empty]
    (if (and
      (marked? contains-hook)
      (marked? first)
      first.debug-root-requires-unsafe
      (marked? again)
      (marked? mutable)
      mutable.debug-root-requires-unsafe
      (marked? shared)
      shared.debug-root-requires-unsafe
      (not (marked? safe))
      (not (marked? safe-ref))
      (string.eq
        (unsafe
          (format.format "{:?}" v))
        "Empty")
      (string.eq (format.format "{:?}" (Safe 7)) "Safe { n: 7 }"))
      42
      1)))