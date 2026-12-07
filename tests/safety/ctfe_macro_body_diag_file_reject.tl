;; #10789: CTFE fuel exhaustion at a spanned node of an imported macro body is
;; located in the defining module's file, not at that line:col in this file.
(import ctfe_macro_body_diag_file_mod as m)

(define (main) : i64
  (m.spin))