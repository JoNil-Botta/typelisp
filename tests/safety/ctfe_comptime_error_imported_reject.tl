;; #7946: a `comptime-error` in an imported macro is located in the defining
;; module's file; this file's call site is the expansion frame.
(import ctfe_comptime_error_imported_mod as m)

(define (main) : i64
  (begin
    (m.refuse 1)
    0))