;; #10789: CTFE fuel exhaustion in an imported macro body is located at the
;; innermost spanned node in the defining module's file, not at 1:1 here.
(import ctfe_macro_body_diag_file_mod as m)

(define (main) : i64
  (m.spin))