;; The entry file's `.*` import beside another module's same names (#11529).
(import shadow_globals)
(import shadow_funs.*)

(defmacro (from-template) : i64
  `(call-it directory))

(define (fill [out : (&mut out (__tl_dyn-array i64))]) : unit
  (foreach ([i : i64 0 8]) (set! (array-ref out i) (lane i))))

(define (main) : i64
  (let
    [out : (__tl_dyn-array i64) (__tl_make-array i64 8)]
    (fill (&mut out))
    (cond
      [(!= shadow_globals.directory 7) 1]
      [(!= (call-it directory) 42) 2]
      [(!= (call-it handler) 42) 3]
      [(!= (handler 41) 42) 4]
      [(!= (array-ref out 1) 42) 5]
      [(let
          [directory : i64 42]
          (!= (from-template) directory))
        6]
      [else 42])))