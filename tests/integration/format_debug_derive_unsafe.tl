(import stdlib.debug)
(import stdlib.format)
(import stdlib.string)

(defenum Link
  (End)
  (Next (Box Link))
  (Address (MutPtr i64)))

(defstruct Tree
  (:lifetimes a)
  (branch (& a Link))
  (empty (__tl_dyn-array (Tuple (Ptr i64)))))

(import (stdlib.debug.derive (type (Tree a))) as tree)

(defstruct Tagged
  (n i64))

(defstruct HasHook
  (item Tagged))

(define calls : i64
  0)

(unsafe
  ;; lint-allow: function-name-case -- the hook name includes its nominal type.
  (define (debug-Tagged
    [v : (& v Tagged)]
    [sink : (&mut s format.Formatter)]
    [ctx : format.DebugContext]) : format.FormatResult
    (+= calls 1)
    (format.debug-child! sink ctx v.n)
    (format.formatter-result sink)))

(import (stdlib.debug.derive HasHook) as has-hook)

(define (chain [depth : i64]) : Link
  (if (= depth 0)
    (unsafe
      (Link.Address (int->ptr 1 : (MutPtr i64))))
    (Link.Next (box (chain (- depth 1))))))

(define (render [link : (& a Link)]) : String
  (let
    [value (Tree link (__tl_make-array (Tuple (Ptr i64)) 0))]
    (unsafe
      (format.format "{:?}" value))))

(define (main) : i64
  (let
    [one (chain 0)]
    [many (chain 33)]
    [end : Link Link.End]
    [hook (HasHook (Tagged 15))]
    (if (and
      (string.eq
        (unsafe
          (format.format "{:X?}" hook))
        "HasHook { item: F }")
      (= calls 1)
      (string.eq (render (& end)) "Tree { branch: End, empty: [] }")
      (string.eq (render (& one)) "Tree { branch: Address(0x1), empty: [] }")
      (string.contains (render (& many)) "Next(...)"))
      42
      1)))